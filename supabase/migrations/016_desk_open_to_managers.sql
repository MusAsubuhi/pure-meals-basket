-- Follow-up desk: Managers (and owners) can read it, add people and record what happened.
-- Turning email alerts on or off, and receiving them, stays with owners.
alter policy enquiries_owner_read on pmb.enquiries using ((select pmb.is_manager()));
alter policy enquiries_owner_read on pmb.enquiries rename to enquiries_manager_read;
alter policy enquiry_events_owner_read on pmb.enquiry_events using ((select pmb.is_manager()));
alter policy enquiry_events_owner_read on pmb.enquiry_events rename to enquiry_events_manager_read;

create or replace function pmb.desk_add(p_name text, p_phone text, p_email text, p_channel text, p_detail text, p_follow_up date default null)
returns uuid language plpgsql security definer set search_path = pmb, pg_temp as $$
declare v_id uuid;
begin
  if not coalesce(pmb.is_manager(), false) then raise exception 'Not allowed'; end if;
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
  if not coalesce(pmb.is_manager(), false) then raise exception 'Not allowed'; end if;
  if p_kind not in ('received','reply','call','note') then raise exception 'Invalid entry'; end if;
  if p_status not in ('WAITING_US','WAITING_THEM','DONE') then raise exception 'Invalid status'; end if;
  insert into pmb.enquiry_events(enquiry_id, kind, channel, detail, actor) values (p_id, p_kind, nullif(p_channel,''), left(p_detail,2000), auth.uid());
  update pmb.enquiries set status = p_status,
    waiting_since = case when p_status <> 'WAITING_US' then null when status = 'WAITING_US' then waiting_since else now() end,
    next_follow_up = case when p_status = 'DONE' then null else p_follow_up end, updated_at = now()
  where id = p_id;
end $$;

