-- Aplica en el OS los cambios de fecha que se hacen en Cowlendar (evento booking.rescheduled).
-- Mueve la reserva de Shopify del pedido al taller de la nueva fecha. No toca talleres ya cerrados
-- (ni el de origen ni el de destino): esos casos quedan en needs_review con una nota.
begin;
alter table public.os_cowlendar_webhook_events drop constraint if exists os_cowlendar_webhook_events_processing_status_check;
alter table public.os_cowlendar_webhook_events add constraint os_cowlendar_webhook_events_processing_status_check
  check (processing_status = any (array['received','staged','needs_review','ignored','applied']));

create or replace function private.os_cow_review(p_event_id text, p_note text) returns void language sql security definer set search_path = '' as $f$
  update public.os_cowlendar_webhook_events set processing_status = 'needs_review', processed_at = now(), notes = p_note where event_id = p_event_id;
$f$;

create or replace function private.os_apply_cowlendar_reschedule(p_event_id text)
returns text language plpgsql security definer set search_path = '' as $$
declare e record; r record; v_target uuid; v_src_status text; v_tgt_status text; v_note text;
begin
  select * into e from public.os_cowlendar_webhook_events where event_id = p_event_id;
  if e is null or e.event_type <> 'booking.rescheduled' or e.booking_starts_at is null then return 'skip'; end if;
  -- si hay un cambio más reciente para la misma reserva, este ya no manda
  if exists (select 1 from public.os_cowlendar_webhook_events x where x.booking_id = e.booking_id and x.event_type = 'booking.rescheduled' and x.event_created_at > e.event_created_at) then
    update public.os_cowlendar_webhook_events set processing_status = 'ignored', processed_at = now(), notes = 'Superado por un cambio posterior' where event_id = p_event_id;
    return 'superseded';
  end if;
  select res.* into r from public.reservations res
   where res.external_reference like '%/Order/' || e.order_id || '/%' and res.status = 'confirmed'
   order by (res.seats = e.booking_quantity) desc, res.created_at limit 1;
  if r is null then perform private.os_cow_review(p_event_id, 'Sin reserva del pedido en el OS'); return 'review'; end if;
  select id, status into v_target, v_tgt_status from public.workshop_sessions
   where starts_at = e.booking_starts_at and status <> 'cancelled' order by created_at limit 1;
  if v_target = r.session_id then
    update public.os_cowlendar_webhook_events set processing_status = 'applied', processed_at = now(), notes = 'Ya estaba en esa fecha' where event_id = p_event_id;
    return 'same';
  end if;
  select status into v_src_status from public.workshop_sessions where id = r.session_id;
  if v_src_status = 'completed' then perform private.os_cow_review(p_event_id, 'La reserva está en un taller ya cerrado; no se mueve'); return 'review'; end if;
  if v_target is null then
    insert into public.workshop_sessions (title, starts_at, ends_at, capacity, status, location)
    values ('Taller de velas y jabones', e.booking_starts_at, e.booking_starts_at + interval '2 hours 15 minutes', 18, 'scheduled', 'Gran Vía 69, Madrid')
    returning id, status into v_target, v_tgt_status;
  end if;
  if v_tgt_status <> 'scheduled' then perform private.os_cow_review(p_event_id, 'El taller de destino está cerrado o no admite reservas'); return 'review'; end if;
  begin
    update public.reservations set session_id = v_target where id = r.id;
  exception when others then
    perform private.os_cow_review(p_event_id, 'No se pudo mover: ' || sqlerrm); return 'review';
  end;
  update public.os_cowlendar_webhook_events set processing_status = 'applied', processed_at = now(),
    notes = 'Reserva movida al ' || to_char(e.booking_starts_at at time zone 'Europe/Madrid', 'DD/MM HH24:MI') where event_id = p_event_id;
  return 'applied';
end $$;

create or replace function private.trg_cowlendar_reschedule() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.event_type = 'booking.rescheduled' and new.processing_status in ('received','staged') then
    perform private.os_apply_cowlendar_reschedule(new.event_id);
  end if;
  return null;
end $$;
drop trigger if exists apply_cowlendar_reschedule on public.os_cowlendar_webhook_events;
create trigger apply_cowlendar_reschedule after insert on public.os_cowlendar_webhook_events
  for each row execute function private.trg_cowlendar_reschedule();
commit;

-- Marcar como revisado un aviso de Cowlendar desde el Centro de alertas (solo administración).
create or replace function public.os_cowlendar_mark_reviewed(p_event_id text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not (select private.is_admin()) then raise exception 'Solo administración'; end if;
  update public.os_cowlendar_webhook_events set processing_status = 'ignored', processed_at = now(),
    notes = coalesce(notes || ' · ', '') || 'revisado en el OS' where event_id = p_event_id and processing_status = 'needs_review';
end $$;
revoke all on function public.os_cowlendar_mark_reviewed(text) from public, anon;
grant execute on function public.os_cowlendar_mark_reviewed(text) to authenticated, service_role;
