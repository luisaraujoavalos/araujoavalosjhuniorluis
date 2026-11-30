

-- ---------------------------------------------------------------------
-- 1. Columnas nuevas en pedidos
-- ---------------------------------------------------------------------
alter table public.pedidos add column if not exists pagar_antes    timestamptz;   -- vence la reserva
alter table public.pedidos add column if not exists cobrando_desde timestamptz;   -- hay un cobro en curso


-- ---------------------------------------------------------------------
-- 2. Historial de intentos de pago (solo lo ve el admin)
-- ---------------------------------------------------------------------
create table if not exists public.pagos (
    id          bigint generated always as identity primary key,
    pedido_id   text not null references public.pedidos (id) on delete cascade,
    proveedor   text not null default 'culqi',
    cargo_id    text,                                  -- chr_... de Culqi
    monto       numeric(10, 2) not null,
    exitoso     boolean not null default false,
    mensaje     text not null default '',
    respuesta   jsonb not null default '{}'::jsonb,    -- respuesta completa de Culqi (tarjeta enmascarada)
    creado_en   timestamptz not null default now()
);
create index if not exists pagos_pedido_idx on public.pagos (pedido_id);
alter table public.pagos enable row level security;

drop policy if exists "pagos: admin lee" on public.pagos;
create policy "pagos: admin lee" on public.pagos for select to authenticated
    using ((select public.es_admin()));
grant select on public.pagos to authenticated;


-- ---------------------------------------------------------------------
-- 3. crear_pedido() actualizado
--    Cambios respecto a 04_pedidos.sql:
--    - tarjeta y yape nacen "Pendiente de pago" (antes nacían "Pagado"
--      sin cobrar nada) y la reserva vence en 30 minutos.
--    - transferencia: "Pendiente de pago" hasta que el admin la verifique.
--    - pagoefectivo queda desactivado hasta integrarlo con Culqi.
-- ---------------------------------------------------------------------
create or replace function public.crear_pedido(
    p_items         jsonb,
    p_entrega       jsonb,
    p_metodo        text,
    p_pago_detalle  text default '',
    p_cupon         text default '',
    p_nombre        text default '',
    p_telefono      text default '',
    p_dni           text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid          uuid := auth.uid();
    v_cliente      public.clientes%rowtype;
    v_linea        record;
    v_var          record;
    v_items        jsonb := '[]'::jsonb;
    v_oferta       boolean;
    v_precio       numeric(10, 2);
    v_subtotal     numeric(10, 2) := 0;
    v_cupon        public.cupones%rowtype;
    v_codigo       text := '';
    v_descuento    numeric(10, 2) := 0;
    v_envio_gratis boolean := false;
    v_envio        numeric(10, 2);
    v_zona         text;
    v_entrega      jsonb;
    v_estado       text;
    v_id           text;
begin
    if v_uid is null then
        raise exception 'NECESITA_SESION';
    end if;
    select * into v_cliente from public.clientes where id = v_uid;
    if not found then
        raise exception 'SIN_PERFIL';
    end if;

    if p_metodo = 'pagoefectivo' then
        raise exception 'METODO_NO_DISPONIBLE';
    end if;
    if p_metodo not in ('tarjeta', 'yape', 'transferencia', 'contraentrega') then
        raise exception 'METODO_INVALIDO';
    end if;
    if jsonb_typeof(p_items) is distinct from 'array' or jsonb_array_length(p_items) = 0 then
        raise exception 'CARRITO_VACIO';
    end if;
    if jsonb_array_length(p_items) > 30 then
        raise exception 'DEMASIADOS_ITEMS';
    end if;

    if p_entrega ->> 'tipo' = 'recojo' then
        v_zona := 'recojo';
        v_entrega := jsonb_build_object('tipo', 'recojo',
            'direccion', left(coalesce(p_entrega ->> 'direccion', ''), 200), 'distrito', '');
    else
        v_zona := case when p_entrega ->> 'zona' = 'provincia' then 'provincia' else 'lima' end;
        if coalesce(trim(p_entrega ->> 'direccion'), '') = '' then
            raise exception 'FALTA_DIRECCION';
        end if;
        v_entrega := jsonb_build_object('tipo', 'domicilio',
            'direccion',    left(coalesce(p_entrega ->> 'direccion', ''), 200),
            'distrito',     left(coalesce(p_entrega ->> 'distrito', ''), 80),
            'referencia',   left(coalesce(p_entrega ->> 'referencia', ''), 200),
            'departamento', left(coalesce(p_entrega ->> 'departamento', ''), 40),
            'zona',         v_zona);
    end if;

    for v_linea in
        select x.producto_id, x.talla, x.color, sum(x.cantidad)::int as cantidad
        from jsonb_to_recordset(p_items) as x(producto_id text, talla text, color text, cantidad int)
        group by x.producto_id, x.talla, x.color
        order by x.producto_id, x.talla, x.color
    loop
        if v_linea.cantidad is null or v_linea.cantidad < 1 or v_linea.cantidad > 20 then
            raise exception 'CANTIDAD_INVALIDA';
        end if;

        select v.id as variante_id, v.stock, p.nombre, p.categoria_id, p.precio, p.descuento,
               p.campana_id, p.oferta_hasta, p.imagen, p.activo
          into v_var
        from public.variantes v
        join public.productos p on p.id = v.producto_id
        where v.producto_id = v_linea.producto_id
          and v.talla = v_linea.talla
          and v.color = v_linea.color
        for update of v;

        if not found or not v_var.activo then
            raise exception 'NO_EXISTE: %', v_linea.producto_id;
        end if;
        if v_var.stock < v_linea.cantidad then
            raise exception 'SIN_STOCK: % (talla %, %): quedan %', v_var.nombre, v_linea.talla, v_linea.color, v_var.stock;
        end if;

        update public.variantes set stock = stock - v_linea.cantidad where id = v_var.variante_id;

        v_oferta := public.oferta_vigente(v_var.descuento, v_var.campana_id, v_var.oferta_hasta);
        v_precio := case when v_oferta then round(v_var.precio * (100 - v_var.descuento) / 100, 2) else v_var.precio end;
        v_subtotal := v_subtotal + v_precio * v_linea.cantidad;

        v_items := v_items || jsonb_build_array(jsonb_build_object(
            'producto_id', v_linea.producto_id, 'variante_id', v_var.variante_id,
            'nombre', v_var.nombre, 'categoria', v_var.categoria_id,
            'talla', v_linea.talla, 'color', v_linea.color, 'cantidad', v_linea.cantidad,
            'precio', v_precio, 'precio_lista', v_var.precio, 'oferta', v_oferta, 'imagen', v_var.imagen));
    end loop;

    if coalesce(trim(p_cupon), '') <> '' then
        select * into v_cupon from public.cupones where codigo = upper(trim(p_cupon)) and activo;
        if found and v_subtotal >= v_cupon.minimo then
            v_codigo := v_cupon.codigo;
            if v_cupon.tipo = 'porcentaje' then
                v_descuento := round(v_subtotal * v_cupon.valor / 100, 2);
            elsif v_cupon.tipo = 'monto' then
                v_descuento := least(v_cupon.valor, v_subtotal);
            else
                v_envio_gratis := true;
            end if;
        end if;
    end if;

    v_envio := case
        when v_zona = 'recojo' or v_envio_gratis or (v_subtotal - v_descuento) >= 199 then 0
        when v_zona = 'provincia' then 18
        else 10
    end;

    -- NUEVO: nada nace "Pagado". Solo la Edge Function lo marca, tras cobrar.
    v_estado := case when p_metodo = 'contraentrega' then 'Preparando' else 'Pendiente de pago' end;

    insert into public.pedidos (cliente_id, correo, nombre, telefono, dni, subtotal, descuento_cupon,
                                cupon_codigo, envio, total, metodo, pago_detalle, estado, entrega, pagar_antes)
    values (v_uid, v_cliente.correo,
            left(coalesce(nullif(trim(p_nombre), ''), v_cliente.nombre), 120),
            left(coalesce(p_telefono, ''), 20), left(coalesce(p_dni, ''), 12),
            v_subtotal, v_descuento, v_codigo, v_envio, v_subtotal - v_descuento + v_envio,
            p_metodo, left(coalesce(p_pago_detalle, ''), 120), v_estado, v_entrega,
            case when p_metodo in ('tarjeta', 'yape') then now() + interval '30 minutes' end)
    returning id into v_id;

    insert into public.pedido_items (pedido_id, producto_id, variante_id, nombre, categoria, talla, color,
                                     cantidad, precio, precio_lista, oferta, imagen)
    select v_id, x.producto_id, x.variante_id, x.nombre, x.categoria, x.talla, x.color,
           x.cantidad, x.precio, x.precio_lista, x.oferta, x.imagen
    from jsonb_to_recordset(v_items) as x(producto_id text, variante_id bigint, nombre text, categoria text,
         talla text, color text, cantidad int, precio numeric, precio_lista numeric, oferta boolean, imagen text);

    return public.pedido_json(v_id);
end;
$$;

revoke execute on function public.crear_pedido(jsonb, jsonb, text, text, text, text, text, text) from public, anon;
grant  execute on function public.crear_pedido(jsonb, jsonb, text, text, text, text, text, text) to authenticated;


-- ---------------------------------------------------------------------
-- 4. Funciones que SOLO usa la Edge Function (rol service_role)
-- ---------------------------------------------------------------------

-- a) Marca "cobro en curso". Si dos pestañas intentan pagar a la vez,
--    solo una lo consigue: así nunca se cobra dos veces el mismo pedido.
create or replace function public.reservar_cobro(p_pedido text, p_cliente uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    v jsonb;
begin
    update public.pedidos p
    set cobrando_desde = now()
    where p.id = p_pedido
      and p.cliente_id = p_cliente
      and p.estado = 'Pendiente de pago'
      and p.metodo in ('tarjeta', 'yape')
      and (p.pagar_antes is null or p.pagar_antes > now())
      and (p.cobrando_desde is null or p.cobrando_desde < now() - interval '2 minutes')
      and not exists (select 1 from public.pagos g where g.pedido_id = p.id and g.exitoso)
    returning to_jsonb(p.*) into v;
    return v;     -- null = no se puede cobrar (ya pagado, vencido o en curso)
end;
$$;

-- b) Guarda el resultado del cobro y, si salió bien, marca el pedido "Pagado"
create or replace function public.registrar_pago(p_pedido text, p_exito boolean, p_cargo_id text,
                                                 p_monto numeric, p_detalle text, p_mensaje text, p_respuesta jsonb)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
    insert into public.pagos (pedido_id, cargo_id, monto, exitoso, mensaje, respuesta)
    values (p_pedido, p_cargo_id, p_monto, p_exito, left(coalesce(p_mensaje, ''), 300), coalesce(p_respuesta, '{}'::jsonb));

    if p_exito then
        update public.pedidos
        set estado = 'Pagado', pago_detalle = left(coalesce(p_detalle, ''), 120), cobrando_desde = null, pagar_antes = null
        where id = p_pedido;
    else
        update public.pedidos set cobrando_desde = null where id = p_pedido;
    end if;
end;
$$;

revoke execute on function public.reservar_cobro(text, uuid) from public, anon, authenticated;
revoke execute on function public.registrar_pago(text, boolean, text, numeric, text, text, jsonb) from public, anon, authenticated;
grant  execute on function public.reservar_cobro(text, uuid) to service_role;
grant  execute on function public.registrar_pago(text, boolean, text, numeric, text, text, jsonb) to service_role;


-- ---------------------------------------------------------------------
-- 5. El cliente puede liberar su propia reserva sin pagar
--    (por ejemplo, si cambió el carrito antes de pagar). El stock vuelve
--    gracias al trigger de 05_admin.sql.
-- ---------------------------------------------------------------------
create or replace function public.cancelar_mi_pedido(p_id text)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
begin
    update public.pedidos p
    set estado = 'Cancelado'
    where p.id = p_id
      and p.cliente_id = auth.uid()
      and p.estado = 'Pendiente de pago'
      and p.metodo in ('tarjeta', 'yape')
      and (p.cobrando_desde is null or p.cobrando_desde < now() - interval '2 minutes')
      and not exists (select 1 from public.pagos g where g.pedido_id = p.id and g.exitoso);
    return found;
end;
$$;
revoke execute on function public.cancelar_mi_pedido(text) from public, anon;
grant  execute on function public.cancelar_mi_pedido(text) to authenticated;


-- ---------------------------------------------------------------------
-- 6. Tarea automática cada 10 minutos (pg_cron): cancela las reservas de
--    tarjeta/Yape vencidas y sin pago. El stock vuelve solo.
--    Si este bloque da error, activa "Cron" en Supabase → Integrations y
--    vuelve a ejecutar el archivo.
-- ---------------------------------------------------------------------
create extension if not exists pg_cron with schema pg_catalog;

do $$
begin
    perform cron.unschedule(jobid) from cron.job where jobname = 'novak-cancelar-vencidos';
end;
$$;

select cron.schedule(
    'novak-cancelar-vencidos',
    '*/10 * * * *',
    $tarea$
    update public.pedidos p
    set estado = 'Cancelado'
    where p.estado = 'Pendiente de pago'
      and p.metodo in ('tarjeta', 'yape')
      and p.pagar_antes < now()
      and (p.cobrando_desde is null or p.cobrando_desde < now() - interval '5 minutes')
      and not exists (select 1 from public.pagos g where g.pedido_id = p.id and g.exitoso)
    $tarea$
);

