begin;
alter table private.production_daily_labor_allocations add column hours numeric(12,2);
update private.production_daily_labor_allocations a set hours=d.total_hours from public.daily_labor d where d.id=a.shift_id;
alter table private.production_daily_labor_allocations alter column hours set not null,add constraint production_daily_labor_positive_hours check(hours>0);
drop index private.production_daily_labor_single_active;
create unique index production_daily_labor_order_shift_active on private.production_daily_labor_allocations(order_id,shift_id) where released_at is null;
create index production_daily_labor_shift_active on private.production_daily_labor_allocations(shift_id) where released_at is null;
CREATE OR REPLACE FUNCTION private.production_daily_labor_candidates(target_order uuid)
 RETURNS TABLE(shift_id uuid, worker_name text, work_date date, amount numeric, journal_id uuid, journal_number text, expense_account_id uuid)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select d.id,d.worker_name,d.work_date,l.debit,j.id,j.entry_number,l.account_id
 from public.production_orders o join public.daily_labor d on d.work_date between o.order_date and current_date
 join public.accounting_source_links sl on sl.source_module='daily_labor' and sl.source_event='daily_labor_accrual_posted' and sl.source_record_id=d.id::text and sl.link_status='active' and sl.source_line_id is null
 join public.accounting_journal_entries j on j.id=sl.journal_entry_id and j.status='posted' and j.reversed_by_entry_id is null and not j.master_overridden
 join public.accounting_journal_lines l on l.journal_entry_id=j.id and l.source_line_id='daily_labor_expense'
 join public.accounting_accounts ac on ac.id=l.account_id and ac.is_active and ac.is_posting and ac.account_type='expense'
 where o.id=target_order and o.project_id is null and o.status in ('released','in_progress') and d.project_id is null
 and d.review_status='approved' and d.actual_cost_entry_id is null and d.cost_posting_status='not_posted'
 and date_trunc('month',d.work_date)=date_trunc('month',current_date) and j.entry_date=d.work_date
 and l.credit=0 and l.debit>0 and l.debit=round(coalesce(d.net_amount,0)+coalesce(d.deduction_amount,0),2)
 and (select count(*) from public.accounting_journal_lines x where x.journal_entry_id=j.id and x.source_line_id='daily_labor_expense')=1
 and d.total_hours>0
 and not exists(select 1 from private.production_daily_labor_allocations a where a.shift_id=d.id and a.order_id=o.id and a.released_at is null)
 and d.total_hours>(select coalesce(sum(a.hours),0) from private.production_daily_labor_allocations a where a.shift_id=d.id and a.released_at is null)
 and l.debit>(select coalesce(sum(a.amount),0) from private.production_daily_labor_allocations a where a.shift_id=d.id and a.released_at is null)
$function$;
CREATE OR REPLACE FUNCTION public.get_production_daily_labor_options(target_order uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if auth.uid() is null or public.current_identity_role() not in ('owner','manager') or not private.production_action_allowed('production_complete') then raise exception using errcode='42501',message='Production labor allocation access required'; end if;
 return coalesce((select jsonb_agg(to_jsonb(x)||jsonb_build_object('total_hours',d.total_hours,'remaining_hours',d.total_hours-u.hours,'remaining_amount',x.amount-u.amount) order by x.work_date,x.worker_name) from private.production_daily_labor_candidates(target_order) x join public.daily_labor d on d.id=x.shift_id cross join lateral(select coalesce(sum(a.hours),0) hours,coalesce(sum(a.amount),0) amount from private.production_daily_labor_allocations a where a.shift_id=x.shift_id and a.released_at is null) u),'[]'::jsonb);
end $function$;
CREATE OR REPLACE FUNCTION public.unlink_production_daily_labor(target_order uuid, target_shift uuid, reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare o public.production_orders%rowtype; actor uuid:=auth.uid();
begin
 if actor is null or public.current_identity_role() not in ('owner','manager') or not private.production_action_allowed('production_complete') then raise exception using errcode='42501',message='Production labor allocation access required'; end if;
 if nullif(btrim(reason),'') is null then raise exception 'Labor unlink reason required'; end if;
 select * into o from public.production_orders where id=target_order for update;
 if not found or o.status not in ('released','in_progress') then raise exception 'Released stock production order required for labor allocation'; end if;
 perform 1 from public.daily_labor where id=target_shift for update;
 update private.production_daily_labor_allocations set released_at=now(),released_by=actor,release_reason=btrim(reason) where order_id=o.id and shift_id=target_shift and released_at is null;
 if found then insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('production_orders',o.id::text,'production_daily_labor_unlinked',actor,jsonb_build_object('shift_id',target_shift,'reason',reason)); end if;
 return jsonb_build_object('ok',true);
end $function$;
CREATE OR REPLACE FUNCTION private.release_cancelled_production_labor()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if new.status='cancelled' and old.status is distinct from new.status then perform 1 from public.daily_labor d where d.id in (select a.shift_id from private.production_daily_labor_allocations a where a.order_id=new.id and a.released_at is null) order by d.id for update; update private.production_daily_labor_allocations set released_at=now(),released_by=auth.uid(),release_reason='Production order cancelled' where order_id=new.id and released_at is null; end if;return new;
end $function$;
CREATE OR REPLACE FUNCTION private.guard_allocated_daily_labor()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if exists(select 1 from private.production_daily_labor_allocations where shift_id=old.id and released_at is null) then
  if tg_op='DELETE' then raise exception 'Daily labor allocated to production is protected'; end if;
  -- net_amount is a stored generated column, unavailable in BEFORE UPDATE.
  -- Compare the source columns instead, preserving financial and operational immutability.
  if new.review_status is distinct from old.review_status
     or new.project_id is distinct from old.project_id
     or new.actual_cost_entry_id is distinct from old.actual_cost_entry_id
     or new.cost_posting_status is distinct from old.cost_posting_status
     or new.work_date is distinct from old.work_date
     or new.total_hours is distinct from old.total_hours
     or new.total_amount is distinct from old.total_amount
     or new.addition_amount is distinct from old.addition_amount
     or new.deduction_amount is distinct from old.deduction_amount then
    raise exception 'Daily labor allocated to production is protected';
  end if;
 end if;
 if tg_op='DELETE' then return old;end if;return new;
end $function$;
CREATE OR REPLACE FUNCTION private.production_linked_labor_cost(target_order uuid, posting_date date)
 RETURNS numeric
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
declare n integer; valid_n integer; total numeric;
begin
 select count(*),sum(a.amount) into n,total from private.production_daily_labor_allocations a where a.order_id=target_order and a.released_at is null;
 if n=0 then return null; end if;
 select count(*) into valid_n from private.production_daily_labor_allocations a
 join public.daily_labor d on d.id=a.shift_id and d.review_status='approved' and d.project_id is null and d.actual_cost_entry_id is null and d.cost_posting_status='not_posted'
 join public.accounting_journal_entries j on j.id=a.journal_id and j.status='posted' and j.reversed_by_entry_id is null and not j.master_overridden and j.entry_date=d.work_date
 join public.accounting_source_links sl on sl.journal_entry_id=j.id and sl.source_module='daily_labor' and sl.source_event='daily_labor_accrual_posted' and sl.source_record_id=d.id::text and sl.link_status='active'
 join public.accounting_journal_lines l on l.journal_entry_id=j.id and l.source_line_id='daily_labor_expense' and l.account_id=a.expense_account_id and l.debit=round(coalesce(d.net_amount,0)+coalesce(d.deduction_amount,0),2) and l.credit=0
 where a.order_id=target_order and a.released_at is null and date_trunc('month',d.work_date)=date_trunc('month',posting_date) and d.work_date<=posting_date and a.hours>0 and a.amount>0
 and (select count(*) from public.accounting_journal_lines x where x.journal_entry_id=j.id and x.source_line_id='daily_labor_expense')=1
 and (select sum(x.hours) from private.production_daily_labor_allocations x where x.shift_id=d.id and x.released_at is null)<=d.total_hours
 and (select sum(x.amount) from private.production_daily_labor_allocations x where x.shift_id=d.id and x.released_at is null)<=l.debit;
 if n<>valid_n then raise exception 'Linked labor accrual invalid or outside completion month'; end if;
 return total;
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
    'actual_labor_linked',(select sum(a.amount) from private.production_daily_labor_allocations a where a.order_id=o.id and a.released_at is null),
    'labor_sources',coalesce((select jsonb_agg(jsonb_build_object('shift_id',a.shift_id,'worker_name',d.worker_name,'work_date',d.work_date,'amount',a.amount,'hours',a.hours,'shift_hours',d.total_hours,'journal',j.entry_number) order by d.work_date,a.shift_id) from private.production_daily_labor_allocations a join public.daily_labor d on d.id=a.shift_id join public.accounting_journal_entries j on j.id=a.journal_id where a.order_id=o.id and a.released_at is null),'[]'::jsonb),
    'actual_overhead_linked',(select sum(a.amount) from private.production_overhead_allocations a where a.order_id=o.id and a.released_at is null),
    'overhead_sources',coalesce((select jsonb_agg(jsonb_build_object('expense_id',a.expense_id,'amount',a.amount,'hours',a.hours,'total_hours',p.total_hours,'basis',p.basis,'basis_note',p.basis_note,'journal',j.entry_number,'expense_date',e.expense_date,'notes',e.notes) order by e.expense_date,a.expense_id) from private.production_overhead_allocations a join private.production_overhead_pools p on p.expense_id=a.expense_id join public.expenses e on e.id=a.expense_id join public.accounting_journal_entries j on j.id=p.journal_id where a.order_id=o.id and a.released_at is null),'[]'::jsonb),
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
CREATE OR REPLACE FUNCTION public.link_production_daily_labor(target_order uuid,target_shift uuid,allocation_hours numeric)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $fn$
declare o public.production_orders%rowtype; d public.daily_labor%rowtype; src record; actor uuid:=auth.uid(); a private.production_daily_labor_allocations%rowtype; used_hours numeric; used_amount numeric; portion numeric;
begin
 if actor is null or public.current_identity_role() not in ('owner','manager') or not private.production_action_allowed('production_complete') then raise exception using errcode='42501',message='Production labor allocation access required';end if;
 if allocation_hours is null or allocation_hours::text in ('NaN','Infinity','-Infinity') or allocation_hours<=0 or allocation_hours<>round(allocation_hours,2) then raise exception 'Valid daily labor allocation hours required';end if;
 select * into o from public.production_orders where id=target_order for update;
 if not found or o.project_id is not null or o.status not in ('released','in_progress') then raise exception 'Released stock production order required for labor allocation';end if;
 select * into d from public.daily_labor where id=target_shift for update;
 if not found then raise exception 'Approved posted unallocated daily labor shift required';end if;
 select * into a from private.production_daily_labor_allocations where shift_id=target_shift and order_id=o.id and released_at is null;
 if found then if a.hours=allocation_hours then return jsonb_build_object('amount',a.amount,'hours',a.hours);end if;raise exception 'Daily labor allocation already exists for this order; unlink first';end if;
 select * into src from private.production_daily_labor_candidates(o.id) where shift_id=target_shift;
 if not found then raise exception 'Approved posted unallocated daily labor shift required';end if;
 perform 1 from public.accounting_journal_entries where id=src.journal_id for update;
 select * into src from private.production_daily_labor_candidates(o.id) where shift_id=target_shift;
 if not found then raise exception 'Approved posted unallocated daily labor shift required';end if;
 select coalesce(sum(hours),0),coalesce(sum(amount),0) into used_hours,used_amount from private.production_daily_labor_allocations where shift_id=target_shift and released_at is null;
 if allocation_hours>d.total_hours-used_hours then raise exception 'Daily labor allocation exceeds remaining shift hours';end if;
 portion:=case when allocation_hours=d.total_hours-used_hours then src.amount-used_amount else least(trunc(src.amount*allocation_hours/d.total_hours,2),src.amount-used_amount) end;
 if portion<=0 then raise exception 'Daily labor allocation amount must be positive';end if;
 insert into private.production_daily_labor_allocations(order_id,shift_id,journal_id,expense_account_id,amount,hours,allocated_by) values(o.id,target_shift,src.journal_id,src.expense_account_id,portion,allocation_hours,actor);
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('production_orders',o.id::text,'production_daily_labor_linked',actor,jsonb_build_object('shift_id',target_shift,'journal_id',src.journal_id,'amount',portion,'hours',allocation_hours,'shift_hours',d.total_hours,'gross_amount',src.amount));
 return jsonb_build_object('amount',portion,'hours',allocation_hours);
end $fn$;
CREATE OR REPLACE FUNCTION public.link_production_daily_labor(target_order uuid,target_shift uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $fn$
declare h numeric;
begin
 if auth.uid() is null or public.current_identity_role() not in ('owner','manager') or not private.production_action_allowed('production_complete') then raise exception using errcode='42501',message='Production labor allocation access required';end if;
 select total_hours into h from public.daily_labor where id=target_shift;
 return public.link_production_daily_labor(target_order,target_shift,h);
end $fn$;
revoke all on function public.link_production_daily_labor(uuid,uuid,numeric) from public,anon;
grant execute on function public.link_production_daily_labor(uuid,uuid,numeric) to authenticated;
commit;