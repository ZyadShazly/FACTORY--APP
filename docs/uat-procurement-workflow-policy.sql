begin;
create table private.procurement_policy_versions(
 version_no bigint primary key,
 mode text not null check(mode in ('standard','quick')),
 max_order_amount numeric(18,2) not null check(max_order_amount>=0),
 allow_manager boolean not null,
 currency text not null,
 reason text not null,
 changed_by uuid references public.profiles(id),
 changed_at timestamptz not null default now(),
 check((mode='standard' and max_order_amount=0 and not allow_manager) or (mode='quick' and max_order_amount>0))
);
insert into private.procurement_policy_versions(version_no,mode,max_order_amount,allow_manager,currency,reason)
values(1,'standard',0,false,private.current_base_currency(),'Initial policy: existing procurement workflow unchanged');
create table private.procurement_quick_commands(
 command_id uuid primary key,
 order_id uuid not null unique references public.purchase_orders(id) on delete restrict,
 request_id uuid not null unique references public.purchase_requests(id) on delete restrict,
 policy_version bigint not null references private.procurement_policy_versions(version_no),
 actor_id uuid not null references public.profiles(id),
 payload jsonb not null,
 created_at timestamptz not null default now()
);
alter table private.procurement_policy_versions enable row level security;
alter table private.procurement_quick_commands enable row level security;
revoke all on private.procurement_policy_versions,private.procurement_quick_commands from public,anon,authenticated;
create function public.get_procurement_workflow_policy()
returns jsonb language plpgsql stable security definer set search_path to '' as $fn$
declare p private.procurement_policy_versions%rowtype; role_name text:=public.current_identity_role();
begin
 if auth.uid() is null or not public.is_current_profile_active() or coalesce(role_name,'') not in ('owner','manager','accountant','production') then raise exception using errcode='42501',message='Procurement access required';end if;
 select * into p from private.procurement_policy_versions order by version_no desc limit 1;
 return jsonb_build_object('version_no',p.version_no,'mode',p.mode,'max_order_amount',p.max_order_amount,'allow_manager',p.allow_manager,'currency',p.currency,'current_currency',private.current_base_currency(),'can_configure',role_name='owner','can_quick',p.mode='quick' and p.currency=private.current_base_currency() and (role_name='owner' or (role_name='manager' and p.allow_manager)), 'history',case when role_name='owner' then (select coalesce(jsonb_agg(to_jsonb(v) order by v.version_no desc),'[]'::jsonb) from private.procurement_policy_versions v) else '[]'::jsonb end);
end $fn$;
create function public.save_procurement_workflow_policy(expected_version bigint,new_mode text,max_amount numeric,manager_allowed boolean,change_reason text)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare old_policy private.procurement_policy_versions%rowtype; new_policy private.procurement_policy_versions%rowtype;actor uuid:=auth.uid();
begin
 if actor is null or not public.is_current_profile_active() or public.current_identity_role() is distinct from 'owner' then raise exception using errcode='42501',message='Owner only procurement policy';end if;
 if new_mode is null or new_mode not in ('standard','quick') or max_amount is null or max_amount::text in ('NaN','Infinity','-Infinity') or max_amount<0 or max_amount<>round(max_amount,2) or max_amount>999999999999 or manager_allowed is null or length(btrim(coalesce(change_reason,''))) not between 5 and 2000 or (new_mode='standard' and (max_amount<>0 or manager_allowed)) or (new_mode='quick' and max_amount<=0) then raise exception 'Invalid procurement policy settings';end if;
 perform pg_catalog.pg_advisory_xact_lock(913406,1);
 select * into old_policy from private.procurement_policy_versions order by version_no desc limit 1;
 if old_policy.version_no is distinct from expected_version then raise exception 'Procurement policy changed; refresh';end if;
 if old_policy.mode=new_mode and old_policy.max_order_amount=max_amount and old_policy.allow_manager=manager_allowed and old_policy.currency=private.current_base_currency() then return public.get_procurement_workflow_policy();end if;
 insert into private.procurement_policy_versions(version_no,mode,max_order_amount,allow_manager,currency,reason,changed_by)
 values(old_policy.version_no+1,new_mode,max_amount,manager_allowed,private.current_base_currency(),btrim(change_reason),actor) returning * into new_policy;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data,metadata)
 values('procurement_policy_versions',new_policy.version_no::text,'procurement_policy_changed',actor,to_jsonb(old_policy),to_jsonb(new_policy),jsonb_build_object('source','procurement_workflow_policy'));
 return public.get_procurement_workflow_policy();
end $fn$;
create function public.create_quick_purchase_order(payload jsonb,expected_policy_version bigint,command_id uuid)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare policy private.procurement_policy_versions%rowtype; cmd private.procurement_quick_commands%rowtype; actor uuid:=auth.uid();role_name text:=public.current_identity_role(); pid uuid:=nullif(payload->>'project_id','')::uuid; supplier uuid:=nullif(payload->>'supplier_id','')::uuid; req uuid; po public.purchase_orders%rowtype; line jsonb; mat public.materials%rowtype; qty numeric;price numeric;tax_pct numeric; net numeric; vat numeric; total numeric:=0; subtotal numeric:=0; tax_total numeric:=0; seq integer:=0; req_lines jsonb:='[]'::jsonb; normalized jsonb:='[]'::jsonb; budget_id uuid; req_result jsonb; base_currency text:=private.current_base_currency(); r public.purchase_request_items%rowtype; bid uuid;
begin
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
end $fn$;
revoke all on function public.get_procurement_workflow_policy() from public,anon;
grant execute on function public.get_procurement_workflow_policy() to authenticated;
revoke all on function public.save_procurement_workflow_policy(bigint,text,numeric,boolean,text) from public,anon;
grant execute on function public.save_procurement_workflow_policy(bigint,text,numeric,boolean,text) to authenticated;
revoke all on function public.create_quick_purchase_order(jsonb,bigint,uuid) from public,anon;
grant execute on function public.create_quick_purchase_order(jsonb,bigint,uuid) to authenticated;
commit;