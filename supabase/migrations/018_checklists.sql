-- 018: daily to yearly checklists for the team. The browser never touches these tables; everything goes through pmb.ck_* functions.
create table if not exists pmb.ck_settings (id int primary key default 1 check (id = 1), starts_on date);
insert into pmb.ck_settings (id) values (1) on conflict do nothing;
create table if not exists pmb.ck_holidays (day date primary key, name text not null);
insert into pmb.ck_holidays (day, name) values
  ('2027-01-01','New Year'),('2027-03-26','Good Friday'),('2027-03-29','Easter Monday'),('2027-05-01','Labour Day'),
  ('2027-06-01','Madaraka Day'),('2027-10-11','Mazingira Day (observed)'),('2027-10-20','Mashujaa Day'),
  ('2027-12-13','Jamhuri Day (observed)'),('2027-12-25','Christmas'),('2027-12-27','Boxing Day (observed)'),('2028-01-01','New Year')
on conflict do nothing;
create table if not exists pmb.ck_items (
  id uuid primary key default gen_random_uuid(), role text not null check (role in ('owner','manager','staff','cashier','cook','driver')),
  cycle text not null check (cycle in ('daily','weekly','monthly','quarterly','half_yearly','yearly')),
  label text not null check (length(btrim(label)) between 1 and 160), needs_proof boolean not null default false,
  status text not null default 'proposed' check (status in ('proposed','active','retired')),
  proposed_by uuid, decided_by uuid, retire_reason text, created_at timestamptz not null default now());
create table if not exists pmb.ck_lists (
  id uuid primary key default gen_random_uuid(), user_id uuid not null references auth.users(id) on delete cascade,
  cycle text not null, period_end date not null, due_on date not null, sign_by date not null,
  state text not null default 'open' check (state in ('open','submitted','signed','sent_back','reviewed')),
  submitted_at timestamptz, signed_by uuid, signed_at timestamptz, note text,
  unique (user_id, cycle, period_end));
create table if not exists pmb.ck_entries (
  id uuid primary key default gen_random_uuid(), list_id uuid not null references pmb.ck_lists(id) on delete cascade,
  item_id uuid references pmb.ck_items(id), role text not null,
  label text not null, needs_proof boolean not null default false,
  mark text check (mark in ('done','partly','not_done')), reason text, proof text,
  marked_at timestamptz, late boolean not null default false, unique (list_id, item_id));
create table if not exists pmb.ck_mail (user_id uuid not null, day date not null, primary key (user_id, day));
create table if not exists pmb.ck_log (
  id bigint generated always as identity primary key, list_id uuid, entry_id uuid, actor uuid,
  action text not null, detail jsonb, at timestamptz not null default now());

-- ---------- time ----------
create or replace function pmb.ck_now() returns timestamptz language sql stable as $$ select now() $$;
create or replace function pmb.ck_today_date() returns date language sql stable set search_path = pmb, pg_temp as $$
  select (pmb.ck_now() at time zone 'Africa/Nairobi')::date $$;
create or replace function pmb.ck_working(d date) returns boolean language sql stable security definer set search_path = pmb, pg_temp as $$
  select extract(isodow from d) < 7 and not exists (select 1 from pmb.ck_holidays where day = d) $$;
create or replace function pmb.ck_back(d date) returns date language plpgsql stable set search_path = pmb, pg_temp as $$
begin while not pmb.ck_working(d) loop d := d - 1; end loop; return d; end $$;
create or replace function pmb.ck_forward(d date) returns date language plpgsql stable set search_path = pmb, pg_temp as $$
begin while not pmb.ck_working(d) loop d := d + 1; end loop; return d; end $$;

create or replace function pmb.ck_period(p_cycle text, p_day date)
returns table(period_end date, due_on date, sign_by date) language plpgsql stable set search_path = pmb, pg_temp as $$
declare e date; y int := extract(year from p_day);
begin
  if p_cycle = 'daily' then
    if pmb.ck_working(p_day) then return query select p_day, p_day, pmb.ck_forward(p_day + 1); end if;
  elsif p_cycle = 'weekly' then
    e := date_trunc('week', p_day)::date + 4;
    return query select e, pmb.ck_back(e), pmb.ck_forward(e + 3);
  elsif p_cycle = 'monthly' then
    e := (date_trunc('month', p_day) + interval '1 month - 1 day')::date;
    return query select e, pmb.ck_back(e), pmb.ck_forward(e + 5);
  elsif p_cycle = 'quarterly' then
    e := (date_trunc('quarter', p_day) + interval '3 months - 1 day')::date;
    return query select e, pmb.ck_back(e), pmb.ck_forward(e + 10);
  elsif p_cycle = 'half_yearly' then
    e := case when extract(month from p_day) <= 6 then make_date(y, 6, 30) else make_date(y, 12, 31) end;
    return query select e, pmb.ck_back(e), pmb.ck_forward(e + 15);
  elsif p_cycle = 'yearly' then
    return query select make_date(y, 12, 31), pmb.ck_back(make_date(y, 12, 15)), pmb.ck_forward(make_date(y + 1, 1, 15));
  end if;
end $$;

-- ---------- who does what: one role each, from pmb.staff ----------
create or replace function pmb.ck_checker_of(p_role text) returns text language sql immutable as $$
  select case p_role when 'owner' then null when 'manager' then 'owner' else 'manager' end $$;
create or replace function pmb.ck_role_name(p_role text) returns text language sql immutable as $$
  select case p_role when 'owner' then 'Owner' when 'manager' then 'Manager' when 'staff' then 'Front desk' when 'cashier' then 'Cashier' when 'cook' then 'Cook' when 'driver' then 'Driver' end $$;
create or replace function pmb.ck_active(p_user uuid) returns boolean language sql stable security definer set search_path = pmb, pg_temp as $$
  select exists (select 1 from pmb.staff where user_id = p_user and active) $$;
create or replace function pmb.ck_is_member() returns boolean language sql stable security definer set search_path = pmb, pg_temp as $$
  select pmb.ck_active((select auth.uid())) $$;
create or replace function pmb.ck_name(p_user uuid) returns text language sql stable security definer set search_path = pmb, pg_temp as $$
  select full_name from pmb.staff where user_id = p_user $$;

-- The active people holding a role; a role nobody holds falls to its checker.
create or replace function pmb.ck_holders(p_role text) returns setof uuid language plpgsql stable security definer set search_path = pmb, pg_temp as $$
declare r text := p_role;
begin
  while r is not null loop
    return query select user_id from pmb.staff where role = r and active;
    if found then return; end if;
    r := pmb.ck_checker_of(r);
  end loop;
end $$;

-- Brings the current period's lists in line with today's items and role holders, and returns how many lists it created.
-- Marked entries and sent or signed lists are never touched.
create or replace function pmb.ck_open_all(p_day date) returns int language plpgsql security definer set search_path = pmb, pg_temp as $$
declare c text; p record; n int; total int := 0; s date;
begin
  select starts_on into s from pmb.ck_settings where id = 1;
  if s is null or p_day < s then return 0; end if;
  perform pg_advisory_xact_lock(hashtext('ck_open_all'));
  foreach c in array array['daily','weekly','monthly','quarterly','half_yearly','yearly'] loop
    select * into p from pmb.ck_period(c, p_day);
    continue when p.period_end is null;
    delete from pmb.ck_entries e using pmb.ck_lists l, pmb.ck_items i
      where e.list_id = l.id and i.id = e.item_id and e.mark is null and l.cycle = c and l.period_end = p.period_end
        and l.state in ('open','sent_back')
        and (i.status <> 'active' or l.user_id not in (select pmb.ck_holders(i.role)));
    if p_day <= p.due_on then
      insert into pmb.ck_lists (user_id, cycle, period_end, due_on, sign_by)
        select distinct h, c, p.period_end, p.due_on, p.sign_by
        from pmb.ck_items i cross join lateral pmb.ck_holders(i.role) h
        where i.status = 'active' and i.cycle = c
        on conflict (user_id, cycle, period_end) do nothing;
      get diagnostics n = row_count; total := total + n;
    end if;
    insert into pmb.ck_entries (list_id, item_id, role, label, needs_proof)
      select l.id, i.id, i.role, i.label, i.needs_proof
      from pmb.ck_items i cross join lateral pmb.ck_holders(i.role) h
      join pmb.ck_lists l on l.user_id = h and l.cycle = c and l.period_end = p.period_end and l.state in ('open','sent_back')
      where i.status = 'active' and i.cycle = c
      order by i.created_at, i.label
      on conflict (list_id, item_id) do nothing;
    delete from pmb.ck_lists l where l.cycle = c and l.period_end = p.period_end and l.state = 'open'
      and not exists (select 1 from pmb.ck_entries e where e.list_id = l.id);
  end loop;
  return total;
end $$;

-- ---------- nobody reads the tables directly: kitchen and driver accounts use the functions only ----------
alter table pmb.ck_settings enable row level security;
alter table pmb.ck_holidays enable row level security;
alter table pmb.ck_items enable row level security;
alter table pmb.ck_lists enable row level security;
alter table pmb.ck_entries enable row level security;
alter table pmb.ck_mail enable row level security;
alter table pmb.ck_log enable row level security;
revoke all on pmb.ck_settings, pmb.ck_holidays, pmb.ck_items, pmb.ck_lists, pmb.ck_entries, pmb.ck_mail, pmb.ck_log from public, anon, authenticated;

-- ---------- using the lists ----------
create or replace function pmb.ck_need_internal() returns uuid language plpgsql stable security definer set search_path = pmb, pg_temp as $$
begin
  if not pmb.ck_is_member() then raise exception 'Not allowed'; end if;
  return auth.uid();
end $$;

-- Who signs a list: the checkers of its most senior role, never the list's own person. Owners may sign anyone else's. None means the top.
create or replace function pmb.ck_checkers(p_list uuid) returns setof uuid language plpgsql stable security definer set search_path = pmb, pg_temp as $$
declare me uuid; r text;
begin
  select l.user_id into me from pmb.ck_lists l where l.id = p_list;
  select case when bool_or(e.role = 'owner') then 'owner' when bool_or(e.role = 'manager') then 'manager' else min(e.role) end into r
    from pmb.ck_entries e where e.list_id = p_list;
  if r is null then return; end if;
  -- money lists: the manager or an owner, so both are told when one is waiting
  if r = 'cashier' and exists (select 1 from pmb.staff where role in ('manager','owner') and active and user_id <> me) then
    return query select user_id from pmb.staff where role in ('manager','owner') and active and user_id <> me;
    return;
  end if;
  r := case when r = 'owner' then 'owner' else pmb.ck_checker_of(r) end;
  while r is not null loop
    return query select user_id from pmb.staff where role = r and active and user_id <> me;
    if found then return; end if;
    r := pmb.ck_checker_of(r);
  end loop;
end $$;

create or replace function pmb.ck_list_json(l pmb.ck_lists) returns jsonb language sql stable security definer set search_path = pmb, pg_temp as $$
  select jsonb_build_object('id', l.id, 'user_id', l.user_id, 'name', pmb.ck_name(l.user_id),
    'cycle', l.cycle, 'period_end', l.period_end, 'due_on', l.due_on, 'sign_by', l.sign_by, 'state', l.state, 'note', l.note,
    'overdue', l.state in ('open','sent_back') and l.due_on < pmb.ck_today_date(),
    'entries', coalesce((select jsonb_agg(jsonb_build_object('id', e.id, 'role', pmb.ck_role_name(e.role), 'label', e.label, 'needs_proof', e.needs_proof,
        'mark', e.mark, 'reason', e.reason, 'proof', e.proof, 'late', e.late) order by e.role, i.created_at, e.label)
      from pmb.ck_entries e left join pmb.ck_items i on i.id = e.item_id where e.list_id = l.id), '[]'::jsonb)) $$;

create or replace function pmb.ck_today() returns jsonb language plpgsql security definer set search_path = pmb, pg_temp as $$
declare uid uuid := pmb.ck_need_internal(); t date := pmb.ck_today_date(); s date; my text;
begin
  perform pmb.ck_open_all(t);
  select starts_on into s from pmb.ck_settings where id = 1;
  select role into my from pmb.staff where user_id = uid and active;
  return jsonb_build_object('on', s is not null and s <= t, 'today', t, 'role', my,
    'checker', my in ('owner','manager'), 'owner', my = 'owner',
    'lists', coalesce((select jsonb_agg(pmb.ck_list_json(l) order by array_position(array['daily','weekly','monthly','quarterly','half_yearly','yearly'], l.cycle), l.period_end desc)
      from pmb.ck_lists l where l.user_id = uid and (l.period_end >= t or l.state = 'sent_back' or (l.state = 'open' and l.due_on >= t - 45))), '[]'::jsonb));
end $$;

create or replace function pmb.ck_mark(p_entry uuid, p_mark text, p_reason text, p_proof text)
returns void language plpgsql security definer set search_path = pmb, pg_temp as $$
declare uid uuid := pmb.ck_need_internal(); l pmb.ck_lists; e pmb.ck_entries;
  why text := nullif(btrim(coalesce(p_reason,'')),''); pr text := nullif(left(btrim(coalesce(p_proof,'')), 300),'');
begin
  select x.* into l from pmb.ck_lists x join pmb.ck_entries y on y.list_id = x.id where y.id = p_entry for update of x;
  if l.id is null or l.user_id <> uid then raise exception 'That item is not yours'; end if;
  if l.state = 'submitted' then raise exception 'This list was already sent for checking'; end if;
  if l.state in ('signed','reviewed') then raise exception 'This list is signed and locked'; end if;
  select * into e from pmb.ck_entries where id = p_entry;
  if p_mark is null or p_mark not in ('done','partly','not_done') then raise exception 'Choose done, partly or not done'; end if;
  if p_mark <> 'done' and why is null then raise exception 'Add a short reason'; end if;
  if p_mark = 'done' and e.needs_proof and pr is null then raise exception 'Add the proof: a figure or reference'; end if;
  update pmb.ck_entries set mark = p_mark, reason = case when p_mark = 'done' then null else why end, proof = pr,
    marked_at = pmb.ck_now(),
    late = case when e.mark is not null and (l.state = 'sent_back' or e.mark = p_mark) then e.late else pmb.ck_today_date() > l.due_on end
  where id = p_entry;
  insert into pmb.ck_log (list_id, entry_id, actor, action, detail) values (l.id, p_entry, uid, 'mark',
    jsonb_build_object('mark', p_mark, 'reason', why, 'proof', pr));
end $$;

create or replace function pmb.ck_submit(p_list uuid) returns void language plpgsql security definer set search_path = pmb, pg_temp as $$
declare uid uuid := pmb.ck_need_internal(); l pmb.ck_lists;
begin
  select * into l from pmb.ck_lists where id = p_list for update;
  if l.id is null or l.user_id <> uid then raise exception 'That list is not yours'; end if;
  if l.state not in ('open','sent_back') then raise exception 'This list was already sent for checking'; end if;
  if exists (select 1 from pmb.ck_entries where list_id = p_list and mark is null) then raise exception 'Mark every item first'; end if;
  update pmb.ck_lists set state = 'submitted', submitted_at = pmb.ck_now() where id = p_list;
  insert into pmb.ck_log (list_id, actor, action) values (p_list, uid, 'send');
end $$;

create or replace function pmb.ck_decide(p_list uuid, p_ok boolean, p_note text) returns void language plpgsql security definer set search_path = pmb, pg_temp as $$
declare uid uuid := pmb.ck_need_internal(); l pmb.ck_lists; top boolean; nt text := nullif(btrim(coalesce(p_note,'')),'');
begin
  select * into l from pmb.ck_lists where id = p_list for update;
  if l.id is null then raise exception 'That list is not waiting to be signed'; end if;
  top := not exists (select 1 from pmb.ck_checkers(p_list));
  if l.user_id = uid then
    if not (top and pmb.is_owner()) then raise exception 'You cannot sign your own list'; end if;
  elsif not (pmb.is_owner() or uid in (select pmb.ck_checkers(p_list))) then raise exception 'You do not check this list';
  end if;
  if l.state <> 'submitted' then raise exception 'That list is not waiting to be signed'; end if;
  if p_ok is null then raise exception 'Sign it or send it back'; end if;
  if not coalesce(p_ok, false) and nt is null then raise exception 'Add a note saying what to fix'; end if;
  update pmb.ck_lists set state = case when not p_ok then 'sent_back' when user_id = uid then 'reviewed' else 'signed' end,
    note = nt, signed_by = case when p_ok then uid end, signed_at = case when p_ok then pmb.ck_now() end where id = p_list;
  insert into pmb.ck_log (list_id, actor, action, detail) values (p_list, uid, case when p_ok then 'sign' else 'send_back' end, jsonb_build_object('note', nt));
end $$;

-- What the signed-in person has to sign, what is missed, and (owner) their own lists for the Friday review.
create or replace function pmb.ck_queue() returns jsonb language plpgsql security definer set search_path = pmb, pg_temp as $$
declare uid uuid := pmb.ck_need_internal(); t date := pmb.ck_today_date(); own boolean := pmb.is_owner(); out jsonb;
begin
  perform pmb.ck_open_all(t);
  with x as (
    select l as row, l.user_id = uid as mine, l.state, l.due_on,
      uid in (select pmb.ck_checkers(l.id)) as checks, not exists (select 1 from pmb.ck_checkers(l.id)) as top
    from pmb.ck_lists l where l.state = 'submitted' or (pmb.ck_active(l.user_id) and ((l.state = 'open' and l.due_on < t and l.due_on >= t - 45) or l.state = 'sent_back')))
  select jsonb_build_object(
    'to_sign', coalesce(jsonb_agg(pmb.ck_list_json(x.row) order by x.due_on) filter (where state = 'submitted' and not mine and (checks or (top and own))), '[]'::jsonb),
    'missed', coalesce(jsonb_agg(pmb.ck_list_json(x.row) order by x.due_on) filter (where state = 'open' and not mine and (checks or own)), '[]'::jsonb),
    'waiting_fix', coalesce(jsonb_agg(pmb.ck_list_json(x.row) order by x.due_on) filter (where state = 'sent_back' and not mine and (checks or own)), '[]'::jsonb),
    'friday', coalesce(jsonb_agg(pmb.ck_list_json(x.row) order by x.due_on) filter (where state = 'submitted' and mine and top and own), '[]'::jsonb))
  into out from x;
  return out;
end $$;

-- ---------- items, people and the start date ----------
create or replace function pmb.ck_need_owner() returns uuid language plpgsql stable security definer set search_path = pmb, pg_temp as $$
begin
  if not pmb.is_owner() then raise exception 'Only the owner can do that'; end if;
  return auth.uid();
end $$;

create or replace function pmb.ck_suggest(p_role text, p_cycle text, p_label text, p_needs_proof boolean)
returns uuid language plpgsql security definer set search_path = pmb, pg_temp as $$
declare uid uuid := pmb.ck_need_internal(); own boolean := pmb.is_owner(); what text := btrim(coalesce(p_label,'')); v uuid;
begin
  if p_cycle is null or p_cycle not in ('daily','weekly','monthly','quarterly','half_yearly','yearly') then raise exception 'Choose a cycle'; end if;
  if length(what) not between 1 and 160 then raise exception 'Write the item in up to 160 characters'; end if;
  if pmb.ck_role_name(p_role) is null then raise exception 'Choose a role'; end if;
  insert into pmb.ck_items (role, cycle, label, needs_proof, status, proposed_by, decided_by)
    values (p_role, p_cycle, what, coalesce(p_needs_proof, false), case when own then 'active' else 'proposed' end, uid, case when own then uid end)
    returning id into v;
  if own then perform pmb.ck_open_all(pmb.ck_today_date()); end if;
  insert into pmb.ck_log (actor, action, detail) values (uid, 'suggest', jsonb_build_object('item', v, 'label', what));
  return v;
end $$;

create or replace function pmb.ck_item_decide(p_item uuid, p_approve boolean) returns void language plpgsql security definer set search_path = pmb, pg_temp as $$
declare uid uuid := pmb.ck_need_owner();
begin
  update pmb.ck_items set status = case when p_approve then 'active' else 'retired' end, decided_by = uid,
    retire_reason = case when p_approve then null else 'Not approved' end where id = p_item and status = 'proposed';
  if not found then raise exception 'That suggestion was already decided'; end if;
  insert into pmb.ck_log (actor, action, detail) values (uid, case when p_approve then 'approve_item' else 'refuse_item' end, jsonb_build_object('item', p_item));
  perform pmb.ck_open_all(pmb.ck_today_date());
end $$;

create or replace function pmb.ck_item_retire(p_item uuid, p_reason text) returns void language plpgsql security definer set search_path = pmb, pg_temp as $$
declare uid uuid := pmb.ck_need_owner(); why text := nullif(btrim(coalesce(p_reason,'')),'');
begin
  if why is null then raise exception 'Give a reason'; end if;
  update pmb.ck_items set status = 'retired', retire_reason = why, decided_by = uid where id = p_item and status = 'active';
  if not found then raise exception 'That item is not on the lists'; end if;
  insert into pmb.ck_log (actor, action, detail) values (uid, 'retire_item', jsonb_build_object('item', p_item, 'reason', why));
  perform pmb.ck_open_all(pmb.ck_today_date());
end $$;

create or replace function pmb.ck_set_start(p_day date) returns void language plpgsql security definer set search_path = pmb, pg_temp as $$
declare uid uuid := pmb.ck_need_owner();
begin
  if p_day < pmb.ck_today_date() then raise exception 'The start date cannot be in the past'; end if;
  update pmb.ck_settings set starts_on = p_day where id = 1;
  insert into pmb.ck_log (actor, action, detail) values (uid, 'set_start', jsonb_build_object('day', p_day));
  perform pmb.ck_open_all(pmb.ck_today_date());
end $$;

-- Holidays are days off: no daily list, and anything falling due or to be signed that day moves.
create or replace function pmb.ck_set_holiday(p_day date, p_name text, p_on boolean) returns void language plpgsql security definer set search_path = pmb, pg_temp as $$
declare uid uuid := pmb.ck_need_owner(); t date := pmb.ck_today_date(); what text := left(btrim(coalesce(p_name,'')), 80);
begin
  if p_day is null or p_day < t then raise exception 'A holiday cannot be in the past'; end if;
  if p_on then
    if what = '' then raise exception 'Give the holiday a name'; end if;
    insert into pmb.ck_holidays (day, name) values (p_day, what) on conflict (day) do update set name = excluded.name;
    delete from pmb.ck_lists l where l.cycle = 'daily' and l.period_end = p_day and l.state = 'open'
      and not exists (select 1 from pmb.ck_entries e where e.list_id = l.id and e.mark is not null);
    -- due dates move earlier, unless that day has already gone
    update pmb.ck_lists set due_on = case when pmb.ck_back(p_day) >= t then pmb.ck_back(p_day) else pmb.ck_forward(p_day) end
      where due_on = p_day and cycle <> 'daily' and state in ('open','sent_back');
    update pmb.ck_lists set sign_by = pmb.ck_forward(p_day) where sign_by = p_day and state <> 'signed';
  else
    delete from pmb.ck_holidays where day = p_day;
  end if;
  insert into pmb.ck_log (actor, action, detail) values (uid, 'set_holiday', jsonb_build_object('day', p_day, 'name', what, 'on', p_on));
  perform pmb.ck_open_all(t);
end $$;

create or replace function pmb.ck_setup() returns jsonb language plpgsql stable security definer set search_path = pmb, pg_temp as $$
begin
  perform pmb.ck_need_owner();
  return jsonb_build_object(
    'starts_on', (select starts_on from pmb.ck_settings where id = 1),
    'holidays', coalesce((select jsonb_agg(jsonb_build_object('day', day, 'name', name) order by day) from pmb.ck_holidays where day >= pmb.ck_today_date()), '[]'::jsonb),
    'items', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'role', role, 'cycle', cycle, 'label', label, 'needs_proof', needs_proof)
        order by array_position(array['owner','manager','staff','cashier','cook','driver'], role), array_position(array['daily','weekly','monthly','quarterly','half_yearly','yearly'], cycle), created_at, label)
      from pmb.ck_items where status = 'active'), '[]'::jsonb),
    'proposed', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'role', role, 'cycle', cycle, 'label', label, 'by', pmb.ck_name(proposed_by)) order by created_at)
      from pmb.ck_items where status = 'proposed'), '[]'::jsonb));
end $$;

-- ---------- the morning email (server only) ----------
create or replace function pmb.ck_digest(p_day date) returns jsonb language plpgsql security definer set search_path = pmb, pg_temp as $$
declare u record; out jsonb := '[]'::jsonb; due jsonb; missed jsonb; sign int; review int; s date;
begin
  select starts_on into s from pmb.ck_settings where id = 1;
  if s is null or p_day < s or not pmb.ck_working(p_day) then return out; end if;
  perform pmb.ck_open_all(p_day);
  for u in select s.user_id as id, a.email, s.full_name as name, s.role = 'owner' as own
      from pmb.staff s join auth.users a on a.id = s.user_id where s.active and a.email like '%@%' order by s.full_name loop
    select coalesce(jsonb_agg(jsonb_build_object('cycle', l.cycle, 'due_on', l.due_on, 'state', l.state, 'note', l.note,
        'left', (select count(*) from pmb.ck_entries e where e.list_id = l.id and e.mark is null)) order by l.due_on, l.cycle), '[]'::jsonb) into due
      from pmb.ck_lists l where l.user_id = u.id and l.state in ('open','sent_back')
        and (l.state = 'sent_back' or (l.due_on <= p_day and l.due_on >= p_day - 45));
    select count(*) into sign from pmb.ck_lists l where l.state = 'submitted' and l.user_id <> u.id
      and (u.id in (select pmb.ck_checkers(l.id)) or (u.own and not exists (select 1 from pmb.ck_checkers(l.id))));
    -- the founder's own lists, named on the last working day of the week (the Friday review)
    review := 0;
    if u.own and p_day = pmb.ck_back(date_trunc('week', p_day)::date + 4) then
      select count(*) into review from pmb.ck_lists l where l.state = 'submitted' and l.user_id = u.id
        and not exists (select 1 from pmb.ck_checkers(l.id));
    end if;
    missed := '[]'::jsonb;
    if u.own then
      select coalesce(jsonb_agg(jsonb_build_object('name', p.full_name, 'cycle', l.cycle, 'due_on', l.due_on) order by l.due_on, p.full_name), '[]'::jsonb) into missed
        from pmb.ck_lists l join pmb.staff p on p.user_id = l.user_id
        where p.active and l.user_id <> u.id and l.state = 'open' and l.due_on < p_day and l.due_on >= p_day - 7;
    end if;
    if jsonb_array_length(due) > 0 or sign > 0 or review > 0 or jsonb_array_length(missed) > 0 then
      out := out || jsonb_build_object('user_id', u.id, 'email', u.email, 'name', u.name, 'due', due, 'to_sign', sign, 'review', review, 'missed', missed);
    end if;
  end loop;
  return out;
end $$;

-- ---------- who may call what ----------
do $$ declare f record; begin
  for f in select p.oid::regprocedure as sig from pg_proc p where p.pronamespace = 'pmb'::regnamespace and p.proname like 'ck\_%' loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
  end loop;
end $$;
grant execute on function pmb.ck_today(), pmb.ck_mark(uuid,text,text,text), pmb.ck_submit(uuid), pmb.ck_decide(uuid,boolean,text), pmb.ck_queue(),
  pmb.ck_suggest(text,text,text,boolean), pmb.ck_item_decide(uuid,boolean), pmb.ck_item_retire(uuid,text), pmb.ck_set_start(date), pmb.ck_setup(),
  pmb.ck_set_holiday(date,text,boolean) to authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function pmb.ck_digest(date) to service_role;
    grant select, insert, delete on pmb.ck_mail to service_role;
  end if;
end $$;

-- ---------- the starter lists (safe to run again) ----------
insert into pmb.ck_items (role, cycle, label, needs_proof, status, created_at)
select v.role, v.cycle, v.label, v.proof, 'active', now() + v.n * interval '1 millisecond'
from (values
  ('owner','daily','Check open enquiries and orders',false,1),
  ('owner','daily','Confirm reported payments',true,2),
  ('owner','weekly','Review sales and unpaid orders',false,3),
  ('owner','weekly','Sign the manager''s list',false,4),
  ('owner','monthly','Review costs, prices and profit',false,5),
  ('owner','monthly','Reconcile money',true,6),
  ('owner','quarterly','Review menu performance and customer feedback',false,7),
  ('owner','quarterly','Review these lists',false,8),
  ('owner','half_yearly','Review suppliers and delivery zone fees',false,9),
  ('owner','yearly','Set targets and budget',false,10),
  ('owner','yearly','Renew permits, domain and hosting',true,11),
  ('manager','daily','Confirm tomorrow''s orders, staff and ingredients',false,12),
  ('manager','daily','Check hygiene',true,13),
  ('manager','weekly','Plan the week''s production',false,14),
  ('manager','weekly','Follow up quotations',false,15),
  ('manager','monthly','Stock count',true,16),
  ('manager','monthly','Review complaints and late deliveries',false,17),
  ('manager','quarterly','Train staff on food safety',false,18),
  ('manager','half_yearly','Service kitchen equipment',true,19),
  ('manager','yearly','Renew health certificates and permits',true,20),
  ('staff','daily','Reply to WhatsApp and enquiries',false,21),
  ('staff','daily','Log every order',false,22),
  ('staff','daily','Confirm delivery details',false,23),
  ('staff','weekly','Follow up unanswered quotations',false,24),
  ('staff','weekly','Ask recent customers for feedback',false,25),
  ('staff','monthly','Clean up customer records',false,26),
  ('staff','quarterly','Review standard replies',false,27),
  ('staff','half_yearly','Check menu and prices shown match the price list',false,28),
  ('staff','yearly','Contact past customers about seasonal and repeat orders',false,29),
  ('cashier','daily','Record every payment',true,30),
  ('cashier','daily','Match M-Pesa',false,31),
  ('cashier','daily','Count and bank cash',true,32),
  ('cashier','weekly','Chase balances',false,33),
  ('cashier','weekly','Reconcile petty cash',true,34),
  ('cashier','monthly','Reconcile statements',true,35),
  ('cashier','monthly','File receipts',false,36),
  ('cashier','quarterly','Report income and expenses',false,37),
  ('cashier','half_yearly','Review payment codes and access',false,38),
  ('cashier','yearly','Close the books and prepare tax files',false,39),
  ('cook','daily','Check freshness',false,40),
  ('cook','daily','Clean kitchen',false,41),
  ('cook','daily','Pack and label orders',false,42),
  ('cook','weekly','Deep clean',false,43),
  ('cook','weekly','List ingredients needed',false,44),
  ('cook','monthly','Check gas, fridge and utensils',false,45),
  ('cook','quarterly','Refresh recipes and portions',false,46),
  ('cook','half_yearly','Pest control',true,47),
  ('cook','yearly','Renew food handler medical certificate',true,48),
  ('driver','daily','Check vehicle and containers',false,49),
  ('driver','daily','Confirm each delivery received',true,50),
  ('driver','weekly','Clean vehicle and baskets',false,51),
  ('driver','weekly','Record fuel and mileage',true,52),
  ('driver','monthly','Check tyres, brakes and lights',false,53),
  ('driver','monthly','Return baskets counted',false,54),
  ('driver','quarterly','Service vehicle as due',true,55),
  ('driver','half_yearly','Review delivery routes',false,56),
  ('driver','yearly','Renew licence, insurance and inspection',true,57)
) as v(role, cycle, label, proof, n)
where not exists (select 1 from pmb.ck_items i where i.role = v.role and i.cycle = v.cycle and i.label = v.label);
