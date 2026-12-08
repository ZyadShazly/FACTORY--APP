-- UAT-only: fixed asset credit financial invoices use the lifecycle source journal,
-- native acquisitions remain procurement invoices. No fictitious stock sale/receipt.
alter table private.fixed_asset_lifecycle_events add column supplier_id uuid references public.suppliers(id),add column customer_id uuid references public.customers(id),add column due_date date;
alter table private.fixed_asset_lifecycle_events add constraint fa_credit_party_contract check(
 (supplier_id is null and customer_id is null and due_date is null)
 or (cash_account_id is null and due_date is not null and due_date>=entry_date and
 ((event_kind in ('maintenance','improvement') and supplier_id is not null and customer_id is null) or
 (event_kind='sale' and customer_id is not null and supplier_id is null))));
create index fa_credit_supplier on private.fixed_asset_lifecycle_events(supplier_id) where supplier_id is not null and status='posted';
create index fa_credit_customer on private.fixed_asset_lifecycle_events(customer_id) where customer_id is not null and status='posted';

create function private.fa_assert_credit_party(kind text,party uuid,ref text) returns uuid language plpgsql security definer set search_path='' as $$
begin
 if kind in ('maintenance','improvement') then
 if not exists(select 1 from public.suppliers s where s.id=party and s.archived_at is null) then raise exception using errcode='23514',message='Active supplier required';end if;
 if exists(select 1 from public.supplier_invoices s where s.supplier_id=party and lower(btrim(s.invoice_number))=lower(btrim(ref))) then raise exception using errcode='23514',message='Supplier invoice reference already exists; do not enter again';end if;
 return private.accounting_resolve_mapping('accounts_payable','global','');
 elsif kind='sale' then
 if not exists(select 1 from public.customers c where c.id=party and c.archived_at is null) then raise exception using errcode='23514',message='Active customer required';end if;
 return private.accounting_resolve_mapping('accounts_receivable','global','');
 end if;
 raise exception using errcode='22023',message='Credit mode supported only for maintenance improvement and sale';
end $$;
create function private.fa_lock_credit_party(kind text,party uuid) returns void language plpgsql set search_path='' as $$
begin
 if kind='sale' then perform 1 from public.customers where id=party and archived_at is null for update;else perform 1 from public.suppliers where id=party and archived_at is null for update;end if;
 if not found then raise exception using errcode='23514',message='Active commercial party required';end if;
end $$;
create function private.fa_guard_credit_supplier_invoice() returns trigger language plpgsql security definer set search_path='' as $$
begin
 perform 1 from public.suppliers where id=new.supplier_id for update;
 if exists(select 1 from private.fixed_asset_lifecycle_events e where e.supplier_id=new.supplier_id and e.status in ('pending','approved','posted') and lower(btrim(e.reference))=lower(btrim(new.invoice_number))) then raise exception using errcode='23514',message='Supplier invoice reference already reserved by fixed asset credit document';end if;
 return new;
end $$;
create trigger fa_credit_invoice_reference_guard before insert or update of supplier_id,invoice_number on public.supplier_invoices for each row execute function private.fa_guard_credit_supplier_invoice();

CREATE FUNCTION private.fa_lifecycle_credit_plan(target_asset uuid, kind text, event_date date, amount numeric, vat numeric, maintenance_order uuid, ref text, party uuid, due date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
declare f private.fixed_assets%rowtype;c private.asset_capitalizations%rowtype;a public.assets%rowtype;m public.asset_maintenance_orders%rowtype;
 b jsonb;g numeric;acc numeric;imp numeric;nbv numeric;cost_delta numeric:=0;acc_delta numeric:=0;imp_delta numeric:=0;gain numeric:=0;loss numeric:=0;ln jsonb:='[]'::jsonb;expense uuid;cost_account uuid;acc_account uuid;imp_account uuid;policy jsonb;req_count integer;actual_count integer;first_month date;settlement_account uuid;party_kind text;
begin
 if kind is null or kind not in ('maintenance','improvement','impairment','sale','scrap') or event_date is null or event_date>current_date or amount is null or vat is null or amount::text in ('NaN','Infinity','-Infinity') or vat::text in ('NaN','Infinity','-Infinity') or amount<0 or vat<0 or amount<>round(amount,2) or vat<>round(vat,2) or amount+vat>=10000000000000000 then raise exception using errcode='22023',message='Valid event date and currency amounts required';end if;
 select * into strict f from private.fixed_assets where id=target_asset;
 select * into strict c from private.asset_capitalizations where fixed_asset_id=f.id;
 select * into strict a from public.assets where id=f.operational_asset_id;
 if f.status<>'active' or event_date<greatest(c.recognition_date,c.in_service_date) or a.operational_status in ('lost','stolen','retired') then raise exception using errcode='23514',message='Active recognized asset and valid event date required';end if;
 if not exists(select 1 from public.accounting_periods p where p.status='open' and event_date between p.period_start and p.period_end) then raise exception using errcode='23514',message='Open accounting date required';end if;
 if exists(select 1 from public.accounting_journal_entries j where lower(btrim(j.reference))=lower(btrim(ref))) then raise exception using errcode='23514',message='Reference already recorded in accounting; use a new unposted source';end if;
 if kind not in ('maintenance','improvement','sale') or amount<=0 or party is null or due is null or due<event_date then raise exception using errcode='22023',message='Credit party, positive amount and valid due date required';end if;
 settlement_account:=private.fa_assert_credit_party(kind,party,ref);
 party_kind:=case when kind='sale' then 'customer' else 'supplier' end;
 if kind='maintenance' or maintenance_order is not null then
 if kind not in ('maintenance','improvement') or maintenance_order is null then raise exception using errcode='22023',message='Completed maintenance order required';end if;
 select * into strict m from public.asset_maintenance_orders where id=maintenance_order;
 if m.asset_id<>a.id or m.status<>'completed' or not m.financial_deferred or m.actual_cost is distinct from amount or m.completed_at::date>event_date or (kind='maintenance' and m.completed_at::date<>event_date) or exists(select 1 from public.accounting_source_links l where l.source_module='assets' and l.source_event='asset_maintenance_cost_posted' and l.source_record_id=m.id::text) then raise exception using errcode='23514',message='Maintenance order must be completed, deferred, match the unposted amount and accounting date';end if;
 end if;
 if kind='maintenance' then
 expense:=private.fixed_asset_posting_account('6.7','expense',false);
 ln:=jsonb_build_array(jsonb_build_object('account_id',expense,'debit',amount,'credit',0),jsonb_build_object('account_id',settlement_account,'partner_type',party_kind,'partner_id',party,'debit',0,'credit',amount+vat));
 if vat>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',private.fixed_asset_posting_account('1.1.07','asset',false),'debit',vat,'credit',0));end if;
 -- Maintenance does not depend on a depreciation balance; immutable source identity is still checked.
 return jsonb_build_object('lines',ln,'cost_delta',0,'accumulated_delta',0,'impairment_delta',0,'gain',0,'loss',0,'maintenance_code',m.maintenance_code);
 end if;
 -- Cost-changing events are explicitly limited to month end after all depreciation through that day.
 if event_date<>(private.fa_month_start(event_date)+interval '1 month - 1 day')::date or not exists(select 1 from public.accounting_periods p where p.status='open' and p.period_start=private.fa_month_start(event_date) and p.period_end=event_date) then raise exception using errcode='23514',message='Value events require an open calendar month end';end if;
 if exists(select 1 from private.fixed_asset_lifecycle_events e where e.fixed_asset_id=f.id and e.status='posted' and e.event_kind<>'maintenance' and e.entry_date>event_date) or exists(select 1 from private.fixed_asset_depreciation_runs r where r.status='posted' and r.period_end>event_date) then raise exception using errcode='23514',message='Cannot backdate a value event before later posted activity';end if;
 if f.profile_snapshot->>'method'<>'none' then
 first_month:=private.fa_month_start(greatest(c.recognition_date,c.in_service_date));
 req_count:=((extract(year from event_date)-extract(year from first_month))*12+extract(month from event_date)-extract(month from first_month)+1)::integer;
 select count(*) into actual_count from private.fixed_asset_depreciation_lines l join private.fixed_asset_depreciation_runs r on r.id=l.run_id where l.fixed_asset_id=f.id and r.status='posted' and r.period_month>=first_month and r.period_end<=event_date;
 if actual_count<>req_count then raise exception using errcode='23514',message='Post depreciation through event month before value event';end if;
 end if;
 b:=private.fa_lifecycle_balances(f.id);g:=(b->>'gross')::numeric;acc:=(b->>'accumulated')::numeric;imp:=(b->>'impairment')::numeric;nbv:=(b->>'nbv')::numeric;
 if g<=0 or acc<0 or imp<0 or nbv<0 then raise exception using errcode='23514',message='Invalid fixed asset carrying balances';end if;
 cost_account:=private.fixed_asset_snapshot_account(f,false);
 imp_account:=private.fixed_asset_posting_account('1.2.91','asset',true);
 if acc>0 then acc_account:=private.fixed_asset_snapshot_account(f,true);end if;
 if kind='improvement' then
 if f.profile_snapshot->>'method'='none' then raise exception using errcode='23514',message='Nondepreciable asset improvement requires separate classification';end if;
 if a.operational_status<>'working' then raise exception using errcode='23514',message='Improvement must be completed and ready for use';end if;
 policy:=private.fa_estimate_as_of(f,c,event_date+1);
 if (policy->>'life_end_exclusive')::date<=event_date+1 and nbv+amount>(policy->>'residual_amount')::numeric then raise exception using errcode='23514',message='Review remaining useful life before improvement';end if;
 cost_delta:=amount;
 ln:=jsonb_build_array(jsonb_build_object('account_id',cost_account,'debit',amount,'credit',0),jsonb_build_object('account_id',settlement_account,'partner_type',party_kind,'partner_id',party,'debit',0,'credit',amount+vat));
 if vat>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',private.fixed_asset_posting_account('1.1.07','asset',false),'debit',vat,'credit',0));end if;
 elsif kind='impairment' then
 if amount>=nbv then raise exception using errcode='23514',message='Recoverable amount must be below carrying amount for impairment loss';end if;
 imp_delta:=nbv-amount;loss:=imp_delta;
 ln:=jsonb_build_array(jsonb_build_object('account_id',private.fixed_asset_posting_account('6.13','expense',false),'debit',loss,'credit',0),jsonb_build_object('account_id',imp_account,'debit',0,'credit',loss));
 else
 if kind='scrap' and amount<>0 then raise exception using errcode='22023',message='Scrap has no proceeds';end if;
 if a.tracking_mode<>'serialized' or f.quantity<>1 or a.total_quantity<>1 or a.available_quantity<>1 or a.assigned_quantity<>0 or a.operational_status='under_maintenance' or exists(select 1 from public.asset_maintenance_orders q where q.asset_id=a.id and (q.status='open' or (q.financial_deferred and not exists(select 1 from private.fixed_asset_lifecycle_events e where e.maintenance_order_id=q.id and e.status='posted')))) or exists(select 1 from public.asset_assignment_items i where i.asset_id=a.id and i.is_active and i.quantity>i.returned_quantity+i.settled_quantity) then raise exception using errcode='23514',message='Whole serialized asset must be available, returned and free of open maintenance';end if;
 if exists(select 1 from private.fixed_asset_estimate_revisions r where r.fixed_asset_id=f.id and (r.status='pending' or (r.status='approved' and r.effective_month>event_date))) then raise exception using errcode='23514',message='Cancel pending or future estimate before disposal';end if;
 cost_delta:=-g;acc_delta:=-acc;imp_delta:=-imp;gain:=greatest(0,amount-nbv);loss:=greatest(0,nbv-amount);
 ln:=jsonb_build_array(jsonb_build_object('account_id',cost_account,'debit',0,'credit',g));
 if acc>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',acc_account,'debit',acc,'credit',0));end if;
 if imp>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',imp_account,'debit',imp,'credit',0));end if;
 if amount>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',settlement_account,'partner_type',party_kind,'partner_id',party,'debit',amount+vat,'credit',0));end if;
 if vat>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',private.fixed_asset_posting_account('2.1.07','liability',false),'debit',0,'credit',vat));end if;
 if gain>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',private.fixed_asset_posting_account('4.5','revenue',false),'debit',0,'credit',gain));end if;
 if loss>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',private.fixed_asset_posting_account('6.12','expense',false),'debit',loss,'credit',0));end if;
 end if;
 return jsonb_build_object('before',b,'after_nbv',nbv+cost_delta-acc_delta-imp_delta,'cost_delta',cost_delta,'accumulated_delta',acc_delta,'impairment_delta',imp_delta,'gain',gain,'loss',loss,'lines',ln,'maintenance_code',m.maintenance_code);
end $function$;

CREATE FUNCTION public.request_fixed_asset_credit_lifecycle(target_asset uuid, event_kind text, entry_date date, amount numeric, vat numeric, target_party uuid, due_date date, maintenance_order uuid, reference text, reason text, evidence_reference text, verified_unposted boolean, command_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r private.fixed_asset_lifecycle_events%rowtype; payload jsonb;plan jsonb;ref text:=btrim(reference);why text:=btrim(reason);ev text:=btrim(evidence_reference);
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 if verified_unposted is distinct from true or command_id is null or ref is null or length(ref) not between 1 and 200 or why is null or length(why) not between 10 and 2000 or ev is null or length(ev) not between 1 and 500 then raise exception using errcode='22023',message='Unique reference, evidence, reason and unposted confirmation required';end if;
 payload:=jsonb_build_object('asset',target_asset,'kind',event_kind,'date',entry_date,'amount',amount,'vat',vat,'party',target_party,'due_date',due_date,'maintenance',maintenance_order,'reference',ref,'reason',why,'evidence',ev);
 perform private.fa_depreciation_lock();
 select * into r from private.fixed_asset_lifecycle_events q where q.command_id=request_fixed_asset_credit_lifecycle.command_id;
 if found then if r.requested_by=auth.uid() and r.request_payload=payload then return r.id;end if;raise exception using errcode='23514',message='Lifecycle command already used';end if;
 if not private.commercial_page_allowed(case when event_kind='sale' then 'customers' else 'suppliers' end) then raise exception using errcode='42501',message='Commercial party permission required';end if;
 perform private.fa_lock_credit_party(event_kind,target_party);
 plan:=private.fa_lifecycle_credit_plan(target_asset,event_kind,entry_date,amount,vat,maintenance_order,ref,target_party,due_date);
 insert into private.fixed_asset_lifecycle_events(command_id,fixed_asset_id,event_kind,entry_date,amount,vat,supplier_id,customer_id,due_date,maintenance_order_id,reference,reason,evidence_reference,request_payload,snapshot,cost_delta,accumulated_delta,impairment_delta,requested_by)
 values(command_id,target_asset,event_kind,entry_date,amount,vat,case when event_kind in ('maintenance','improvement') then target_party end,case when event_kind='sale' then target_party end,due_date,maintenance_order,ref,why,ev,payload,plan,(plan->>'cost_delta')::numeric,(plan->>'accumulated_delta')::numeric,(plan->>'impairment_delta')::numeric,auth.uid()) returning * into r;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('fixed_asset_lifecycle_events',r.id::text,'fixed_asset_lifecycle_requested',auth.uid(),to_jsonb(r));return r.id;
end $function$;

CREATE OR REPLACE FUNCTION public.review_fixed_asset_lifecycle(target_event uuid, approve boolean, reason text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r private.fixed_asset_lifecycle_events%rowtype;q private.fixed_asset_lifecycle_events%rowtype;why text:=btrim(reason);
begin
 if not private.fixed_asset_post_allowed() then raise exception using errcode='42501',message='Fixed asset posting permission required';end if;
 if approve is null or why is null or length(regexp_replace(why,'[[:space:]]','','g'))<10 or length(why)>2000 then raise exception using errcode='22023',message='Decision reason requires 10 non-whitespace characters';end if;
 perform private.fa_depreciation_lock();select * into strict r from private.fixed_asset_lifecycle_events where id=target_event for update;
 if r.requested_by=auth.uid() then raise exception using errcode='42501',message='Requester cannot review own lifecycle event';end if;
 if r.status=(case when approve then 'approved' else 'rejected' end) and r.decided_by=auth.uid() and r.decision_reason=why then return r.id;end if;
 if r.status<>'pending' then raise exception using errcode='23514',message='Pending lifecycle event required';end if;
 if approve and r.snapshot<>(case when r.supplier_id is not null or r.customer_id is not null then private.fa_lifecycle_credit_plan(r.fixed_asset_id,r.event_kind,r.entry_date,r.amount,r.vat,r.maintenance_order_id,r.reference,coalesce(r.supplier_id,r.customer_id),r.due_date) else private.fa_lifecycle_plan(r.fixed_asset_id,r.event_kind,r.entry_date,r.amount,r.vat,r.cash_account_id,r.maintenance_order_id,r.reference) end) then raise exception using errcode='23514',message='Lifecycle request is stale; cancel and reprepare';end if;
 update private.fixed_asset_lifecycle_events set status=case when approve then 'approved' else 'rejected' end,decided_by=auth.uid(),decided_at=now(),decision_reason=why where id=r.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_asset_lifecycle_events',r.id::text,'fixed_asset_lifecycle_reviewed',auth.uid(),to_jsonb(r),to_jsonb(q));return r.id;
end $function$;

CREATE OR REPLACE FUNCTION public.post_fixed_asset_lifecycle(target_event uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r private.fixed_asset_lifecycle_events%rowtype;q private.fixed_asset_lifecycle_events%rowtype;f private.fixed_assets%rowtype;a public.assets%rowtype;j uuid;plan jsonb;
begin
 if not private.fixed_asset_post_allowed() then raise exception using errcode='42501',message='Fixed asset posting permission required';end if;
 perform private.fa_depreciation_lock();select * into strict r from private.fixed_asset_lifecycle_events where id=target_event for update;
 if r.status='posted' then return r.id;end if;
 if r.status<>'approved' then raise exception using errcode='23514',message='Approved lifecycle event required';end if;
 select * into strict f from private.fixed_assets where id=r.fixed_asset_id for update;
 select * into strict a from public.assets where id=f.operational_asset_id for update;
 if r.maintenance_order_id is not null then perform 1 from public.asset_maintenance_orders where id=r.maintenance_order_id for update;end if;
 perform private.accounting_assert_date_open(r.entry_date);
 if r.supplier_id is not null or r.customer_id is not null then
 perform private.fa_lock_credit_party(r.event_kind,coalesce(r.supplier_id,r.customer_id));
 plan:=private.fa_lifecycle_credit_plan(r.fixed_asset_id,r.event_kind,r.entry_date,r.amount,r.vat,r.maintenance_order_id,r.reference,coalesce(r.supplier_id,r.customer_id),r.due_date);
 else plan:=private.fa_lifecycle_plan(r.fixed_asset_id,r.event_kind,r.entry_date,r.amount,r.vat,r.cash_account_id,r.maintenance_order_id,r.reference);end if;
 if plan<>r.snapshot then raise exception using errcode='23514',message='Lifecycle request is stale; cancel and reprepare';end if;
 j:=private.accounting_post_source_journal('fixed_assets','lifecycle_'||r.event_kind||'_posted',r.id::text,r.entry_date,'أصول ثابتة — '||r.event_kind||' — '||a.asset_code,r.reference,null,plan->'lines',auth.uid());
 update private.fixed_asset_lifecycle_events set status='posted',posted_by=auth.uid(),posted_at=now(),journal_id=j where id=r.id returning * into q;
 if r.event_kind in ('sale','scrap') then
 update private.fixed_assets set status='disposed' where id=f.id;
 insert into public.asset_movements(asset_id,movement_type,quantity,total_delta,available_delta,reason,metadata,actor_id) values(a.id,'retired',1,-1,-1,r.reason,jsonb_build_object('fixed_asset_lifecycle_event_id',r.id,'journal_id',j),auth.uid());
 update public.assets set operational_status='retired',updated_at=now(),updated_by=auth.uid() where id=a.id;
 end if;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_asset_lifecycle_events',r.id::text,'fixed_asset_lifecycle_posted',auth.uid(),to_jsonb(r),to_jsonb(q));return r.id;
end $function$;

CREATE OR REPLACE FUNCTION public.get_fixed_asset_lifecycle_workspace()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if not private.fixed_asset_access(false) then raise exception using errcode='42501',message='Fixed asset financial permission required';end if;
 return jsonb_build_object('actor_id',auth.uid(),'can_request',private.fixed_asset_access(true),'can_post',private.fixed_asset_post_allowed(),'business_date',current_date,
 'assets',coalesce((select jsonb_agg(jsonb_build_object('id',f.id,'code',a.asset_code,'name',a.name,'status',f.status,'operational_status',a.operational_status,'recognition_date',c.recognition_date,'ready_date',c.in_service_date,'original_cost',c.gross_cost,'balances',private.fa_lifecycle_balances(f.id)) order by a.asset_code) from private.fixed_assets f join private.asset_capitalizations c on c.fixed_asset_id=f.id join public.assets a on a.id=f.operational_asset_id where f.status in ('active','disposed')),'[]'::jsonb),
 'events',coalesce((select jsonb_agg(to_jsonb(e)||jsonb_build_object('asset_code',a.asset_code,'journal_number',j.entry_number) order by e.requested_at desc) from private.fixed_asset_lifecycle_events e join private.fixed_assets f on f.id=e.fixed_asset_id join public.assets a on a.id=f.operational_asset_id left join public.accounting_journal_entries j on j.id=e.journal_id),'[]'::jsonb),
 'maintenance',coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'asset_id',f.id,'code',m.maintenance_code,'completed_date',m.completed_at::date,'description',m.description,'actual_cost',m.actual_cost) order by m.completed_at desc) from public.asset_maintenance_orders m join private.fixed_assets f on f.operational_asset_id=m.asset_id where f.status='active' and m.status='completed' and m.financial_deferred and m.actual_cost>0 and not exists(select 1 from private.fixed_asset_lifecycle_events e where e.maintenance_order_id=m.id and e.status in ('pending','approved','posted')) and not exists(select 1 from public.accounting_source_links l where l.source_module='assets' and l.source_event='asset_maintenance_cost_posted' and l.source_record_id=m.id::text)),'[]'::jsonb),
 'suppliers',case when private.commercial_page_allowed('suppliers') then coalesce((select jsonb_agg(jsonb_build_object('id',s.id,'name',s.name) order by s.name) from public.suppliers s where s.archived_at is null),'[]'::jsonb) else '[]'::jsonb end,
 'customers',case when private.commercial_page_allowed('customers') then coalesce((select jsonb_agg(jsonb_build_object('id',s.id,'name',s.name) order by s.name) from public.customers s where s.archived_at is null),'[]'::jsonb) else '[]'::jsonb end,
 'account_labels',coalesce((select jsonb_object_agg(a.id::text,a.account_code||' · '||a.name_ar) from public.accounting_accounts a where a.is_posting),'{}'::jsonb),'cash_accounts',public.get_fixed_asset_capitalization_workspace()->'cash_accounts');
end $function$;

CREATE OR REPLACE FUNCTION private.supplier_due(target_supplier uuid)
 RETURNS numeric
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select greatest(0,
    coalesce((select sum(mp.qty*mp.unit_cost) from public.material_purchases mp where mp.supplier_id=target_supplier),0)
    + coalesce((select sum(si.total_amount) from public.supplier_invoices si where si.supplier_id=target_supplier and si.status in ('approved','paid')),0)
    + coalesce((select sum(e.amount+e.vat) from private.fixed_asset_lifecycle_events e where e.supplier_id=target_supplier and e.status='posted'),0)
    - coalesce((select sum(case when sp.transaction_classification is null then sp.amount else sp.settlement_amount+sp.allocated_advance_amount end)
      from public.supplier_payments sp where sp.supplier_id=target_supplier and sp.status='posted'),0)
  )
$function$;

CREATE OR REPLACE FUNCTION private.customer_due(target_customer uuid)
 RETURNS numeric
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select greatest(0,
    coalesce((
      select sum(s.total)
      from public.sales s
      where s.customer_id=target_customer
        and coalesce(s.status,'posted')<>'cancelled'
    ),0)
    + coalesce((
      select sum(r.rental_fee)
      from public.rentals r
      where r.customer_id=target_customer
        and coalesce(r.status,'active')<>'cancelled'
    ),0)
    + coalesce((
      select sum(p.revenue)
      from public.projects p
      where p.customer_id=target_customer
        and p.lifecycle='closed'
        and coalesce(p.revenue,0)>0
    ),0)
    + coalesce((select sum(e.amount+e.vat) from private.fixed_asset_lifecycle_events e where e.customer_id=target_customer and e.status='posted'),0)
    - coalesce((
      select sum(
        case when cr.transaction_classification is null
          then cr.amount
          else cr.settlement_amount + cr.allocated_advance_amount
        end
      )
      from public.customer_receipts cr
      where cr.customer_id=target_customer
        and cr.status='posted'
    ),0)
    - coalesce((
      select sum(ca.amount)
      from public.customer_adjustments ca
      where ca.customer_id=target_customer
        and ca.status='posted'
    ),0)
  )
$function$;

-- Explicit allocations of EXISTING native settlement amounts: no new GL or cash journal.
-- A general unallocated party payment is not automatically a payment of this particular invoice.
create table private.fixed_asset_credit_allocations(
 id uuid primary key default gen_random_uuid(),command_id uuid not null unique,
 lifecycle_event_id uuid references private.fixed_asset_lifecycle_events(id),
 supplier_invoice_id uuid references public.supplier_invoices(id),
 supplier_payment_id uuid references public.supplier_payments(id),
 customer_receipt_id uuid references public.customer_receipts(id),
 amount numeric(18,2) not null check(amount>0 and amount<'Infinity'::numeric),
 created_by uuid not null references public.profiles(id),created_at timestamptz not null default now(),
 unlinked_by uuid references public.profiles(id),unlinked_at timestamptz,unlink_reason text,
 check((unlinked_at is null and unlinked_by is null and unlink_reason is null) or (unlinked_at is not null and unlinked_by is not null and unlink_reason is not null)),
 check(num_nonnulls(lifecycle_event_id,supplier_invoice_id)=1),
 check(num_nonnulls(supplier_payment_id,customer_receipt_id)=1),
 check(supplier_invoice_id is null or supplier_payment_id is not null)
);
alter table private.fixed_asset_credit_allocations enable row level security;
revoke all on private.fixed_asset_credit_allocations from public,anon,authenticated;
create index fa_credit_allocation_event on private.fixed_asset_credit_allocations(lifecycle_event_id);
create index fa_credit_allocation_invoice on private.fixed_asset_credit_allocations(supplier_invoice_id);
create index fa_credit_allocation_supplier_payment on private.fixed_asset_credit_allocations(supplier_payment_id);
create index fa_credit_allocation_customer_receipt on private.fixed_asset_credit_allocations(customer_receipt_id);
create function private.fa_credit_allocations_active() returns table(id uuid, lifecycle_event_id uuid, supplier_invoice_id uuid,supplier_payment_id uuid,customer_receipt_id uuid,amount numeric) language sql stable set search_path='' as $$
 select a.id,a.lifecycle_event_id,a.supplier_invoice_id,a.supplier_payment_id,a.customer_receipt_id,a.amount
 from private.fixed_asset_credit_allocations a left join public.supplier_payments p on p.id=a.supplier_payment_id left join public.customer_receipts r on r.id=a.customer_receipt_id where a.unlinked_at is null and (p.status='posted' or r.status='posted')
$$;
create function private.fa_credit_document_rows() returns table(document_type text,id uuid,party_type text,party_id uuid,asset_code text,event_kind text,reference text,entry_date date,due_date date,amount numeric,vat numeric,total numeric,allocated numeric,unallocated numeric,journal_id uuid) language sql stable set search_path='' as $$
 with docs as (
 select 'lifecycle'::text document_type,e.id,case when e.supplier_id is not null then 'supplier' else 'customer' end party_type,coalesce(e.supplier_id,e.customer_id) party_id,a.asset_code,e.event_kind,e.reference,e.entry_date,e.due_date,e.amount,e.vat,e.amount+e.vat total,e.journal_id
 from private.fixed_asset_lifecycle_events e join private.fixed_assets f on f.id=e.fixed_asset_id join public.assets a on a.id=f.operational_asset_id
 where e.status='posted' and (e.supplier_id is not null or e.customer_id is not null)
 union all
 select 'purchase',i.id,'supplier',i.supplier_id,a.asset_code,'purchase',i.invoice_number,i.invoice_date,i.due_date,i.subtotal-i.discount_amount,i.tax_amount,i.total_amount,c.invoice_journal_id
 from private.asset_capitalizations c join private.fixed_assets f on f.id=c.fixed_asset_id join public.assets a on a.id=f.operational_asset_id join public.supplier_invoices i on i.id=c.supplier_invoice_id
 where c.source_kind='purchase' and c.payment_account_id is null and i.status in ('approved','paid')
 ),alloc as (
 select d.*,coalesce((select sum(x.amount) from private.fa_credit_allocations_active() x where (d.document_type='lifecycle' and x.lifecycle_event_id=d.id) or (d.document_type='purchase' and x.supplier_invoice_id=d.id)),0)+case when d.document_type='purchase' then coalesce((select sum(x.amount) from public.supplier_advance_allocations x where x.target_type='supplier_invoice' and x.target_id=d.id and x.status='allocated'),0) else 0 end allocated
 from docs d)
 select document_type,id,party_type,party_id,asset_code,event_kind,reference,entry_date,due_date,amount,vat,total,allocated,greatest(0,total-allocated),journal_id from alloc
$$;
create function public.get_fixed_asset_credit_documents() returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce(jsonb_agg(to_jsonb(d) order by d.entry_date,d.reference),'[]'::jsonb)
 from private.fa_credit_document_rows() d
 where private.commercial_page_allowed(case when d.party_type='supplier' then 'suppliers' else 'customers' end)
$$;
create function public.get_fixed_asset_credit_settlement_workspace(party_type text,target_party uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare result jsonb;docs jsonb;sources jsonb;allocs jsonb;
begin
 if party_type not in ('supplier','customer') or not private.commercial_payment_allowed() or not private.commercial_page_allowed(case when party_type='supplier' then 'suppliers' else 'customers' end) then raise exception using errcode='42501',message='Commercial party permission required';end if;
 select coalesce(jsonb_agg(to_jsonb(d) order by d.entry_date,d.reference),'[]'::jsonb) into docs from private.fa_credit_document_rows() d where d.party_type=get_fixed_asset_credit_settlement_workspace.party_type and d.party_id=target_party;
 if party_type='supplier' then
 select coalesce(jsonb_agg(to_jsonb(x) order by x.date,x.id),'[]'::jsonb) into sources from (
 select p.id,p.payment_date date,p.amount,p.settlement_amount,p.note,p.settlement_amount-coalesce((select sum(a.amount) from private.fa_credit_allocations_active() a where a.supplier_payment_id=p.id),0) available
 from public.supplier_payments p where p.supplier_id=target_party and p.status='posted' and p.transaction_classification is not null and p.settlement_amount>0 and not exists(select 1 from private.asset_capitalizations c where c.supplier_payment_id=p.id)) x where x.available>0;
 else
 select coalesce(jsonb_agg(to_jsonb(x) order by x.date,x.id),'[]'::jsonb) into sources from (
 select p.id,p.receipt_date date,p.amount,p.settlement_amount,p.note,p.settlement_amount-coalesce((select sum(a.amount) from private.fa_credit_allocations_active() a where a.customer_receipt_id=p.id),0) available
 from public.customer_receipts p where p.customer_id=target_party and p.status='posted' and p.transaction_classification is not null and p.settlement_amount>0) x where x.available>0;
 end if;
 select coalesce(jsonb_agg(to_jsonb(a)||jsonb_build_object('active',coalesce(p.status='posted' or r.status='posted',false) and a.unlinked_at is null,'reference',d.reference,'source_date',coalesce(p.payment_date,r.receipt_date)) order by a.created_at desc),'[]'::jsonb) into allocs
 from private.fixed_asset_credit_allocations a join private.fa_credit_document_rows() d on (a.lifecycle_event_id=d.id and d.document_type='lifecycle') or (a.supplier_invoice_id=d.id and d.document_type='purchase')
 left join public.supplier_payments p on p.id=a.supplier_payment_id left join public.customer_receipts r on r.id=a.customer_receipt_id
 where d.party_type=get_fixed_asset_credit_settlement_workspace.party_type and d.party_id=target_party;
 return jsonb_build_object('documents',docs,'sources',sources,'allocations',allocs,'can_unlink',public.is_current_profile_active() and public.current_identity_role() in ('owner','manager'),'party_due',case when party_type='supplier' then private.supplier_due(target_party) else private.customer_due(target_party) end);
end $$;
create function public.link_fixed_asset_credit_settlement(document_type text,target_document uuid,source_transaction uuid,allocation_amount numeric,command_id uuid) returns uuid language plpgsql security definer set search_path='' as $$
declare d record;a private.fixed_asset_credit_allocations%rowtype;p public.supplier_payments%rowtype;r public.customer_receipts%rowtype;available numeric;source_date date;
begin
 if not private.commercial_payment_allowed() then raise exception using errcode='42501',message='Finance payment permission required';end if;
 if document_type not in ('purchase','lifecycle') or target_document is null or source_transaction is null or command_id is null or allocation_amount is null or allocation_amount::text in ('NaN','Infinity','-Infinity') or allocation_amount<=0 or allocation_amount<>round(allocation_amount,2) then raise exception using errcode='22023',message='Valid settlement allocation required';end if;
 perform private.fa_depreciation_lock();
 select * into d from private.fa_credit_document_rows() x where x.document_type=link_fixed_asset_credit_settlement.document_type and x.id=target_document;
 if not found then raise exception using errcode='23514',message='Posted fixed asset credit document required';end if;
 if not private.commercial_page_allowed(case when d.party_type='supplier' then 'suppliers' else 'customers' end) then raise exception using errcode='42501',message='Commercial party permission required';end if;
 -- Serialize against native allocations and settlement reversals.
 if d.party_type='supplier' then
 perform 1 from public.suppliers where id=d.party_id for update;
 select * into strict p from public.supplier_payments where id=source_transaction for update;
 if p.supplier_id<>d.party_id or p.status<>'posted' or p.transaction_classification is null or exists(select 1 from private.asset_capitalizations c where c.supplier_payment_id=p.id) then raise exception using errcode='23514',message='Posted settlement for the same supplier required';end if;
 available:=p.settlement_amount-coalesce((select sum(x.amount) from private.fa_credit_allocations_active() x where x.supplier_payment_id=p.id),0);source_date:=p.payment_date;
 else
 perform 1 from public.customers where id=d.party_id for update;
 select * into strict r from public.customer_receipts where id=source_transaction for update;
 if r.customer_id<>d.party_id or r.status<>'posted' or r.transaction_classification is null then raise exception using errcode='23514',message='Posted settlement for the same customer required';end if;
 available:=r.settlement_amount-coalesce((select sum(x.amount) from private.fa_credit_allocations_active() x where x.customer_receipt_id=r.id),0);source_date:=r.receipt_date;
 end if;
 select * into a from private.fixed_asset_credit_allocations q where q.command_id=link_fixed_asset_credit_settlement.command_id;
 if found then
 if a.created_by=auth.uid() and coalesce(a.lifecycle_event_id,a.supplier_invoice_id)=target_document and coalesce(a.supplier_payment_id,a.customer_receipt_id)=source_transaction and a.amount=allocation_amount then if a.unlinked_at is not null then raise exception using errcode='23514',message='Settlement allocation was unlinked; use a new command';end if;return a.id;end if;
 raise exception using errcode='23514',message='Settlement allocation command already used';end if;
 select * into strict d from private.fa_credit_document_rows() x where x.document_type=link_fixed_asset_credit_settlement.document_type and x.id=target_document;
 if source_date<d.entry_date or allocation_amount>least(available,d.unallocated) then raise exception using errcode='23514',message='Allocation exceeds document or available settlement, or payment predates invoice';end if;
 insert into private.fixed_asset_credit_allocations(command_id,lifecycle_event_id,supplier_invoice_id,supplier_payment_id,customer_receipt_id,amount,created_by)
 values(command_id,case when document_type='lifecycle' then target_document end,case when document_type='purchase' then target_document end,case when d.party_type='supplier' then source_transaction end,case when d.party_type='customer' then source_transaction end,allocation_amount,auth.uid()) returning * into a;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('fixed_asset_credit_allocations',a.id::text,'fixed_asset_credit_settlement_linked',auth.uid(),to_jsonb(a));
 return a.id;
end $$;
create function private.fa_credit_allocation_guard() returns trigger language plpgsql set search_path='' as $$
begin
 if tg_op='DELETE' then raise exception using errcode='23514',message='Fixed asset settlement history is immutable';end if;
 if old.unlinked_at is not null or new.unlinked_at is null or (to_jsonb(new)-array['unlinked_at','unlinked_by','unlink_reason'])<>(to_jsonb(old)-array['unlinked_at','unlinked_by','unlink_reason']) then raise exception using errcode='23514',message='Fixed asset settlement history is immutable';end if;
 return new;
end $$;
create trigger fa_credit_allocation_history before update or delete on private.fixed_asset_credit_allocations for each row execute function private.fa_credit_allocation_guard();

create function public.unlink_fixed_asset_credit_settlement(target_allocation uuid,reason text) returns uuid language plpgsql security definer set search_path='' as $$
declare a private.fixed_asset_credit_allocations%rowtype;q private.fixed_asset_credit_allocations%rowtype;d record;why text:=btrim(reason);
begin
 if not private.commercial_payment_allowed() or not public.is_current_profile_active() or public.current_identity_role() not in ('owner','manager') then raise exception using errcode='42501',message='Owner or manager payment permission required';end if;
 if why is null or length(regexp_replace(why,'[[:space:]]','','g'))<10 or length(why)>2000 then raise exception using errcode='22023',message='Decision reason requires 10 non-whitespace characters';end if;
 perform private.fa_depreciation_lock();
 select * into strict a from private.fixed_asset_credit_allocations where id=target_allocation for update;
 if a.unlinked_at is not null then return a.id;end if;
 select * into strict d from private.fa_credit_document_rows() x where x.id=coalesce(a.lifecycle_event_id,a.supplier_invoice_id) and x.document_type=case when a.lifecycle_event_id is not null then 'lifecycle' else 'purchase' end;
 if d.party_type='supplier' then perform 1 from public.suppliers where id=d.party_id for update;else perform 1 from public.customers where id=d.party_id for update;end if;
 update private.fixed_asset_credit_allocations set unlinked_by=auth.uid(),unlinked_at=now(),unlink_reason=why where id=a.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_asset_credit_allocations',a.id::text,'fixed_asset_credit_settlement_unlinked',auth.uid(),to_jsonb(a),to_jsonb(q));
 return a.id;
end $$;
revoke all on function public.unlink_fixed_asset_credit_settlement(uuid,text) from public,anon,authenticated;
grant execute on function public.unlink_fixed_asset_credit_settlement(uuid,text) to authenticated;

CREATE OR REPLACE FUNCTION private.supplier_advance_target_remaining(target_type text, target_id uuid, target_supplier uuid)
 RETURNS numeric
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select greatest(0, coalesce(case
    when target_type='material_purchase' then (
      select mp.qty*mp.unit_cost from public.material_purchases mp
      where mp.id=target_id and mp.supplier_id=target_supplier
    )
    when target_type='supplier_invoice' then (
      select si.total_amount from public.supplier_invoices si
      where si.id=target_id and si.supplier_id=target_supplier and si.status in ('approved','paid')
    )
  end,0) - coalesce((
    select sum(a.amount) from public.supplier_advance_allocations a
    where a.target_type=supplier_advance_target_remaining.target_type
      and a.target_id=supplier_advance_target_remaining.target_id
      and a.status='allocated'
  ),0) - case when target_type='supplier_invoice' then coalesce((select sum(a.amount) from private.fa_credit_allocations_active() a where a.supplier_invoice_id=target_id),0) else 0 end)
$function$;

revoke all on function private.fa_assert_credit_party(text,uuid,text),private.fa_lock_credit_party(text,uuid),private.fa_guard_credit_supplier_invoice(),private.fa_lifecycle_credit_plan(uuid,text,date,numeric,numeric,uuid,text,uuid,date),private.fa_credit_allocations_active(),private.fa_credit_document_rows(),private.fa_credit_allocation_guard() from public,anon,authenticated;
revoke all on function public.request_fixed_asset_credit_lifecycle(uuid,text,date,numeric,numeric,uuid,date,uuid,text,text,text,boolean,uuid),public.get_fixed_asset_credit_documents(),public.get_fixed_asset_credit_settlement_workspace(text,uuid),public.link_fixed_asset_credit_settlement(text,uuid,uuid,numeric,uuid) from public,anon,authenticated;
grant execute on function public.request_fixed_asset_credit_lifecycle(uuid,text,date,numeric,numeric,uuid,date,uuid,text,text,text,boolean,uuid),public.get_fixed_asset_credit_documents(),public.get_fixed_asset_credit_settlement_workspace(text,uuid),public.link_fixed_asset_credit_settlement(text,uuid,uuid,numeric,uuid) to authenticated;
