-- Movimientos del banco (cuenta compartida) para Caja, y saldo de partida de Soap. Solo administración.
begin;
create or replace function public.os_bank_movements_admin(p_from date)
returns table (id text, bank_date date, amount numeric, description text, project_attribution text)
language sql stable security definer set search_path = '' as $$
  select m.id::text, m.bank_date::date, m.amount, m.description, m.project_attribution from public.os_finance_bank_movements m
  where (select private.is_admin()) and m.bank_date >= p_from
$$;
revoke all on function public.os_bank_movements_admin(date) from public, anon;
grant execute on function public.os_bank_movements_admin(date) to authenticated, service_role;
create table if not exists public.os_cash_opening (id int primary key default 1, opening_date date not null, amount numeric not null, note text, updated_at timestamptz not null default now(), check (id = 1));
alter table public.os_cash_opening enable row level security;
drop policy if exists os_cash_opening_admin on public.os_cash_opening;
create policy os_cash_opening_admin on public.os_cash_opening for all to authenticated using ((select private.is_admin())) with check ((select private.is_admin()));
revoke all on public.os_cash_opening from anon;
grant select, insert, update, delete on public.os_cash_opening to authenticated;
grant all on public.os_cash_opening to service_role;
commit;
