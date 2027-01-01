-- 020: holiday greetings to customers who agreed to receive them. Needs 018.
-- The front desk writes, an owner approves, and only approved wording is ever sent.
create table if not exists pmb.greet_days (
  day date not null, name text not null, subject text not null, body text not null, whatsapp text not null,
  active boolean not null default true, primary key (day, name));
create table if not exists pmb.greetings (
  id uuid primary key default gen_random_uuid(), name text not null, send_on date not null,
  subject text not null, body text not null, whatsapp text not null, status text not null default 'draft' check (status in ('draft','sending','sent')),
  edited_by uuid, approved_at timestamptz, approved_by uuid, whatsapp_done_at timestamptz, told_on date, unique (name, send_on));
create table if not exists pmb.greet_sends (
  greeting_id uuid not null references pmb.greetings(id) on delete cascade, email text not null,
  status text not null default 'sending', error text, at timestamptz not null default now(), primary key (greeting_id, email));
create table if not exists pmb.greet_contacts (
  id uuid primary key default gen_random_uuid(), name text not null, email text not null unique, how text not null,
  added_by uuid, agreed_at timestamptz not null default now(), unsubscribed_at timestamptz, token uuid not null default gen_random_uuid(), removed_at timestamptz);
alter table pmb.greet_days enable row level security;
alter table pmb.greetings enable row level security;
alter table pmb.greet_sends enable row level security;
alter table pmb.greet_contacts enable row level security;
revoke all on pmb.greet_days, pmb.greetings, pmb.greet_sends, pmb.greet_contacts from public, anon, authenticated;

alter table pmb.ck_entries add column if not exists link text;
alter table pmb.ck_entries add column if not exists once_ref text;
create unique index if not exists ck_entries_once on pmb.ck_entries (list_id, once_ref) where once_ref is not null;

-- the same list as before, now with the link a one-off task carries
create or replace function pmb.ck_list_json(l pmb.ck_lists) returns jsonb language sql stable security definer set search_path = pmb, pg_temp as $$
  select jsonb_build_object('id', l.id, 'user_id', l.user_id, 'name', pmb.ck_name(l.user_id),
    'cycle', l.cycle, 'period_end', l.period_end, 'due_on', l.due_on, 'sign_by', l.sign_by, 'state', l.state, 'note', l.note,
    'overdue', l.state in ('open','sent_back') and l.due_on < pmb.ck_today_date(),
    'entries', coalesce((select jsonb_agg(jsonb_build_object('id', e.id, 'role', pmb.ck_role_name(e.role), 'label', e.label, 'link', e.link, 'needs_proof', e.needs_proof,
        'mark', e.mark, 'reason', e.reason, 'proof', e.proof, 'late', e.late) order by e.role, i.created_at, e.label)
      from pmb.ck_entries e left join pmb.ck_items i on i.id = e.item_id where e.list_id = l.id), '[]'::jsonb)) $$;


-- Polling day is kept free of greetings. Expected on 10 August 2027.
create or replace function pmb.greet_blocked(d date) returns boolean language sql immutable as $$ select d = date '2027-08-10' $$;
create or replace function pmb.greet_task(p_name text, p_day date) returns text language sql stable set search_path = pmb, pg_temp as $$
  select left('Greeting: ' || p_name || ' on ' || to_char(p_day, 'FMDD Mon'), 160) $$;

-- Drafts for the next seven days, each once, and a task on the front desk's weekly list. Safe to run as often as you like.
create or replace function pmb.greet_draft(p_today date) returns int language plpgsql security definer set search_path = pmb, pg_temp as $$
declare n int; w record; s date;
begin
  insert into pmb.greetings (name, send_on, subject, body, whatsapp)
    select d.name, d.day, d.subject, d.body, d.whatsapp from pmb.greet_days d
    where d.active and d.day between p_today and p_today + 7 and not pmb.greet_blocked(d.day)
    on conflict (name, send_on) do nothing;
  get diagnostics n = row_count;
  select starts_on into s from pmb.ck_settings where id = 1;
  if s is null or p_today < s then return n; end if;
  perform pmb.ck_open_all(p_today);
  select * into w from pmb.ck_period('weekly', p_today);
  if p_today <= w.due_on and exists (select 1 from pmb.greetings where status = 'draft' and send_on between p_today and p_today + 7) then
    insert into pmb.ck_lists (user_id, cycle, period_end, due_on, sign_by)
      select h, 'weekly', w.period_end, w.due_on, w.sign_by from pmb.ck_holders('staff') h on conflict (user_id, cycle, period_end) do nothing;
    insert into pmb.ck_entries (list_id, role, label, link, once_ref)
      select l.id, 'staff', pmb.greet_task(g.name, g.send_on), '#/staff/greetings', 'greet:' || g.id
      from pmb.greetings g cross join pmb.ck_holders('staff') h
      join pmb.ck_lists l on l.user_id = h and l.cycle = 'weekly' and l.period_end = w.period_end and l.state in ('open','sent_back')
      where g.status = 'draft' and g.send_on between p_today and p_today + 7
        and not exists (select 1 from pmb.ck_entries e join pmb.ck_lists o on o.id = e.list_id where o.user_id = h and e.once_ref = 'greet:' || g.id);
    delete from pmb.ck_lists l where l.cycle = 'weekly' and l.period_end = w.period_end and l.state = 'open'
      and not exists (select 1 from pmb.ck_entries e where e.list_id = l.id);
  end if;
  return n;
end $$;

create or replace function pmb.greet_need_writer() returns uuid language plpgsql stable security definer set search_path = pmb, pg_temp as $$
begin
  if not coalesce(pmb.ck_is_member() and (pmb.is_owner() or auth.uid() in (select pmb.ck_holders('staff'))
      or exists (select 1 from pmb.staff s where s.user_id = auth.uid() and s.active and s.role = 'manager')), false) then raise exception 'Not allowed: greetings are written by the front desk'; end if;
  return auth.uid();
end $$;

create or replace function pmb.greet_list() returns jsonb language plpgsql security definer set search_path = pmb, pg_temp as $$
declare t date := pmb.ck_today_date(); own boolean;
begin
  perform pmb.greet_need_writer(); own := pmb.is_owner();
  perform pmb.greet_draft(t);
  return jsonb_build_object('today', t, 'owner', own,
    'contacts', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'name', name, 'email', email, 'how', how) order by name) from pmb.greet_contacts where unsubscribed_at is null and removed_at is null), '[]'::jsonb),
    'drafts', coalesce((select jsonb_agg(jsonb_build_object('id', g.id, 'name', g.name, 'day', g.send_on, 'subject', g.subject, 'body', g.body, 'whatsapp', g.whatsapp,
        'status', g.status, 'approved', g.approved_at is not null, 'whatsapp_done', g.whatsapp_done_at is not null,
        'sent', (select count(*) from pmb.greet_sends x where x.greeting_id = g.id and x.status = 'sent'),
        'missed', coalesce((select jsonb_agg(x.email order by x.email) from pmb.greet_sends x where x.greeting_id = g.id and x.status in ('failed','unsure')), '[]'::jsonb)) order by g.send_on, g.name)
      from pmb.greetings g where g.send_on >= t - 7), '[]'::jsonb),
    'coming', coalesce((select jsonb_agg(jsonb_build_object('name', d.name, 'day', d.day) order by d.day)
      from pmb.greet_days d where d.active and d.day >= t and not exists (select 1 from pmb.greetings g where g.name = d.name and g.send_on = d.day)), '[]'::jsonb));
end $$;

-- p_seen is what the person's screen was opened with, so an old screen cannot overwrite newer words.
create or replace function pmb.greet_save(p_id uuid, p_subject text, p_body text, p_whatsapp text, p_seen jsonb default null) returns void language plpgsql security definer set search_path = pmb, pg_temp as $$
declare me uuid := pmb.greet_need_writer(); g pmb.greetings; sj text := btrim(coalesce(p_subject,'')); bd text := btrim(coalesce(p_body,'')); wa text := btrim(coalesce(p_whatsapp,''));
begin
  select * into g from pmb.greetings where id = p_id for update;
  if g.id is null then raise exception 'That greeting was not found'; end if;
  if g.status <> 'draft' then raise exception 'This greeting has already started going out'; end if;
  if p_seen is not null and (btrim(p_seen->>'subject'), replace(btrim(p_seen->>'body'), E'\r\n', E'\n'), replace(btrim(p_seen->>'whatsapp'), E'\r\n', E'\n'))
      is distinct from (g.subject, g.body, g.whatsapp) then
    raise exception 'Someone has changed the wording since you opened it. Read it again.';
  end if;
  if sj = '' or bd = '' or wa = '' then raise exception 'Write a subject, an email and a WhatsApp message'; end if;
  if length(sj) > 200 or length(bd) > 6000 or length(wa) > 2000 then raise exception 'That is too long'; end if;
  -- browsers send new lines as CR LF; only a real change cancels the approval
  bd := replace(bd, E'\r\n', E'\n'); wa := replace(wa, E'\r\n', E'\n');
  if (sj, bd, wa) is distinct from (g.subject, g.body, g.whatsapp) then
    update pmb.greetings set subject = sj, body = bd, whatsapp = wa, edited_by = me, approved_at = null, approved_by = null where id = p_id;
  end if;
end $$;

create or replace function pmb.greet_approve(p_id uuid) returns void language plpgsql security definer set search_path = pmb, pg_temp as $$
declare g pmb.greetings;
begin
  if not coalesce(pmb.is_owner(), false) then raise exception 'Only an owner approves a greeting'; end if;
  select * into g from pmb.greetings where id = p_id for update;
  if g.id is null then raise exception 'That greeting was not found'; end if;
  if g.status <> 'draft' then raise exception 'This greeting has already started going out'; end if;
  if g.send_on < pmb.ck_today_date() then raise exception 'That day has passed'; end if;
  -- the last run of the day starts at 17:40
  if g.send_on = pmb.ck_today_date() and (pmb.ck_now() at time zone 'Africa/Nairobi')::time >= time '17:40' then
    raise exception 'It is too late to send it today. Change the date, or send the WhatsApp message yourself.';
  end if;
  update pmb.greetings set approved_at = now(), approved_by = auth.uid() where id = p_id;
end $$;

create or replace function pmb.greet_whatsapp_done(p_id uuid) returns void language plpgsql security definer set search_path = pmb, pg_temp as $$
begin
  perform pmb.greet_need_writer();
  update pmb.greetings set whatsapp_done_at = now() where id = p_id and approved_at is not null;
  if not found then raise exception 'Approve it first'; end if;
end $$;

-- For Idd, when the moon decides. Moves the day, its draft and its task.
create or replace function pmb.greet_set_day(p_name text, p_from date, p_to date) returns void language plpgsql security definer set search_path = pmb, pg_temp as $$
declare t date := pmb.ck_today_date(); g pmb.greetings;
begin
  perform pmb.ck_need_owner();
  if p_to is null or p_to < t then raise exception 'The new date cannot be in the past'; end if;
  if pmb.greet_blocked(p_to) then raise exception 'No greetings go out on election day'; end if;
  select * into g from pmb.greetings where name = p_name and send_on = p_from for update;
  if g.status <> 'draft' then raise exception 'This greeting has already started going out'; end if;
  if p_to <> p_from and exists (select 1 from pmb.greet_days where name = p_name and day = p_to) then raise exception 'It is already on that date'; end if;
  update pmb.greet_days set day = p_to where name = p_name and day = p_from;
  if not found then raise exception 'That greeting was not found'; end if;
  if g.id is not null then
    update pmb.greetings set send_on = p_to where id = g.id;
    update pmb.ck_entries e set label = pmb.greet_task(p_name, p_to) from pmb.ck_lists l
      where l.id = e.list_id and e.once_ref = 'greet:' || g.id and l.state in ('open','sent_back');
  end if;
end $$;

-- ---------- who receives: only people who agreed ----------
create or replace function pmb.greet_add_contact(p_name text, p_email text, p_how text) returns void language plpgsql security definer set search_path = pmb, pg_temp as $$
declare uid uuid := pmb.greet_need_writer(); em text := lower(btrim(coalesce(p_email,''))); nm text := btrim(coalesce(p_name,'')); how_ text := btrim(coalesce(p_how,''));
begin
  if nm = '' or em !~ '^[^@ ]+@[^@ ]+\.[^@ ]+$' then raise exception 'Give a name and a real email address'; end if;
  if how_ = '' then raise exception 'Say how and when they agreed'; end if;
  if exists (select 1 from pmb.greet_contacts where email = em and unsubscribed_at is not null) then raise exception 'They asked to stop receiving these'; end if;
  insert into pmb.greet_contacts (name, email, how, added_by) values (left(nm, 120), em, left(how_, 200), uid)
    on conflict (email) do update set name = excluded.name, how = excluded.how, removed_at = null;
end $$;
create or replace function pmb.greet_remove_contact(p_id uuid) returns void language plpgsql security definer set search_path = pmb, pg_temp as $$
begin
  perform pmb.greet_need_writer();
  -- kept, not deleted: the unsubscribe link already in their inbox must go on working
  update pmb.greet_contacts set removed_at = now() where id = p_id and unsubscribed_at is null;
end $$;
create or replace function pmb.greet_unsubscribe(p_token uuid) returns boolean language plpgsql security definer set search_path = pmb, pg_temp as $$
begin
  update pmb.greet_contacts set unsubscribed_at = coalesce(unsubscribed_at, now()) where token = p_token;
  return found;
end $$;

-- ---------- for the sender (service role only) ----------
-- Today's greetings, and for two days after, any that started and did not reach everyone.
create or replace function pmb.greet_due(p_today date) returns setof pmb.greetings language sql stable security definer set search_path = pmb, pg_temp as $$
  select * from pmb.greetings where status <> 'sent' and not pmb.greet_blocked(p_today)
    and (send_on = p_today or (status = 'sending' and send_on between p_today - 2 and p_today)) order by send_on, name $$;
-- The free email plan allows 300 a day, shared with orders and everything else: greetings take at most 150.
create or replace function pmb.greet_quota(p_today date) returns int language sql stable security definer set search_path = pmb, pg_temp as $$
  select greatest(0, 150 - count(*))::int from pmb.greet_sends where (at at time zone 'Africa/Nairobi')::date = p_today $$;
create or replace function pmb.greet_waiting(p_id uuid, p_limit int) returns table (email text, name text, token uuid)
  language sql stable security definer set search_path = pmb, pg_temp as $$
  select c.email, c.name, c.token from pmb.greet_contacts c
  where c.unsubscribed_at is null and c.removed_at is null
    and not exists (select 1 from pmb.greet_sends s where s.greeting_id = p_id and s.email = c.email)
  order by c.email limit greatest(0, p_limit) $$;
-- Locks the wording, but only if it is still the approved wording just read. (Sent in the request body, however long.)
create or replace function pmb.greet_claim(p_id uuid, p_subject text, p_body text) returns boolean language plpgsql security definer set search_path = pmb, pg_temp as $$
begin
  update pmb.greetings set status = 'sending' where id = p_id and status <> 'sent' and approved_at is not null and subject = p_subject and body = p_body;
  return found;
end $$;
create or replace function pmb.greet_finish(p_id uuid) returns void language sql security definer set search_path = pmb, pg_temp as $$
  update pmb.greetings set status = 'sent' where id = p_id and status = 'sending' and not exists (select 1 from pmb.greet_waiting(p_id, 1)) $$;

-- ---------- who may call what ----------
do $$ declare f record; begin
  for f in select p.oid::regprocedure as sig from pg_proc p where p.pronamespace = 'pmb'::regnamespace and p.proname like 'greet\_%' loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
  end loop;
  revoke all on function pmb.ck_list_json(pmb.ck_lists) from public, anon, authenticated;
end $$;
grant execute on function pmb.greet_list(), pmb.greet_save(uuid,text,text,text,jsonb), pmb.greet_approve(uuid), pmb.greet_whatsapp_done(uuid),
  pmb.greet_set_day(text,date,date), pmb.greet_add_contact(text,text,text), pmb.greet_remove_contact(uuid) to authenticated;
grant execute on function pmb.greet_unsubscribe(uuid) to anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function pmb.greet_draft(date), pmb.greet_due(date), pmb.greet_quota(date), pmb.greet_waiting(uuid,int),
      pmb.greet_claim(uuid,text,text), pmb.greet_finish(uuid) to service_role;
    grant select, update on pmb.greetings to service_role;
    grant select on pmb.greet_contacts to service_role;
    grant select, insert, update, delete on pmb.greet_sends to service_role;
  end if;
end $$;

-- ---------- the calendar ----------
insert into pmb.greet_days (day, name, subject, body, whatsapp)
select v.day::date, v.name, v.subject, E'Dear {name},\n\n' || v.body || E'\n\nWarmly,\nPure Meals Basket', v.body || E'\n\nPure Meals Basket'
from (values
  ('2027-03-08','International Women''s Day','Happy International Women''s Day','Happy International Women''s Day. Here is to every woman who has cooked, served and held a family together.'),
  ('2027-03-10','Idd-ul-Fitr','Eid Mubarak from Pure Meals Basket','Eid Mubarak. May your table be full and your gathering joyful.'),
  ('2027-03-26','Easter','Easter greetings from Pure Meals Basket','Wishing you and your family a blessed Easter and a good meal together.'),
  ('2027-05-01','Labour Day','Happy Labour Day','Happy Labour Day. Thank you for your work. We hope you get to rest and eat well today.'),
  ('2027-05-09','Mother''s Day','Happy Mother''s Day','Happy Mother''s Day. Today, may someone else do the cooking.'),
  ('2027-05-17','Idd-ul-Adha','Eid al-Adha Mubarak','Eid Mubarak. We wish you and your family peace and a joyful meal together.'),
  ('2027-06-01','Madaraka Day','Happy Madaraka Day','Happy Madaraka Day to you and your family.'),
  ('2027-06-07','World Food Safety Day','World Food Safety Day','Happy World Food Safety Day. Clean hands, clean water and fresh food look after everyone at the table.'),
  ('2027-06-20','Father''s Day','Happy Father''s Day','Happy Father''s Day to every father and everyone who has stood in as one.'),
  ('2027-10-10','Mazingira Day','Happy Mazingira Day','Happy Mazingira Day. Let us waste less food and look after the land that grows it.'),
  ('2027-10-16','World Food Day','Happy World Food Day','Happy World Food Day. We are grateful to everyone who grows, cooks and shares food.'),
  ('2027-10-20','Mashujaa Day','Happy Mashujaa Day','Happy Mashujaa Day. Here is to the everyday heroes who keep us fed.'),
  ('2027-10-29','Diwali','Happy Diwali','Happy Diwali. May the season bring light, sweetness and good company.'),
  ('2027-12-12','Jamhuri Day','Happy Jamhuri Day','Happy Jamhuri Day to you and your family.'),
  ('2027-12-25','Christmas','Merry Christmas from Pure Meals Basket','Merry Christmas. May your table be full and your home happy.'),
  ('2028-01-01','New Year','Happy New Year','Happy New Year. Thank you for eating with us. May this year bring you good health and full tables.')
) as v(day, name, subject, body)
where not exists (select 1 from pmb.greet_days d where d.name = v.name and extract(year from d.day) = extract(year from v.day::date));
