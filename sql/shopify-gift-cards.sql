-- Estado de uso de las tarjetas regalo de Shopify (saldo inicial y saldo actual).
-- Lo rellena soap-shopify-order-sync con el permiso read_gift_cards. No guarda el código de la tarjeta.
begin;
create table if not exists public.os_shopify_gift_cards (
  gift_card_gid text primary key,
  order_gid text,
  last_characters text,
  initial_value numeric not null,
  balance numeric not null,
  currency text not null,
  enabled boolean not null,
  created_at timestamptz,
  expires_on date,
  deactivated_at timestamptz,
  shopify_updated_at timestamptz,
  captured_at timestamptz not null default now(),
  usage_state text generated always as (
    case when not enabled then 'disabled'
         when balance <= 0 then 'spent'
         when balance < initial_value then 'partial'
         else 'unused' end) stored
);
create index if not exists os_shopify_gift_cards_order on public.os_shopify_gift_cards (order_gid);
alter table public.os_shopify_gift_cards enable row level security;
drop policy if exists os_shopify_gift_cards_admin_read on public.os_shopify_gift_cards;
create policy os_shopify_gift_cards_admin_read on public.os_shopify_gift_cards
  for select to authenticated using ((select private.is_admin()));
revoke all on public.os_shopify_gift_cards from anon;
grant select on public.os_shopify_gift_cards to authenticated;
grant all on public.os_shopify_gift_cards to service_role;
commit;
