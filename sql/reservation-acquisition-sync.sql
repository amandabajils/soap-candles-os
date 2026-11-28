-- Captación («¿Cómo nos has conocido?») de las reservas de Shopify/Cowlendar, sin intervención manual.
-- Fuentes: el webhook de Cowlendar (form_data) y, para reservas antiguas, los correos de Cowlendar en Gmail.
-- Nunca sobrescribe una captación ya registrada.
begin;

alter table public.os_reservation_acquisition drop constraint if exists os_reservation_acquisition_source_system_check;
alter table public.os_reservation_acquisition add constraint os_reservation_acquisition_source_system_check
  check (source_system = any (array['cowlendar_email', 'cowlendar_webhook', 'manual', 'shopify', 'other']));

create or replace function public.os_cowlendar_answer(p_payload jsonb)
returns text language sql immutable set search_path = '' as $$
  select nullif(trim(coalesce(
    p_payload->'data'->'form_data'->>'¿Cómo nos has conocido?',
    p_payload->'data'->'form_data'->>'¿Cómo nos conociste?')), '')
$$;

-- Rellena desde los eventos de webhook: por booking (cowlendar:<id>) o por pedido Shopify.
create or replace function public.os_sync_acquisition_from_cowlendar()
returns integer language sql security definer set search_path = '' as $$
  with ans as (
    select distinct on (e.booking_id) e.booking_id, e.order_id, e.event_id, public.os_cowlendar_answer(e.payload) as src
    from public.os_cowlendar_webhook_events e
    where public.os_cowlendar_answer(e.payload) is not null
    order by e.booking_id, e.received_at desc
  ), m as (
    select distinct on (r.id) r.id, a.src, a.event_id
    from public.reservations r
    join ans a on r.external_reference = 'cowlendar:' || a.booking_id
      or split_part(r.external_reference, '/gid://shopify/LineItem/', 1) = 'gid://shopify/Order/' || a.order_id
    where r.source = 'shopify'
    order by r.id
  ), ins as (
    insert into public.os_reservation_acquisition (reservation_id, discovery_source, source_system, source_reference, updated_at, notes)
    select id, src, 'cowlendar_webhook', event_id, now(), 'Respuesta del formulario de Cowlendar'
    from m
    on conflict (reservation_id) do nothing
    returning 1
  )
  select count(*)::int from ins
$$;
revoke all on function public.os_sync_acquisition_from_cowlendar() from public, anon, authenticated;
grant execute on function public.os_sync_acquisition_from_cowlendar() to service_role;

-- Disparo automático: al llegar un evento de Cowlendar y al crearse una reserva de Shopify.
create or replace function private.trg_sync_acquisition()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  perform public.os_sync_acquisition_from_cowlendar();
  return null;
end $$;

drop trigger if exists sync_acquisition_on_cowlendar_event on public.os_cowlendar_webhook_events;
create trigger sync_acquisition_on_cowlendar_event
  after insert or update on public.os_cowlendar_webhook_events
  for each statement execute function private.trg_sync_acquisition();

drop trigger if exists sync_acquisition_on_reservation on public.reservations;
create trigger sync_acquisition_on_reservation
  after insert on public.reservations
  for each statement execute function private.trg_sync_acquisition();

-- Correos antiguos de Cowlendar: empareja por email del cliente + hora del taller (y nombre si hay varias).
create or replace function public.os_import_cowlendar_acquisition_emails(p_items jsonb)
returns table (matched int, ambiguous int, unmatched int)
language plpgsql set search_path = '' as $$
declare it record; v_ids uuid[]; n_m int := 0; n_a int := 0; n_u int := 0;
begin
  for it in select * from jsonb_to_recordset(coalesce(p_items, '[]'::jsonb))
    as x(message_id text, email text, starts_at timestamptz, name text, answer text)
    where answer is not null and starts_at is not null
  loop
    -- 1) mismo email y misma hora: todas las reservas de ese cliente en ese taller comparten respuesta
    select array_agg(r.id) into v_ids
    from public.reservations r
    join public.workshop_sessions s on s.id = r.session_id
    join public.reservation_contacts c on c.reservation_id = r.id
    where r.source = 'shopify' and s.starts_at = it.starts_at
      and it.email is not null and lower(c.email) = lower(it.email);
    -- 2) reserva movida de fecha: el email identifica una única reserva de Shopify
    if v_ids is null and it.email is not null then
      select array_agg(r.id) into v_ids
      from public.reservations r join public.reservation_contacts c on c.reservation_id = r.id
      where r.source = 'shopify' and lower(c.email) = lower(it.email)
      having count(*) = 1;
    end if;
    -- 3) sin email: nombre exacto y misma hora, solo si es única
    if v_ids is null then
      select array_agg(r.id) into v_ids
      from public.reservations r join public.workshop_sessions s on s.id = r.session_id
      left join public.reservation_contacts c on c.reservation_id = r.id
      where r.source = 'shopify' and s.starts_at = it.starts_at and c.email is null
        and lower(trim(r.booking_name)) = lower(trim(it.name))
      having count(*) = 1;
    end if;
    if coalesce(array_length(v_ids, 1), 0) >= 1 then
      insert into public.os_reservation_acquisition (reservation_id, discovery_source, source_system, source_reference, updated_at, notes)
      select unnest(v_ids), it.answer, 'cowlendar_email', 'gmail:' || it.message_id, now(), 'Respuesta del correo de Cowlendar (Gmail)'
      on conflict (reservation_id) do nothing;
      n_m := n_m + 1;
    else n_u := n_u + 1;
    end if;
    v_ids := null;
  end loop;
  return query select n_m, n_a, n_u;
end $$;
revoke all on function public.os_import_cowlendar_acquisition_emails(jsonb) from public, anon, authenticated;
grant execute on function public.os_import_cowlendar_acquisition_emails(jsonb) to service_role;

commit;
