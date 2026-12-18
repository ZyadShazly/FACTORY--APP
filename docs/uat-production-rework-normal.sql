begin;
alter table public.production_operation_events drop constraint production_operation_events_event_type_check;
alter table public.production_operation_events add constraint production_operation_events_event_type_check check(event_type in ('assigned','started','paused','resumed','completed','quality_submitted','quality_approved','quality_rejected','rework_material_issued','rework_submitted','rework_approved','rework_rejected'));
create unique index production_rework_review_once on public.production_operation_events ((event_data->>'submission_id')) where event_type in ('rework_approved','rework_rejected');
create or replace function private.production_rework_context(target_operation uuid)
returns public.production_order_operations language plpgsql set search_path to '' as $fn$
declare o public.production_orders%rowtype; op public.production_order_operations%rowtype; oid uuid;
begin
 select production_order_id into oid from public.production_order_operations where id=target_operation;
 select * into o from public.production_orders where id=oid for update;
 if not found or o.project_id is not null or o.status<>'in_progress' then raise exception 'Open stock production order required for rework';end if;
 select * into op from public.production_order_operations where id=target_operation for update;
 if not found or op.status<>'completed' or op.quality_status<>'approved' or op.rework_quantity<=0 or op.rework_quantity>op.rejected_quantity or op.accepted_quantity+op.rejected_quantity<>o.qty then raise exception 'Quality-approved pending rework quantities required';end if;
 if exists(select 1 from public.production_order_operations x where x.production_order_id=o.id and x.sequence_no>op.sequence_no and x.status<>'skipped') then raise exception 'Rework currently supported only at final stock operation';end if;
 if exists(select 1 from public.production_order_operations x where x.production_order_id=o.id and x.id<>op.id and (x.status not in ('completed','skipped') or (x.status='completed' and x.quality_status<>'approved') or x.rework_quantity>0)) then raise exception 'Complete earlier operations and quality before rework';end if;
 return op;
end $fn$;
create or replace function private.production_rework_pending(target_operation uuid)
returns uuid language sql stable set search_path to '' as $fn$
 select e.id from public.production_operation_events e where e.operation_id=target_operation and e.event_type='rework_submitted' and not exists(select 1 from public.production_operation_events r where r.event_type in ('rework_approved','rework_rejected') and r.event_data->>'submission_id'=e.id::text) order by e.occurred_at,e.id limit 1
$fn$;
create or replace function public.submit_production_rework(target_operation uuid,recovered_quantity numeric,discarded_quantity numeric,actual_rework_minutes numeric,rework_reason text,command_id uuid)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare op public.production_order_operations%rowtype; old_event public.production_operation_events%rowtype; actor uuid:=auth.uid(); payload jsonb;
begin
 if actor is null or not private.can_operate_assigned_operation(target_operation) or not private.production_action_allowed('production_operation_update') then raise exception using errcode='42501',message='Rework operation access required';end if;
 if command_id is null or recovered_quantity is null or discarded_quantity is null or actual_rework_minutes is null or recovered_quantity::text in ('NaN','Infinity','-Infinity') or discarded_quantity::text in ('NaN','Infinity','-Infinity') or actual_rework_minutes::text in ('NaN','Infinity','-Infinity') or recovered_quantity<0 or discarded_quantity<0 or recovered_quantity+discarded_quantity<=0 or recovered_quantity<>round(recovered_quantity,4) or discarded_quantity<>round(discarded_quantity,4) or actual_rework_minutes<0 or actual_rework_minutes<>round(actual_rework_minutes,2) or nullif(btrim(rework_reason),'') is null then raise exception 'Valid rework quantities, time and reason required';end if;
 payload:=jsonb_build_object('recovered_quantity',recovered_quantity,'discarded_quantity',discarded_quantity,'actual_minutes',actual_rework_minutes,'cost_class','normal','reason',btrim(rework_reason));
 select * into old_event from public.production_operation_events where id=command_id;
 if found then if old_event.operation_id=target_operation and old_event.actor_id=actor and old_event.event_type='rework_submitted' and old_event.event_data=payload then return to_jsonb(old_event);end if;raise exception 'Rework command already used';end if;
 op:=private.production_rework_context(target_operation);
 if private.production_rework_pending(op.id) is not null then raise exception 'Review pending rework submission first';end if;
 if recovered_quantity+discarded_quantity>op.rework_quantity then raise exception 'Rework quantities exceed pending units';end if;
 insert into public.production_operation_events(id,operation_id,event_type,reason,event_data,actor_id) values(command_id,op.id,'rework_submitted',btrim(rework_reason),payload,actor) returning * into old_event;
 return to_jsonb(old_event);
end $fn$;
create or replace function public.review_production_rework(target_submission uuid,approve boolean,review_reason text)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare op public.production_order_operations%rowtype; ev public.production_operation_events%rowtype; previous public.production_operation_events%rowtype; actor uuid:=auth.uid(); recovered numeric; discarded numeric;
begin
 if actor is null or public.current_identity_role() not in ('owner','manager') or not private.production_action_allowed('production_complete') then raise exception using errcode='42501',message='Rework quality approval access required';end if;
 if approve is null or nullif(btrim(review_reason),'') is null then raise exception 'Rework review reason required';end if;
 select * into ev from public.production_operation_events where id=target_submission and event_type='rework_submitted';
 if not found then raise exception 'Pending rework submission required';end if;
 select * into previous from public.production_operation_events where event_type in ('rework_approved','rework_rejected') and event_data->>'submission_id'=ev.id::text;
 if found then if previous.event_type=(case when approve then 'rework_approved' else 'rework_rejected' end) then return to_jsonb(previous);end if;raise exception 'Rework review already decided';end if;
 op:=private.production_rework_context(ev.operation_id);
 if private.production_rework_pending(op.id) is distinct from ev.id then raise exception 'Pending rework submission required';end if;
 recovered:=(ev.event_data->>'recovered_quantity')::numeric;discarded:=(ev.event_data->>'discarded_quantity')::numeric;
 if recovered+discarded>op.rework_quantity then raise exception 'Rework quantities exceed pending units';end if;
 if approve then
   update public.production_order_operations set accepted_quantity=accepted_quantity+recovered,rejected_quantity=rejected_quantity-recovered,rework_quantity=rework_quantity-recovered-discarded where id=op.id returning * into op;
 end if;
 insert into public.production_operation_events(operation_id,event_type,reason,event_data,actor_id) values(op.id,case when approve then 'rework_approved' else 'rework_rejected' end,btrim(review_reason),jsonb_build_object('submission_id',ev.id,'recovered_quantity',recovered,'discarded_quantity',discarded,'accepted_after',op.accepted_quantity,'rejected_after',op.rejected_quantity,'pending_after',op.rework_quantity),actor) returning * into previous;
 return to_jsonb(previous);
end $fn$;
create or replace function public.issue_production_rework_material(target_operation uuid,target_requirement uuid,extra_quantity numeric,issue_reason text,command_id uuid)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare op public.production_order_operations%rowtype; req public.production_material_requirements%rowtype; ev public.production_operation_events%rowtype; actor uuid:=auth.uid(); result jsonb;
begin
 if actor is null or public.current_identity_role() not in ('owner','manager') or not private.production_action_allowed('production_material_issue') then raise exception using errcode='42501',message='Rework material issue access required';end if;
 if command_id is null or extra_quantity is null or extra_quantity::text in ('NaN','Infinity','-Infinity') or extra_quantity<=0 or extra_quantity<>round(extra_quantity,4) or nullif(btrim(issue_reason),'') is null then raise exception 'Valid additional rework quantity and reason required';end if;
 select * into ev from public.production_operation_events where id=command_id;
 if found then if ev.operation_id=target_operation and ev.actor_id=actor and ev.event_type='rework_material_issued' and ev.event_data->>'requirement_id'=target_requirement::text and (ev.event_data->>'quantity')::numeric=extra_quantity and ev.reason=btrim(issue_reason) then return to_jsonb(ev);end if;raise exception 'Rework command already used';end if;
 op:=private.production_rework_context(target_operation);
 if private.production_rework_pending(op.id) is not null then raise exception 'Review pending rework submission first';end if;
 if not private.accounting_source_event_in_scope(current_date) then raise exception 'Rework material issue requires accounting posting scope';end if;
 if exists(select 1 from public.production_material_requirements where production_order_id=op.production_order_id and issued_quantity<required_quantity) then raise exception 'Issue all original materials before additional rework materials';end if;
 select * into req from public.production_material_requirements where id=target_requirement and production_order_id=op.production_order_id for update;
 if not found then raise exception 'Existing order material requirement required';end if;
 update public.production_material_requirements set required_quantity=required_quantity+extra_quantity where id=req.id;
 result:=public.issue_production_material(req.id,extra_quantity,'Normal rework: '||btrim(issue_reason));
 insert into public.production_operation_events(id,operation_id,event_type,reason,event_data,actor_id) values(command_id,op.id,'rework_material_issued',btrim(issue_reason),jsonb_build_object('requirement_id',req.id,'quantity',extra_quantity,'issue_id',result->'issue'->>'id','movement_id',result->'inventory_movement'->>'id','cost_class','normal'),actor) returning * into ev;
 return to_jsonb(ev);
end $fn$;
revoke all on function public.submit_production_rework(uuid,numeric,numeric,numeric,text,uuid) from public,anon;
grant execute on function public.submit_production_rework(uuid,numeric,numeric,numeric,text,uuid) to authenticated;
revoke all on function public.review_production_rework(uuid,boolean,text) from public,anon;
grant execute on function public.review_production_rework(uuid,boolean,text) to authenticated;
revoke all on function public.issue_production_rework_material(uuid,uuid,numeric,text,uuid) from public,anon;
grant execute on function public.issue_production_rework_material(uuid,uuid,numeric,text,uuid) to authenticated;
revoke all on function private.production_rework_context(uuid),private.production_rework_pending(uuid) from public,anon,authenticated;
CREATE OR REPLACE FUNCTION public.record_production_operation_event(target_operation uuid, target_event text, event_reason text DEFAULT NULL::text, good_quantity numeric DEFAULT NULL::numeric, bad_quantity numeric DEFAULT NULL::numeric, rework_qty numeric DEFAULT NULL::numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid:=(select auth.uid());
  current_row record;
  saved public.production_order_operations%rowtype;
  paused_minutes numeric:=0;
begin
  if actor is null or not private.can_operate_assigned_operation(target_operation) then
    raise exception using errcode='42501',message='Assigned production operation access required';
  end if;
  if target_event not in ('start','pause','resume','complete','submit_quality') then
    raise exception 'Invalid production event';
  end if;
  select o.*,po.qty order_quantity,po.status order_status
  into current_row
  from public.production_order_operations o
  join public.production_orders po on po.id=o.production_order_id
  where o.id=target_operation
  for update of o,po;
  if not found or current_row.order_status not in ('released','in_progress') then
    raise exception 'Released or in-progress production order required';
  end if;

  if target_event='start' then
    if current_row.status<>'ready' or current_row.paused_at is not null then
      raise exception 'Ready operation required';
    end if;
    update public.production_order_operations
    set status='in_progress',started_at=coalesce(started_at,now())
    where id=target_operation returning * into saved;
    update public.production_orders
    set status='in_progress',started_at=coalesce(started_at,now())
    where id=current_row.production_order_id and status='released';
  elsif target_event='pause' then
    if current_row.status<>'in_progress' or current_row.paused_at is not null then
      raise exception 'Running operation required';
    end if;
    if btrim(coalesce(event_reason,''))='' then
      raise exception 'Pause reason required';
    end if;
    update public.production_order_operations
    set paused_at=now()
    where id=target_operation returning * into saved;
  elsif target_event='resume' then
    if current_row.status<>'in_progress' or current_row.paused_at is null then
      raise exception 'Paused operation required';
    end if;
    paused_minutes:=greatest(
      extract(epoch from (now()-current_row.paused_at))/60,0
    );
    update public.production_order_operations
    set paused_at=null,
        total_paused_minutes=total_paused_minutes+paused_minutes
    where id=target_operation returning * into saved;
  elsif target_event='complete' then
    if current_row.status<>'in_progress' or current_row.paused_at is not null then
      raise exception 'Running operation required';
    end if;
    if coalesce(good_quantity,-1)<0 or coalesce(bad_quantity,-1)<0
       or coalesce(rework_qty,-1)<0 then
      raise exception 'Valid production quantities required';
    end if;
    if good_quantity+bad_quantity<>current_row.order_quantity then
      raise exception 'Accepted and rejected quantities must equal production order quantity';
    end if;
    if rework_qty>0 and exists(select 1 from public.production_orders po where po.id=current_row.production_order_id and po.project_id is null) and exists(select 1 from public.production_order_operations op where op.production_order_id=current_row.production_order_id and op.sequence_no>current_row.sequence_no and op.status<>'skipped') then
      raise exception 'Rework currently supported only at final stock operation';
    end if;
    if rework_qty>bad_quantity then
      raise exception 'Rework quantity cannot exceed rejected quantity';
    end if;
    if (bad_quantity>0 or rework_qty>0)
       and btrim(coalesce(event_reason,''))='' then
      raise exception 'Rejection or rework reason required';
    end if;
    update public.production_order_operations
    set status='completed',
        completed_at=now(),
        actual_minutes=greatest(
          extract(epoch from (now()-coalesce(started_at,now())))/60
          -total_paused_minutes,0
        ),
        accepted_quantity=good_quantity,
        rejected_quantity=bad_quantity,
        rework_quantity=rework_qty,
        quality_status='awaiting_review',
        note=coalesce(nullif(btrim(event_reason),''),note)
    where id=target_operation returning * into saved;
  else
    if current_row.status<>'completed'
       or current_row.quality_status not in ('pending','rejected') then
      raise exception 'Completed operation requiring quality submission required';
    end if;
    update public.production_order_operations
    set quality_status='awaiting_review'
    where id=target_operation returning * into saved;
  end if;

  insert into public.production_operation_events(
    operation_id,event_type,reason,event_data,actor_id
  ) values(
    target_operation,
    case target_event
      when 'start' then 'started'
      when 'pause' then 'paused'
      when 'resume' then 'resumed'
      when 'complete' then 'completed'
      else 'quality_submitted'
    end,
    nullif(btrim(coalesce(event_reason,'')),''),
    jsonb_build_object(
      'accepted_quantity',good_quantity,
      'rejected_quantity',bad_quantity,
      'rework_quantity',rework_qty
    ),
    actor
  );
  return to_jsonb(saved);
end $function$;
CREATE OR REPLACE FUNCTION public.complete_production_order(target_order uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid:=(select auth.uid());
  saved public.production_orders%rowtype;
  product_row public.products%rowtype;
  output_item uuid;
  output_warehouse uuid;
  warehouse_count integer;
  actual_material_cost numeric:=0;
  output_unit_cost numeric:=0;
  receipt public.inventory_movements%rowtype;
begin
  if not private.production_action_allowed('production_complete') then
    raise exception using errcode='42501',message='Production completion access required';
  end if;

  select * into saved
  from public.production_orders
  where id=target_order
  for update;

  if not found then raise exception 'Production order not found'; end if;
  if saved.status='completed' then return to_jsonb(saved); end if;
  if saved.status<>'in_progress' then
    raise exception 'In-progress production order required';
  end if;

  if exists(
    select 1 from public.production_material_requirements
    where production_order_id=target_order
      and issued_quantity<required_quantity
  ) then
    raise exception 'All required materials must be issued before completion';
  end if;

  if exists(
    select 1 from public.production_order_operations
    where production_order_id=target_order
      and status not in ('completed','skipped')
  ) then
    raise exception 'All operations must be completed or skipped';
  end if;

  if exists(
    select 1 from public.production_order_operations
    where production_order_id=target_order
      and status='completed'
      and quality_status<>'approved'
  ) then
    raise exception 'All completed operations require approved quality review';
  end if;

  if saved.project_id is null and exists(select 1 from public.production_order_operations where production_order_id=target_order and rework_quantity>0) then
    raise exception 'Resolve pending rework quantities before completion';
  end if;

  select count(distinct warehouse_id)
  into warehouse_count
  from public.production_material_requirements
  where production_order_id=target_order;

  select warehouse_id
  into output_warehouse
  from public.production_material_requirements
  where production_order_id=target_order
  order by warehouse_id::text
  limit 1;

  if output_warehouse is null then
    raise exception 'Finished goods warehouse is required';
  end if;
  if warehouse_count<>1 then
    raise exception 'Production order materials must use one warehouse before completion';
  end if;

  select * into product_row from public.products where id=saved.product_id;
  if not found then raise exception 'Product not found'; end if;

  select id into output_item
  from public.inventory_items
  where product_id=saved.product_id and active
  limit 1
  for update;

  if output_item is null then
    select id into output_item
    from public.inventory_items
    where product_id is null
      and material_id is null
      and active
      and (
        lower(name)=lower(product_row.name)
        or (product_row.sku is not null and sku=product_row.sku)
      )
    order by case when product_row.sku is not null and sku=product_row.sku then 0 else 1 end,id
    limit 1
    for update;

    if output_item is not null then
      update public.inventory_items
      set product_id=saved.product_id
      where id=output_item;
    else
      insert into public.inventory_items(sku,name,unit,active,product_id)
      values(
        'FG-'||replace(saved.product_id::text,'-',''),
        product_row.name,
        'وحدة',
        true,
        saved.product_id
      )
      returning id into output_item;
    end if;
  end if;

  select coalesce(sum(abs(m.quantity_delta)*m.unit_cost),0)
  into actual_material_cost
  from public.production_material_issues i
  join public.production_material_requirements r on r.id=i.requirement_id
  join public.inventory_movements m on m.id=i.inventory_movement_id
  where r.production_order_id=target_order
    and not exists(
      select 1 from public.inventory_movements rev
      where rev.reversed_movement_id=m.id
    );

  output_unit_cost:=round(
    (actual_material_cost+coalesce(saved.labor_cost,0)+coalesce(saved.overhead_cost,0))
    /nullif(saved.qty,0),
    4
  );

  insert into public.inventory_movements(
    movement_type,inventory_item_id,warehouse_id,quantity_delta,unit_cost,
    project_id,production_order_id,reason,posted_by,metadata
  ) values(
    'production_receipt',output_item,output_warehouse,saved.qty,output_unit_cost,
    saved.project_id,saved.id,'استلام منتج تام من أمر الإنتاج',actor,
    jsonb_build_object(
      'source','production_order_completion',
      'production_order_id',saved.id,
      'product_id',saved.product_id,
      'actual_material_cost',actual_material_cost
    )
  )
  returning * into receipt;

  update public.production_orders
  set status='completed',completed_at=now(),completed_by=actor
  where id=target_order
  returning * into saved;

  insert into public.audit_log(
    table_name,record_id,action,actor_id,new_data,metadata
  ) values(
    'production_orders',saved.id::text,'production_order_completed',
    actor,to_jsonb(saved),jsonb_build_object(
      'finished_goods_inventory_item_id',output_item,
      'finished_goods_movement_id',receipt.id,
      'finished_goods_quantity',receipt.quantity_delta,
      'finished_goods_unit_cost',receipt.unit_cost
    )
  );

  return jsonb_build_object(
    'order',to_jsonb(saved),
    'finished_goods_receipt',to_jsonb(receipt)
  );
end $function$;
CREATE OR REPLACE FUNCTION private.align_production_receipt_with_quality()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  order_row public.production_orders%rowtype;
  accepted_output numeric;
  actual_material_cost numeric:=0;
  total_output_cost numeric:=0;
  actual_labor numeric;
  effective_labor numeric;
  actual_overhead numeric;
  effective_overhead numeric;
begin
  if new.movement_type<>'production_receipt' then return new; end if;
  if new.production_order_id is null then raise exception using errcode='23514',message='Production receipt requires an order'; end if;

  select * into order_row from public.production_orders where id=new.production_order_id for update;
  if not found then raise exception using errcode='23503',message='Production order not found'; end if;

  if order_row.project_id is null and exists(select 1 from public.production_order_operations where production_order_id=order_row.id and rework_quantity>0) then
    raise exception 'Resolve pending rework quantities before completion';
  end if;

  select operation.accepted_quantity into accepted_output
  from public.production_order_operations operation
  where operation.production_order_id=new.production_order_id
    and operation.status='completed' and operation.quality_status='approved'
  order by operation.sequence_no desc
  limit 1;

  if accepted_output is null or accepted_output<=0 or accepted_output>order_row.qty then
    raise exception using errcode='23514',message='A positive quality-approved final output is required';
  end if;

  select coalesce(sum(abs(movement.quantity_delta)*movement.unit_cost),0)
  into actual_material_cost
  from public.production_material_issues issue
  join public.production_material_requirements requirement on requirement.id=issue.requirement_id
  join public.inventory_movements movement on movement.id=issue.inventory_movement_id
  where requirement.production_order_id=new.production_order_id
    and not exists(select 1 from public.inventory_movements reversal where reversal.reversed_movement_id=movement.id);

  actual_labor:=private.production_linked_labor_cost(order_row.id,coalesce(new.posted_at::date,current_date));
  effective_labor:=coalesce(actual_labor,order_row.labor_cost,0);
  if actual_labor is not null and not private.accounting_source_event_in_scope(coalesce(new.posted_at::date,current_date)) then raise exception 'Linked labor requires active accounting scope'; end if;
  actual_overhead:=private.production_linked_overhead_cost(order_row.id,coalesce(new.posted_at::date,current_date));
  effective_overhead:=coalesce(actual_overhead,order_row.overhead_cost,0);
  if actual_overhead is not null and not private.accounting_source_event_in_scope(coalesce(new.posted_at::date,current_date)) then raise exception 'Linked overhead requires active accounting scope'; end if;
  total_output_cost:=actual_material_cost+effective_labor+effective_overhead;
  new.quantity_delta:=accepted_output;
  new.unit_cost:=round(total_output_cost/accepted_output,4);
  new.metadata:=coalesce(new.metadata,'{}'::jsonb)||jsonb_build_object(
    'planned_quantity',order_row.qty,
    'quality_accepted_quantity',accepted_output,
    'quality_rejected_quantity',order_row.qty-accepted_output,
    'capitalized_total_cost',total_output_cost,
    'actual_daily_labor_cost',actual_labor,
    'effective_labor_cost',effective_labor,
    'actual_variable_overhead_cost',actual_overhead,
    'effective_overhead_cost',effective_overhead,
    'cost_basis','actual_material_plus_order_labor_overhead'
  );
  return new;
end
$function$;
commit;