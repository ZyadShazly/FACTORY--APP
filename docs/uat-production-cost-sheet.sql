-- UAT only; read-only cost sheet, no change to posting or historical data.
begin;
create or replace function private.production_cost_sheet_data(target_order uuid)
returns jsonb language plpgsql stable set search_path to '' as $$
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
    'loaded_variance',case when o.status='completed' and receipts_qty>0 and baseline_source='release_audit' then round(receipts_value-planned_total,2) end,
    'material_issues',issues,'receipts',receipts,'gl',gl);
end $$;
revoke all on function private.production_cost_sheet_data(uuid) from public,anon,authenticated;
create or replace function public.get_production_cost_sheet(target_order uuid)
returns jsonb language plpgsql stable security definer set search_path to '' as $$
begin
  if auth.uid() is null or public.current_identity_role() not in ('owner','manager','accountant')
    or not private.production_action_allowed('production_view') then
    raise exception using errcode='42501',message='Production financial access required';
  end if;
  return private.production_cost_sheet_data(target_order);
end $$;
revoke all on function public.get_production_cost_sheet(uuid) from public,anon,authenticated;
grant execute on function public.get_production_cost_sheet(uuid) to authenticated;
commit;
