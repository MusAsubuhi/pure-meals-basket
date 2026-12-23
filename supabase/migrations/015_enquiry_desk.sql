-- Enquiry follow-up desk: one record per person, with history. Visible to owners (approvers) only.
create table pmb.enquiries (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  name text not null,
  phone text,
  phone_key text,
  email text,
  first_channel text not null check (first_channel in ('website','app','whatsapp','phone','email','in_person')),
  status text not null default 'WAITING_US' check (status in ('WAITING_US','WAITING_THEM','DONE')),
  waiting_since timestamptz default now(),
  next_follow_up date,
  updated_at timestamptz not null default now()
);
create unique index enquiries_phone_key on pmb.enquiries(phone_key) where phone_key is not null;
create unique index enquiries_email_key on pmb.enquiries(lower(email)) where phone_key is null and email is not null;

create table pmb.enquiry_events (
  id bigint generated always as identity primary key,
  enquiry_id uuid not null references pmb.enquiries(id) on delete cascade,
  at timestamptz not null default now(),
  kind text not null check (kind in ('received','reply','call','note','system')),
  channel text,
  detail text,
  request_id uuid references pmb.requests(id) on delete set null,
  actor uuid
);
create index enquiry_events_enquiry on pmb.enquiry_events(enquiry_id, at desc);

create table pmb.desk_settings (id int primary key default 1 check (id = 1), alerts_on boolean not null default false);
insert into pmb.desk_settings default values;

alter table pmb.enquiries enable row level security;
alter table pmb.enquiry_events enable row level security;
alter table pmb.desk_settings enable row level security;
revoke all on pmb.enquiries, pmb.enquiry_events, pmb.desk_settings from public, anon, authenticated;
grant select on pmb.enquiries, pmb.enquiry_events, pmb.desk_settings to authenticated, service_role;
create policy enquiries_owner_read on pmb.enquiries for select to authenticated using ((select pmb.is_owner()));
create policy enquiry_events_owner_read on pmb.enquiry_events for select to authenticated using ((select pmb.is_owner()));
create policy desk_settings_owner_read on pmb.desk_settings for select to authenticated using ((select pmb.is_owner()));

-- find or create the person, then record what they sent
create or replace function pmb._enquiry_in(p_name text, p_phone text, p_email text, p_channel text, p_detail text, p_request uuid default null, p_actor uuid default null)
returns uuid language plpgsql security definer set search_path = pmb, pg_temp as $$
declare v_key text := right(regexp_replace(coalesce(p_phone,''), '\D', '', 'g'), 9); v_email text := nullif(lower(btrim(coalesce(p_email,''))), ''); v_id uuid;
begin
  if length(v_key) < 9 then v_key := null; end if;
  if v_key is not null then select id into v_id from pmb.enquiries where phone_key = v_key;
  elsif v_email is not null then select id into v_id from pmb.enquiries where phone_key is null and lower(email) = v_email;
  end if;
  if v_id is null then
    insert into pmb.enquiries(name, phone, phone_key, email, first_channel)
    values (left(btrim(p_name),120), nullif(btrim(coalesce(p_phone,'')),''), v_key, v_email, p_channel) returning id into v_id;
  else
    update pmb.enquiries set status = 'WAITING_US', waiting_since = case when status = 'WAITING_US' then waiting_since else now() end,
      email = coalesce(email, v_email), updated_at = now() where id = v_id;
  end if;
  insert into pmb.enquiry_events(enquiry_id, kind, channel, detail, request_id, actor) values (v_id, 'received', p_channel, left(p_detail, 2000), p_request, p_actor);
  return v_id;
end $$;

-- app requests and their later history
create or replace function pmb._desk_on_request_event() returns trigger language plpgsql security definer set search_path = pmb, pg_temp as $$
declare r record; v_id uuid;
begin
  begin
    select q.id, q.reference, q.event_date, q.notes, q.recurrence_parent_id, c.name, c.phone, c.email into r
      from pmb.requests q join pmb.customers c on c.id = q.customer_id where q.id = new.request_id;
    if r.recurrence_parent_id is not null then return new; end if;
    if new.event = 'SUBMITTED' then
      perform pmb._enquiry_in(r.name, r.phone, r.email, 'app',
        r.reference || coalesce(', for ' || to_char(r.event_date, 'DD Mon YYYY'), '') || coalesce('. ' || r.notes, ''), r.id);
      return new;
    end if;
    select enquiry_id into v_id from pmb.enquiry_events where request_id = r.id order by id limit 1;
    if v_id is null then return new; end if;
    insert into pmb.enquiry_events(enquiry_id, kind, channel, detail, request_id, actor)
    values (v_id, case when new.event in ('QUOTATION_SENT','NEEDS_INFORMATION') then 'reply' when new.event in ('QUOTATION_ACCEPTED','QUOTATION_DECLINED') then 'received' else 'system' end,
      'app', r.reference || ': ' || lower(replace(new.event,'_',' ')) || coalesce('. ' || new.detail, ''), r.id, new.actor);
    if new.event in ('QUOTATION_SENT','NEEDS_INFORMATION') then
      update pmb.enquiries set status = 'WAITING_THEM', waiting_since = null, updated_at = now() where id = v_id;
    elsif new.event in ('QUOTATION_ACCEPTED','QUOTATION_DECLINED') then
      update pmb.enquiries set status = 'WAITING_US', waiting_since = now(), updated_at = now() where id = v_id;
    elsif new.event in ('DECLINED','CANCELLED') then
      update pmb.enquiries set status = 'DONE', waiting_since = null, updated_at = now() where id = v_id;
    end if;
  exception when others then raise warning 'enquiry desk: %', sqlerrm;  -- the desk must never block a customer
  end;
  return new;
end $$;
create trigger desk_on_request_event after insert on pmb.request_events for each row execute function pmb._desk_on_request_event();

-- website feedback form
create or replace function pmb._desk_on_feedback() returns trigger language plpgsql security definer set search_path = pmb, pg_temp as $$
begin
  begin
    perform pmb._enquiry_in(new.name, new.phone, null, 'website', 'Feedback (' || new.star_rating || '/5, ' || coalesce(new.event_type,'') || '): ' || coalesce(new.experience,''));
  exception when others then raise warning 'enquiry desk: %', sqlerrm;
  end;
  return new;
end $$;
create trigger desk_on_feedback after insert on public.feedback for each row execute function pmb._desk_on_feedback();

-- name filter on both public routes
create or replace function pmb._name_filter() returns trigger language plpgsql set search_path = pg_temp as $$
begin
  if new.name ~* '(https?:|://|www\.|@|\.(com|net|org|app|ru|xyz|top|info|io|link|online|site)([/?]|\M))' or length(new.name) > 120 then
    raise exception 'Please enter your name without links or email addresses';
  end if;
  return new;
end $$;
create trigger name_filter before insert on pmb.customers for each row execute function pmb._name_filter();
create trigger name_filter before insert on public.feedback for each row execute function pmb._name_filter();

-- approver actions
create or replace function pmb.desk_add(p_name text, p_phone text, p_email text, p_channel text, p_detail text, p_follow_up date default null)
returns uuid language plpgsql security definer set search_path = pmb, pg_temp as $$
declare v_id uuid;
begin
  if not coalesce(pmb.is_owner(), false) then raise exception 'Not allowed'; end if;
  if length(btrim(coalesce(p_name,''))) < 2 then raise exception 'Please enter a name'; end if;
  if length(regexp_replace(coalesce(p_phone,''), '\D', '', 'g')) < 9 and coalesce(p_email,'') !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Please enter a phone number or an email address'; end if;
  if p_channel not in ('whatsapp','phone','email','in_person') then raise exception 'Choose how they reached you'; end if;
  v_id := pmb._enquiry_in(p_name, p_phone, p_email, p_channel, p_detail, null, auth.uid());
  if p_follow_up is not null then update pmb.enquiries set next_follow_up = p_follow_up where id = v_id; end if;
  return v_id;
end $$;

create or replace function pmb.desk_log(p_id uuid, p_kind text, p_channel text, p_detail text, p_status text, p_follow_up date)
returns void language plpgsql security definer set search_path = pmb, pg_temp as $$
begin
  if not coalesce(pmb.is_owner(), false) then raise exception 'Not allowed'; end if;
  if p_kind not in ('received','reply','call','note') then raise exception 'Invalid entry'; end if;
  if p_status not in ('WAITING_US','WAITING_THEM','DONE') then raise exception 'Invalid status'; end if;
  insert into pmb.enquiry_events(enquiry_id, kind, channel, detail, actor) values (p_id, p_kind, nullif(p_channel,''), left(p_detail,2000), auth.uid());
  update pmb.enquiries set status = p_status,
    waiting_since = case when p_status <> 'WAITING_US' then null when status = 'WAITING_US' then waiting_since else now() end,
    next_follow_up = case when p_status = 'DONE' then null else p_follow_up end, updated_at = now()
  where id = p_id;
end $$;

create or replace function pmb.desk_set_alerts(p_on boolean) returns void language plpgsql security definer set search_path = pmb, pg_temp as $$
begin
  if not coalesce(pmb.is_owner(), false) then raise exception 'Not allowed'; end if;
  update pmb.desk_settings set alerts_on = p_on where id = 1;
end $$;

-- alerts: the database calls the notify function with a secret only it knows. Nothing is sent while alerts are off.
do $$ begin
  if not exists (select 1 from vault.secrets where name = 'pmb_notify_secret') then
    perform vault.create_secret(encode(extensions.gen_random_bytes(32), 'hex'), 'pmb_notify_secret');
  end if;
end $$;

create or replace function pmb.check_notify_secret(p text) returns boolean language sql stable security definer set search_path = pmb, pg_temp as $$
  select exists (select 1 from vault.decrypted_secrets where name = 'pmb_notify_secret' and decrypted_secret = p)
$$;

create or replace function pmb._notify(p_body jsonb) returns void language plpgsql security definer set search_path = pmb, pg_temp as $$
begin
  if not (select alerts_on from pmb.desk_settings where id = 1) then return; end if;
  perform net.http_post(url := 'https://pwzdbuzwblgflpadbfxv.supabase.co/functions/v1/pmb-desk-notify',
    headers := jsonb_build_object('Content-Type','application/json','x-pmb-secret', (select decrypted_secret from vault.decrypted_secrets where name = 'pmb_notify_secret')),
    body := p_body);
end $$;

create or replace function pmb._desk_alert() returns trigger language plpgsql security definer set search_path = pmb, pg_temp as $$
begin
  if new.kind = 'received' and new.channel in ('website','app') then
    begin perform pmb._notify(jsonb_build_object('type','new','event_id', new.id));
    exception when others then raise warning 'enquiry alert: %', sqlerrm; end;
  end if;
  return new;
end $$;
create trigger desk_alert after insert on pmb.enquiry_events for each row execute function pmb._desk_alert();

revoke execute on function pmb._enquiry_in(text,text,text,text,text,uuid,uuid), pmb._desk_on_request_event(), pmb._desk_on_feedback(), pmb._name_filter(),
  pmb.desk_add(text,text,text,text,text,date), pmb.desk_log(uuid,text,text,text,text,date), pmb.desk_set_alerts(boolean),
  pmb.check_notify_secret(text), pmb._notify(jsonb), pmb._desk_alert() from public, anon, authenticated;
grant execute on function pmb.desk_add(text,text,text,text,text,date), pmb.desk_log(uuid,text,text,text,text,date), pmb.desk_set_alerts(boolean) to authenticated;
grant execute on function pmb.check_notify_secret(text) to service_role;
-- the gate function submits requests with the service role
grant execute on function pmb.submit_request(jsonb,jsonb,jsonb,text) to service_role;
grant select on pmb.settings to service_role;
grant insert on public.feedback to service_role;

-- 07:00 Africa/Nairobi every day
select cron.schedule('pmb-morning-summary', '0 4 * * *', $c$select pmb._notify('{"type":"summary"}'::jsonb)$c$);

-- requests that existed before the desk: marked as tests on the owner's instruction, closed, not alerted
do $$
declare r record; v uuid;
begin
  for r in select q.id, q.reference, q.created_at, c.name, c.phone, c.email from pmb.requests q join pmb.customers c on c.id = q.customer_id where q.recurrence_parent_id is null order by q.created_at loop
    v := pmb._enquiry_in(r.name, r.phone, r.email, 'app', r.reference, r.id);
    update pmb.enquiries set status = 'DONE', waiting_since = null, created_at = r.created_at where id = v;
    update pmb.enquiry_events set at = r.created_at where request_id = r.id;
    insert into pmb.enquiry_events(enquiry_id, kind, detail, request_id) values (v, 'note', 'Closed as a test enquiry on Asubuhi''s instruction, 23 Dec 2026', r.id);
  end loop;
end $$;
