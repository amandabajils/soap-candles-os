-- Apuntes de gasto (cuentas 6xx) de Holded para detectar tickets sin factura en la lista de Gastos. Solo administración.
begin;
create or replace function public.os_holded_expense_lines_admin(p_from date)
returns table (id text, entry_date date, account text, debit numeric, credit numeric, description text, doc_description text)
language sql stable security definer set search_path = '' as $$
  select l.id::text, l.entry_date::date, l.account::text, l.debit, l.credit, l.description, l.doc_description
  from public.os_holded_ledger_lines l
  where (select private.is_admin()) and l.entry_date >= p_from and l.account::text like '6%'
$$;
revoke all on function public.os_holded_expense_lines_admin(date) from public, anon;
grant execute on function public.os_holded_expense_lines_admin(date) to authenticated, service_role;
insert into public.os_expense_supplier_rules (supplier_key, category) values ('tiger gran via 67','Otros') on conflict (supplier_key) do update set category = excluded.category, updated_at = now();
commit;
