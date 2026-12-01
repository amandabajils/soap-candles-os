-- Apuntes de Holded que el OS ignora (p. ej. facturación entre entidades que se compensa ingreso con gasto).
begin;
create table if not exists public.os_holded_exclusions (
  doc_reference text primary key, kind text not null check (kind in ('income','expense')),
  reason text, created_at timestamptz not null default now());
alter table public.os_holded_exclusions enable row level security;
drop policy if exists os_holded_exclusions_admin on public.os_holded_exclusions;
create policy os_holded_exclusions_admin on public.os_holded_exclusions for all to authenticated
  using ((select private.is_admin())) with check ((select private.is_admin()));
revoke all on public.os_holded_exclusions from anon;
grant select, insert, update, delete on public.os_holded_exclusions to authenticated;
grant all on public.os_holded_exclusions to service_role;
commit;
