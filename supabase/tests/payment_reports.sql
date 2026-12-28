\set ON_ERROR_STOP 1
\set QUIET 1
create schema t;
create table t.results(n serial, name text, ok boolean, got text);
grant usage on schema t to anon, authenticated; grant all on all tables in schema t to anon, authenticated; grant all on all sequences in schema t to anon, authenticated;
create function t.ok(p_name text, p_sql text) returns void language plpgsql as $$
declare v boolean;
begin
  begin execute p_sql into v; insert into t.results(name,ok,got) values (p_name, coalesce(v,false), v::text);
  exception when others then insert into t.results(name,ok,got) values (p_name, false, sqlerrm); end;
end $$;
create function t.fails(p_name text, p_sql text, p_like text) returns void language plpgsql as $$
begin
  begin execute p_sql; insert into t.results(name,ok,got) values (p_name, false, 'no error');
  exception when others then insert into t.results(name,ok,got) values (p_name, sqlerrm ilike p_like, sqlerrm); end;
end $$;
create function t.as_user(p uuid) returns void language sql as $$ select set_config('test.uid', coalesce(p::text,''), false) $$;
create table t.o(k text primary key, id uuid, token uuid);
grant select on t.o to anon, authenticated;

-- people: Asubuhi (a, owner, seeded), Jardine (b, owner), customer c, stranger d
insert into auth.users(id,email) values ('00000000-0000-0000-0000-00000000000b','jp@x'),('00000000-0000-0000-0000-00000000000c','c@x'),('00000000-0000-0000-0000-00000000000d','d@x');
insert into pmb.staff(user_id,full_name,role) values ('00000000-0000-0000-0000-00000000000b','Jardine Patience','owner') on conflict do nothing;
do $$
declare c1 bigint; c2 bigint; r uuid; tok uuid; o uuid; x record;
begin
  insert into pmb.customers(name,phone,user_id) values ('Amina Test','0700000001','00000000-0000-0000-0000-00000000000c') returning id into c1;
  insert into pmb.customers(name,phone,user_id) values ('Other Person','0700000002','00000000-0000-0000-0000-00000000000d') returning id into c2;
  -- k, customer, total, event in days
  for x in select * from (values ('a',c1,1000,10),('b',c1,2000,5),('other',c2,500,7),('g',c2,9000,8)) v(k,c,total,d) loop
    insert into pmb.requests(reference,customer_id,fulfillment_method) values ('REQ-'||x.k, x.c, 'CUSTOMER_COLLECTION') returning id, access_token into r, tok;
    insert into pmb.orders(request_id,reference,status,payment_status,fulfillment_method,customer_id,customer_name,customer_phone,subtotal,discount,delivery_fee,total,payment_required,amount_paid,balance_due,event_date)
      values (r,'ORD-'||x.k,'PENDING_PAYMENT','UNPAID','CUSTOMER_COLLECTION',x.c,'Name '||x.k,'0700',x.total,0,0,x.total,x.total*0.7,0,x.total,current_date+x.d) returning id into o;
    insert into t.o values (x.k,o,tok);
  end loop;
end $$;
create function t.tok(text) returns uuid language sql as 'select token from t.o where k=$1';
create function t.id(text) returns uuid language sql as 'select id from t.o where k=$1';
create function t.today() returns date language sql as $$ select (now() at time zone 'Africa/Nairobi')::date $$;
create function t.paid(text) returns numeric language sql security definer as 'select amount_paid from pmb.orders where id=t.id($1)';
create function t.rep(text) returns uuid language plpgsql security definer as $$ begin return (select id from pmb.payment_reports where code=$1 order by created_at desc limit 1); end $$;
grant execute on all functions in schema t to anon, authenticated;

-- ---- customer with the private link (not signed in) ----
set role anon; select t.as_user(null);
select t.ok('guest can report with the private link', $q$ select pmb.report_payment_by_link(t.tok('a'),'qab1cd2ef3',t.today(),700) is not null $q$);
reset role;
select t.ok('report changes no balance', $q$ select t.paid('a') = 0 and not exists(select 1 from pmb.payments) $q$);
set role anon;
select t.fails('same code twice is refused', $q$ select pmb.report_payment_by_link(t.tok('b'),' QAB1 CD2EF3 ',t.today(),10) $q$, '%code%already%');
select t.fails('future date refused', $q$ select pmb.report_payment_by_link(t.tok('a'),'FUT1111111',t.today()+1,10) $q$, '%future%');
select t.fails('91 days old refused', $q$ select pmb.report_payment_by_link(t.tok('a'),'OLD1111111',t.today()-91,10) $q$, '%90 days%');
select t.ok('90 days old accepted', $q$ select pmb.report_payment_by_link(t.tok('other'),'OLD9090909',t.today()-90,10) is not null $q$);
select t.fails('bad code refused', $q$ select pmb.report_payment_by_link(t.tok('a'),'abc',t.today(),10) $q$, '%code%');
select t.fails('zero amount refused', $q$ select pmb.report_payment_by_link(t.tok('a'),'ZER1111111',t.today(),0) $q$, '%amount%');
select t.fails('unknown link refused', $q$ select pmb.report_payment_by_link(gen_random_uuid(),'UNK1111111',t.today(),10) $q$, '%not find%');
select t.fails('guest cannot use the signed-in split', $q$ select pmb.report_payment(array[t.id('a')],'GST1111111',t.today(),10) $q$, '%permission denied%');
select t.fails('guest cannot call the internal function', $q$ select pmb._new_report(array[t.id('a')],'INT1111111',t.today(),10) $q$, '%permission denied%');
select t.fails('guest cannot confirm', $q$ select pmb.confirm_report(gen_random_uuid(),10) $q$, '%permission denied%');
select t.fails('guest cannot read the reports table', $q$ select count(*) from pmb.payment_reports $q$, '%permission denied%');
select t.ok('tracking page shows the report and the number to pay', $q$ select j->'order'->'reports'->0->>'status'='WAITING' and j->'order'->>'payment_instructions' like '%0710 814455%' and pmb.public_settings()->>'payment_instructions' like '%0710 814455%' from (select pmb.public_request(t.tok('a')) j) z $q$);
reset role;

-- ---- signed-in customer ----
set role authenticated; select t.as_user('00000000-0000-0000-0000-00000000000c');
select t.fails('cannot report for someone else''s order', $q$ select pmb.report_payment(array[t.id('other')],'STR1111111',t.today(),100) $q$, '%your own%');
select t.fails('cannot mix in someone else''s order', $q$ select pmb.report_payment(array[t.id('a'),t.id('other')],'STR2222222',t.today(),100) $q$, '%your own%');
select t.ok('one code split across two orders', $q$ select pmb.report_payment(array[t.id('a'),t.id('b')],'SPL1111111',t.today(),2500) is not null $q$);
select t.ok('third waiting report accepted', $q$ select pmb.report_payment(array[t.id('b')],'THR1111111',t.today(),100) is not null $q$);
select t.fails('fourth waiting report refused', $q$ select pmb.report_payment(array[t.id('b')],'FOU1111111',t.today(),100) $q$, '%waiting%');
select t.ok('my orders carry the order id', $q$ select (pmb.my_orders()->0->>'order_id') is not null $q$);
select t.ok('customer sees own reports only', $q$ select jsonb_array_length(pmb.my_reports()) = 3 $q$);
select t.fails('customer cannot confirm', $q$ select pmb.confirm_report(t.rep('SPL1111111'),2500) $q$, '%Finance%');
select t.fails('customer cannot decline', $q$ select pmb.decline_report(t.rep('SPL1111111'),'x') $q$, '%Finance%');
select t.fails('customer cannot list the team queue', $q$ select pmb.staff_reports() $q$, '%Finance%');

-- ---- team ----
select t.as_user('00000000-0000-0000-0000-00000000000a');
select t.ok('queue is oldest first', $q$ select j->0->>'code'='QAB1CD2EF3' and jsonb_array_length(j)=4 from (select pmb.staff_reports() j) z $q$);
select t.ok('dashboard counts waiting reports', $q$ select (pmb.staff_dashboard()->>'payments_to_confirm')::int = 4 $q$);
select t.fails('confirming needs the phone amount', $q$ select pmb.confirm_report(t.rep('SPL1111111'),null) $q$, '%amount%');
-- phone says 2,300 although customer typed 2,500: b (earlier event) is filled first
select t.ok('confirm splits the phone amount', $q$ select pmb.confirm_report(t.rep('SPL1111111'),2300) is not null $q$);
select t.ok('earliest event first, never above what is owed', $q$ select t.paid('b')=2000 and t.paid('a')=300 $q$);
reset role;
select t.ok('each part has its own receipt number', $q$ select count(*)=2 and count(distinct reference)=2 and bool_and(status='SUCCESS' and reference like 'PAY-%') from pmb.payments where provider_reference='SPL1111111' $q$);
select t.ok('typed amount and phone amount both kept', $q$ select amount=2500 and confirmed_amount=2300 and unclaimed_amount=0 from pmb.payment_reports where code='SPL1111111' $q$);
set role authenticated; select t.as_user('00000000-0000-0000-0000-00000000000a');
select t.fails('confirming twice is refused', $q$ select pmb.confirm_report(t.rep('SPL1111111'),2300) $q$, '%already%');
select t.ok('still only counted once', $q$ select t.paid('b')=2000 and t.paid('a')=300 $q$);
select t.ok('money above what is owed is set aside', $q$ select pmb.confirm_report(t.rep('QAB1CD2EF3'),900) is not null and t.paid('a')=1000 $q$);
reset role;
select t.ok('unclaimed is 200', $q$ select unclaimed_amount=200 from pmb.payment_reports where code='QAB1CD2EF3' $q$);
set role authenticated; select t.as_user('00000000-0000-0000-0000-00000000000a');
select t.fails('decline needs a reason', $q$ select pmb.decline_report(t.rep('THR1111111'),'  ') $q$, '%reason%');
select t.ok('decline', $q$ select true from (select pmb.decline_report(t.rep('THR1111111'),'No such message on the phone')) z $q$);
select t.fails('declined cannot then be confirmed', $q$ select pmb.confirm_report(t.rep('THR1111111'),100) $q$, '%already%');
set role anon; select t.as_user(null);
select t.ok('declined code can be sent again', $q$ select pmb.report_payment_by_link(t.tok('g'),'THR1111111',t.today(),100) is not null $q$);

-- ---- hand-recorded money and self-confirmation ----
set role authenticated; select t.as_user('00000000-0000-0000-0000-00000000000a');
select t.fails('hand entry cannot reuse a reported code', $q$ select pmb.record_payment(t.id('g'),100,'MPESA','thr1111111') $q$, '%code%already%');
select t.fails('hand entry cannot reuse a confirmed code', $q$ select pmb.record_payment(t.id('g'),100,'MPESA','SPL1111111') $q$, '%code%already%');
select t.ok('tickbox no longer confirms own entry', $q$ select pmb.record_payment(t.id('g'),1000,'MPESA','HAN1111111',null,null,true) is not null and t.paid('g')=0 $q$);
reset role;
create function t.pay(text) returns uuid language sql security definer as $$ select id from pmb.payments where provider_reference=$1 order by created_at desc limit 1 $$;
grant execute on function t.pay(text) to anon, authenticated;
set role anon; select t.as_user(null);
select t.fails('customer cannot report a hand-entered code', $q$ select pmb.report_payment_by_link(t.tok('g'),'HAN1111111',t.today(),1000) $q$, '%code%already%');
set role authenticated; select t.as_user('00000000-0000-0000-0000-00000000000a');
select t.fails('owner cannot confirm own entry', $q$ select pmb.confirm_payment(t.pay('HAN1111111')) $q$, '%Another%');
select t.as_user('00000000-0000-0000-0000-00000000000b');
select t.ok('second owner confirms it', $q$ select true from (select pmb.confirm_payment(t.pay('HAN1111111'))) z $q$);
select t.ok('and it then counts', $q$ select t.paid('g')=1000 $q$);
select t.ok('reversing frees the code', $q$ select true from (select pmb.reverse_payment(t.pay('HAN1111111'),'wrong order')) z $q$);
select t.ok('freed code can be used again', $q$ select pmb.record_payment(t.id('g'),1000,'MPESA','HAN1111111') is not null $q$);
select t.ok('rejecting a hand entry frees its code', $q$ select true from (select pmb.reject_payment(t.pay('HAN1111111'),'typo')) z $q$);
select t.ok('and it can be reported', $q$ select pmb.report_payment_by_link(t.tok('g'),'HAN1111111',t.today(),50) is not null $q$);
-- a staff member who is also the payer cannot confirm their own report
select t.as_user('00000000-0000-0000-0000-00000000000b');
select t.ok('a fourth waiting report is refused by link too, so clear one first', $q$ select true from (select pmb.decline_report(t.rep('OLD9090909'),'test')) z $q$);
select t.ok('staff reports from a link', $q$ select pmb.report_payment_by_link(t.tok('other'),'OWN1111111',t.today(),50) is not null $q$);
select t.fails('and cannot confirm that report', $q$ select pmb.confirm_report(t.rep('OWN1111111'),50) $q$, '%Another%');
-- cancelled order: nothing is applied to it
select t.as_user('00000000-0000-0000-0000-00000000000a');
select t.ok('cancel an unpaid order', $q$ select true from (select pmb.cancel_order(t.id('other'),'test')) z $q$);
select t.ok('confirming its report only sets money aside', $q$ select pmb.confirm_report(t.rep('OWN1111111'),50) is not null and t.paid('other')=0 $q$);
reset role;
\set QUIET 0
\pset tuples_only on
select case when ok then 'PASS ' else 'FAIL ' end || name || case when ok then '' else '  -> '||coalesce(got,'null') end from t.results order by n;
select count(*) filter (where ok)||' passed, '||count(*) filter (where not ok)||' failed' from t.results;
