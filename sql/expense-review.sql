-- Revisión de gastos de Holded en el OS: categoría confirmada por administración y reglas por proveedor.
-- Consumo de materiales por taller y materiales de cada compra, solo para administración.
begin;
create table if not exists public.os_expense_reviews (
  expense_id uuid primary key references public.os_expenses(id) on delete cascade,
  category text not null, reviewed_at timestamptz not null default now(), reviewed_by uuid default auth.uid());
create table if not exists public.os_expense_supplier_rules (
  supplier_key text primary key, category text not null, updated_at timestamptz not null default now());
do $$ declare t text; begin
  foreach t in array array['os_expense_reviews','os_expense_supplier_rules'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists %I on public.%I', t||'_admin', t);
    execute format('create policy %I on public.%I for all to authenticated using ((select private.is_admin())) with check ((select private.is_admin()))', t||'_admin', t);
    execute format('revoke all on public.%I from anon', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
    execute format('grant all on public.%I to service_role', t);
  end loop; end $$;

create or replace function public.os_session_material_costs_admin()
returns table (session_id uuid, total_cost numeric, lines int)
language sql stable security definer set search_path = '' as $$
  select c.session_id, sum(c.total_cost), count(*)::int from public.session_material_costs c
  where (select private.is_admin()) group by c.session_id
$$;
create or replace function public.os_expense_materials_admin()
returns table (expense_id uuid, materials text)
language sql stable security definer set search_path = '' as $$
  select l.expense_id, string_agg(distinct m.name, ', ') from public.os_expense_inventory_links l
  join public.materials m on m.id = l.material_id where (select private.is_admin()) group by l.expense_id
$$;
revoke all on function public.os_session_material_costs_admin() from public, anon;
revoke all on function public.os_expense_materials_admin() from public, anon;
grant execute on function public.os_session_material_costs_admin() to authenticated, service_role;
grant execute on function public.os_expense_materials_admin() to authenticated, service_role;
commit;

-- Nota de qué es cada gasto (editable desde Gastos).
alter table public.os_expense_reviews add column if not exists note text;
