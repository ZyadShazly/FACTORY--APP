-- Per-user procurement operation permissions. Owner-managed; role defaults are unchanged.
create table if not exists private.procurement_user_permissions (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  role_at_grant text not null check(role_at_grant in ('manager','accountant')),
  permissions jsonb not null check(jsonb_typeof(permissions)='object'),
  updated_by uuid not null,
  updated_at timestamptz not null default now()
);
alter table private.procurement_user_permissions enable row level security;
revoke all on private.procurement_user_permissions from public, anon, authenticated;
create or replace function private.procurement_role_defaults(r text) returns jsonb
language sql immutable set search_path='' as $$ select jsonb_build_object('request',r in ('owner','manager','accountant','production'),'submit_request',r in ('owner','manager','accountant','production'),'approve_request',r in ('owner','manager'),'reject_request',r in ('owner','manager'),'quote',r in ('owner','manager','accountant'),'order',r in ('owner','manager'),'approve_order',r in ('owner','manager'),'send_order',r in ('owner','manager','accountant'),'receive',r in ('owner','manager','accountant'),'invoice',r in ('owner','manager')) $$;
create or replace function private.procurement_permissions_for(target_user uuid) returns jsonb
language sql stable security definer set search_path='' as $$
 select coalesce((select case when p.status='active' then private.procurement_role_defaults(p.role)
   || coalesce(case when p.role in ('manager','accountant') and o.role_at_grant=p.role then o.permissions end,'{}'::jsonb)
   else private.procurement_role_defaults('none') end
 from public.profiles p left join private.procurement_user_permissions o on o.user_id=p.id where p.id=target_user),
 private.procurement_role_defaults('none'))
$$;
create or replace function private.procurement_allowed(operation text) returns boolean
language sql stable security definer set search_path='' as $$
 select coalesce((private.procurement_permissions_for(auth.uid())->>operation)::boolean,false)
$$;
revoke all on function private.procurement_role_defaults(text),private.procurement_permissions_for(uuid),private.procurement_allowed(text) from public,anon,authenticated;
create or replace function public.get_procurement_user_permissions(target_user uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare target_role text; saved jsonb;
begin
 if auth.uid() is null or not public.is_current_profile_active() or public.current_identity_role() is distinct from 'owner' then raise exception using errcode='42501',message='Active owner required'; end if;
 select role into target_role from public.profiles where id=target_user;
 if coalesce(target_role,'') not in ('manager','accountant') then raise exception 'Only manager and accountant permissions can be customized'; end if;
 select permissions into saved from private.procurement_user_permissions where user_id=target_user and role_at_grant=target_role;
 return jsonb_build_object('role',target_role,'permissions',private.procurement_role_defaults(target_role)||coalesce(saved,'{}'::jsonb),'defaults',private.procurement_role_defaults(target_role));
end $$;
create or replace function public.save_procurement_user_permissions(target_user uuid, expected_role text, expected_permissions jsonb, new_permissions jsonb, reason text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare target_role text; previous jsonb; actor uuid:=auth.uid();
begin
 if actor is null or not public.is_current_profile_active() or public.current_identity_role() is distinct from 'owner' then raise exception using errcode='42501',message='Active owner required'; end if;
 if nullif(btrim(reason),'') is null then raise exception 'Permission change reason required'; end if;
 select role into target_role from public.profiles where id=target_user for update;
 if coalesce(target_role,'') not in ('manager','accountant') or target_role is distinct from expected_role then raise exception 'User role changed; reload permissions'; end if;
 if jsonb_typeof(new_permissions) is distinct from 'object' then raise exception 'Invalid permissions'; end if;
 if (select count(*) from jsonb_each(new_permissions))<>10 or exists(select 1 from jsonb_each(new_permissions) e where e.key not in ('request','submit_request','approve_request','reject_request','quote','order','approve_order','send_order','receive','invoice') or jsonb_typeof(e.value)<>'boolean') then raise exception 'Invalid procurement permission keys or values'; end if;
 previous:=public.get_procurement_user_permissions(target_user)->'permissions';
 if previous is distinct from expected_permissions then raise exception 'Permissions changed; reload'; end if;
 if previous=new_permissions then return public.get_procurement_user_permissions(target_user); end if;
 insert into private.procurement_user_permissions(user_id,role_at_grant,permissions,updated_by)
 values(target_user,target_role,new_permissions,actor)
 on conflict(user_id) do update set role_at_grant=excluded.role_at_grant,permissions=excluded.permissions,updated_by=excluded.updated_by,updated_at=now();
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data,metadata)
 values('profiles',target_user::text,'procurement_permissions_changed',actor,previous,new_permissions,jsonb_build_object('reason',btrim(reason),'role',target_role));
 return public.get_procurement_user_permissions(target_user);
end $$;
revoke all on function public.get_procurement_user_permissions(uuid),public.save_procurement_user_permissions(uuid,text,jsonb,jsonb,text) from public,anon,authenticated;
grant execute on function public.get_procurement_user_permissions(uuid),public.save_procurement_user_permissions(uuid,text,jsonb,jsonb,text) to authenticated;
create or replace function private.clear_procurement_permissions_on_role_change() returns trigger
language plpgsql security definer set search_path='' as $$
begin
 if old.role is distinct from new.role then delete from private.procurement_user_permissions where user_id=new.id; end if;
 return new;
end $$;
revoke all on function private.clear_procurement_permissions_on_role_change() from public,anon,authenticated;
drop trigger if exists clear_procurement_permissions_on_role_change on public.profiles;
create trigger clear_procurement_permissions_on_role_change after update of role on public.profiles for each row execute function private.clear_procurement_permissions_on_role_change();

CREATE OR REPLACE FUNCTION public.save_purchase_request(payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$ declare actor uuid:=auth.uid(); role_name text:=public.current_identity_role(); target uuid; saved public.purchase_requests%rowtype; item jsonb; begin
 if not private.procurement_allowed('request') then raise exception using errcode='42501',message='Procurement operation permission required: request'; end if;
 if actor is null or role_name not in('owner','manager','accountant','production') then raise exception 'Procurement access required'; end if; target:=nullif(payload->>'id','')::uuid; if target is null then insert into public.purchase_requests(project_id,requested_by,department_id,required_date,priority,justification) values(nullif(payload->>'project_id','')::uuid,actor,nullif(payload->>'department_id','')::uuid,nullif(payload->>'required_date','')::date,coalesce(nullif(payload->>'priority',''),'normal'),payload->>'justification') returning * into saved; else select * into saved from public.purchase_requests where id=target for update; if not found or saved.status<>'draft' then raise exception 'Only draft purchase requests can be edited'; end if; if saved.requested_by<>actor and role_name not in('owner','manager') then raise exception 'Request access denied'; end if; update public.purchase_requests set project_id=nullif(payload->>'project_id','')::uuid,department_id=nullif(payload->>'department_id','')::uuid,required_date=nullif(payload->>'required_date','')::date,priority=coalesce(nullif(payload->>'priority',''),priority),justification=payload->>'justification',updated_at=now() where id=target returning * into saved; delete from public.purchase_request_items where purchase_request_id=target; end if; for item in select * from jsonb_array_elements(coalesce(payload->'items','[]'::jsonb)) loop insert into public.purchase_request_items(purchase_request_id,material_id,description,quantity,unit,estimated_unit_cost,budget_item_id,milestone_id,cost_center_reference,notes,sequence) values(saved.id,nullif(item->>'material_id','')::uuid,item->>'description',(item->>'quantity')::numeric,coalesce(nullif(item->>'unit',''),'وحدة'),coalesce((item->>'estimated_unit_cost')::numeric,0),nullif(item->>'budget_item_id','')::uuid,nullif(item->>'milestone_id','')::uuid,item->>'cost_center_reference',item->>'notes',coalesce((item->>'sequence')::int,0)); end loop; if not exists(select 1 from public.purchase_request_items where purchase_request_id=saved.id) then raise exception 'At least one request item is required'; end if; return to_jsonb(saved); end $function$;

CREATE OR REPLACE FUNCTION public.set_purchase_request_display_name(target_id uuid, new_display_name text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare actor uuid:=auth.uid(); saved public.purchase_requests%rowtype;
begin
 if not private.procurement_allowed('request') then raise exception using errcode='42501',message='Procurement operation permission required: request'; end if;

  if actor is null then raise exception using errcode='42501',message='Authentication required'; end if;
  if btrim(coalesce(new_display_name,''))='' then raise exception 'Purchase request name required'; end if;
  select * into saved from public.purchase_requests where id=target_id for update;
  if not found then raise exception 'Purchase request not found'; end if;
  if saved.requested_by<>actor and public.current_identity_role() not in('owner','manager') then raise exception using errcode='42501',message='Request access denied'; end if;
  update public.purchase_requests set display_name=btrim(new_display_name),updated_at=now() where id=target_id returning * into saved;
  insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata)
  values('purchase_requests',saved.id::text,'purchase_request_renamed',actor,to_jsonb(saved),jsonb_build_object('source','procurement_workflow'));
  return to_jsonb(saved);
end $function$;

CREATE OR REPLACE FUNCTION public.submit_purchase_request(target_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$ declare actor uuid:=auth.uid(); saved public.purchase_requests%rowtype; begin
 if not private.procurement_allowed('submit_request') then raise exception using errcode='42501',message='Procurement operation permission required: submit_request'; end if;
 select * into saved from public.purchase_requests where id=target_id for update; if not found or saved.status<>'draft' then raise exception 'Draft request required'; end if; if saved.requested_by<>actor and public.current_identity_role() not in('owner','manager') then raise exception 'Request access denied'; end if; if not exists(select 1 from public.purchase_request_items where purchase_request_id=target_id) then raise exception 'Request has no items'; end if; update public.purchase_requests set status='submitted',submitted_at=now(),updated_at=now() where id=target_id returning * into saved; return to_jsonb(saved); end $function$;

CREATE OR REPLACE FUNCTION public.decide_purchase_request(target_id uuid, approve boolean, reason text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  actor uuid:=auth.uid();
  role_name text:=public.current_identity_role();
  saved public.purchase_requests%rowtype;
  variances jsonb;
begin
  if not private.procurement_allowed(case when approve then 'approve_request' else 'reject_request' end) then raise exception using errcode='42501',message='Owner or manager role required'; end if;
  select * into saved from public.purchase_requests where id=target_id for update;
  if not found or saved.status<>'submitted' then raise exception 'Submitted request required'; end if;

  if approve then
    variances:=private.purchase_request_budget_variances(target_id);
    if jsonb_array_length(variances)>0 then
      if role_name<>'owner' then
        raise exception using errcode='23514',message='Purchase request exceeds the approved project budget; Owner override is required';
      end if;
      if btrim(coalesce(reason,''))='' then
        raise exception using errcode='23514',message='Owner override reason is required for an over-budget purchase request';
      end if;
      update public.purchase_requests
      set status='approved',approved_by=actor,approved_at=now(),rejection_reason=null,
          budget_override_reason=btrim(reason),budget_override_by=actor,budget_override_at=now(),updated_at=now()
      where id=target_id returning * into saved;
      insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata)
      values('purchase_requests',saved.id::text,'purchase_request_budget_override',actor,to_jsonb(saved),
             jsonb_build_object('reason',btrim(reason),'variances',variances,'policy','owner_break_glass'));
    else
      update public.purchase_requests
      set status='approved',approved_by=actor,approved_at=now(),rejection_reason=null,updated_at=now()
      where id=target_id returning * into saved;
    end if;
  else
    if btrim(coalesce(reason,''))='' then raise exception 'Rejection reason required'; end if;
    update public.purchase_requests set status='rejected',rejected_by=actor,rejected_at=now(),rejection_reason=reason,updated_at=now()
    where id=target_id returning * into saved;
  end if;
  return to_jsonb(saved)||jsonb_build_object('budget_variances',coalesce(variances,'[]'::jsonb));
end
$function$;

CREATE OR REPLACE FUNCTION public.save_supplier_quote(payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid:=auth.uid(); q public.supplier_quotes%rowtype; item jsonb; req_status text;
  document_currency text:=upper(nullif(btrim(payload->>'currency'),''));
  base_currency text:=upper(nullif(btrim(payload->>'base_currency'),''));
  rate numeric:=nullif(payload->>'exchange_rate','')::numeric;
  rate_on date:=nullif(payload->>'rate_date','')::date;
  quote_total numeric;
begin
 if not private.procurement_allowed('quote') then raise exception using errcode='42501',message='Procurement operation permission required: quote'; end if;

  if actor is null or public.current_identity_role() not in('owner','manager','accountant') then raise exception using errcode='42501',message='Procurement access required'; end if;
  if document_currency !~ '^[A-Z]{3}$' or base_currency !~ '^[A-Z]{3}$' then raise exception using errcode='22023',message='Valid document and base currency codes are required'; end if;
  if rate is null or rate<=0 then raise exception using errcode='22023',message='A positive exchange rate is required'; end if;
  if document_currency=base_currency and rate<>1 then raise exception using errcode='22023',message='Exchange rate must equal 1 when currencies match'; end if;
  if document_currency<>base_currency and rate_on is null then raise exception using errcode='22023',message='Exchange-rate date is required for foreign currency'; end if;
  select status into req_status from public.purchase_requests where id=(payload->>'purchase_request_id')::uuid;
  if req_status<>'approved' then raise exception 'Approved purchase request required'; end if;
  insert into public.supplier_quotes(purchase_request_id,supplier_id,supplier_reference,quote_date,valid_until,currency,base_currency,exchange_rate,rate_date,base_total_amount,status,payment_terms,delivery_days,notes,created_by)
  values((payload->>'purchase_request_id')::uuid,(payload->>'supplier_id')::uuid,payload->>'supplier_reference',coalesce(nullif(payload->>'quote_date','')::date,current_date),nullif(payload->>'valid_until','')::date,document_currency,base_currency,rate,coalesce(rate_on,current_date),0,'received',payload->>'payment_terms',nullif(payload->>'delivery_days','')::int,payload->>'notes',actor) returning * into q;
  for item in select * from jsonb_array_elements(coalesce(payload->'items','[]'::jsonb)) loop
    if (item->>'quantity')::numeric<=0 or (item->>'unit_price')::numeric<=0 then raise exception using errcode='22023',message='Quote quantity and unit price must be positive'; end if;
    insert into public.supplier_quote_items(supplier_quote_id,purchase_request_item_id,quantity,unit_price,discount_amount,tax_amount,notes)
    values(q.id,(item->>'purchase_request_item_id')::uuid,(item->>'quantity')::numeric,(item->>'unit_price')::numeric,coalesce((item->>'discount_amount')::numeric,0),coalesce((item->>'tax_amount')::numeric,0),item->>'notes');
  end loop;
  select coalesce(sum(line_total),0) into quote_total from public.supplier_quote_items where supplier_quote_id=q.id;
  if quote_total<=0 then raise exception 'Quote items with positive total are required'; end if;
  update public.supplier_quotes set base_total_amount=round(quote_total*rate,2),updated_at=now() where id=q.id returning * into q;
  insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata)
  values('supplier_quotes',q.id::text,'supplier_quote_currency_contract',actor,to_jsonb(q),jsonb_build_object('document_total',quote_total,'currency',document_currency,'base_currency',base_currency,'exchange_rate',rate,'rate_date',q.rate_date));
  return to_jsonb(q);
end
$function$;

CREATE OR REPLACE FUNCTION public.create_purchase_order_draft_from_quote(target_quote uuid, order_display_name text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid:=auth.uid();
  q public.supplier_quotes%rowtype;
  req public.purchase_requests%rowtype;
  po public.purchase_orders%rowtype;
  effective_name text;
begin
  if not private.procurement_allowed('order') then
    raise exception using errcode='42501',message='Owner or manager role required';
  end if;
  select * into q from public.supplier_quotes where id=target_quote for update;
  if not found or q.status not in('received','selected') then raise exception 'Received quote required'; end if;
  if q.base_currency is null or q.exchange_rate is null or q.exchange_rate<=0 or q.rate_date is null or q.base_total_amount is null then raise exception 'Quote currency conversion contract is incomplete'; end if;
  if q.currency=q.base_currency and q.exchange_rate<>1 then raise exception 'Exchange rate must equal 1 when currencies match'; end if;
  select * into req from public.purchase_requests where id=q.purchase_request_id for update;
  if req.status<>'approved' then raise exception 'Approved request required'; end if;
  if exists(select 1 from public.purchase_orders where selected_quote_id=q.id and status<>'cancelled') then raise exception 'Purchase order already exists for this quote'; end if;
  effective_name:=coalesce(nullif(btrim(order_display_name),''),nullif(btrim(req.display_name),''),req.request_number);

  insert into public.purchase_orders(
    purchase_request_id,selected_quote_id,supplier_id,project_id,currency,base_currency,
    exchange_rate,rate_date,base_total_amount,status,payment_terms,created_by,display_name
  )
  values(
    req.id,q.id,q.supplier_id,req.project_id,q.currency,q.base_currency,
    q.exchange_rate,q.rate_date,0,'draft',q.payment_terms,actor,effective_name
  ) returning * into po;

  insert into public.purchase_order_items(purchase_order_id,purchase_request_item_id,material_id,description,quantity,unit,unit_price,discount_amount,tax_amount,budget_item_id,milestone_id,cost_center_reference,sequence)
  select po.id,ri.id,ri.material_id,ri.description,qi.quantity,ri.unit,qi.unit_price,qi.discount_amount,qi.tax_amount,ri.budget_item_id,ri.milestone_id,ri.cost_center_reference,ri.sequence
  from public.supplier_quote_items qi
  join public.purchase_request_items ri on ri.id=qi.purchase_request_item_id
  where qi.supplier_quote_id=q.id;

  update public.purchase_orders p set
    subtotal=x.subtotal,
    discount_amount=x.discount_amount,
    tax_amount=x.tax_amount,
    total_amount=x.total_amount,
    base_total_amount=round(x.total_amount*q.exchange_rate,2),
    updated_at=now()
  from(
    select coalesce(sum(quantity*unit_price),0) subtotal,
           coalesce(sum(discount_amount),0) discount_amount,
           coalesce(sum(tax_amount),0) tax_amount,
           coalesce(sum(line_total),0) total_amount
    from public.purchase_order_items
    where purchase_order_id=po.id
  )x
  where p.id=po.id returning p.* into po;

  if po.total_amount<=0 then raise exception 'Purchase order total must be positive'; end if;
  update public.supplier_quotes set status=case when id=q.id then 'selected' else 'rejected' end where purchase_request_id=req.id and status in('received','selected');
  update public.purchase_requests set status='converted',updated_at=now() where id=req.id;
  insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata)
  values('purchase_orders',po.id::text,'purchase_order_draft_created',actor,to_jsonb(po),jsonb_build_object('quote_id',q.id,'request_id',req.id,'currency_contract_preserved',true));
  return to_jsonb(po);
end
$function$;

CREATE OR REPLACE FUNCTION public.set_purchase_order_display_name(target_id uuid, new_display_name text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare actor uuid:=auth.uid(); saved public.purchase_orders%rowtype;
begin
  if actor is null then raise exception using errcode='42501',message='Authentication required'; end if;
  if btrim(coalesce(new_display_name,''))='' then raise exception 'Purchase order name required'; end if;
  if not private.procurement_allowed('order') then
    raise exception using errcode='42501',message='Owner or manager role required';
  end if;
  select * into saved from public.purchase_orders where id=target_id for update;
  if not found then raise exception 'Purchase order not found'; end if;
  if saved.status<>'draft' then raise exception 'Only draft purchase orders can be renamed'; end if;
  update public.purchase_orders
  set display_name=btrim(new_display_name),updated_at=now()
  where id=target_id returning * into saved;
  insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata)
  values('purchase_orders',saved.id::text,'purchase_order_renamed',actor,to_jsonb(saved),jsonb_build_object('source','procurement_workflow'));
  return to_jsonb(saved);
end $function$;

CREATE OR REPLACE FUNCTION public.approve_purchase_order(target_order uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare actor uuid:=auth.uid(); saved public.purchase_orders%rowtype;
begin
  if not private.procurement_allowed('approve_order') then raise exception using errcode='42501',message='Owner or manager role required'; end if;
  select * into saved from public.purchase_orders where id=target_order for update;
  if not found or saved.status<>'draft' then raise exception 'Draft purchase order required'; end if;
  if not exists(select 1 from public.purchase_order_items where purchase_order_id=target_order) then raise exception 'Purchase order has no items'; end if;
  update public.purchase_orders set status='approved',approved_by=actor,approved_at=now(),updated_at=now() where id=target_order returning * into saved;
  insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata)
  values('purchase_orders',saved.id::text,'purchase_order_approved',actor,to_jsonb(saved),jsonb_build_object('source','procurement_workflow'));
  return to_jsonb(saved);
end $function$;

CREATE OR REPLACE FUNCTION public.mark_purchase_order_sent(target_order uuid, send_reference text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare actor uuid:=auth.uid(); saved public.purchase_orders%rowtype;
begin
 if not private.procurement_allowed('send_order') then raise exception using errcode='42501',message='Procurement operation permission required: send_order'; end if;

  if public.current_identity_role() not in('owner','manager','accountant') then raise exception using errcode='42501',message='Procurement sending access required'; end if;
  select * into saved from public.purchase_orders where id=target_order for update;
  if not found or saved.status<>'approved' then raise exception 'Approved purchase order required'; end if;
  update public.purchase_orders set status='sent',sent_by=actor,sent_at=now(),supplier_send_reference=nullif(btrim(send_reference),''),updated_at=now() where id=target_order returning * into saved;
  insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata)
  values('purchase_orders',saved.id::text,'purchase_order_sent',actor,to_jsonb(saved),jsonb_build_object('send_reference',saved.supplier_send_reference,'source','procurement_workflow'));
  return to_jsonb(saved);
end $function$;

CREATE OR REPLACE FUNCTION public.confirm_goods_receipt(payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid:=auth.uid(); po_id uuid:=(payload->>'purchase_order_id')::uuid; gr public.goods_receipts%rowtype; po public.purchase_orders%rowtype; po_item public.purchase_order_items%rowtype; item jsonb; item_id uuid; delivered numeric; accepted numeric; remaining numeric; condition_value text; line_count integer:=0;
begin
 if not private.procurement_allowed('receive') then raise exception using errcode='42501',message='Procurement operation permission required: receive'; end if;

  if actor is null or public.current_identity_role() not in ('owner','manager','accountant') or not public.is_current_profile_active() then raise exception using errcode='42501',message='Receiving access required'; end if;
  select * into po from public.purchase_orders where id=po_id for update;
  if not found or po.status not in ('approved','sent','partially_received') then raise exception using errcode='23514',message='Receivable purchase order required'; end if;
  insert into public.goods_receipts(purchase_order_id,received_by,status,supplier_delivery_reference,notes,confirmed_by,confirmed_at)
  values(po_id,actor,'confirmed',nullif(btrim(payload->>'supplier_delivery_reference'),''),nullif(btrim(payload->>'notes'),''),actor,statement_timestamp()) returning * into gr;
  for item in select value from jsonb_array_elements(coalesce(payload->'items','[]'::jsonb)) loop
    item_id:=(item->>'purchase_order_item_id')::uuid; delivered:=(item->>'quantity_received')::numeric; accepted:=coalesce((item->>'accepted_quantity')::numeric,delivered); condition_value:=coalesce(nullif(item->>'condition',''),'accepted');
    if delivered is null or delivered<=0 or accepted is null or accepted<0 or accepted>delivered then raise exception using errcode='22023',message='Receipt quantities are invalid'; end if;
    if condition_value not in ('accepted','partially_rejected','rejected','damaged') then raise exception using errcode='22023',message='Receipt condition is invalid'; end if;
    if accepted=delivered and condition_value<>'accepted' then raise exception using errcode='22023',message='Accepted receipt condition is inconsistent'; end if;
    if accepted<delivered and condition_value='accepted' then raise exception using errcode='22023',message='Rejected quantity requires a rejection condition'; end if;
    select * into po_item from public.purchase_order_items where id=item_id and purchase_order_id=po_id for update;
    if not found then raise exception using errcode='23503',message='Receipt item does not belong to purchase order'; end if;
    remaining:=po_item.quantity-po_item.received_quantity; if accepted>remaining then raise exception using errcode='23514',message='Accepted quantity exceeds purchase order remainder'; end if;
    insert into public.goods_receipt_items(goods_receipt_id,purchase_order_item_id,quantity_received,accepted_quantity,condition,notes) values(gr.id,item_id,delivered,accepted,condition_value,nullif(btrim(item->>'notes'),''));
    update public.purchase_order_items set received_quantity=received_quantity+accepted where id=item_id; line_count:=line_count+1;
  end loop;
  if line_count=0 then raise exception using errcode='22023',message='Receipt items required'; end if;
  update public.purchase_orders set status=case when not exists(select 1 from public.purchase_order_items where purchase_order_id=po_id and received_quantity<quantity) then 'fully_received' else 'partially_received' end,updated_at=statement_timestamp() where id=po_id;
  insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata) values('goods_receipts',gr.id::text,'goods_receipt_confirmed',actor,to_jsonb(gr),jsonb_build_object('purchase_order_id',po_id,'line_count',line_count));
  return to_jsonb(gr);
end $function$;

CREATE OR REPLACE FUNCTION public.confirm_goods_receipt_to_inventory(payload jsonb, target_warehouse uuid, target_location uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare receipt jsonb; receipt_id uuid; line record; target_item uuid; movement jsonb; movements jsonb:='[]'::jsonb; missing_material text;
begin
 if not private.procurement_allowed('receive') then raise exception using errcode='42501',message='Procurement operation permission required: receive'; end if;

 if auth.uid() is null or public.current_identity_role() not in ('owner','manager','accountant') or not public.is_current_profile_active() then raise exception using errcode='42501',message='Receiving access required'; end if;
 if target_warehouse is null or not exists(select 1 from public.inventory_warehouses where id=target_warehouse and active) then raise exception using errcode='23514',message='Active warehouse required'; end if;
 if target_location is not null and not exists(select 1 from public.inventory_locations where id=target_location and warehouse_id=target_warehouse and active) then raise exception using errcode='23514',message='Active warehouse location required'; end if;
 select coalesce(material.name,order_item.description) into missing_material from jsonb_array_elements(coalesce(payload->'items','[]'::jsonb)) item join public.purchase_order_items order_item on order_item.id=(item->>'purchase_order_item_id')::uuid left join public.materials material on material.id=order_item.material_id left join public.inventory_items inventory_item on inventory_item.material_id=order_item.material_id and inventory_item.active where coalesce((item->>'accepted_quantity')::numeric,(item->>'quantity_received')::numeric)>0 and (order_item.material_id is null or inventory_item.id is null) order by order_item.sequence limit 1;
 if missing_material is not null then raise exception 'يجب ربط المادة "%" بصنف مخزون نشط قبل تأكيد الاستلام',missing_material; end if;
 receipt:=public.confirm_goods_receipt(payload); receipt_id:=(receipt->>'id')::uuid;
 for line in select receipt_item.id receipt_item_id,order_item.material_id from public.goods_receipt_items receipt_item join public.purchase_order_items order_item on order_item.id=receipt_item.purchase_order_item_id where receipt_item.goods_receipt_id=receipt_id and receipt_item.accepted_quantity>0 order by receipt_item.id loop
   select inventory_item.id into target_item from public.inventory_items inventory_item where inventory_item.material_id=line.material_id and inventory_item.active order by inventory_item.created_at limit 1;
   movement:=public.post_goods_receipt_to_inventory(line.receipt_item_id,target_item,target_warehouse,target_location); movements:=movements||jsonb_build_array(movement);
 end loop;
 return jsonb_build_object('receipt',receipt,'inventory_movements',movements,'inventory_posted',jsonb_array_length(movements)>0);
end $function$;

CREATE OR REPLACE FUNCTION public.post_goods_receipt_to_inventory(target_goods_receipt_item uuid, target_inventory_item uuid, target_warehouse uuid, target_location uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare actor uuid:=auth.uid(); role_name text:=public.current_identity_role(); line record; saved public.inventory_movements%rowtype; effective_cost numeric;
begin
 if not private.procurement_allowed('receive') then raise exception using errcode='42501',message='Procurement operation permission required: receive'; end if;

 if actor is null or not public.is_current_profile_active() or role_name not in ('owner','manager','accountant') then raise exception using errcode='42501',message='Inventory receiving access required'; end if;
 select gri.accepted_quantity,gr.status,poi.unit_price,poi.discount_amount,poi.quantity,poi.material_id,l.warehouse_id into line from public.goods_receipt_items gri join public.goods_receipts gr on gr.id=gri.goods_receipt_id join public.purchase_order_items poi on poi.id=gri.purchase_order_item_id left join public.inventory_locations l on l.id=target_location where gri.id=target_goods_receipt_item;
 if not found or line.status<>'confirmed' or line.accepted_quantity<=0 then raise exception 'Confirmed accepted receipt item required'; end if;
 if target_location is not null and line.warehouse_id<>target_warehouse then raise exception 'Location does not belong to warehouse'; end if;
 if not exists(select 1 from public.inventory_items i where i.id=target_inventory_item and i.active and (i.material_id is null or line.material_id is null or i.material_id=line.material_id)) then raise exception 'Inventory item does not match receipt material'; end if;
 effective_cost:=round((line.unit_price-(line.discount_amount/nullif(line.quantity,0))),4);
 insert into public.inventory_movements(movement_type,inventory_item_id,warehouse_id,location_id,quantity_delta,unit_cost,goods_receipt_item_id,posted_by,metadata) values('receipt',target_inventory_item,target_warehouse,target_location,line.accepted_quantity,effective_cost,target_goods_receipt_item,actor,jsonb_build_object('source','procurement_receipt')) returning * into saved;
 return to_jsonb(saved);
end $function$;

CREATE OR REPLACE FUNCTION public.approve_supplier_invoice(payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
DECLARE
  po_id uuid;
  invoice_no text;
  existing public.supplier_invoices%rowtype;
BEGIN
  IF not private.procurement_allowed('invoice') THEN
    RAISE EXCEPTION USING errcode='42501', message='Active owner or manager role required';
  END IF;
  po_id := nullif(payload->>'purchase_order_id','')::uuid;
  invoice_no := btrim(coalesce(payload->>'invoice_number',''));
  IF po_id IS NULL THEN RAISE EXCEPTION USING errcode='22023', message='Purchase order is required'; END IF;
  IF invoice_no='' THEN RAISE EXCEPTION USING errcode='22023', message='Invoice number is required'; END IF;
  PERFORM 1 FROM public.purchase_orders WHERE id=po_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING errcode='P0002', message='Purchase order was not found'; END IF;
  SELECT * INTO existing FROM public.supplier_invoices
    WHERE purchase_order_id=po_id AND btrim(coalesce(invoice_number,''))=invoice_no
      AND status NOT IN ('cancelled','reversed','rejected')
    ORDER BY created_at DESC LIMIT 1;
  IF FOUND THEN RETURN to_jsonb(existing) || jsonb_build_object('idempotent_replay',true); END IF;
  RETURN public.approve_supplier_invoice_impl_20260907(payload);
END
$function$;

CREATE OR REPLACE FUNCTION public.approve_supplier_invoice_impl_20260907(payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  actor uuid:=auth.uid();
  inv public.supplier_invoices%rowtype;
  item jsonb;
  line_id uuid;
  entry jsonb;
  po public.purchase_orders%rowtype;
  po_item public.purchase_order_items%rowtype;
  received numeric;
  line_total_value numeric;
  base_line_total numeric;
  qty_variance boolean:=false;
  price_variance boolean:=false;
  effective_base_currency text;
  effective_rate numeric;
  effective_rate_date date;
begin
  if not private.procurement_allowed('invoice') then raise exception 'Owner or manager role required'; end if;

  select * into po from public.purchase_orders where id=(payload->>'purchase_order_id')::uuid for update;
  if not found or po.status not in('fully_received','partially_received') then raise exception 'Received purchase order required'; end if;

  effective_base_currency:=nullif(po.base_currency,'');
  effective_rate:=po.exchange_rate;
  effective_rate_date:=po.rate_date;
  if effective_base_currency is null or effective_rate is null or effective_rate_date is null then
    raise exception 'Purchase order currency contract is incomplete; repair metadata explicitly before invoice approval';
  end if;
  if effective_rate<=0 then raise exception 'A positive exchange rate is required before invoice approval'; end if;
  if po.currency=effective_base_currency and effective_rate<>1 then raise exception 'Exchange rate must equal 1 when document and base currencies match'; end if;

  insert into public.supplier_invoices(
    invoice_number,supplier_id,purchase_order_id,project_id,invoice_date,due_date,
    currency,base_currency,exchange_rate,rate_date,base_total_amount,status,notes,created_by
  ) values(
    payload->>'invoice_number',po.supplier_id,po.id,po.project_id,(payload->>'invoice_date')::date,
    nullif(payload->>'due_date','')::date,po.currency,effective_base_currency,effective_rate,effective_rate_date,
    0,'submitted',payload->>'notes',actor
  ) returning * into inv;

  for item in select * from jsonb_array_elements(coalesce(payload->'items','[]'::jsonb)) loop
    select * into po_item from public.purchase_order_items
    where id=(item->>'purchase_order_item_id')::uuid and purchase_order_id=po.id;
    if not found then raise exception 'Invoice line purchase order mismatch'; end if;

    select coalesce(sum(gri.accepted_quantity),0) into received
    from public.goods_receipt_items gri
    join public.goods_receipts gr on gr.id=gri.goods_receipt_id
    where gr.purchase_order_id=po.id and gr.status='confirmed' and gri.purchase_order_item_id=po_item.id;

    if (item->>'quantity')::numeric>received then qty_variance:=true; end if;
    if (item->>'unit_price')::numeric<>po_item.unit_price then price_variance:=true; end if;

    line_total_value:=round(
      ((item->>'quantity')::numeric*(item->>'unit_price')::numeric)
      -coalesce((item->>'discount_amount')::numeric,0)
      +coalesce((item->>'tax_amount')::numeric,0),2
    );
    if line_total_value<0 then raise exception 'Invoice line total cannot be negative'; end if;
    base_line_total:=round(line_total_value*effective_rate,2);

    insert into public.supplier_invoice_lines(
      supplier_invoice_id,purchase_order_item_id,goods_receipt_item_id,description,quantity,unit_price,
      discount_amount,tax_amount,budget_item_id,milestone_id,cost_center_reference
    ) values(
      inv.id,po_item.id,nullif(item->>'goods_receipt_item_id','')::uuid,item->>'description',
      (item->>'quantity')::numeric,(item->>'unit_price')::numeric,
      coalesce((item->>'discount_amount')::numeric,0),coalesce((item->>'tax_amount')::numeric,0),
      coalesce(nullif(item->>'budget_item_id','')::uuid,po_item.budget_item_id),
      coalesce(nullif(item->>'milestone_id','')::uuid,po_item.milestone_id),
      coalesce(item->>'cost_center_reference',po_item.cost_center_reference)
    ) returning id into line_id;

    if po.project_id is not null then
      entry:=public.save_project_actual_cost(jsonb_build_object(
        'project_id',po.project_id,'cost_category','purchase_invoice','source_type','purchase_invoice_line',
        'source_id',line_id,'source_line_reference','main','source_revision',1,
        'source_reference_key','purchase_invoice_line:'||line_id::text||':main:1',
        'description',item->>'description','quantity',1,'unit','سطر فاتورة','unit_cost',base_line_total,
        'cost_date',(payload->>'invoice_date')::date,
        'budget_item_id',coalesce(nullif(item->>'budget_item_id','')::uuid,po_item.budget_item_id),
        'milestone_id',coalesce(nullif(item->>'milestone_id','')::uuid,po_item.milestone_id),
        'metadata',jsonb_build_object(
          'supplier_invoice_id',inv.id,'po_item_id',po_item.id,'document_amount',line_total_value,
          'document_currency',po.currency,'base_amount',base_line_total,'base_currency',effective_base_currency,
          'exchange_rate',effective_rate,'rate_date',effective_rate_date
        )
      ));
      perform public.submit_project_actual_cost((entry->>'id')::uuid);
      perform public.approve_project_actual_cost((entry->>'id')::uuid);
      update public.supplier_invoice_lines set actual_cost_entry_id=(entry->>'id')::uuid where id=line_id;
    end if;
  end loop;

  if not exists(select 1 from public.supplier_invoice_lines where supplier_invoice_id=inv.id) then
    raise exception 'Invoice lines required';
  end if;

  update public.supplier_invoices s
  set subtotal=x.subtotal,
      discount_amount=x.discount_amount,
      tax_amount=x.tax_amount,
      total_amount=x.total_amount,
      base_total_amount=round(x.total_amount*effective_rate,2),
      status='approved',
      match_status=case
        when qty_variance and price_variance then 'both_variance'
        when qty_variance then 'quantity_variance'
        when price_variance then 'price_variance'
        else 'matched'
      end,
      approved_by=actor,approved_at=now(),updated_at=now()
  from(
    select coalesce(sum(quantity*unit_price),0) subtotal,
           coalesce(sum(discount_amount),0) discount_amount,
           coalesce(sum(tax_amount),0) tax_amount,
           coalesce(sum(line_total),0) total_amount
    from public.supplier_invoice_lines where supplier_invoice_id=inv.id
  ) x
  where s.id=inv.id
  returning s.* into inv;

  update public.purchase_orders set status='invoiced',updated_at=now() where id=po.id;
  return to_jsonb(inv);
end
$function$;

CREATE OR REPLACE FUNCTION public.get_procurement_workspace_v2(target_project uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare role_name text:=public.current_identity_role();
begin
 if auth.uid() is null or not public.is_current_profile_active() or role_name not in ('owner','manager','accountant') then raise exception using errcode='42501',message='Procurement access required'; end if;
 if target_project is not null and not private.project_can_view(target_project) then raise exception using errcode='42501',message='Project access denied'; end if;
 return jsonb_build_object(
  'requests',coalesce((select jsonb_agg(to_jsonb(r) order by r.created_at desc) from public.purchase_requests r where target_project is null or r.project_id=target_project),'[]'::jsonb),
  'request_items',coalesce((select jsonb_agg(to_jsonb(i) order by i.purchase_request_id,i.sequence) from public.purchase_request_items i join public.purchase_requests r on r.id=i.purchase_request_id where target_project is null or r.project_id=target_project),'[]'::jsonb),
  'request_history',coalesce((select jsonb_agg(to_jsonb(h) order by h.changed_at desc) from public.purchase_request_status_history h join public.purchase_requests r on r.id=h.purchase_request_id where target_project is null or r.project_id=target_project),'[]'::jsonb),
  'quotes',coalesce((select jsonb_agg(to_jsonb(q) order by q.created_at desc) from public.supplier_quotes q join public.purchase_requests r on r.id=q.purchase_request_id where target_project is null or r.project_id=target_project),'[]'::jsonb),
  'quote_items',coalesce((select jsonb_agg(to_jsonb(i)) from public.supplier_quote_items i join public.supplier_quotes q on q.id=i.supplier_quote_id join public.purchase_requests r on r.id=q.purchase_request_id where target_project is null or r.project_id=target_project),'[]'::jsonb),
  'orders',coalesce((select jsonb_agg(to_jsonb(o) order by o.created_at desc) from public.purchase_orders o where target_project is null or o.project_id=target_project),'[]'::jsonb),
  'order_items',coalesce((select jsonb_agg(to_jsonb(i) order by i.purchase_order_id,i.sequence) from public.purchase_order_items i join public.purchase_orders o on o.id=i.purchase_order_id where target_project is null or o.project_id=target_project),'[]'::jsonb),
  'order_audit',coalesce((select jsonb_agg(to_jsonb(a) order by a.created_at desc) from public.audit_log a join public.purchase_orders o on o.id::text=a.record_id where a.table_name='purchase_orders' and (target_project is null or o.project_id=target_project)),'[]'::jsonb),
  'receipts',coalesce((select jsonb_agg(to_jsonb(g) order by g.created_at desc) from public.goods_receipts g join public.purchase_orders o on o.id=g.purchase_order_id where target_project is null or o.project_id=target_project),'[]'::jsonb),
  'receipt_items',coalesce((select jsonb_agg(to_jsonb(i)) from public.goods_receipt_items i join public.goods_receipts g on g.id=i.goods_receipt_id join public.purchase_orders o on o.id=g.purchase_order_id where target_project is null or o.project_id=target_project),'[]'::jsonb),
  'invoices',coalesce((select jsonb_agg(to_jsonb(i) order by i.created_at desc) from public.supplier_invoices i where target_project is null or i.project_id=target_project),'[]'::jsonb),
  'invoice_lines',coalesce((select jsonb_agg(to_jsonb(l)) from public.supplier_invoice_lines l join public.supplier_invoices i on i.id=l.supplier_invoice_id where target_project is null or i.project_id=target_project),'[]'::jsonb),
  'capabilities',private.procurement_permissions_for(auth.uid())
 );
end
$function$;

CREATE OR REPLACE FUNCTION public.get_procurement_workflow_policy()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare p private.procurement_policy_versions%rowtype; role_name text:=public.current_identity_role();
begin
 if auth.uid() is null or not public.is_current_profile_active() or coalesce(role_name,'') not in ('owner','manager','accountant','production') then raise exception using errcode='42501',message='Procurement access required';end if;
 select * into p from private.procurement_policy_versions order by version_no desc limit 1;
 return jsonb_build_object('version_no',p.version_no,'mode',p.mode,'max_order_amount',p.max_order_amount,'allow_manager',p.allow_manager,'currency',p.currency,'current_currency',private.current_base_currency(),'can_configure',role_name='owner','can_quick',private.procurement_allowed('request') and private.procurement_allowed('submit_request') and private.procurement_allowed('approve_request') and private.procurement_allowed('order') and private.procurement_allowed('approve_order') and p.mode='quick' and p.currency=private.current_base_currency() and (role_name='owner' or (role_name='manager' and p.allow_manager)), 'request_merge_limit',p.request_merge_limit,'request_merge_manager',p.request_merge_manager,'order_merge_limit',p.order_merge_limit,'order_merge_manager',p.order_merge_manager,'can_merge_request',private.procurement_allowed('submit_request') and private.procurement_allowed('approve_request') and p.request_merge_limit>0 and p.currency=private.current_base_currency() and (role_name='owner' or (role_name='manager' and p.request_merge_manager)),'can_merge_order',private.procurement_allowed('order') and private.procurement_allowed('approve_order') and p.order_merge_limit>0 and p.currency=private.current_base_currency() and (role_name='owner' or (role_name='manager' and p.order_merge_manager)), 'history',case when role_name='owner' then (select coalesce(jsonb_agg(to_jsonb(v) order by v.version_no desc),'[]'::jsonb) from private.procurement_policy_versions v) else '[]'::jsonb end);
end $function$;

CREATE OR REPLACE FUNCTION public.create_quick_purchase_order(payload jsonb, expected_policy_version bigint, command_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare policy private.procurement_policy_versions%rowtype; cmd private.procurement_quick_commands%rowtype; actor uuid:=auth.uid();role_name text:=public.current_identity_role(); pid uuid:=nullif(payload->>'project_id','')::uuid; supplier uuid:=nullif(payload->>'supplier_id','')::uuid; req uuid; po public.purchase_orders%rowtype; line jsonb; mat public.materials%rowtype; qty numeric;price numeric;tax_pct numeric; net numeric; vat numeric; total numeric:=0; subtotal numeric:=0; tax_total numeric:=0; seq integer:=0; req_lines jsonb:='[]'::jsonb; normalized jsonb:='[]'::jsonb; budget_id uuid; req_result jsonb; base_currency text:=private.current_base_currency(); r public.purchase_request_items%rowtype; bid uuid;
begin
 if not (private.procurement_allowed('request') and private.procurement_allowed('submit_request') and private.procurement_allowed('approve_request') and private.procurement_allowed('order') and private.procurement_allowed('approve_order')) then raise exception using errcode='42501',message='Required procurement operations not permitted';end if;

 if actor is null or not public.is_current_profile_active() or coalesce(role_name,'') not in ('owner','manager') then raise exception using errcode='42501',message='Quick purchase access denied';end if;
 if command_id is null or expected_policy_version is null then raise exception 'Quick purchase command required';end if;
 perform pg_catalog.pg_advisory_xact_lock(913406,1);
 select * into cmd from private.procurement_quick_commands c where c.command_id=$3;
 if found then
   if cmd.actor_id=actor and cmd.payload=payload and cmd.policy_version=expected_policy_version then return (select to_jsonb(o)||jsonb_build_object('idempotent_replay',true) from public.purchase_orders o where o.id=cmd.order_id);end if;
   raise exception 'Quick purchase command already used';
 end if;
 select * into policy from private.procurement_policy_versions order by version_no desc limit 1;
 if policy.version_no<>expected_policy_version then raise exception 'Procurement policy changed; refresh';end if;
 if policy.mode<>'quick' or (role_name='manager' and not policy.allow_manager) then raise exception using errcode='42501',message='Quick purchase disabled for this role';end if;
 if policy.currency<>base_currency then raise exception 'Procurement policy currency changed; refresh policy';end if;
 if payload->>'currency' is distinct from base_currency then raise exception 'Quick purchase requires base currency';end if;
 if length(btrim(coalesce(payload->>'display_name',''))) not between 3 and 200 or length(btrim(coalesce(payload->>'reason',''))) not between 3 and 2000 or supplier is null or jsonb_typeof(payload->'items') is distinct from 'array' then raise exception 'Quick purchase details required';end if;
 if jsonb_array_length(payload->'items') not between 1 and 50 then raise exception 'Quick purchase details required';end if;
 if not exists(select 1 from public.suppliers s where s.id=supplier and s.archived_at is null) then raise exception 'Active supplier required';end if;
 if pid is not null then
   perform 1 from public.projects p where p.id=pid and p.lifecycle='active' for update;
   if not found then raise exception 'Active project required';end if;
   select id into bid from public.project_budget_versions where project_id=pid and status='approved' order by version_number desc limit 1;
   if bid is null then raise exception 'Quick purchase requires approved project budget';end if;
 end if;
 for line in select value from jsonb_array_elements(payload->'items') loop
   seq:=seq+1;
   select * into mat from public.materials where id=nullif(line->>'material_id','')::uuid and active;
   if not found or not exists(select 1 from public.inventory_items i where i.material_id=mat.id and i.active) then raise exception 'Quick purchase requires active stock material';end if;
   qty:=(line->>'quantity')::numeric;price:=(line->>'unit_price')::numeric;tax_pct:=(line->>'tax_rate')::numeric;budget_id:=nullif(line->>'budget_item_id','')::uuid;
   if qty is null or price is null or tax_pct is null or qty::text in ('NaN','Infinity','-Infinity') or price::text in ('NaN','Infinity','-Infinity') or tax_pct::text in ('NaN','Infinity','-Infinity') or qty<=0 or price<=0 or qty>1000000000 or price>1000000000 or qty<>round(qty,4) or price<>round(price,4) or tax_pct<0 or tax_pct>100 or tax_pct<>round(tax_pct,4) then raise exception 'Invalid quick purchase quantity or price';end if;
   if pid is not null and (budget_id is null or not exists(select 1 from public.project_budget_items i where i.id=budget_id and i.budget_version_id=bid and btrim(i.unit)=btrim(mat.unit))) then raise exception 'Quick purchase requires matching approved budget item and unit';end if;
   if pid is null and budget_id is not null then raise exception 'Quick purchase budget item requires project';end if;
   net:=round(qty*price,2);vat:=round(qty*price*tax_pct/100,2);
   if net<=0 then raise exception 'Invalid quick purchase quantity or price';end if;
   subtotal:=subtotal+net;tax_total:=tax_total+vat;total:=total+net+vat;
   req_lines:=req_lines||jsonb_build_array(jsonb_build_object('material_id',mat.id,'description',mat.name,'quantity',qty,'unit',mat.unit,'estimated_unit_cost',price,'budget_item_id',budget_id,'sequence',seq));
   normalized:=normalized||jsonb_build_array(jsonb_build_object('sequence',seq,'unit_price',price,'tax_amount',vat));
 end loop;
 if total>policy.max_order_amount then raise exception 'Quick purchase exceeds policy limit';end if;
 req_result:=public.save_purchase_request_v2(jsonb_build_object('display_name',btrim(payload->>'display_name'),'project_id',pid,'priority','normal','justification','شراء مباشر: '||btrim(payload->>'reason'),'items',req_lines));
 req:=(req_result->>'id')::uuid;
 perform public.submit_purchase_request(req);
 if jsonb_array_length(private.purchase_request_budget_variances(req))>0 then raise exception 'Quick purchase budget exception requires standard workflow';end if;
 perform public.decide_purchase_request(req,true,null);
 insert into public.purchase_orders(id,purchase_request_id,selected_quote_id,supplier_id,project_id,currency,base_currency,exchange_rate,rate_date,base_total_amount,status,subtotal,tax_amount,total_amount,discount_amount,created_by,display_name,notes)
 values(command_id,req,null,supplier,pid,base_currency,base_currency,1,current_date,total,'draft',subtotal,tax_total,total,0,actor,btrim(payload->>'display_name'),'شراء مباشر دون عرض مورد منفصل: '||btrim(payload->>'reason')) returning * into po;
 for r in select * from public.purchase_request_items where purchase_request_id=req order by sequence loop
   select value into line from jsonb_array_elements(normalized) where (value->>'sequence')::integer=r.sequence;
   insert into public.purchase_order_items(purchase_order_id,purchase_request_item_id,material_id,description,quantity,unit,unit_price,discount_amount,tax_amount,budget_item_id,sequence)
   values(po.id,r.id,r.material_id,r.description,r.quantity,r.unit,(line->>'unit_price')::numeric,0,(line->>'tax_amount')::numeric,r.budget_item_id,r.sequence);
 end loop;
 if (select sum(line_total) from public.purchase_order_items where purchase_order_id=po.id)<>total then raise exception 'Quick purchase total mismatch';end if;
 perform public.approve_purchase_order(po.id);
 update public.purchase_requests set status='converted',converted_at=now(),updated_at=now() where id=req;
 insert into private.procurement_quick_commands(command_id,order_id,request_id,policy_version,actor_id,payload) values(command_id,po.id,req,policy.version_no,actor,payload);
 select * into po from public.purchase_orders where id=po.id;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata) values('purchase_orders',po.id::text,'quick_purchase_approved',actor,to_jsonb(po),jsonb_build_object('policy_version',policy.version_no,'limit',policy.max_order_amount,'reason',btrim(payload->>'reason'),'request_id',req,'supplier_quote_required',false,'approval','authorized_same_actor'));
 return to_jsonb(po);
end $function$;

CREATE OR REPLACE FUNCTION public.submit_and_approve_purchase_request(target_request uuid, expected_policy_version bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare p private.procurement_policy_versions%rowtype;r public.purchase_requests%rowtype;actor uuid:=auth.uid();role_name text:=public.current_identity_role();amount numeric;result jsonb;
begin
 if not (private.procurement_allowed('submit_request') and private.procurement_allowed('approve_request')) then raise exception using errcode='42501',message='Required procurement operations not permitted';end if;

 if actor is null or not public.is_current_profile_active() or coalesce(role_name,'') not in ('owner','manager') then raise exception using errcode='42501',message='Procurement stage approval denied';end if;
 perform pg_catalog.pg_advisory_xact_lock(913406,1);
 select * into p from private.procurement_policy_versions order by version_no desc limit 1;
 if p.version_no is distinct from expected_policy_version then raise exception 'Procurement policy changed; refresh';end if;
 if p.request_merge_limit<=0 or p.currency<>private.current_base_currency() or (role_name='manager' and not p.request_merge_manager) then raise exception 'Combined request approval disabled for this role';end if;
 select * into r from public.purchase_requests where id=target_request for update;
 if not found or r.status<>'draft' then raise exception 'Draft request required';end if;
 if r.project_id is not null then raise exception 'Project procurement requires separate approval';end if;
 select coalesce(sum(i.estimated_total),0) into amount from public.purchase_request_items i where i.purchase_request_id=r.id;
 if amount<=0 or amount>p.request_merge_limit or exists(select 1 from public.purchase_request_items i where i.purchase_request_id=r.id and coalesce(i.estimated_unit_cost,0)<=0) then raise exception 'Request estimate exceeds stage limit or contains unpriced items';end if;
 perform public.submit_purchase_request(r.id);
 result:=public.decide_purchase_request(r.id,true,null);
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata) values('purchase_requests',r.id::text,'purchase_request_combined_approval',actor,result,jsonb_build_object('policy_version',p.version_no,'limit',p.request_merge_limit,'estimated_net',amount,'approval','authorized_same_actor'));
 return result;
end $function$;

CREATE OR REPLACE FUNCTION public.create_and_approve_purchase_order(target_quote uuid, order_display_name text, expected_policy_version bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare p private.procurement_policy_versions%rowtype;q public.supplier_quotes%rowtype;r public.purchase_requests%rowtype;actor uuid:=auth.uid();role_name text:=public.current_identity_role();draft jsonb;result jsonb;amount numeric;
begin
 if not (private.procurement_allowed('order') and private.procurement_allowed('approve_order')) then raise exception using errcode='42501',message='Required procurement operations not permitted';end if;

 if actor is null or not public.is_current_profile_active() or coalesce(role_name,'') not in ('owner','manager') then raise exception using errcode='42501',message='Procurement stage approval denied';end if;
 perform pg_catalog.pg_advisory_xact_lock(913406,1);
 select * into p from private.procurement_policy_versions order by version_no desc limit 1;
 if p.version_no is distinct from expected_policy_version then raise exception 'Procurement policy changed; refresh';end if;
 if p.order_merge_limit<=0 or p.currency<>private.current_base_currency() or (role_name='manager' and not p.order_merge_manager) then raise exception 'Combined order approval disabled for this role';end if;
 select * into q from public.supplier_quotes where id=target_quote for update;
 if not found or q.status not in ('received','selected') then raise exception 'Received quote required';end if;
 select * into r from public.purchase_requests where id=q.purchase_request_id for update;
 if not found or r.status<>'approved' then raise exception 'Approved request required';end if;
 if r.project_id is not null then raise exception 'Project procurement requires separate approval';end if;
 if q.currency<>p.currency or q.base_currency<>p.currency or q.exchange_rate<>1 then raise exception 'Combined approval requires base currency';end if;
 if not exists(select 1 from public.suppliers s where s.id=q.supplier_id and s.archived_at is null) then raise exception 'Active supplier required';end if;
 draft:=public.create_purchase_order_draft_from_quote(target_quote,order_display_name);
 amount:=(draft->>'total_amount')::numeric;
 if amount<=0 or amount>p.order_merge_limit then raise exception 'Purchase order exceeds stage approval limit';end if;
 result:=public.approve_purchase_order((draft->>'id')::uuid);
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata) values('purchase_orders',result->>'id','purchase_order_combined_approval',actor,result,jsonb_build_object('policy_version',p.version_no,'limit',p.order_merge_limit,'gross_amount',amount,'approval','authorized_same_actor'));
 return result;
end $function$;

-- Obsolete direct approval endpoint bypassed the policy. Keep definition for history, remove client access.
revoke execute on function public.create_purchase_order_from_quote(uuid) from public,anon,authenticated;
