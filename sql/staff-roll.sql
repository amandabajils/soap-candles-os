-- Pasar lista desde el panel del equipo: solo nombre y plazas, sin contacto ni importes.
-- Disponible mientras el taller no esté cerrado.
create or replace function public.os_staff_roll(p_session_id uuid)
returns table (reservation_id uuid, name text, seats integer, present integer)
language plpgsql stable security definer set search_path to '' as $$
begin
  if not private.os_is_staff() then raise exception 'No autorizado'; end if;
  return query select r.id, btrim(r.booking_name), r.seats, a.present_seats
    from public.reservations r join public.workshop_sessions s on s.id = r.session_id
    left join public.attendance a on a.reservation_id = r.id
    where r.session_id = p_session_id and r.status = 'confirmed' and s.status = 'scheduled'
      and (s.starts_at at time zone 'Europe/Madrid')::date >= date '2026-12-18'
    order by lower(btrim(r.booking_name));
end $$;

create or replace function public.os_staff_set_present(p_reservation_id uuid, p_present integer)
returns void language plpgsql security definer set search_path to '' as $$
declare b record;
begin
  if not private.os_is_staff() then raise exception 'No autorizado'; end if;
  select r.seats, r.status, s.status as session_status, s.starts_at into b
    from public.reservations r join public.workshop_sessions s on s.id = r.session_id where r.id = p_reservation_id;
  if not found or b.status <> 'confirmed' then raise exception 'Esta reserva ya no está en la lista.'; end if;
  if b.session_status <> 'scheduled' then raise exception 'Este taller ya está cerrado.'; end if;
  if (b.starts_at at time zone 'Europe/Madrid')::date > (now() at time zone 'Europe/Madrid')::date then
    raise exception 'Podrás pasar lista el día del taller.';
  end if;
  if p_present is null or p_present not between 0 and b.seats then raise exception 'Número de personas no válido.'; end if;
  insert into public.attendance (reservation_id, present_seats, recorded_by, recorded_at)
  values (p_reservation_id, p_present, auth.uid(), now())
  on conflict (reservation_id) do update set present_seats = excluded.present_seats,
    recorded_by = excluded.recorded_by, recorded_at = now();
end $$;

revoke all on function public.os_staff_roll(uuid) from public, anon;
revoke all on function public.os_staff_set_present(uuid, integer) from public, anon;
grant execute on function public.os_staff_roll(uuid), public.os_staff_set_present(uuid, integer) to authenticated;
