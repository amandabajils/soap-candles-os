-- Sección Talleres: una fila por sesión con ventas, asistencia, descuadre, instructora, vino y resultado.
-- security_invoker: respeta la RLS de cada tabla (los importes solo los ve administración).
begin;

-- Motivo del descuadre entre entradas vendidas y asistentes reales (lo indica administración).
create table if not exists public.os_session_discrepancies (
  session_id uuid primary key references public.workshop_sessions(id) on delete cascade,
  reason text not null check (reason in ('no_show','refund','reschedule','overflow','invitation','walk_in','data_error','other')),
  notes text,
  recorded_at timestamptz not null default now(),
  recorded_by uuid default auth.uid()
);
alter table public.os_session_discrepancies enable row level security;
drop policy if exists os_session_discrepancies_admin on public.os_session_discrepancies;
create policy os_session_discrepancies_admin on public.os_session_discrepancies
  for all to authenticated using ((select private.is_admin())) with check ((select private.is_admin()));
grant select, insert, update, delete on public.os_session_discrepancies to authenticated;
grant all on public.os_session_discrepancies to service_role;

-- Resultado por taller de Finanzas, solo para administración (la vista de origen usa tablas de configuración privadas).
create or replace function public.os_session_results_admin()
returns table (session_id uuid, revenue_net_estimate numeric, contribution_before_fees_and_overhead numeric)
language sql stable security definer set search_path = '' as $$
  select r.session_id, r.revenue_net_estimate, r.contribution_before_fees_and_overhead
  from public.os_finance_completed_session_results r
  where (select private.is_admin())
$$;
revoke all on function public.os_session_results_admin() from public, anon;
grant execute on function public.os_session_results_admin() to authenticated, service_role;

-- Comisión sin IVA (el IVA de la comisión es recuperable) del último extracto de cada plataforma.
create or replace function public.os_platform_fee_rates_admin()
returns table (provider text, fee_rate numeric)
language sql stable security definer set search_path = '' as $f$
  select distinct on (m.provider) m.provider, m.fee_base / nullif(m.charges_gross, 0)
  from public.os_finance_processor_monthly_statements m
  where (select private.is_admin()) and m.charges_gross > 0
  order by m.provider, m.period desc
$f$;
revoke all on function public.os_platform_fee_rates_admin() from public, anon;
grant execute on function public.os_platform_fee_rates_admin() to authenticated, service_role;

create or replace view public.os_workshop_overview with (security_invoker = true) as
with res as (
  select r.session_id,
    sum(r.seats) filter (where r.status = 'confirmed') as sold_seats,
    sum(r.seats) filter (where r.status = 'confirmed' and r.source = 'shopify') as shopify_seats,
    sum(r.seats) filter (where r.status = 'confirmed' and r.source = 'atrapalo') as atrapalo_seats,
    sum(r.seats) filter (where r.status = 'confirmed' and r.source not in ('shopify','atrapalo')) as other_seats,
    sum(r.seats) filter (where r.status = 'refunded') as refunded_seats,
    sum(r.seats) filter (where r.status = 'cancelled') as cancelled_seats,
    count(*) filter (where r.status = 'confirmed') as bookings
  from public.reservations r group by r.session_id
), ovf as (
  select o.session_id, sum(o.seats) as overflow_seats
  from public.os_confirmed_external_overflow o where o.session_id is not null group by o.session_id
), shop_money as (
  select r.session_id, sum(f.paid_amount - coalesce(f.refunded_amount, 0)) as amount
  from public.reservations r join public.reservation_financials f on f.reservation_id = r.id
  where r.source <> 'atrapalo' group by r.session_id
), shop_split as (
  select r.session_id,
    sum(f.paid_amount - coalesce(f.refunded_amount, 0)) filter (where r.source = 'shopify') as shopify_gross,
    sum(f.paid_amount - coalesce(f.refunded_amount, 0)) filter (where r.source not in ('shopify','atrapalo')) as other_gross
  from public.reservations r join public.reservation_financials f on f.reservation_id = r.id group by r.session_id
), atr_money as (
  select s.id as session_id, sum(l.gross_amount) as amount
  from public.atrapalo_booking_ledger l
  join public.workshop_sessions s on s.starts_at = coalesce(l.actual_session_at, l.original_session_at)
  where l.booking_status in ('confirmed','attended','transferred') group by s.id
), staff as (
  select sh.session_id, string_agg(distinct i.display_name, ', ') as names, sum(sh.amount_eur) as cost
  from public.os_instructor_shifts sh left join public.os_instructors i on i.id = sh.instructor_id
  group by sh.session_id
)
, vat as (
  select 0.21::numeric as rate
), fees as (
  select max(fee_rate) filter (where provider = 'atrapalo') as atr,
         max(fee_rate) filter (where provider = 'shopify_payments') as shop
  from public.os_platform_fee_rates_admin()
)
select
  s.id as session_id, s.title,
  case when s.title ~* 'privad|b2b' then 'private'
       when s.title ~* 'gratuit|colabora|prensa|influenc' then 'special'
       else 'public' end as event_kind, s.starts_at, s.capacity, s.status, s.closed_at,
  (s.starts_at < now()) as is_past,
  coalesce(res.sold_seats, 0) + coalesce(ovf.overflow_seats, 0) as sold_seats,
  coalesce(res.shopify_seats, 0) as shopify_seats,
  coalesce(res.atrapalo_seats, 0) + coalesce(ovf.overflow_seats, 0) as atrapalo_seats,
  coalesce(res.other_seats, 0) as other_seats,
  coalesce(ovf.overflow_seats, 0) as overflow_seats,
  coalesce(res.refunded_seats, 0) as refunded_seats,
  coalesce(res.cancelled_seats, 0) as cancelled_seats,
  coalesce(res.bookings, 0) as bookings,
  a.actual_attendees,
  case when a.actual_attendees is null then null
       else a.actual_attendees - (coalesce(res.sold_seats, 0) + coalesce(ovf.overflow_seats, 0)) end as attendance_gap,
  d.reason as gap_reason, d.notes as gap_notes, a.notes as attendance_notes,
  coalesce(staff.names, f.instructor_name, s.instructor_name) as instructor,
  staff.cost as staff_cost,
  coalesce(w.bottles, sr.wine_bottles) as wine_bottles,
  nullif(coalesce(shop_money.amount, 0) + coalesce(atr_money.amount, 0), 0) as billed_gross,
  nullif(round(
      coalesce(sp.shopify_gross, 0) / (1 + vat.rate) - coalesce(sp.shopify_gross, 0) * fees.shop
    + coalesce(atr_money.amount, 0) / (1 + vat.rate) - coalesce(atr_money.amount, 0) * fees.atr
    + coalesce(sp.other_gross, 0) / (1 + vat.rate), 2), 0) as billed_net,
  fr.revenue_net_estimate as revenue_net,
  fr.contribution_before_fees_and_overhead as earned
from public.workshop_sessions s
left join res on res.session_id = s.id
left join ovf on ovf.session_id = s.id
left join public.os_session_attendance a on a.session_id = s.id
left join public.os_session_discrepancies d on d.session_id = s.id
left join public.os_session_facilitators f on f.session_id = s.id
left join staff on staff.session_id = s.id
left join public.os_session_wine_usage w on w.session_id = s.id
left join lateral (select x.wine_bottles from public.session_reports x where x.session_id = s.id order by x.submitted_at desc nulls last limit 1) sr on true
left join shop_money on shop_money.session_id = s.id
left join atr_money on atr_money.session_id = s.id
left join public.os_session_results_admin() fr on fr.session_id = s.id
left join shop_split sp on sp.session_id = s.id
cross join vat cross join fees;

revoke all on public.os_workshop_overview from anon;
grant select on public.os_workshop_overview to authenticated, service_role;
commit;
