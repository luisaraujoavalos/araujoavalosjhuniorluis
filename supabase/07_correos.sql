
create extension if not exists pg_net;

do $$
begin
    if not exists (select 1 from vault.secrets where name = 'novak_notificar_secreto') then
        perform vault.create_secret(
            replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''),
            'novak_notificar_secreto',
            'Secreto para que la base llame a la Edge Function notificar');
    end if;
end;
$$;


-- ---------------------------------------------------------------------
-- 2. Enviar un aviso a la Edge Function (en segundo plano)
-- ---------------------------------------------------------------------
create or replace function public.enviar_notificacion(p_tipo text, p_id text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_secreto text;
begin
    select decrypted_secret into v_secreto
    from vault.decrypted_secrets where name = 'novak_notificar_secreto' limit 1;
    if v_secreto is null then
        return;
    end if;
    perform net.http_post(
        url := 'https://zqtyxnjrsiydrokktqod.supabase.co/functions/v1/notificar',
        body := jsonb_build_object('tipo', p_tipo, 'id', p_id),
        headers := jsonb_build_object('Content-Type', 'application/json', 'x-novak-secreto', v_secreto),
        timeout_milliseconds := 10000
    );
exception when others then
    -- Un correo nunca debe impedir una compra, un reclamo o un registro
    raise warning 'NOVAK: no se pudo encolar el correo (% %): %', p_tipo, p_id, sqlerrm;
end;
$$;
revoke execute on function public.enviar_notificacion(text, text) from public, anon, authenticated;


-- ---------------------------------------------------------------------
-- 3. Triggers: cuándo se envía cada correo
-- ---------------------------------------------------------------------

-- Pedidos: al crearse y cada vez que cambia el estado
create or replace function public.tr_correo_pedido()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
    if new.es_ejemplo then
        return new;
    end if;
    if tg_op = 'INSERT' then
        perform public.enviar_notificacion('pedido_nuevo', new.id);
    elsif new.estado is distinct from old.estado then
        perform public.enviar_notificacion('pedido_estado', new.id);
    end if;
    return new;
end;
$$;
drop trigger if exists correo_pedido on public.pedidos;
create trigger correo_pedido
    after insert or update of estado on public.pedidos
    for each row execute function public.tr_correo_pedido();

-- Libro de Reclamaciones: copia al consumidor al registrarse y su respuesta
create or replace function public.tr_correo_reclamo()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
    if tg_op = 'INSERT' then
        perform public.enviar_notificacion('reclamo_nuevo', new.numero);
    elsif new.estado = 'Respondido' and new.respuesta is distinct from old.respuesta then
        perform public.enviar_notificacion('reclamo_respuesta', new.numero);
    end if;
    return new;
end;
$$;
drop trigger if exists correo_reclamo on public.reclamaciones;
create trigger correo_reclamo
    after insert or update of respuesta on public.reclamaciones
    for each row execute function public.tr_correo_reclamo();

-- Mensajes de contacto: aviso a la tienda
create or replace function public.tr_correo_mensaje()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
    perform public.enviar_notificacion('mensaje_nuevo', new.numero);
    return new;
end;
$$;
drop trigger if exists correo_mensaje on public.mensajes;
create trigger correo_mensaje
    after insert on public.mensajes
    for each row execute function public.tr_correo_mensaje();

-- Clientes nuevos: correo de bienvenida con el cupón
create or replace function public.tr_correo_bienvenida()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
    perform public.enviar_notificacion('bienvenida', new.id::text);
    return new;
end;
$$;
drop trigger if exists correo_bienvenida on public.clientes;
create trigger correo_bienvenida
    after insert on public.clientes
    for each row execute function public.tr_correo_bienvenida();


-- 4. TU SECRETO: copia el valor que aparece abajo (columna "secreto") 

select decrypted_secret as secreto
from vault.decrypted_secrets
where name = 'novak_notificar_secreto';