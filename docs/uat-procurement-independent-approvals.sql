begin;
alter table private.procurement_policy_versions
 add column if not exists request_merge_limit numeric(18,2) not null default 0 check(request_merge_limit>=0),
 add column if not exists request_merge_manager boolean not null default false,
 add column if not exists order_merge_limit numeric(18,2) not null default 0 check(order_merge_limit>=0),
 add column if not exists order_merge_manager boolean not null default false;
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
 return jsonb_build_object('version_no',p.version_no,'mode',p.mode,'max_order_amount',p.max_order_amount,'allow_manager',p.allow_manager,'currency',p.currency,'current_currency',private.current_base_currency(),'can_configure',role_name='owner','can_quick',p.mode='quick' and p.currency=private.current_base_currency() and (role_name='owner' or (role_name='manager' and p.allow_manager)), 'request_merge_limit',p.request_merge_limit,'request_merge_manager',p.request_merge_manager,'order_merge_limit',p.order_merge_limit,'order_merge_manager',p.order_merge_manager,'can_merge_request',p.request_merge_limit>0 and p.currency=private.current_base_currency() and (role_name='owner' or (role_name='manager' and p.request_merge_manager)),'can_merge_order',p.order_merge_limit>0 and p.currency=private.current_base_currency() and (role_name='owner' or (role_name='manager' and p.order_merge_manager)), 'history',case when role_name='owner' then (select coalesce(jsonb_agg(to_jsonb(v) order by v.version_no desc),'[]'::jsonb) from private.procurement_policy_versions v) else '[]'::jsonb end);
end $function$;
CREATE OR REPLACE FUNCTION public.save_procurement_workflow_policy_v2(expected_version bigint, new_mode text, max_amount numeric, manager_allowed boolean, change_reason text, request_limit numeric, request_manager boolean, order_limit numeric, order_manager boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare old_policy private.procurement_policy_versions%rowtype; new_policy private.procurement_policy_versions%rowtype;actor uuid:=auth.uid();
begin
 if actor is null or not public.is_current_profile_active() or public.current_identity_role() is distinct from 'owner' then raise exception using errcode='42501',message='Owner only procurement policy';end if;
 if new_mode is null or new_mode not in ('standard','quick') or max_amount is null or max_amount::text in ('NaN','Infinity','-Infinity') or max_amount<0 or max_amount<>round(max_amount,2) or max_amount>999999999999 or manager_allowed is null or length(btrim(coalesce(change_reason,''))) not between 5 and 2000 or (new_mode='standard' and (max_amount<>0 or manager_allowed)) or (new_mode='quick' and max_amount<=0) then raise exception 'Invalid procurement policy settings';end if;
 if request_limit is null or order_limit is null or request_manager is null or order_manager is null or request_limit::text in ('NaN','Infinity','-Infinity') or order_limit::text in ('NaN','Infinity','-Infinity') or request_limit<0 or order_limit<0 or request_limit>999999999999 or order_limit>999999999999 or request_limit<>round(request_limit,2) or order_limit<>round(order_limit,2) or (request_limit=0 and request_manager) or (order_limit=0 and order_manager) then raise exception 'Invalid stage approval settings';end if;
 perform pg_catalog.pg_advisory_xact_lock(913406,1);
 select * into old_policy from private.procurement_policy_versions order by version_no desc limit 1;
 if old_policy.version_no is distinct from expected_version then raise exception 'Procurement policy changed; refresh';end if;
 if old_policy.mode=new_mode and old_policy.max_order_amount=max_amount and old_policy.allow_manager=manager_allowed and old_policy.currency=private.current_base_currency() and old_policy.request_merge_limit=request_limit and old_policy.request_merge_manager=request_manager and old_policy.order_merge_limit=order_limit and old_policy.order_merge_manager=order_manager then return public.get_procurement_workflow_policy();end if;
 insert into private.procurement_policy_versions(version_no,mode,max_order_amount,allow_manager,currency,reason,changed_by,request_merge_limit,request_merge_manager,order_merge_limit,order_merge_manager)
 values(old_policy.version_no+1,new_mode,max_amount,manager_allowed,private.current_base_currency(),btrim(change_reason),actor,request_limit,request_manager,order_limit,order_manager) returning * into new_policy;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data,metadata)
 values('procurement_policy_versions',new_policy.version_no::text,'procurement_policy_changed',actor,to_jsonb(old_policy),to_jsonb(new_policy),jsonb_build_object('source','procurement_workflow_policy'));
 return public.get_procurement_workflow_policy();
end $function$;
create or replace function public.save_procurement_workflow_policy(expected_version bigint,new_mode text,max_amount numeric,manager_allowed boolean,change_reason text)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare p private.procurement_policy_versions%rowtype;
begin
 if auth.uid() is null or not public.is_current_profile_active() or public.current_identity_role() is distinct from 'owner' then raise exception using errcode='42501',message='Owner only procurement policy';end if;
 perform pg_catalog.pg_advisory_xact_lock(913406,1);
 select * into p from private.procurement_policy_versions order by version_no desc limit 1;
 return public.save_procurement_workflow_policy_v2(expected_version,new_mode,max_amount,manager_allowed,change_reason,p.request_merge_limit,p.request_merge_manager,p.order_merge_limit,p.order_merge_manager);
end $fn$;
-- Explicit combined actions only: ordinary manual approval paths remain available.
create or replace function public.submit_and_approve_purchase_request(target_request uuid,expected_policy_version bigint)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare p private.procurement_policy_versions%rowtype;r public.purchase_requests%rowtype;actor uuid:=auth.uid();role_name text:=public.current_identity_role();amount numeric;result jsonb;
begin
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
end $fn$;
create or replace function public.create_and_approve_purchase_order(target_quote uuid,order_display_name text,expected_policy_version bigint)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare p private.procurement_policy_versions%rowtype;q public.supplier_quotes%rowtype;r public.purchase_requests%rowtype;actor uuid:=auth.uid();role_name text:=public.current_identity_role();draft jsonb;result jsonb;amount numeric;
begin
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
end $fn$;
revoke all on function public.save_procurement_workflow_policy_v2(bigint,text,numeric,boolean,text,numeric,boolean,numeric,boolean),public.submit_and_approve_purchase_request(uuid,bigint),public.create_and_approve_purchase_order(uuid,text,bigint) from public,anon;
grant execute on function public.save_procurement_workflow_policy_v2(bigint,text,numeric,boolean,text,numeric,boolean,numeric,boolean),public.submit_and_approve_purchase_request(uuid,bigint),public.create_and_approve_purchase_order(uuid,text,bigint) to authenticated;
commit;