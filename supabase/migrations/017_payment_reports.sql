-- 017: customers report an M-Pesa code; the team checks it against the phone and confirms.
-- A report is not a payment: nothing reaches balances or receipts until it is confirmed.
begin;

-- The payee name is kept out of this public repository: add it under Settings, "How customers pay".
update pmb.settings set payment_instructions = 'Pay by M-Pesa to 0710 814455.' where id = 1;

-- one row per transaction code in use, whether a customer reported it or the team typed it
create table pmb.payment_codes (code text primary key, created_at timestamptz not null default now());

create table pmb.payment_reports (
  id uuid primary key default gen_random_uuid(),
  code text not null,
  paid_on date not null,
  amount numeric(12,2) not null check (amount > 0),
  confirmed_amount numeric(12,2),
  unclaimed_amount numeric(12,2) not null default 0,
  status text not null default 'WAITING' check (status in ('WAITING','CONFIRMED','DECLINED')),
  reason text,
  created_by uuid references auth.users(id) on delete set null,
  decided_by uuid references auth.users(id) on delete set null,
  decided_at timestamptz,
  created_at timestamptz not null default clock_timestamp()
);
create index payment_reports_status_idx on pmb.payment_reports(status, created_at);

create table pmb.payment_report_orders (
  report_id uuid not null references pmb.payment_reports(id) on delete cascade,
  order_id uuid not null references pmb.orders(id) on delete restrict,
  primary key (report_id, order_id)
);
create index payment_report_orders_order_idx on pmb.payment_report_orders(order_id);
alter table pmb.payments add column report_id uuid references pmb.payment_reports(id) on delete set null;

alter table pmb.payment_codes enable row level security;
alter table pmb.payment_reports enable row level security;
alter table pmb.payment_report_orders enable row level security;
revoke all on pmb.payment_codes, pmb.payment_reports, pmb.payment_report_orders from public, anon, authenticated;

-- a split report makes one payment per order, so a code is unique per order here and unique overall in payment_codes
drop index pmb.payments_provider_ref_idx;
create unique index payments_provider_ref_idx on pmb.payments(method, provider_reference, order_id)
  where provider_reference is not null and status in ('PENDING','PROCESSING','SUCCESS');

create function pmb._norm_code(p text) returns text language sql immutable set search_path to 'pmb','pg_temp' as $$
  select nullif(upper(regexp_replace(coalesce(p, ''), '[^A-Za-z0-9]', '', 'g')), '') $$;

create function pmb._claim_code(p_code text) returns void language plpgsql security definer set search_path to 'pmb','pg_temp' as $$
begin
  insert into pmb.payment_codes(code) values (p_code);
exception when unique_violation then
  raise exception 'That M-Pesa code has already been recorded or reported';
end $$;

insert into pmb.payment_codes(code)
  select distinct pmb._norm_code(provider_reference) from pmb.payments
  where method = 'MPESA' and status in ('PENDING','PROCESSING','SUCCESS') and pmb._norm_code(provider_reference) is not null;

-- free a code once nothing live uses it (declined, rejected, cancelled or reversed)
create function pmb._release_code() returns trigger language plpgsql security definer set search_path to 'pmb','pg_temp' as $$
declare v_code text;
begin
  v_code := pmb._norm_code(case when tg_table_name = 'payments' then to_jsonb(new)->>'provider_reference' else to_jsonb(new)->>'code' end);
  if v_code is null then return new; end if;
  delete from pmb.payment_codes c where c.code = v_code
    and not exists (select 1 from pmb.payments p where p.method = 'MPESA' and p.provider_reference = v_code and p.status in ('PENDING','PROCESSING','SUCCESS'))
    and not exists (select 1 from pmb.payment_reports r where r.code = v_code and r.status = 'WAITING');
  return new;
end $$;
create trigger payments_release_code after update of status on pmb.payments for each row
  when (new.status in ('FAILED','CANCELLED','REVERSED')) execute function pmb._release_code();
create trigger reports_release_code after update of status on pmb.payment_reports for each row
  when (new.status = 'DECLINED') execute function pmb._release_code();

-- what a customer sees about their own reports
create function pmb._report_json(p_report uuid) returns jsonb language sql stable security definer set search_path to 'pmb','pg_temp' as $$
  select jsonb_build_object('id', r.id, 'code', r.code, 'paid_on', r.paid_on, 'amount', r.amount, 'confirmed_amount', r.confirmed_amount,
    'unclaimed', r.unclaimed_amount, 'reason', r.reason, 'sent_at', r.created_at,
    'status', case when r.status = 'CONFIRMED' and exists (select 1 from pmb.payments p where p.report_id = r.id)
      and not exists (select 1 from pmb.payments p where p.report_id = r.id and p.status = 'SUCCESS') then 'REVERSED' else r.status end,
    'orders', (select jsonb_agg(o.reference order by o.event_date nulls last, o.created_at) from pmb.payment_report_orders ro join pmb.orders o on o.id = ro.order_id where ro.report_id = r.id))
  from pmb.payment_reports r where r.id = p_report $$;

create function pmb._reports_json(p_order uuid) returns jsonb language sql stable security definer set search_path to 'pmb','pg_temp' as $$
  select coalesce(jsonb_agg(pmb._report_json(r.id) order by r.created_at desc), '[]'::jsonb)
  from pmb.payment_reports r join pmb.payment_report_orders ro on ro.report_id = r.id where ro.order_id = p_order $$;

create function pmb._new_report(p_orders uuid[], p_code text, p_paid_on date, p_amount numeric) returns uuid
language plpgsql security definer set search_path to 'pmb','pg_temp' as $$
declare v_code text := pmb._norm_code(p_code); v_today date := (now() at time zone 'Africa/Nairobi')::date; v_id uuid; v_customers bigint[]; v_n int;
begin
  if v_code is null or length(v_code) not between 8 and 12 then raise exception 'Enter the transaction code from your M-Pesa message'; end if;
  if p_amount is null or round(p_amount, 2) <= 0 or p_amount > 10000000 then raise exception 'Enter the amount you paid'; end if;
  if p_paid_on is null then raise exception 'Enter the date you paid'; end if;
  if p_paid_on > v_today then raise exception 'The payment date cannot be in the future'; end if;
  if p_paid_on < v_today - 90 then raise exception 'That payment is more than 90 days old. Please message us about it'; end if;
  -- lock the orders so two reports sent at once cannot both slip under the limit
  perform 1 from pmb.orders where id = any(p_orders) order by id for update;
  select count(*), array_agg(distinct customer_id) into v_n, v_customers from pmb.orders
    where id = any(p_orders) and status not in ('CANCELLED','COMPLETED','DRAFT') and balance_due > 0;
  if v_n = 0 or v_n <> (select count(distinct x) from unnest(p_orders) x) then raise exception 'There is nothing left to pay on that order'; end if;
  perform 1 from pmb.customers where id = any(v_customers) order by id for update;
  if (select count(distinct r.id) from pmb.payment_reports r join pmb.payment_report_orders ro on ro.report_id = r.id join pmb.orders o on o.id = ro.order_id
      where r.status = 'WAITING' and o.customer_id = any(v_customers)) >= 3 then
    raise exception 'You already have 3 payments waiting to be checked. Please wait for us to check them';
  end if;
  perform pmb._claim_code(v_code);
  insert into pmb.payment_reports(code, paid_on, amount, created_by) values (v_code, p_paid_on, round(p_amount, 2), auth.uid()) returning id into v_id;
  insert into pmb.payment_report_orders(report_id, order_id) select v_id, x from (select distinct unnest(p_orders) x) z;
  insert into pmb.order_events(order_id, event, detail, actor) select x, 'PAYMENT_REPORTED', v_code, auth.uid() from (select distinct unnest(p_orders) x) z;
  return v_id;
end $$;

create function pmb.report_payment_by_link(p_token uuid, p_code text, p_paid_on date, p_amount numeric) returns uuid
language plpgsql security definer set search_path to 'pmb','pg_temp' as $$
declare v_order uuid;
begin
  select o.id into v_order from pmb.requests r join pmb.orders o on o.request_id = r.id where r.access_token = p_token;
  if v_order is null then raise exception 'We could not find that order'; end if;
  return pmb._new_report(array[v_order], p_code, p_paid_on, p_amount);
end $$;

create function pmb.report_payment(p_orders uuid[], p_code text, p_paid_on date, p_amount numeric) returns uuid
language plpgsql security definer set search_path to 'pmb','pg_temp' as $$
begin
  if auth.uid() is null or coalesce(cardinality(p_orders), 0) = 0 or exists (
    select 1 from unnest(p_orders) x where not exists (select 1 from pmb.orders o where o.id = x and o.customer_id in (select pmb._my_customers())))
  then raise exception 'Choose from your own orders'; end if;
  return pmb._new_report(p_orders, p_code, p_paid_on, p_amount);
end $$;

create function pmb.my_reports() returns jsonb language sql stable security definer set search_path to 'pmb','pg_temp' as $$
  select coalesce(jsonb_agg(pmb._report_json(r.id) order by r.created_at desc), '[]'::jsonb) from pmb.payment_reports r
  where exists (select 1 from pmb.payment_report_orders ro join pmb.orders o on o.id = ro.order_id
    where ro.report_id = r.id and o.customer_id in (select pmb._my_customers())) $$;

-- the team's queue, oldest first
create function pmb.staff_reports() returns jsonb language plpgsql stable security definer set search_path to 'pmb','pg_temp' as $$
begin
  perform pmb._need_finance();
  return (select coalesce(jsonb_agg(pmb._report_json(r.id) || jsonb_build_object('mine', r.created_by is not distinct from auth.uid() and r.created_by is not null,
      'overdue', r.created_at < now() - interval '24 hours',
      'lines', (select jsonb_agg(jsonb_build_object('id', o.id, 'reference', o.reference, 'customer', o.customer_name, 'balance', o.balance_due) order by o.event_date nulls last, o.created_at)
        from pmb.payment_report_orders ro join pmb.orders o on o.id = ro.order_id where ro.report_id = r.id)) order by r.created_at), '[]'::jsonb)
    from pmb.payment_reports r where r.status = 'WAITING');
end $$;

-- p_amount is the figure on the receiving phone; it wins over what the customer typed
create function pmb.confirm_report(p_report uuid, p_amount numeric) returns jsonb
language plpgsql security definer set search_path to 'pmb','pg_temp' as $$
declare r record; o record; v_left numeric; v_part numeric; v_id uuid; v_ref text; v_paid_at timestamptz;
begin
  perform pmb._need_finance();
  if p_amount is null or round(p_amount, 2) <= 0 or p_amount > 10000000 then raise exception 'Enter the amount shown in the message on the phone'; end if;
  select * into r from pmb.payment_reports where id = p_report for update;
  if not found then raise exception 'Report not found'; end if;
  if r.status <> 'WAITING' then raise exception 'This report has already been dealt with'; end if;
  if r.created_by = auth.uid() then raise exception 'Another person must confirm a payment you reported'; end if;
  v_left := round(p_amount, 2);
  v_paid_at := (r.paid_on::text || ' 12:00')::timestamp at time zone 'Africa/Nairobi';
  for o in select ord.* from pmb.orders ord where ord.id in (select order_id from pmb.payment_report_orders where report_id = p_report)
      order by ord.event_date nulls last, ord.created_at for update loop
    exit when v_left <= 0;
    continue when o.status in ('CANCELLED','COMPLETED','DRAFT');
    v_part := least(v_left, o.balance_due);
    continue when v_part <= 0;
    v_ref := pmb.next_ref('payment', 'PAY');
    insert into pmb.payments(order_id, reference, method, status, amount, provider_reference, paid_at, confirmed_by, report_id)
      values (o.id, v_ref, 'MPESA', 'SUCCESS', v_part, r.code, v_paid_at, auth.uid(), r.id) returning id into v_id;
    insert into pmb.payment_events(payment_id, event, detail, actor) values (v_id, 'CONFIRMED', 'Reported by the customer', auth.uid());
    insert into pmb.order_events(order_id, event, detail, actor) values (o.id, 'PAYMENT_CONFIRMED', v_ref, auth.uid());
    perform pmb._recompute_order(o.id);
    v_left := v_left - v_part;
  end loop;
  update pmb.payment_reports set status = 'CONFIRMED', confirmed_amount = round(p_amount, 2), unclaimed_amount = v_left, decided_by = auth.uid(), decided_at = now() where id = p_report;
  return pmb._report_json(p_report);
end $$;

create function pmb.decline_report(p_report uuid, p_reason text) returns void
language plpgsql security definer set search_path to 'pmb','pg_temp' as $$
declare r record;
begin
  perform pmb._need_finance();
  select * into r from pmb.payment_reports where id = p_report for update;
  if not found then raise exception 'Report not found'; end if;
  if r.status <> 'WAITING' then raise exception 'This report has already been dealt with'; end if;
  if btrim(coalesce(p_reason, '')) = '' then raise exception 'Give a reason the customer can act on'; end if;
  update pmb.payment_reports set status = 'DECLINED', reason = left(btrim(p_reason), 300), decided_by = auth.uid(), decided_at = now() where id = p_report;
  insert into pmb.order_events(order_id, event, detail, actor) select order_id, 'PAYMENT_REPORT_DECLINED', r.code, auth.uid() from pmb.payment_report_orders where report_id = p_report;
end $$;

CREATE OR REPLACE FUNCTION pmb.record_payment(p_order uuid, p_amount numeric, p_method text, p_provider_ref text DEFAULT NULL::text, p_paid_at timestamp with time zone DEFAULT NULL::timestamp with time zone, p_note text DEFAULT NULL::text, p_confirm boolean DEFAULT false)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pmb', 'pg_temp'
AS $function$
declare o record; v_pending numeric; v_id uuid; v_ref text;
begin
  perform pmb._need_staff();
  select * into o from pmb.orders where id = p_order for update;
  if not found then raise exception 'Order not found'; end if;
  if o.status in ('CANCELLED','COMPLETED','DRAFT') then raise exception 'Payments cannot be recorded on a % order', o.status; end if;
  if p_method not in ('MPESA','CASH') then raise exception 'Choose M-Pesa or Cash'; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'Enter an amount above zero'; end if;
  if p_paid_at is not null and p_paid_at > now() + interval '5 minutes' then raise exception 'The payment date cannot be in the future'; end if;
  if p_method = 'MPESA' and btrim(coalesce(p_provider_ref, '')) = '' then raise exception 'Enter the M-Pesa transaction code'; end if;
  select coalesce(sum(amount), 0) into v_pending from pmb.payments where order_id = p_order and status = 'PENDING';
  if p_amount > o.balance_due - v_pending then raise exception 'That is more than the balance still to be paid (%)', (o.balance_due - v_pending); end if;
  if p_method = 'MPESA' then perform pmb._claim_code(pmb._norm_code(p_provider_ref)); end if;
  v_ref := pmb.next_ref('payment', 'PAY');
  begin
    insert into pmb.payments(order_id, reference, method, status, amount, provider_reference, paid_at, note, recorded_by)
    values (p_order, v_ref, p_method, 'PENDING', round(p_amount, 2), case when p_method = 'MPESA' then pmb._norm_code(p_provider_ref) else upper(nullif(btrim(p_provider_ref), '')) end, coalesce(p_paid_at, now()), left(p_note, 500), auth.uid())
    returning id into v_id;
  exception when unique_violation then
    raise exception 'That M-Pesa code has already been recorded';
  end;
  insert into pmb.payment_events(payment_id, event, detail, actor) values (v_id, 'RECORDED', p_method, auth.uid());
  insert into pmb.order_events(order_id, event, detail, actor) values (p_order, 'PAYMENT_RECORDED', v_ref || ' ' || p_amount::text, auth.uid());
  -- p_confirm is ignored: whoever records money by hand never confirms it.
  return v_id;
end $function$;

CREATE OR REPLACE FUNCTION pmb.confirm_payment(p_payment uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pmb', 'pg_temp'
AS $function$
declare p record; o record;
begin
  perform pmb._need_finance();
  select * into p from pmb.payments where id = p_payment for update;
  if not found then raise exception 'Payment not found'; end if;
  if p.status <> 'PENDING' then raise exception 'Only a pending payment can be confirmed'; end if;
  if p.recorded_by is not distinct from auth.uid() then raise exception 'Another person must confirm a payment you recorded'; end if;
  select * into o from pmb.orders where id = p.order_id for update;
  if p.amount > o.balance_due then raise exception 'This payment is more than the balance due'; end if;
  update pmb.payments set status = 'SUCCESS', confirmed_by = auth.uid() where id = p_payment;
  insert into pmb.payment_events(payment_id, event, actor) values (p_payment, 'CONFIRMED', auth.uid());
  insert into pmb.order_events(order_id, event, detail, actor) values (p.order_id, 'PAYMENT_CONFIRMED', p.reference, auth.uid());
  perform pmb._recompute_order(p.order_id);
end $function$;

CREATE OR REPLACE FUNCTION pmb.public_request(p_token uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pmb', 'pg_temp'
AS $function$
declare r record; q record; o record; s record; v_out jsonb;
begin
  perform pmb.expire_quotations();
  select * into r from pmb.requests where access_token = p_token;
  if not found then return null; end if;
  select * into s from pmb.settings where id = 1;
  select * into q from pmb.quotations where request_id = r.id and status in ('SENT','ACCEPTED','DECLINED','EXPIRED') order by created_at desc limit 1;
  select * into o from pmb.orders where request_id = r.id;
  v_out := jsonb_build_object(
    'reference', r.reference, 'status', r.status, 'fulfillment_method', r.fulfillment_method, 'event_date', r.event_date, 'event_time', r.event_time,
    'location', r.location, 'delivery_address', r.delivery_address, 'notes', r.notes, 'staff_message', r.staff_message, 'submitted_at', r.submitted_at,
    'customer_name', (select name from pmb.customers where id = r.customer_id),
    'customer_email', (select email from pmb.customers where id = r.customer_id),
    'items', coalesce((select jsonb_agg(jsonb_build_object('name', ri.name, 'quantity', ri.quantity, 'unit', ri.unit, 'unit_price', ri.unit_price, 'subtotal', ri.subtotal, 'pricing_status', ri.pricing_status, 'notes', ri.notes) order by ri.created_at) from pmb.request_items ri where ri.request_id = r.id), '[]'::jsonb),
    'business', jsonb_build_object('name', s.business_name, 'phone', s.contact_phone, 'email', s.contact_email, 'deposit_percent', s.deposit_percent));
  if r.recurrence_frequency is not null then
    v_out := v_out || jsonb_build_object('recurrence', jsonb_build_object('frequency', r.recurrence_frequency, 'count', r.recurrence_count, 'discount_percent', s.recurring_discount_percent));
  end if;
  if q.id is not null then
    v_out := v_out || jsonb_build_object('quotation', jsonb_build_object(
      'reference', q.reference, 'status', q.status, 'valid_until', q.valid_until, 'subtotal', q.subtotal, 'discount', q.discount, 'delivery_fee', q.delivery_fee, 'total', q.total,
      'customer_message', q.customer_message,
      'items', coalesce((select jsonb_agg(jsonb_build_object('name', qi.name, 'description', qi.description, 'quantity', qi.quantity, 'unit', qi.unit, 'unit_price', qi.unit_price, 'subtotal', qi.subtotal) order by qi.sort_order) from pmb.quotation_items qi where qi.quotation_id = q.id), '[]'::jsonb)));
  end if;
  if o.id is not null then
    v_out := v_out || jsonb_build_object('order', jsonb_build_object(
      'reference', o.reference, 'status', o.status, 'payment_status', o.payment_status, 'total', o.total, 'payment_required', o.payment_required,
      'amount_paid', o.amount_paid, 'balance_due', o.balance_due, 'delivery_fee', o.delivery_fee,
      'payment_instructions', s.payment_instructions,
      'reports', pmb._reports_json(o.id),
      'payments', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'reference', p.reference, 'amount', p.amount, 'method', p.method, 'status', p.status, 'paid_at', p.paid_at) order by p.created_at) from pmb.payments p where p.order_id = o.id and p.status in ('PENDING','SUCCESS')), '[]'::jsonb),
      'timeline', coalesce((select jsonb_agg(jsonb_build_object('event', e.event, 'at', e.created_at) order by e.created_at) from pmb.order_events e where e.order_id = o.id and e.event in ('CREATED','CONFIRMED','PREPARING','READY','OUT_FOR_DELIVERY','DELIVERED','COMPLETED','CANCELLED')), '[]'::jsonb)));
  end if;
  return v_out;
end $function$;

CREATE OR REPLACE FUNCTION pmb.staff_dashboard()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pmb', 'pg_temp'
AS $function$
declare m_start timestamptz := date_trunc('month', now() at time zone 'Africa/Nairobi') at time zone 'Africa/Nairobi';
begin
  perform pmb._need_staff();
  return jsonb_build_object(
    'new_requests', (select count(*) from pmb.requests where status = 'SUBMITTED'),
    'under_review', (select count(*) from pmb.requests where status in ('UNDER_REVIEW','NEEDS_INFORMATION') and not exists (select 1 from pmb.quotations q where q.request_id = requests.id and q.status in ('DRAFT','SENT','ACCEPTED'))),
    'quotes_draft', (select count(*) from pmb.quotations where status = 'DRAFT'),
    'quotes_waiting', (select count(*) from pmb.quotations where status = 'SENT'),
    'quotes_expiring', (select count(*) from pmb.quotations where status = 'SENT' and valid_until < now() + interval '48 hours'),
    'awaiting_payment', (select count(*) from pmb.orders where status = 'PENDING_PAYMENT'),
    'payments_to_confirm', (select count(*) from pmb.payments where status = 'PENDING') + (select count(*) from pmb.payment_reports where status = 'WAITING'),
    'in_progress', (select count(*) from pmb.orders where status in ('CONFIRMED','PREPARING','READY','OUT_FOR_DELIVERY')),
    'upcoming_7d', (select count(*) from pmb.orders where status in ('CONFIRMED','PREPARING','READY','OUT_FOR_DELIVERY') and event_date between (now() at time zone 'Africa/Nairobi')::date and (now() at time zone 'Africa/Nairobi')::date + 7),
    'balance_outstanding', (select coalesce(sum(balance_due), 0) from pmb.orders where status not in ('CANCELLED','DRAFT')),
    'collected_this_month', (select coalesce(sum(amount), 0) from pmb.payments where status = 'SUCCESS' and paid_at >= m_start));
end $function$;

CREATE OR REPLACE FUNCTION pmb.public_settings()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'pmb', 'pg_temp'
AS $function$
  select jsonb_build_object('business_name', business_name, 'deposit_percent', deposit_percent, 'quote_valid_days', quote_valid_days,
    'payment_instructions', payment_instructions, 'contact_phone', contact_phone, 'contact_email', contact_email,
    'recurring_discount_percent', recurring_discount_percent, 'recurring_min_deliveries', recurring_min_deliveries)
  from pmb.settings where id = 1 $function$;

CREATE OR REPLACE FUNCTION pmb.my_orders()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'pmb', 'pg_temp'
AS $function$
  select coalesce(jsonb_agg(x order by x.created_at desc), '[]'::jsonb) from (
    select r.id, r.reference, r.access_token as token, r.status, r.fulfillment_method, r.event_date, r.created_at,
      (select string_agg(ri.name, ', ' order by ri.created_at) from pmb.request_items ri where ri.request_id = r.id) as summary,
      (select q.total from pmb.quotations q where q.request_id = r.id and q.status in ('SENT','ACCEPTED') order by q.created_at desc limit 1) as quoted_total,
      o.id as order_id, o.payment_required, o.reference as order_reference, o.status as order_status, o.payment_status, o.total, o.amount_paid, o.balance_due
    from pmb.requests r left join pmb.orders o on o.request_id = r.id
    where r.customer_id in (select pmb._my_customers())
  ) x
$function$;

revoke all on function pmb._norm_code(text) from public, anon, authenticated;
revoke all on function pmb._claim_code(text) from public, anon, authenticated;
revoke all on function pmb._release_code() from public, anon, authenticated;
revoke all on function pmb._report_json(uuid) from public, anon, authenticated;
revoke all on function pmb._reports_json(uuid) from public, anon, authenticated;
revoke all on function pmb._new_report(uuid[],text,date,numeric) from public, anon, authenticated;
revoke all on function pmb.report_payment_by_link(uuid,text,date,numeric) from public, anon, authenticated;
revoke all on function pmb.report_payment(uuid[],text,date,numeric) from public, anon, authenticated;
revoke all on function pmb.my_reports() from public, anon, authenticated;
revoke all on function pmb.staff_reports() from public, anon, authenticated;
revoke all on function pmb.confirm_report(uuid,numeric) from public, anon, authenticated;
revoke all on function pmb.decline_report(uuid,text) from public, anon, authenticated;
grant execute on function pmb.report_payment_by_link(uuid,text,date,numeric) to anon, authenticated;
grant execute on function pmb.report_payment(uuid[],text,date,numeric) to authenticated;
grant execute on function pmb.my_reports() to authenticated;
grant execute on function pmb.staff_reports() to authenticated;
grant execute on function pmb.confirm_report(uuid,numeric) to authenticated;
grant execute on function pmb.decline_report(uuid,text) to authenticated;
commit;
