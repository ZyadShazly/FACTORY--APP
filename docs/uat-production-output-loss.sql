begin;
create table if not exists private.production_loss_policies(order_id uuid primary key references public.production_orders(id),normal_loss_pct numeric(7,4) not null check(normal_loss_pct>=0 and normal_loss_pct<100),approved_by uuid not null,approved_at timestamptz not null default now());
alter table private.production_loss_policies enable row level security;
revoke all on private.production_loss_policies from public,anon,authenticated;
insert into public.accounting_accounts(account_code,name_ar,name_en,parent_id,account_type,normal_balance,is_contra,is_posting,is_active)
select '6.14','خسائر الهالك غير الطبيعي للإنتاج','Abnormal production loss',id,'expense','debit',false,true,true from public.accounting_accounts where account_code='6' and not exists(select 1 from public.accounting_accounts where account_code='6.14');
do $$ begin if not exists(select 1 from public.accounting_accounts where account_code='6.14' and name_en='Abnormal production loss' and account_type='expense' and is_posting and is_active) then raise exception 'Abnormal production loss account conflict'; end if; end $$;
insert into public.accounting_account_mappings(mapping_key,scope_type,scope_value,account_id,is_active)
select 'production_abnormal_loss','global','',id,true from public.accounting_accounts where account_code='6.14' and not exists(select 1 from public.accounting_account_mappings where mapping_key='production_abnormal_loss' and scope_type='global' and scope_value='');
create or replace function public.set_production_normal_loss_policy(target_order uuid,normal_pct numeric) returns jsonb language plpgsql security definer set search_path to '' as $$
declare o public.production_orders%rowtype; actor uuid:=auth.uid();
begin
 if actor is null or public.current_identity_role() not in ('owner','manager') or not private.production_action_allowed('production_release') then raise exception using errcode='42501',message='Production loss policy approval required'; end if;
 if normal_pct is null or normal_pct<0 or normal_pct>=100 or normal_pct<>round(normal_pct,4) then raise exception 'Normal loss percentage must be between 0 and less than 100'; end if;
 select * into o from public.production_orders where id=target_order for update;
 if not found or o.status not in ('draft','planned') or o.project_id is not null then raise exception 'Stock production loss policy can only be approved before release'; end if;
 insert into private.production_loss_policies(order_id,normal_loss_pct,approved_by,approved_at) values(o.id,normal_pct,actor,now()) on conflict(order_id) do update set normal_loss_pct=excluded.normal_loss_pct,approved_by=excluded.approved_by,approved_at=excluded.approved_at;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('production_orders',o.id::text,'production_normal_loss_policy_approved',actor,jsonb_build_object('normal_loss_pct',normal_pct));
 return jsonb_build_object('normal_loss_pct',normal_pct);
end $$;
revoke all on function public.set_production_normal_loss_policy(uuid,numeric) from public,anon,authenticated;
grant execute on function public.set_production_normal_loss_policy(uuid,numeric) to authenticated;
create or replace function private.production_loss_split(planned numeric,accepted numeric,normal_pct numeric,total numeric) returns jsonb language plpgsql immutable set search_path to '' as $$
declare rejected numeric; normal_qty numeric; abnormal_qty numeric; loss_cost numeric;
begin
 if planned is null or accepted is null or normal_pct is null or total is null or planned<=0 or accepted<=0 or accepted>planned or normal_pct<0 or normal_pct>=100 or total<0 then raise exception 'Invalid production loss inputs'; end if;
 rejected:=planned-accepted;
 normal_qty:=least(rejected,case when planned=trunc(planned) and accepted=trunc(accepted) then floor(planned*normal_pct/100) else trunc(planned*normal_pct/100,4) end);
 abnormal_qty:=rejected-normal_qty;
 loss_cost:=round(total*abnormal_qty/(planned-normal_qty),2);
 return jsonb_build_object('normal_loss_quantity',normal_qty,'abnormal_loss_quantity',abnormal_qty,'abnormal_loss_cost',loss_cost,'normal_loss_pct',normal_pct,'capitalized_total_cost',round(total,2)-loss_cost,'total_production_cost',round(total,2));
end $$;
revoke all on function private.production_loss_split(numeric,numeric,numeric,numeric) from public,anon,authenticated;
create or replace function private.apply_production_output_loss() returns trigger language plpgsql security definer set search_path to '' as $$
declare o public.production_orders%rowtype; q public.production_order_operations%rowtype; pct numeric; split jsonb; total numeric; accepted numeric; wip_total numeric; wip_account uuid;
begin
 if new.movement_type<>'production_receipt' then return new; end if;
 select * into o from public.production_orders where id=new.production_order_id;
 if o.project_id is not null then return new; end if;
 accepted:=new.quantity_delta;
 select * into q from public.production_order_operations where production_order_id=o.id and status='completed' and quality_status='approved' order by sequence_no desc limit 1;
 if accepted<o.qty then
   if q.rejected_quantity is distinct from o.qty-accepted or coalesce(q.rework_quantity,0)<>0 then raise exception 'Reconcile final rejected and rework quantities before costing'; end if;
   select normal_loss_pct into pct from private.production_loss_policies where order_id=o.id;
   if not found then raise exception 'Approve normal output loss policy before releasing production order'; end if;
   if not private.accounting_source_event_in_scope(coalesce(new.posted_at::date,current_date)) then raise exception 'Production loss requires accounting posting scope'; end if;
 else
   select normal_loss_pct into pct from private.production_loss_policies where order_id=o.id;
   pct:=coalesce(pct,0);
 end if;
 total:=round((new.metadata->>'capitalized_total_cost')::numeric,2);
 if accepted<o.qty then
   wip_account:=private.accounting_resolve_mapping('production_wip','global','');
   select coalesce(sum(l.debit-l.credit),0) into wip_total from public.production_material_issues i join public.production_material_requirements r on r.id=i.requirement_id join public.accounting_source_links sl on sl.source_module='production' and sl.source_event='production_material_issue_posted' and sl.source_record_id=i.id::text and sl.link_status='active' join public.accounting_journal_entries j on j.id=sl.journal_entry_id and j.status='posted' join public.accounting_journal_lines l on l.journal_entry_id=j.id and l.account_id=wip_account where r.production_order_id=o.id;
   if abs(wip_total+round(coalesce(o.labor_cost,0),2)+round(coalesce(o.overhead_cost,0),2)-total)>0.02 then raise exception 'Production WIP does not reconcile to manufacturing cost'; end if;
 end if;
 split:=private.production_loss_split(o.qty,accepted,pct,total);
 new.unit_cost:=round((split->>'capitalized_total_cost')::numeric/accepted,4);
 new.metadata:=new.metadata||split||jsonb_build_object('cost_basis','quality_output_loss_split_v1');
 return new;
end $$;
revoke all on function private.apply_production_output_loss() from public,anon,authenticated;
drop trigger if exists production_receipt_waste_allocation on public.inventory_movements;
create trigger production_receipt_waste_allocation before insert on public.inventory_movements for each row when(new.movement_type='production_receipt') execute function private.apply_production_output_loss();
CREATE OR REPLACE FUNCTION private.accounting_production_receipt_gl_trigger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid:=coalesce(auth.uid(),new.posted_by);
  production_order public.production_orders%rowtype;
  event_date date:=coalesce(new.posted_at::date,current_date);
  wip_account uuid;
  inventory_account uuid;
  labor_clearing_account uuid;
  overhead_clearing_account uuid;
  variance_account uuid;
  waste_account uuid;
  abnormal_loss_base numeric(18,2);
  labor_base numeric(18,2);
  overhead_base numeric(18,2);
  absorption_base numeric(18,2);
  material_wip_base numeric(18,2);
  expected_wip_base numeric(18,2);
  receipt_base numeric(18,2);
  variance_base numeric(18,2);
  reference_value text;
  absorption_lines jsonb:='[]'::jsonb;
  completion_lines jsonb:='[]'::jsonb;
begin
  if new.movement_type<>'production_receipt'
     or new.production_order_id is null then
    return new;
  end if;

  if not private.accounting_source_event_in_scope(event_date) then
    return new;
  end if;

  select * into production_order
  from public.production_orders
  where id=new.production_order_id;

  if not found then
    raise exception using errcode='23503',message='Production order was not found for finished-goods receipt';
  end if;

  wip_account:=private.accounting_resolve_mapping('production_wip','global','');
  inventory_account:=private.accounting_resolve_mapping('inventory','global','');

  labor_base:=round(coalesce(production_order.labor_cost,0),2);
  overhead_base:=round(coalesce(production_order.overhead_cost,0),2);

  if labor_base<0 or overhead_base<0 then
    raise exception using errcode='23514',message='Negative production labor or overhead cost is not allowed';
  end if;

  absorption_base:=labor_base+overhead_base;

  select coalesce(sum(line.debit-line.credit),0)::numeric(18,2)
  into material_wip_base
  from public.production_material_issues issue
  join public.production_material_requirements requirement
    on requirement.id=issue.requirement_id
  join public.accounting_source_links source_link
    on lower(btrim(source_link.source_module))='production'
   and lower(btrim(source_link.source_event))='production_material_issue_posted'
   and source_link.source_record_id=issue.id::text
   and source_link.source_line_id is null
   and source_link.source_revision=1
   and source_link.link_status='active'
  join public.accounting_journal_entries journal
    on journal.id=source_link.journal_entry_id
   and journal.status='posted'
  join public.accounting_journal_lines line
    on line.journal_entry_id=journal.id
   and line.account_id=wip_account
  where requirement.production_order_id=new.production_order_id;

  expected_wip_base:=round(material_wip_base+absorption_base,2);
  receipt_base:=round(abs(coalesce(new.quantity_delta,0))*coalesce(new.unit_cost,0),2);

  if material_wip_base<0 or expected_wip_base<0 then
    raise exception using errcode='23514',message='Production WIP balance cannot be negative at completion';
  end if;
  if receipt_base<=0 then
    raise exception using errcode='23514',message='Positive finished-goods receipt value is required for accounting posting';
  end if;

  reference_value:=coalesce(
    new.movement_number,
    'production_receipt:'||new.id::text
  );

  if absorption_base>0 then
    absorption_lines:=jsonb_build_array(
      jsonb_build_object(
        'account_id',wip_account,
        'debit',absorption_base,
        'credit',0,
        'description','تحميل عمالة وتكاليف غير مباشرة على الإنتاج تحت التشغيل',
        'project_id',production_order.project_id,
        'source_line_id','production_wip_absorption',
        'reference',reference_value
      )
    );

    if labor_base>0 then
      labor_clearing_account:=private.accounting_resolve_mapping(
        'production_labor_clearing','global',''
      );
      absorption_lines:=absorption_lines||jsonb_build_array(jsonb_build_object(
        'account_id',labor_clearing_account,
        'debit',0,
        'credit',labor_base,
        'description','مقاصة عمالة الإنتاج',
        'project_id',production_order.project_id,
        'source_line_id','labor_clearing',
        'reference',reference_value
      ));
    end if;

    if overhead_base>0 then
      overhead_clearing_account:=private.accounting_resolve_mapping(
        'production_overhead_clearing','global',''
      );
      absorption_lines:=absorption_lines||jsonb_build_array(jsonb_build_object(
        'account_id',overhead_clearing_account,
        'debit',0,
        'credit',overhead_base,
        'description','مقاصة التكاليف غير المباشرة للإنتاج',
        'project_id',production_order.project_id,
        'source_line_id','overhead_clearing',
        'reference',reference_value
      ));
    end if;

    perform private.accounting_post_source_journal(
      'production',
      'production_labor_overhead_absorbed',
      new.id::text,
      event_date,
      'تحميل تكاليف الإنتاج — '||new.production_order_id::text,
      reference_value,
      production_order.project_id,
      absorption_lines,
      actor
    );
  end if;

  abnormal_loss_base:=coalesce((new.metadata->>'abnormal_loss_cost')::numeric,0);
  if abnormal_loss_base<0 or abnormal_loss_base>expected_wip_base then raise exception 'Invalid abnormal loss cost'; end if;
  variance_base:=round(receipt_base+abnormal_loss_base-expected_wip_base,2);

  completion_lines:=jsonb_build_array(jsonb_build_object(
    'account_id',inventory_account,
    'debit',receipt_base,
    'credit',0,
    'description','استلام منتج تام من الإنتاج',
    'project_id',production_order.project_id,
    'source_line_id','finished_goods_inventory',
    'reference',reference_value
  ));

  if expected_wip_base>0 then
    completion_lines:=completion_lines||jsonb_build_array(jsonb_build_object(
      'account_id',wip_account,
      'debit',0,
      'credit',expected_wip_base,
      'description','إقفال الإنتاج تحت التشغيل',
      'project_id',production_order.project_id,
      'source_line_id','production_wip_close',
      'reference',reference_value
    ));
  end if;

  if abnormal_loss_base>0 then
    waste_account:=private.accounting_resolve_mapping('production_abnormal_loss','global','');
    completion_lines:=completion_lines||jsonb_build_array(jsonb_build_object('account_id',waste_account,'debit',abnormal_loss_base,'credit',0,'description','خسائر الهالك غير الطبيعي للإنتاج','project_id',production_order.project_id,'source_line_id','production_abnormal_loss','reference',reference_value));
  end if;
  if variance_base<>0 then
    variance_account:=private.accounting_resolve_mapping(
      'production_cost_variance','global',''
    );
    completion_lines:=completion_lines||jsonb_build_array(jsonb_build_object(
      'account_id',variance_account,
      'debit',case when variance_base<0 then abs(variance_base) else 0 end,
      'credit',case when variance_base>0 then variance_base else 0 end,
      'description','فرق إقفال تكلفة الإنتاج',
      'project_id',production_order.project_id,
      'source_line_id','production_cost_variance',
      'reference',reference_value
    ));
  end if;

  perform private.accounting_post_source_journal(
    'production',
    'production_completion_posted',
    new.id::text,
    event_date,
    'إتمام إنتاج — '||new.production_order_id::text,
    reference_value,
    production_order.project_id,
    completion_lines,
    actor
  );

  return new;
end
$function$;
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
CREATE OR REPLACE FUNCTION private.production_cost_sheet_data(target_order uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
declare
  o public.production_orders%rowtype;
  snapshot jsonb;
  baseline_source text;
  baseline_at timestamptz;
  materials numeric;
  material_value numeric;
  receipts_qty numeric;
  receipts_value numeric;
  issues jsonb;
  receipts jsonb;
  gl jsonb;
  planned_total numeric;
begin
  select * into o from public.production_orders where id=target_order;
  if not found then raise exception using errcode='P0002',message='Production order not found'; end if;
  select a.new_data,a.created_at into snapshot,baseline_at
  from public.audit_log a
  where a.table_name='production_orders' and a.record_id=o.id::text
    and a.action='production_order_released'
    and a.new_data ?& array['materials_cost','labor_cost','overhead_cost','total_cost','qty']
  order by a.created_at,a.id limit 1;
  if snapshot is not null then baseline_source:='release_audit';
  elsif o.status in ('draft','planned') then
    snapshot:=to_jsonb(o);baseline_source:='provisional';
  else baseline_source:='unavailable'; end if;
  planned_total:=(snapshot->>'total_cost')::numeric;
  select coalesce(sum(abs(m.quantity_delta)*m.unit_cost),0),
    coalesce(sum(abs(m.value_delta)),0),
    coalesce(jsonb_agg(jsonb_build_object('movement',m.movement_number,'item',it.name,'quantity',abs(m.quantity_delta),'unit_cost',m.unit_cost,'value',abs(m.value_delta)) order by m.posted_at,m.id),'[]'::jsonb)
  into materials,material_value,issues
  from public.production_material_requirements r
  join public.production_material_issues i on i.requirement_id=r.id
  join public.inventory_movements m on m.id=i.inventory_movement_id
  join public.inventory_items it on it.id=m.inventory_item_id
  where r.production_order_id=o.id
    and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id);
  select coalesce(sum(m.quantity_delta),0),coalesce(sum(m.value_delta),0),
    coalesce(jsonb_agg(jsonb_build_object('movement',m.movement_number,'quantity',m.quantity_delta,'unit_cost',m.unit_cost,'value',m.value_delta) order by m.posted_at,m.id),'[]'::jsonb)
  into receipts_qty,receipts_value,receipts
  from public.inventory_movements m where m.production_order_id=o.id and m.movement_type='production_receipt'
    and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id);
  with sources as (
    select i.id::text id,'production_material_issue_posted' event from public.production_material_issues i
    join public.production_material_requirements r on r.id=i.requirement_id
    where r.production_order_id=o.id and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=i.inventory_movement_id)
    union all
    select m.id::text,v.event from public.inventory_movements m
    cross join (values ('production_labor_overhead_absorbed'),('production_completion_posted')) v(event)
    where m.production_order_id=o.id and m.movement_type='production_receipt'
      and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id)
  ), journals as (
    select distinct j.id,j.entry_number,j.source_event from sources s
    join public.accounting_source_links sl on sl.source_module='production' and sl.source_event=s.event
      and sl.source_record_id=s.id and sl.link_status='active'
    join public.accounting_journal_entries j on j.id=sl.journal_entry_id and j.status='posted'
  ), amounts as (
    select count(distinct j.id) journal_count,
      sum(l.debit-l.credit) filter(where l.source_line_id='production_wip') material_wip,
      sum(l.debit-l.credit) filter(where l.source_line_id in ('production_wip','production_wip_absorption','production_wip_close')) net_wip,
      sum(l.credit-l.debit) filter(where l.source_line_id='labor_clearing') labor_absorbed,
      sum(l.credit-l.debit) filter(where l.source_line_id='overhead_clearing') overhead_absorbed,
      sum(l.debit-l.credit) filter(where l.source_line_id='finished_goods_inventory') fg,
      sum(l.debit-l.credit) filter(where l.source_line_id='production_abnormal_loss') abnormal_loss,
      sum(l.debit-l.credit) filter(where l.source_line_id='production_cost_variance') posting_variance
    from journals j join public.accounting_journal_lines l on l.journal_entry_id=j.id
  )
  select to_jsonb(amounts)||jsonb_build_object('journals',coalesce((select jsonb_agg(jsonb_build_object('number',entry_number,'event',source_event) order by entry_number) from journals),'[]'::jsonb)) into gl from amounts;
  return jsonb_build_object('order_id',o.id,'status',o.status,'baseline_source',baseline_source,'baseline_at',baseline_at,
    'planned',case when snapshot is null then null else jsonb_build_object('materials',(snapshot->>'materials_cost')::numeric,'labor',(snapshot->>'labor_cost')::numeric,'overhead',(snapshot->>'overhead_cost')::numeric,'total',planned_total,'quantity',(snapshot->>'qty')::numeric) end,
    'material_actual',round(materials,2),'material_inventory_value',material_value,
    'labor_estimated_current',o.labor_cost,'overhead_estimated_current',o.overhead_cost,
    'output_quantity',receipts_qty,'output_value',receipts_value,
    'output_unit_cost',case when receipts_qty>0 then round(receipts_value/receipts_qty,4) end,
    'loaded_total',case when o.status='completed' and receipts_qty>0 then receipts_value end,
    'loaded_variance',case when o.status='completed' and receipts_qty>0 and baseline_source='release_audit' then round(receipts_value+coalesce((select sum((m.metadata->>'abnormal_loss_cost')::numeric) from public.inventory_movements m where m.production_order_id=o.id and m.movement_type='production_receipt' and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id)),0)-planned_total,2) end,
    'normal_loss_policy',(select normal_loss_pct from private.production_loss_policies where order_id=o.id),
    'project_mode',o.project_id is not null,
    'loss_details',(select jsonb_build_object('normal_quantity',m.metadata->'normal_loss_quantity','abnormal_quantity',m.metadata->'abnormal_loss_quantity','abnormal_cost',m.metadata->'abnormal_loss_cost','normal_pct',m.metadata->'normal_loss_pct','rejected_quantity',m.metadata->'quality_rejected_quantity') from public.inventory_movements m where m.production_order_id=o.id and m.movement_type='production_receipt' and m.metadata ? 'abnormal_loss_cost' and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id) order by m.posted_at desc limit 1),
    'material_issues',issues,'receipts',receipts,'gl',gl);
end $function$;
commit;