-- Undo 017. Confirmed payments stay on their orders; reports and codes are kept in their tables for reference.
-- It stops safely if a split report exists (one code on two orders), because the old rule forbids that.
begin;
do $$ begin if exists (select 1 from pmb.payments where provider_reference is not null and status in ('PENDING','PROCESSING','SUCCESS')
  group by method, provider_reference having count(*) > 1) then raise notice 'A code is shared by two orders: the old one-code index is not restored'; end if; end $$;
drop trigger payments_release_code on pmb.payments;
drop trigger reports_release_code on pmb.payment_reports;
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
  v_ref := pmb.next_ref('payment', 'PAY');
  begin
    insert into pmb.payments(order_id, reference, method, status, amount, provider_reference, paid_at, note, recorded_by)
    values (p_order, v_ref, p_method, 'PENDING', round(p_amount, 2), upper(nullif(btrim(p_provider_ref), '')), coalesce(p_paid_at, now()), left(p_note, 500), auth.uid())
    returning id into v_id;
  exception when unique_violation then
    raise exception 'That M-Pesa code has already been recorded';
  end;
  insert into pmb.payment_events(payment_id, event, detail, actor) values (v_id, 'RECORDED', p_method, auth.uid());
  insert into pmb.order_events(order_id, event, detail, actor) values (p_order, 'PAYMENT_RECORDED', v_ref || ' ' || p_amount::text, auth.uid());
  if p_confirm and pmb.is_manager() then perform pmb.confirm_payment(v_id); end if;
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
  if p.recorded_by is not distinct from auth.uid() and not pmb.is_owner() then raise exception 'Another manager must confirm payments you recorded'; end if;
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
    'payments_to_confirm', (select count(*) from pmb.payments where status = 'PENDING'),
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
    'contact_phone', contact_phone, 'contact_email', contact_email,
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
      o.reference as order_reference, o.status as order_status, o.payment_status, o.total, o.amount_paid, o.balance_due
    from pmb.requests r left join pmb.orders o on o.request_id = r.id
    where r.customer_id in (select pmb._my_customers())
  ) x
$function$;

revoke execute on function pmb.report_payment_by_link(uuid,text,date,numeric), pmb.report_payment(uuid[],text,date,numeric), pmb.my_reports(), pmb.staff_reports(), pmb.confirm_report(uuid,numeric), pmb.decline_report(uuid,text) from anon, authenticated;
update pmb.settings set payment_instructions = 'Pay by M-Pesa to 0710 814455 and quote your order reference. PMB will confirm your payment.' where id = 1;
do $$ begin if not exists (select 1 from pmb.payments where provider_reference is not null and status in ('PENDING','PROCESSING','SUCCESS')
  group by method, provider_reference having count(*) > 1) then
  drop index pmb.payments_provider_ref_idx;
  create unique index payments_provider_ref_idx on pmb.payments(method, provider_reference) where provider_reference is not null and status in ('PENDING','PROCESSING','SUCCESS');
end if; end $$;
commit;
