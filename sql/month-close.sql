-- Cierre del mes de gestión en el OS (independiente del cierre contable de Holded). Solo administración.
begin;
create table if not exists public.os_finance_month_close (period date primary key, closed_at timestamptz not null default now(), closed_by uuid default auth.uid(), note text);
alter table public.os_finance_month_close enable row level security;
drop policy if exists os_finance_month_close_admin on public.os_finance_month_close;
create policy os_finance_month_close_admin on public.os_finance_month_close for all to authenticated using ((select private.is_admin())) with check ((select private.is_admin()));
revoke all on public.os_finance_month_close from anon;
grant select, insert, update, delete on public.os_finance_month_close to authenticated;
grant all on public.os_finance_month_close to service_role;
commit;
