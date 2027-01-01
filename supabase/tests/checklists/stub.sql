-- Local stand-in for the parts of the project the checklists rely on.
do $$ begin create role anon nologin; exception when duplicate_object then null; end $$;
do $$ begin create role authenticated nologin; exception when duplicate_object then null; end $$;
do $$ begin create role service_role nologin bypassrls; exception when duplicate_object then null; end $$;
create schema auth;
create table auth.users (id uuid primary key, email text);
create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
create schema pmb;
grant usage on schema auth, pmb to anon, authenticated, service_role;
grant execute on function auth.uid() to anon, authenticated;
create table pmb.staff (user_id uuid primary key references auth.users(id), full_name text not null,
  role text not null check (role in ('owner','manager','staff','cashier','cook','driver')), active boolean not null default true);
create function pmb.is_owner() returns boolean language sql stable security definer set search_path = pmb, pg_temp as $$
  select exists (select 1 from pmb.staff s where s.user_id = (select auth.uid()) and s.active and s.role = 'owner') $$;
grant execute on function pmb.is_owner() to authenticated;
