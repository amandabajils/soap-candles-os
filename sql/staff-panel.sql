-- Panel del equipo: rol propio («worker») sin acceso directo a ninguna tabla.
-- Todo lo que ve o guarda pasa por las funciones os_staff_* de este archivo.

alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check
  check (role = any (array['pending','admin','instructor','worker']));

create table if not exists public.os_staff_workshop_reports (
  session_id uuid primary key references public.workshop_sessions(id) on delete cascade,
  attendees integer not null check (attendees between 0 and 100),
  bottles integer not null check (bottles between 0 and 200),
  instructor_ids uuid[] not null check (cardinality(instructor_ids) between 1 and 10),
  submitted_by uuid references public.profiles(id) on delete set null,
  submitted_at timestamptz not null default now()
);
alter table public.os_staff_workshop_reports enable row level security;
revoke all on public.os_staff_workshop_reports from anon, authenticated;
grant select on public.os_staff_workshop_reports to authenticated;
grant all on public.os_staff_workshop_reports to service_role;
drop policy if exists os_staff_reports_admin_read on public.os_staff_workshop_reports;
create policy os_staff_reports_admin_read on public.os_staff_workshop_reports
  for select to authenticated using ((select private.is_admin()));

create or replace function private.os_is_staff() returns boolean
language sql stable security definer set search_path to '' as $$
  select exists (select 1 from public.profiles
    where id = (select auth.uid()) and role in ('worker', 'admin') and active)
$$;

-- Talleres del mes en curso, más los anteriores que sigan sin rellenar.
create or replace function public.os_staff_workshops()
returns table (session_id uuid, title text, starts_at timestamptz, ends_at timestamptz,
  capacity integer, seats integer, state text, attendees integer, bottles integer,
  instructor_ids uuid[], instructor_names text)
language plpgsql stable security definer set search_path to '' as $$
begin
  if not private.os_is_staff() then raise exception 'No autorizado'; end if;
  return query
  select s.id,
    -- El título de los eventos privados lleva el nombre del cliente: no se envía.
    case when s.title ~* 'privad|b2b' then 'Evento privado' else 'Taller' end,
    s.starts_at, s.ends_at, s.capacity::integer, coalesce(c.live_expected, 0)::integer,
    case when s.status = 'completed' then 'closed' when s.ends_at > now() then 'upcoming'
         when r.session_id is not null then 'sent' else 'todo' end,
    case when s.status = 'completed' then a.actual_attendees else r.attendees end::integer,
    case when s.status = 'completed' then w.bottles else r.bottles end::integer,
    case when s.status <> 'completed' and r.session_id is not null then r.instructor_ids else sh.ids end,
    case when s.status <> 'completed' and r.session_id is not null
      then (select string_agg(i.display_name, ', ' order by i.display_name)
            from public.os_instructors i where i.id = any (r.instructor_ids))
      else sh.names end
  from public.workshop_sessions s
  left join public.os_session_live_capacity_status c on c.session_id = s.id
  left join public.os_staff_workshop_reports r on r.session_id = s.id
  left join public.os_session_attendance a on a.session_id = s.id
  left join public.os_session_wine_usage w on w.session_id = s.id
  left join lateral (
    select array_agg(i.id order by i.display_name) ids, string_agg(i.display_name, ', ' order by i.display_name) names
    from public.os_instructor_shifts x join public.os_instructors i on i.id = x.instructor_id
    where x.session_id = s.id and x.attendance_status in ('planned', 'confirmed')
  ) sh on true
  where s.status in ('scheduled', 'completed')
    and (date_trunc('month', s.starts_at at time zone 'Europe/Madrid') = date_trunc('month', now() at time zone 'Europe/Madrid')
      or (s.status = 'scheduled' and s.ends_at <= now()))
  order by s.starts_at;
end $$;

create or replace function public.os_staff_instructors()
returns table (id uuid, display_name text)
language plpgsql stable security definer set search_path to '' as $$
begin
  if not private.os_is_staff() then raise exception 'No autorizado'; end if;
  return query select i.id, i.display_name::text from public.os_instructors i
    where i.status = 'active' order by i.display_name;
end $$;

-- Guarda lo que apunta el equipo. No cierra el taller ni toca stock o pagos.
create or replace function public.os_staff_submit_report(
  p_session_id uuid, p_instructors uuid[], p_attendees integer, p_bottles integer)
returns void language plpgsql security definer set search_path to '' as $$
declare
  workshop public.workshop_sessions%rowtype;
  old_row jsonb;
  new_row jsonb;
  ids uuid[];
begin
  if not private.os_is_staff() then raise exception 'No autorizado'; end if;
  select * into workshop from public.workshop_sessions where id = p_session_id for update;
  if not found or workshop.status not in ('scheduled', 'completed') then raise exception 'Este taller no está disponible.'; end if;
  if workshop.status = 'completed' then raise exception 'Este taller ya está cerrado. Pide a administración que lo corrija.'; end if;
  if workshop.ends_at > now() then raise exception 'Podrás rellenarlo cuando termine el taller.'; end if;
  if p_attendees is null or p_attendees not between 0 and 100 then raise exception 'Indica entre 0 y 100 asistentes.'; end if;
  if p_bottles is null or p_bottles not between 0 and 200 then raise exception 'Indica entre 0 y 200 botellas.'; end if;
  select array_agg(i.id) into ids from public.os_instructors i where i.id = any (p_instructors) and i.status = 'active';
  if ids is null then raise exception 'Marca quién ha impartido el taller.'; end if;
  select to_jsonb(r) into old_row from public.os_staff_workshop_reports r where r.session_id = p_session_id;
  insert into public.os_staff_workshop_reports as t (session_id, attendees, bottles, instructor_ids, submitted_by)
  values (p_session_id, p_attendees, p_bottles, ids, auth.uid())
  on conflict (session_id) do update set attendees = excluded.attendees, bottles = excluded.bottles,
    instructor_ids = excluded.instructor_ids, submitted_by = excluded.submitted_by, submitted_at = now()
  returning to_jsonb(t) into new_row;
  insert into public.audit_log (table_name, record_id, operation, actor_id, old_data, new_data)
  values ('os_staff_workshop_reports', p_session_id::text, case when old_row is null then 'INSERT' else 'UPDATE' end,
    auth.uid(), old_row, new_row);
end $$;

-- Accesos: solo administración, y nunca sobre cuentas de administración.
create or replace function public.os_staff_accounts()
returns table (id uuid, email text, display_name text, role text, active boolean, email_confirmed boolean, created_at timestamptz)
language plpgsql stable security definer set search_path to '' as $$
begin
  if not private.is_admin() then raise exception 'Solo administración'; end if;
  return query select p.id, u.email::text, p.display_name, p.role, p.active, u.email_confirmed_at is not null, p.created_at
    from public.profiles p join auth.users u on u.id = p.id where p.role <> 'admin' order by p.created_at;
end $$;

create or replace function public.os_staff_set_access(p_id uuid, p_active boolean, p_name text default null)
returns void language plpgsql security definer set search_path to '' as $$
begin
  if not private.is_admin() then raise exception 'Solo administración'; end if;
  update public.profiles set role = 'worker', active = p_active,
    display_name = coalesce(nullif(left(btrim(p_name), 60), ''), display_name)
  where id = p_id and role <> 'admin';
  if not found then raise exception 'Cuenta no encontrada'; end if;
end $$;

revoke all on function private.os_is_staff() from public, anon;
revoke all on function public.os_staff_workshops() from public, anon;
revoke all on function public.os_staff_instructors() from public, anon;
revoke all on function public.os_staff_submit_report(uuid, uuid[], integer, integer) from public, anon;
revoke all on function public.os_staff_accounts() from public, anon;
revoke all on function public.os_staff_set_access(uuid, boolean, text) from public, anon;
grant execute on function public.os_staff_workshops(), public.os_staff_instructors(),
  public.os_staff_submit_report(uuid, uuid[], integer, integer),
  public.os_staff_accounts(), public.os_staff_set_access(uuid, boolean, text) to authenticated;

-- Vistas que no aplicaban los permisos de quien consulta.
do $$
declare v record;
begin
  for v in select c.relname, pg_get_viewdef(c.oid) def from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public' and c.relkind = 'v' and coalesce(c.reloptions::text, '') not like '%security_invoker=%'
  loop
    execute format('revoke all on public.%I from anon', v.relname);
    if v.relname in ('os_holded_monthly_pnl', 'os_shopify_finance_link') then
      -- Las usa la web: solo administración (y los procesos internos).
      if v.def not like '%is_admin%' then
        execute format('create or replace view public.%I as select q.* from (%s) q where (select private.is_admin()) or coalesce(auth.role(), ''service_role'') not in (''anon'', ''authenticated'')',
          v.relname, rtrim(btrim(v.def), ';'));
      end if;
    elsif v.relname not in ('os_session_live_capacity_status', 'os_finance_monthly_completed_sales_by_channel') then
      execute format('revoke all on public.%I from authenticated', v.relname);
    end if;
  end loop;
end $$;
grant execute on function private.is_admin() to service_role;
