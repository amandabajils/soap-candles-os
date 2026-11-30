-- Remuneración al cerrar un taller teniendo en cuenta las instructoras asignadas con antelación.
-- Antes: solo leía os_session_facilitators y no hacía nada si ya existía un turno (aunque fuera "planned").
-- Ahora: si no hay facilitadoras apuntadas en el cierre, usa los turnos asignados; un turno "planned"
-- pasa a "confirmed" con el importe de la tarifa vigente. Nunca duplica ni toca turnos confirmados.
begin;
create or replace function public.os_sync_instructor_pay_for_session(p_session_id uuid)
returns void
language plpgsql
set search_path to 'public'
as $function$
declare v_date date; v_count integer; v_names text; v_name text; v_id uuid; v_model text; v_fixed numeric; v_amount numeric;
begin
 select (s.starts_at at time zone 'Europe/Madrid')::date, a.actual_attendees,
        coalesce(f.instructor_name,
          (select string_agg(i.display_name, ', ' order by i.display_name)
             from os_instructor_shifts sh join os_instructors i on i.id = sh.instructor_id
            where sh.session_id = s.id and sh.attendance_status in ('planned', 'confirmed')))
   into v_date, v_count, v_names
 from workshop_sessions s
 join os_session_attendance a on a.session_id = s.id
 left join os_session_facilitators f on f.session_id = s.id
 where s.id = p_session_id and s.status = 'completed';
 if v_date is null or v_date < '2026-11-01' or v_count is null or v_count < 1 or v_names is null then return; end if;
 for v_name in select trim(x) from regexp_split_to_table(regexp_replace(v_names, '\s+[yY]\s+', ',', 'g'), ',') x loop
  v_id := null;
  select i.id into v_id from os_instructors i where lower(i.display_name) = lower(v_name) limit 1;
  if v_id is null then continue; end if;
  select r.pay_model, r.fixed_amount_eur into v_model, v_fixed from os_instructor_pay_rules r
   where lower(r.instructor_name) = lower(v_name) and r.effective_from <= v_date and (r.effective_until is null or r.effective_until >= v_date)
   order by r.effective_from desc limit 1;
  if v_model = 'fixed' then v_amount := v_fixed;
  elsif v_model = 'zero' then v_amount := 0;
  elsif v_model = 'fran_scale' then
   select fs.amount_eur into v_amount from os_instructor_fran_scale fs
    where v_count between fs.min_attendees and fs.max_attendees and fs.effective_from <= v_date order by fs.effective_from desc limit 1;
  else v_amount := null; end if;
  if v_amount is null then continue; end if;
  update os_instructor_shifts
     set attendance_status = 'confirmed', pay_basis = 'per_session', rate_eur = v_amount, amount_eur = v_amount,
         notes = coalesce(notes || ' · ', '') || 'Asignada con antelación; importe calculado al cerrar según tarifa vigente',
         updated_at = now()
   where session_id = p_session_id and instructor_id = v_id and attendance_status = 'planned';
  if not found and not exists (select 1 from os_instructor_shifts sh where sh.session_id = p_session_id and sh.instructor_id = v_id) then
   insert into os_instructor_shifts (session_id, instructor_id, attendance_status, pay_basis, rate_eur, amount_eur, payment_status, notes)
   values (p_session_id, v_id, 'confirmed', 'per_session', v_amount, v_amount, 'unverified', 'Calculado automáticamente según tarifa vigente');
  end if;
 end loop;
end $function$;
commit;
