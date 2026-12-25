-- Enlace del equipo sin cuenta: la clave viaja en la cabecera x-equipo-key.
-- La clave se genera en la base de datos y nunca se guarda en el repositorio.
create table if not exists public.os_staff_link (
  id boolean primary key default true check (id),
  link_key text not null check (length(link_key) >= 48),
  created_at timestamptz not null default now()
);
alter table public.os_staff_link enable row level security;
revoke all on public.os_staff_link from anon, authenticated;
grant select on public.os_staff_link to authenticated;
drop policy if exists os_staff_link_admin_read on public.os_staff_link;
create policy os_staff_link_admin_read on public.os_staff_link
  for select to authenticated using ((select private.is_admin()));
insert into public.os_staff_link (link_key)
  values (replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '')) on conflict do nothing;

create or replace function private.os_is_staff() returns boolean
language sql stable security definer set search_path to '' as $$
  select exists (select 1 from public.profiles
      where id = (select auth.uid()) and role in ('worker', 'admin') and active)
    or exists (select 1 from public.os_staff_link
      where link_key = nullif(current_setting('request.headers', true), '')::json ->> 'x-equipo-key')
$$;

-- Con el enlace no hay usuario que registrar.
alter table public.attendance alter column recorded_by drop not null;

-- Cambiar la clave deja sin efecto el enlace anterior.
create or replace function public.os_staff_link_rotate() returns void
language plpgsql security definer set search_path to '' as $$
begin
  if not private.is_admin() then raise exception 'Solo administración'; end if;
  update public.os_staff_link set created_at = now(),
    link_key = replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '') where id;
end $$;
revoke all on function public.os_staff_link_rotate() from public, anon;
grant execute on function public.os_staff_link_rotate() to authenticated;

grant execute on function public.os_staff_workshops(), public.os_staff_instructors(), public.os_staff_payments(),
  public.os_staff_submit_report(uuid, uuid[], integer, integer),
  public.os_staff_roll(uuid), public.os_staff_set_present(uuid, integer) to anon;
