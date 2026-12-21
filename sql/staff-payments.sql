-- Pagos a instructoras: a quién se paga cada turno y desde cuándo.
-- Los datos (destinatarios) se cargan aparte; aquí solo está la estructura.
create table if not exists public.os_instructor_payees (
  instructor_id uuid not null references public.os_instructors(id) on delete cascade,
  payee text not null check (btrim(payee) <> ''),
  direct boolean not null default false,
  effective_from date not null,
  primary key (instructor_id, effective_from)
);
alter table public.os_instructor_payees enable row level security;
revoke all on public.os_instructor_payees from anon, authenticated;
grant select on public.os_instructor_payees to authenticated;
grant all on public.os_instructor_payees to service_role;
drop policy if exists os_instructor_payees_admin_read on public.os_instructor_payees;
create policy os_instructor_payees_admin_read on public.os_instructor_payees
  for select to authenticated using ((select private.is_admin()));

-- Misma tarifa que aplica os_sync_instructor_pay_for_session al cerrar.
create or replace function private.os_instructor_rate(p_instructor uuid, p_date date, p_attendees integer)
returns numeric language sql stable security definer set search_path to '' as $$
  select case r.pay_model when 'fixed' then r.fixed_amount_eur when 'zero' then 0
    when 'fran_scale' then (select fs.amount_eur from public.os_instructor_fran_scale fs
      where p_attendees between fs.min_attendees and fs.max_attendees and fs.effective_from <= p_date
      order by fs.effective_from desc limit 1) end
  from public.os_instructor_pay_rules r join public.os_instructors i on lower(i.display_name) = lower(r.instructor_name)
  where i.id = p_instructor and r.effective_from <= p_date and (r.effective_until is null or r.effective_until >= p_date)
  order by r.effective_from desc limit 1
$$;
revoke all on function private.os_instructor_rate(uuid, date, integer) from public, anon, authenticated;

-- Administración ve los turnos desde el 1 de diciembre de 2026; el equipo, desde el 18. «estimated»: enviado por el equipo, sin confirmar aún.
create or replace function public.os_staff_payments()
returns table (shift_id uuid, session_id uuid, starts_at timestamptz, instructor text, payee text,
  direct boolean, amount numeric, state text, paid_at date)
language plpgsql stable security definer set search_path to '' as $$
begin
  if not private.os_is_staff() then raise exception 'No autorizado'; end if;
  return query
  with lines as (
    select x.id as sid, s.id as wid, s.starts_at as at, x.instructor_id as iid, x.amount_eur as amt,
      case when x.payment_status = 'paid' or mi.payment_status = 'paid' then 'paid' else 'pending' end as st,
      coalesce(x.paid_at::date, mi.paid_at::date) as paid
    from public.os_instructor_shifts x join public.workshop_sessions s on s.id = x.session_id
    left join public.os_instructor_monthly_invoices mi on mi.instructor_id = x.instructor_id
      and mi.service_month = date_trunc('month', s.starts_at at time zone 'Europe/Madrid')::date
    where s.status = 'completed' and x.attendance_status = 'confirmed'
    union all
    select null, s.id, s.starts_at, u.iid,
      private.os_instructor_rate(u.iid, (s.starts_at at time zone 'Europe/Madrid')::date, r.attendees), 'estimated', null
    from public.os_staff_workshop_reports r join public.workshop_sessions s on s.id = r.session_id
    cross join lateral unnest(r.instructor_ids) u(iid)
    where s.status = 'scheduled' and r.attendees > 0
  )
  select l.sid, l.wid, l.at, i.display_name::text, coalesce(p.payee, i.display_name)::text,
    coalesce(p.direct, true), l.amt::numeric, l.st, case when l.st = 'paid' then l.paid end
  from lines l join public.os_instructors i on i.id = l.iid
  left join lateral (select q.payee, q.direct from public.os_instructor_payees q
    where q.instructor_id = l.iid and q.effective_from <= (l.at at time zone 'Europe/Madrid')::date
    order by q.effective_from desc limit 1) p on true
  where (l.at at time zone 'Europe/Madrid')::date >= case when private.is_admin() then date '2026-12-01' else date '2026-12-18' end and l.amt is distinct from 0
  order by l.at, i.display_name;
end $$;

-- Marca turnos como pagados (o lo deshace) y mantiene al día el resumen mensual.
create or replace function public.os_instructor_set_paid(p_shifts uuid[], p_paid boolean)
returns void language plpgsql security definer set search_path to '' as $$
declare m record;
begin
  perform private.os_inventory_check_admin();
  if p_paid is null or coalesce(cardinality(p_shifts), 0) = 0 then raise exception 'No hay turnos que marcar.'; end if;
  if exists (select 1 from public.os_instructor_shifts x where x.id = any (p_shifts)
    and (x.attendance_status <> 'confirmed' or x.amount_eur is null)) then
    raise exception 'Hay turnos sin confirmar o sin importe.';
  end if;
  -- Si el mes estaba marcado en bloque, se traslada a cada turno antes de cambiar uno.
  update public.os_instructor_shifts x set payment_status = 'paid', paid_at = coalesce(x.paid_at, mi.paid_at)
  from public.workshop_sessions s, public.os_instructor_monthly_invoices mi
  where s.id = x.session_id and mi.instructor_id = x.instructor_id and mi.payment_status = 'paid'
    and mi.service_month = date_trunc('month', s.starts_at at time zone 'Europe/Madrid')::date
    and x.attendance_status = 'confirmed' and x.payment_status <> 'paid'
    and exists (select 1 from public.os_instructor_shifts y join public.workshop_sessions t on t.id = y.session_id
      where y.id = any (p_shifts) and y.instructor_id = x.instructor_id
        and date_trunc('month', t.starts_at at time zone 'Europe/Madrid') = date_trunc('month', s.starts_at at time zone 'Europe/Madrid'));
  update public.os_instructor_shifts x set payment_status = case when p_paid then 'paid' else 'unverified' end,
    paid_at = case when p_paid then (now() at time zone 'Europe/Madrid')::date end, updated_at = now()
  where x.id = any (p_shifts);
  for m in select distinct x.instructor_id, date_trunc('month', s.starts_at at time zone 'Europe/Madrid')::date as mon
    from public.os_instructor_shifts x join public.workshop_sessions s on s.id = x.session_id where x.id = any (p_shifts)
  loop
    insert into public.os_instructor_monthly_invoices as mi (instructor_id, service_month, payment_status, paid_at)
    select m.instructor_id, m.mon, case when bool_and(x.payment_status = 'paid') then 'paid' else 'unverified' end,
      case when bool_and(x.payment_status = 'paid') then max(x.paid_at) end
    from public.os_instructor_shifts x join public.workshop_sessions s on s.id = x.session_id
    where x.instructor_id = m.instructor_id and x.attendance_status = 'confirmed'
      and date_trunc('month', s.starts_at at time zone 'Europe/Madrid')::date = m.mon
    on conflict (instructor_id, service_month) do update
      set payment_status = excluded.payment_status, paid_at = excluded.paid_at, updated_at = now();
  end loop;
end $$;

create or replace function public.os_instructor_set_month_paid(p_instructor uuid, p_month date, p_paid boolean)
returns void language plpgsql security definer set search_path to '' as $$
begin
  perform private.os_inventory_check_admin();
  perform public.os_instructor_set_paid((select array_agg(x.id) from public.os_instructor_shifts x
    join public.workshop_sessions s on s.id = x.session_id
    where x.instructor_id = p_instructor and x.attendance_status = 'confirmed'
      and date_trunc('month', s.starts_at at time zone 'Europe/Madrid')::date = p_month), p_paid);
end $$;

revoke all on function public.os_staff_payments() from public, anon;
revoke all on function public.os_instructor_set_paid(uuid[], boolean) from public, anon;
revoke all on function public.os_instructor_set_month_paid(uuid, date, boolean) from public, anon;
grant execute on function public.os_staff_payments(), public.os_instructor_set_paid(uuid[], boolean),
  public.os_instructor_set_month_paid(uuid, date, boolean) to authenticated;
