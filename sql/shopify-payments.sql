-- Shopify Payments: pagos al banco, movimientos con comisión y saldo (escritor único: función shopify-payments-sync).
begin;
create table if not exists public.os_shopify_payments_payouts (
  id text primary key, issued_at timestamptz, status text, net numeric,
  charges_gross numeric, charges_fee numeric, refunds_gross numeric, refunds_fee numeric,
  adjustments_gross numeric, adjustments_fee numeric, synced_at timestamptz);
create table if not exists public.os_shopify_payments_transactions (
  id text primary key, transaction_date timestamptz, type text, amount numeric, fee numeric, net numeric,
  payout_id text, payout_status text, order_gid text, order_name text, synced_at timestamptz);
create table if not exists public.os_shopify_payments_balance (id int primary key, amount numeric, synced_at timestamptz);
do $$ declare t text; begin
  foreach t in array array['os_shopify_payments_payouts','os_shopify_payments_transactions','os_shopify_payments_balance'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists %I on public.%I', t||'_admin_read', t);
    execute format('create policy %I on public.%I for select to authenticated using ((select private.is_admin()))', t||'_admin_read', t);
    execute format('revoke all on public.%I from anon', t);
    execute format('grant select on public.%I to authenticated', t);
    execute format('grant all on public.%I to service_role', t);
  end loop; end $$;

create or replace function private.invoke_shopify_payments_sync() returns void
language plpgsql security definer set search_path to 'pg_catalog','public','extensions','vault' as $f$
declare token text;
begin
  select decrypted_secret into token from vault.decrypted_secrets where name = 'shopify_recovery_cron_token' order by created_at desc limit 1;
  if token is null or length(token) < 24 then raise exception 'Missing valid Shopify cron token'; end if;
  perform net.http_post(url := 'https://stiucnalemcwedlreaux.supabase.co/functions/v1/shopify-payments-sync',
    headers := jsonb_build_object('Content-Type','application/json','x-recovery-cron-token',token),
    body := '{}'::jsonb, timeout_milliseconds := 120000);
end $f$;
select cron.unschedule(jobid) from cron.job where jobname = 'shopify-payments-sync';
select cron.schedule('shopify-payments-sync', '10 6,14 * * *', 'select private.invoke_shopify_payments_sync()');
commit;
