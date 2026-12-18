begin;
insert into public.accounting_accounts(account_code,name_ar,name_en,parent_id,account_type,normal_balance,is_posting,is_active,description)
select '6.15','تكاليف صناعية متغيرة فعلية','Actual variable manufacturing overhead',id,'expense','debit',true,true,'مصروف صناعي متغير مؤهل للتوزيع على أوامر إنتاج المخزون حسب ساعات استخدام فعلية موثقة' from public.accounting_accounts where account_code='6';
create table private.production_overhead_pools(
 expense_id uuid primary key references public.expenses(id), journal_id uuid not null unique references public.accounting_journal_entries(id), expense_account_id uuid not null references public.accounting_accounts(id),
 original_amount numeric(18,2) not null check(original_amount>0), total_hours numeric(14,4) not null check(total_hours>0),
 basis text not null check(basis in ('machine_hours','labor_hours')),basis_note text not null check(btrim(basis_note)<>''),approved_by uuid not null,approved_at timestamptz not null default now()
);
create table private.production_overhead_allocations(
 id uuid primary key default gen_random_uuid(),order_id uuid not null references public.production_orders(id),expense_id uuid not null references private.production_overhead_pools(expense_id),
 expense_account_id uuid not null references public.accounting_accounts(id), hours numeric(14,4) not null check(hours>0),amount numeric(18,2) not null check(amount>0),allocated_by uuid not null,allocated_at timestamptz not null default now(),
 released_at timestamptz,released_by uuid,release_reason text
);
create unique index production_overhead_one_active_per_order_source on private.production_overhead_allocations(order_id,expense_id) where released_at is null;
create index production_overhead_by_expense on private.production_overhead_allocations(expense_id) where released_at is null;
alter table private.production_overhead_pools enable row level security;
alter table private.production_overhead_allocations enable row level security;
revoke all on private.production_overhead_pools,private.production_overhead_allocations from public,anon,authenticated;
create function private.production_overhead_sources(target_order uuid)
returns table(expense_id uuid,journal_id uuid,journal_number text,expense_account_id uuid,original_amount numeric,expense_date date,notes text,total_hours numeric,basis text,basis_note text,remaining_hours numeric,remaining_amount numeric)
language sql stable set search_path to '' as $$
 select e.id,j.id,j.entry_number,l.account_id,l.debit,e.expense_date,e.notes,p.total_hours,p.basis,p.basis_note,
 p.total_hours-coalesce(used.hours,0),l.debit-coalesce(used.amount,0)
 from public.production_orders o join public.expenses e on date_trunc('month',e.expense_date)=date_trunc('month',current_date) and e.expense_date<=current_date
 join public.accounting_source_links sl on sl.source_module='expenses' and sl.source_event='expense_posted' and sl.source_record_id=e.id::text and sl.link_status='active' and sl.source_line_id is null
 join public.accounting_journal_entries j on j.id=sl.journal_entry_id and j.status='posted' and j.reversed_by_entry_id is null and not j.master_overridden and j.project_id is null and j.entry_date=e.expense_date
 join public.accounting_journal_lines l on l.journal_entry_id=j.id and l.source_line_id='expense' and l.project_id is null and l.credit=0 and l.debit>0 and l.debit=e.net_amount
 join public.accounting_accounts ac on ac.id=l.account_id and ac.account_code='6.15' and ac.is_active and ac.is_posting and ac.account_type='expense'
 left join private.production_overhead_pools p on p.expense_id=e.id
 left join lateral(select sum(a.hours) hours,sum(a.amount) amount from private.production_overhead_allocations a where a.expense_id=e.id and a.released_at is null) used on true
 where o.id=target_order and o.project_id is null and o.status in ('released','in_progress') and e.project_id is null and e.cancelled_at is null and e.actual_cost_entry_id is null and e.cost_posting_status='not_posted' and e.expense_account_id=l.account_id
 and (p.expense_id is null or (p.journal_id=j.id and p.original_amount=l.debit and p.expense_account_id=l.account_id))
 and not exists(select 1 from public.expense_project_allocations a where a.expense_id=e.id)
 and not exists(select 1 from public.project_actual_cost_entries c where c.source_id=e.id and c.source_type in ('approved_expense','approved_expense_allocation') and c.status not in ('rejected','reversed'))
 and not exists(select 1 from private.production_overhead_allocations a where a.expense_id=e.id and a.order_id=o.id and a.released_at is null)
 and (p.total_hours is null or p.total_hours>coalesce(used.hours,0)) and l.debit>coalesce(used.amount,0)
$$;
revoke all on function private.production_overhead_sources(uuid) from public,anon,authenticated;
create function public.get_production_overhead_options(target_order uuid) returns jsonb language plpgsql stable security definer set search_path to '' as $$
begin
 if auth.uid() is null or not coalesce(public.is_current_profile_active(),false) or coalesce(public.current_identity_role(),'') not in ('owner','manager') or not coalesce(private.production_action_allowed('production_complete'),false) then raise exception using errcode='42501',message='Production overhead allocation access required';end if;
 return coalesce((select jsonb_agg(to_jsonb(s) order by s.expense_date,s.journal_number) from private.production_overhead_sources(target_order) s),'[]'::jsonb);
end $$;
revoke all on function public.get_production_overhead_options(uuid) from public,anon,authenticated;
grant execute on function public.get_production_overhead_options(uuid) to authenticated;
create function public.link_production_overhead(target_order uuid,target_expense uuid,allocation_basis text,pool_hours numeric,order_hours numeric,approval_note text) returns jsonb language plpgsql security definer set search_path to '' as $$
declare o public.production_orders%rowtype;src record;p private.production_overhead_pools%rowtype;existing private.production_overhead_allocations%rowtype;actor uuid:=auth.uid();used_hours numeric;used_amount numeric;v_amount numeric;
begin
 if actor is null or not coalesce(public.is_current_profile_active(),false) or coalesce(public.current_identity_role(),'') not in ('owner','manager') or not coalesce(private.production_action_allowed('production_complete'),false) then raise exception using errcode='42501',message='Production overhead allocation access required';end if;
 if allocation_basis is null or allocation_basis not in ('machine_hours','labor_hours') or pool_hours is null or order_hours is null or pool_hours::text in ('NaN','Infinity','-Infinity') or order_hours::text in ('NaN','Infinity','-Infinity') or pool_hours<=0 or order_hours<=0 or pool_hours>=10000000000 or order_hours>pool_hours or pool_hours<>round(pool_hours,4) or order_hours<>round(order_hours,4) or nullif(btrim(approval_note),'') is null then raise exception 'Valid overhead usage basis and documented hours required';end if;
 select * into o from public.production_orders where id=target_order for update;
 if not found or o.project_id is not null or o.status not in ('released','in_progress') then raise exception 'Released stock production order required for overhead allocation';end if;
 perform 1 from public.expenses where id=target_expense for update;
 select * into existing from private.production_overhead_allocations where order_id=o.id and expense_id=target_expense and released_at is null;
 if found then
  if existing.hours=order_hours and exists(select 1 from private.production_overhead_pools x where x.expense_id=target_expense and x.basis=allocation_basis and x.total_hours=pool_hours) then return jsonb_build_object('amount',existing.amount,'idempotent',true);end if;
  raise exception 'Overhead source already allocated to this order; unlink first';
 end if;
 select * into src from private.production_overhead_sources(o.id) s where s.expense_id=target_expense;
 if not found then raise exception 'Eligible unallocated production overhead expense required';end if;
 perform 1 from public.accounting_journal_entries where id=src.journal_id for update;
 select * into src from private.production_overhead_sources(o.id) s where s.expense_id=target_expense;
 if not found then raise exception 'Eligible unallocated production overhead expense required';end if;
 insert into private.production_overhead_pools(expense_id,journal_id,expense_account_id,original_amount,total_hours,basis,basis_note,approved_by) values(target_expense,src.journal_id,src.expense_account_id,src.original_amount,pool_hours,allocation_basis,btrim(approval_note),actor) on conflict(expense_id) do nothing;
 select * into p from private.production_overhead_pools where expense_id=target_expense for update;
 if p.total_hours<>pool_hours or p.basis<>allocation_basis then raise exception 'Overhead pool approved basis and total hours cannot change';end if;
 select coalesce(sum(hours),0),coalesce(sum(amount),0) into used_hours,used_amount from private.production_overhead_allocations where expense_id=target_expense and released_at is null;
 if order_hours>p.total_hours-used_hours then raise exception 'Overhead allocation exceeds remaining usage hours';end if;
 v_amount:=case when order_hours=p.total_hours-used_hours then p.original_amount-used_amount else trunc(p.original_amount*order_hours/p.total_hours,2) end;
 if v_amount<=0 or v_amount>p.original_amount-used_amount then raise exception 'Overhead allocation exceeds available expense amount or rounds to zero';end if;
 insert into private.production_overhead_allocations(order_id,expense_id,expense_account_id,hours,amount,allocated_by) values(o.id,target_expense,p.expense_account_id,order_hours,v_amount,actor);
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('production_orders',o.id::text,'production_overhead_linked',actor,jsonb_build_object('expense_id',target_expense,'hours',order_hours,'total_hours',pool_hours,'basis',allocation_basis,'basis_note',approval_note,'amount',v_amount));
 return jsonb_build_object('amount',v_amount);
end $$;
revoke all on function public.link_production_overhead(uuid,uuid,text,numeric,numeric,text) from public,anon,authenticated;
grant execute on function public.link_production_overhead(uuid,uuid,text,numeric,numeric,text) to authenticated;
create function public.unlink_production_overhead(target_order uuid,target_expense uuid,reason text) returns jsonb language plpgsql security definer set search_path to '' as $$
declare o public.production_orders%rowtype;actor uuid:=auth.uid();
begin
 if actor is null or not coalesce(public.is_current_profile_active(),false) or coalesce(public.current_identity_role(),'') not in ('owner','manager') or not coalesce(private.production_action_allowed('production_complete'),false) then raise exception using errcode='42501',message='Production overhead allocation access required';end if;
 if nullif(btrim(reason),'') is null then raise exception 'Overhead unlink reason required';end if;
 select * into o from public.production_orders where id=target_order for update;
 if not found or o.status not in ('released','in_progress') then raise exception 'Released stock production order required for overhead allocation';end if;
 perform 1 from public.expenses where id=target_expense for update;
 update private.production_overhead_allocations set released_at=now(),released_by=actor,release_reason=btrim(reason) where order_id=o.id and expense_id=target_expense and released_at is null;
 if found then insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('production_orders',o.id::text,'production_overhead_unlinked',actor,jsonb_build_object('expense_id',target_expense,'reason',reason));end if;
 return jsonb_build_object('ok',true);
end $$;
revoke all on function public.unlink_production_overhead(uuid,uuid,text) from public,anon,authenticated;
grant execute on function public.unlink_production_overhead(uuid,uuid,text) to authenticated;
create function private.production_linked_overhead_cost(target_order uuid,posting_date date) returns numeric language plpgsql stable set search_path to '' as $$
declare n integer;valid_n integer;total numeric;
begin
 select count(*),sum(amount) into n,total from private.production_overhead_allocations where order_id=target_order and released_at is null;
 if n=0 then return null;end if;
 select count(*) into valid_n from private.production_overhead_allocations a join private.production_overhead_pools p on p.expense_id=a.expense_id
 join public.expenses e on e.id=p.expense_id and e.cancelled_at is null and e.project_id is null and e.actual_cost_entry_id is null and e.cost_posting_status='not_posted' and e.net_amount=p.original_amount
 join public.accounting_journal_entries j on j.id=p.journal_id and j.status='posted' and j.reversed_by_entry_id is null and not j.master_overridden and j.entry_date=e.expense_date
 join public.accounting_source_links sl on sl.journal_entry_id=j.id and sl.source_module='expenses' and sl.source_event='expense_posted' and sl.source_record_id=e.id::text and sl.link_status='active' and sl.source_line_id is null
 join public.accounting_journal_lines l on l.journal_entry_id=j.id and l.source_line_id='expense' and l.account_id=a.expense_account_id and l.debit=p.original_amount and l.credit=0
 where a.order_id=target_order and a.released_at is null and date_trunc('month',e.expense_date)=date_trunc('month',posting_date) and e.expense_date<=posting_date;
 if n<>valid_n then raise exception 'Linked overhead source invalid or outside completion month';end if;
 return total;
end $$;
revoke all on function private.production_linked_overhead_cost(uuid,date) from public,anon,authenticated;
create function private.release_cancelled_production_overhead() returns trigger language plpgsql security definer set search_path to '' as $$
begin
 if new.status='cancelled' and old.status is distinct from new.status then update private.production_overhead_allocations set released_at=now(),released_by=auth.uid(),release_reason='Production order cancelled' where order_id=new.id and released_at is null;end if;return new;
end $$;
revoke all on function private.release_cancelled_production_overhead() from public,anon,authenticated;
create trigger release_cancelled_production_overhead after update of status on public.production_orders for each row execute function private.release_cancelled_production_overhead();
create function private.guard_production_overhead_expense() returns trigger language plpgsql security definer set search_path to '' as $$
declare dedicated boolean;
begin
 if tg_op<>'DELETE' then
  select exists(select 1 from public.accounting_accounts where id=new.expense_account_id and account_code='6.15') into dedicated;
  if dedicated and (new.project_id is not null or new.actual_cost_entry_id is not null or new.cost_posting_status not in ('not_posted','reversed')) then raise exception 'Production overhead expenses cannot be allocated to projects';end if;
 end if;
 if tg_op<>'INSERT' and exists(select 1 from private.production_overhead_allocations where expense_id=old.id and released_at is null) then raise exception 'Production overhead allocated expense is protected';end if;
 if tg_op='DELETE' then return old;end if;return new;
end $$;
revoke all on function private.guard_production_overhead_expense() from public,anon,authenticated;
create trigger guard_production_overhead_expense before insert or update or delete on public.expenses for each row execute function private.guard_production_overhead_expense();
create function private.guard_production_overhead_project_allocation() returns trigger language plpgsql security definer set search_path to '' as $$
begin
 if exists(select 1 from public.expenses e join public.accounting_accounts a on a.id=e.expense_account_id and a.account_code='6.15' where e.id=new.expense_id) then raise exception 'Production overhead expenses cannot be allocated to projects';end if;return new;
end $$;
revoke all on function private.guard_production_overhead_project_allocation() from public,anon,authenticated;
create trigger guard_production_overhead_project_allocation before insert or update on public.expense_project_allocations for each row execute function private.guard_production_overhead_project_allocation();
create function private.guard_production_overhead_journal() returns trigger language plpgsql security definer set search_path to '' as $$
declare old_j uuid;new_j uuid;
begin
 if tg_table_name='accounting_journal_entries' then old_j:=old.id;
 else
  if tg_op<>'INSERT' then old_j:=old.journal_entry_id;end if;
  if tg_op<>'DELETE' then new_j:=new.journal_entry_id;end if;
 end if;
 if exists(select 1 from private.production_overhead_pools p join private.production_overhead_allocations a on a.expense_id=p.expense_id and a.released_at is null where p.journal_id in (old_j,new_j)) then raise exception 'Production overhead allocated journal is protected';end if;
 if tg_op='DELETE' then return old;end if;return new;
end $$;
revoke all on function private.guard_production_overhead_journal() from public,anon,authenticated;
create trigger guard_production_overhead_entry before update or delete on public.accounting_journal_entries for each row execute function private.guard_production_overhead_journal();
create trigger guard_production_overhead_lines before insert or update or delete on public.accounting_journal_lines for each row execute function private.guard_production_overhead_journal();
create trigger guard_production_overhead_source before insert or update or delete on public.accounting_source_links for each row execute function private.guard_production_overhead_journal();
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
CREATE OR REPLACE FUNCTION private.apply_production_output_loss()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
   if abs(wip_total+round(coalesce((new.metadata->>'effective_labor_cost')::numeric,o.labor_cost,0),2)+round(coalesce((new.metadata->>'effective_overhead_cost')::numeric,o.overhead_cost,0),2)-total)>0.02 then raise exception 'Production WIP does not reconcile to manufacturing cost'; end if;
 end if;
 split:=private.production_loss_split(o.qty,accepted,pct,total);
 new.unit_cost:=round((split->>'capitalized_total_cost')::numeric/accepted,4);
 new.metadata:=new.metadata||split||jsonb_build_object('cost_basis','quality_output_loss_split_v1');
 return new;
end $function$;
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

  labor_base:=round(coalesce((new.metadata->>'effective_labor_cost')::numeric,production_order.labor_cost,0),2);
  overhead_base:=round(coalesce((new.metadata->>'effective_overhead_cost')::numeric,production_order.overhead_cost,0),2);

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

    if labor_base>0 and new.metadata->>'actual_daily_labor_cost' is not null then
      select absorption_lines||coalesce(jsonb_agg(jsonb_build_object('account_id',a.expense_account_id,'debit',0,'credit',a.amount,'description','تحميل استحقاق عمالة يومية فعلي على الإنتاج','source_line_id','labor_clearing','reference',reference_value||':'||a.shift_id::text) order by a.shift_id),'[]'::jsonb)
      into absorption_lines from private.production_daily_labor_allocations a where a.order_id=production_order.id and a.released_at is null;
    elsif labor_base>0 then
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

    if overhead_base>0 and new.metadata->>'actual_variable_overhead_cost' is not null then
      select absorption_lines||coalesce(jsonb_agg(jsonb_build_object('account_id',a.expense_account_id,'debit',0,'credit',a.amount,'description','تحميل التكاليف الصناعية المتغيرة الفعلية','source_line_id','overhead_clearing','reference',reference_value||':'||a.expense_id::text) order by a.expense_id),'[]'::jsonb)
      into absorption_lines from private.production_overhead_allocations a where a.order_id=production_order.id and a.released_at is null;
    elsif overhead_base>0 then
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
    'labor_sources',coalesce((select jsonb_agg(jsonb_build_object('shift_id',a.shift_id,'worker_name',d.worker_name,'work_date',d.work_date,'amount',a.amount,'journal',j.entry_number) order by d.work_date,a.shift_id) from private.production_daily_labor_allocations a join public.daily_labor d on d.id=a.shift_id join public.accounting_journal_entries j on j.id=a.journal_id where a.order_id=o.id and a.released_at is null),'[]'::jsonb),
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
commit;