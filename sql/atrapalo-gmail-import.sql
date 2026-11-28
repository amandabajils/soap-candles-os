-- Ingesta de correos de Atrápalo (Gmail, solo lectura) en el OS. Sustituye a la revisión con ChatGPT.
-- Reglas:
--  * Deduplicación por ID de correo (external_sync_events: provider 'atrapalo', event_type 'gmail_booking').
--  * Orden temporal: un correo más antiguo que el último procesado para ese localizador se ignora
--    (un correo viejo nunca reactiva una reserva cancelada).
--  * Confirmación nueva: crea la reserva si hay taller a esa hora y cabe; si no cabe (trigger de aforo),
--    va a la bandeja como sobreaforo sin aumentar el cupo. Taller cerrado o datos distintos -> revisión.
--  * Localizadores ya gestionados fuera del correo (registro de ventas, cambios, sobreaforo, bandeja) no se recrean.
--  * Cancelación: cancela la reserva confirmada salvo en talleres cerrados (revisión); actualiza el registro de ventas.
--  * Registro de ventas (atrapalo_booking_ledger): alta de reservas nuevas con el total del correo (venta, no cobro).
begin;

create or replace function public.os_import_atrapalo_gmail(p_events jsonb)
returns table (processed int, created int, cancelled int, needs_review int, skipped int)
language plpgsql
set search_path = ''
as $$
declare
  e record; v_session uuid; v_session_status text; v_res public.reservations%rowtype;
  v_last timestamptz; v_outcome text; v_reason text; v_known boolean; v_new_id uuid;
  n_processed int := 0; n_created int := 0; n_cancelled int := 0; n_review int := 0; n_skipped int := 0;
begin
  for e in
    select * from jsonb_to_recordset(coalesce(p_events, '[]'::jsonb)) as x(
      message_id text, received_at timestamptz, kind text, localizador text, starts_at timestamptz,
      name text, seats int, total numeric)
    where message_id is not null and localizador ~ '^A[0-9]{7,9}$' and kind in ('confirmed', 'cancelled')
    order by received_at, message_id
  loop
    -- dedupe por mensaje
    if exists (select 1 from public.external_sync_events s where s.provider = 'atrapalo' and s.event_type = 'gmail_booking' and s.external_id = e.message_id) then
      n_skipped := n_skipped + 1; continue;
    end if;

    v_outcome := 'processed'; v_reason := null;
    select max((s.payload->>'received_at')::timestamptz) into v_last
    from public.external_sync_events s
    where s.provider = 'atrapalo' and s.event_type = 'gmail_booking' and s.payload->>'localizador' = e.localizador;

    select * into v_res from public.reservations r where r.source = 'atrapalo' and r.external_reference = e.localizador
    order by r.created_at desc limit 1;

    if v_last is not null and e.received_at < v_last then
      v_reason := 'older_than_latest_email';
    elsif exists (select 1 from jsonb_to_recordset(p_events) as y(localizador text, received_at timestamptz, message_id text)
                  where y.localizador = e.localizador and (y.received_at, y.message_id) > (e.received_at, e.message_id)) then
      v_reason := 'superseded_by_newer_email';
    elsif e.kind = 'confirmed' then
      if v_res.id is not null then
        if v_res.status <> 'confirmed' then
          v_outcome := 'needs_review'; v_reason := 'confirmation_for_' || v_res.status || '_reservation';
        elsif v_res.seats <> e.seats or (select s.starts_at from public.workshop_sessions s where s.id = v_res.session_id) <> e.starts_at then
          v_outcome := 'needs_review'; v_reason := 'differs_from_os';
        else
          v_reason := 'already_in_os';
        end if;
      else
        v_known := exists (select 1 from public.atrapalo_booking_ledger l where l.external_reference = e.localizador)
          or exists (select 1 from public.os_reservation_changes c where c.source = 'atrapalo' and c.external_reference = e.localizador)
          or exists (select 1 from public.os_confirmed_external_overflow o where o.source = 'atrapalo' and o.external_reference = e.localizador)
          or exists (select 1 from public.os_external_booking_inbox i where i.source = 'atrapalo' and i.external_reference = e.localizador);
        if v_known then
          v_reason := 'handled_outside_email';
        else
          select s.id, s.status into v_session, v_session_status from public.workshop_sessions s where s.starts_at = e.starts_at
          order by s.created_at limit 1;
          if v_session is null then
            v_outcome := 'needs_review'; v_reason := 'no_session_at_time';
          else
            begin
              insert into public.reservations (session_id, booking_name, seats, source, status, external_reference, created_at)
              values (v_session, e.name, e.seats, 'atrapalo', 'confirmed', e.localizador, e.received_at)
              returning id into v_new_id;
              n_created := n_created + 1; v_reason := 'created';
            exception when others then
              v_outcome := 'needs_review';
              v_reason := case when sqlerrm like '%plazas%' then 'overflow' when sqlerrm like '%cerrados%' then 'session_closed' else 'insert_failed' end;
              v_new_id := null;
            end;
          end if;
          if v_outcome = 'needs_review' then
            insert into public.os_external_booking_inbox (source, external_reference, booking_name, starts_at, seats, paid_amount, booking_status, review_status, reason, notes)
            values ('atrapalo', e.localizador, e.name, e.starts_at, e.seats, coalesce(e.total, 0), 'confirmed', 'pending',
              case v_reason when 'overflow' then 'Sobreaforo: no quedan plazas; no se aumenta el cupo'
                            when 'session_closed' then 'Taller cerrado: no se modifica'
                            when 'no_session_at_time' then 'No hay taller programado a esa hora'
                            else 'No se pudo registrar automáticamente' end,
              'Correo Gmail ' || e.message_id)
            on conflict (source, external_reference) do nothing;
          end if;
          insert into public.atrapalo_booking_ledger (external_reference, booking_name, seats, confirmation_at, original_session_at, booking_status, gross_amount, os_reservation_id, notes, updated_at)
          values (e.localizador, e.name, e.seats, e.received_at, e.starts_at, 'confirmed', e.total, v_new_id, 'Alta desde correo de confirmación (Gmail)', now())
          on conflict (external_reference) do nothing;
        end if;
      end if;
      -- reserva ya existente sin registro de ventas: completar el registro (no sobrescribe)
      if v_res.id is not null and v_res.status = 'confirmed' and v_reason = 'already_in_os' then
        insert into public.atrapalo_booking_ledger (external_reference, booking_name, seats, confirmation_at, original_session_at, booking_status, gross_amount, os_reservation_id, notes, updated_at)
        values (e.localizador, e.name, e.seats, e.received_at, e.starts_at, 'confirmed', e.total, v_res.id, 'Completado desde correo de confirmación (Gmail)', now())
        on conflict (external_reference) do nothing;
      end if;
    else -- cancelled
      if v_res.id is not null and v_res.status = 'confirmed' then
        begin
          update public.reservations set status = 'cancelled', updated_at = now() where id = v_res.id;
          insert into public.os_reservation_changes (source, external_reference, change_type, original_starts_at, seats, status, notes, source_reference)
          values ('atrapalo', e.localizador, 'cancelled', e.starts_at, e.seats, 'verified', 'Cancelación recibida por correo de Atrápalo', 'gmail:' || e.message_id)
          on conflict (source, external_reference, change_type) do nothing;
          n_cancelled := n_cancelled + 1; v_reason := 'cancelled';
        exception when others then
          v_outcome := 'needs_review'; v_reason := case when sqlerrm like '%cerrados%' then 'cancel_on_closed_session' else 'cancel_failed' end;
        end;
      else
        v_reason := coalesce('already_' || v_res.status, 'cancel_without_os_reservation');
      end if;
      update public.atrapalo_booking_ledger
      set booking_status = 'cancelled', updated_at = now(),
          notes = trim(both ' ' from coalesce(notes, '') || ' [Cancelación por correo Atrápalo ' || to_char(e.received_at at time zone 'Europe/Madrid', 'DD/MM/YYYY') || ']')
      where external_reference = e.localizador and booking_status = 'confirmed';
    end if;

    if v_outcome = 'needs_review' then n_review := n_review + 1; else n_processed := n_processed + 1; end if;
    insert into public.external_sync_events (provider, external_id, event_type, state, payload, error_message, processed_at)
    values ('atrapalo', e.message_id, 'gmail_booking', v_outcome,
      jsonb_build_object('localizador', e.localizador, 'kind', e.kind, 'received_at', e.received_at, 'starts_at', e.starts_at, 'seats', e.seats, 'outcome', v_reason),
      case when v_outcome = 'needs_review' then v_reason end, now())
    on conflict (provider, external_id, event_type) where external_id is not null do nothing;
    v_session := null; v_new_id := null; v_res := null;
  end loop;
  return query select n_processed, n_created, n_cancelled, n_review, n_skipped;
end;
$$;

revoke all on function public.os_import_atrapalo_gmail(jsonb) from public, anon, authenticated;
grant execute on function public.os_import_atrapalo_gmail(jsonb) to service_role;

create or replace function private.invoke_atrapalo_gmail_sync()
returns void language plpgsql security definer
set search_path to 'pg_catalog', 'public', 'extensions', 'vault'
as $$
declare token text;
begin
  select decrypted_secret into token from vault.decrypted_secrets where name = 'shopify_recovery_cron_token' order by created_at desc limit 1;
  if token is null or length(token) < 24 then raise exception 'Missing valid cron token'; end if;
  perform net.http_post(
    url := 'https://stiucnalemcwedlreaux.supabase.co/functions/v1/atrapalo-gmail-sync',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-recovery-cron-token', token),
    body := jsonb_build_object('mode', 'apply'), timeout_milliseconds := 120000);
end;
$$;
revoke all on function private.invoke_atrapalo_gmail_sync() from public, anon, authenticated;
commit;
-- Activación tras validar: select cron.schedule('soap-candles-atrapalo-gmail', '*/15 * * * *', 'select private.invoke_atrapalo_gmail_sync()');
