-- Ingresos de Holded (cuentas 7xx) para la comprobación de Ventas, solo para administración.
begin;
create or replace function public.os_holded_income_admin(p_from date)
returns table (entry_date date, account text, credit numeric, debit numeric, description text, doc_description text)
language sql stable security definer set search_path = '' as $$
  select l.entry_date::date, l.account::text, l.credit, l.debit, l.description, l.doc_description
  from public.os_holded_ledger_lines l
  where (select private.is_admin()) and l.entry_date >= p_from and l.account::text like '7%'
$$;
revoke all on function public.os_holded_income_admin(date) from public, anon;
grant execute on function public.os_holded_income_admin(date) to authenticated, service_role;
commit;
