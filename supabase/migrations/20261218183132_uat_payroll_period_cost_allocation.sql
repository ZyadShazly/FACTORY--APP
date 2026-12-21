-- NEXTEP | dated payroll overtime and protected payroll period cost allocation.
alter table public.payroll add column overtime_details jsonb not null default '[]'::jsonb;

create function private.validate_payroll_overtime_details() returns trigger language plpgsql set search_path='' as $$
declare item jsonb; dt date; h numeric; hrs numeric:=0; seen date[]:='{}';
begin
 if tg_op='UPDATE' and old.status in ('approved','paid') and new.overtime_details is distinct from old.overtime_details then raise exception 'لا يمكن تعديل تفاصيل الإضافي بعد اعتماد المسير'; end if;
 if jsonb_typeof(new.overtime_details)<>'array' then raise exception 'تفاصيل الإضافي يجب أن تكون قائمة'; end if;
 for item in select value from jsonb_array_elements(new.overtime_details) loop
  dt:=(item->>'date')::date; h:=(item->>'hours')::numeric;
  if dt is null or h is null or h::text in ('NaN','Infinity','-Infinity') or h<=0 or h>24 or h<>round(h,2) or date_trunc('month',dt)::date<>new.payroll_month or dt=any(seen) then raise exception 'سجل تاريخًا واحدًا وساعات صحيحة لكل يوم إضافي داخل شهر المسير'; end if;
  seen:=array_append(seen,dt); hrs:=hrs+h;
 end loop;
 if jsonb_array_length(new.overtime_details)>0 and hrs<>new.overtime_hours then raise exception 'مجموع ساعات الإضافي المؤرخة لا يساوي ساعات المسير'; end if;
 return new;
end $$;
create trigger validate_payroll_overtime_details before insert or update on public.payroll for each row execute function private.validate_payroll_overtime_details();

create table private.payroll_period_allocations (
 id uuid primary key default gen_random_uuid(),
 payroll_id uuid not null references public.payroll(id) on delete restrict,
 order_id uuid references public.production_orders(id) on delete restrict,
 project_id uuid references public.projects(id) on delete restrict,
 date_from date not null, date_to date not null,
 salary_amount numeric(18,2) not null check(salary_amount>=0),
 overtime_amount numeric(18,2) not null check(overtime_amount>=0),
 amount numeric(18,2) generated always as (salary_amount+overtime_amount) stored,
 journal_id uuid not null references public.accounting_journal_entries(id) on delete restrict,
 expense_account_id uuid not null references public.accounting_accounts(id) on delete restrict,
 actual_cost_entry_id uuid references public.project_actual_cost_entries(id) on delete restrict,
 allocated_by uuid not null references public.profiles(id), allocated_at timestamptz not null default now(),
 released_at timestamptz, released_by uuid references public.profiles(id), release_reason text,
 check(num_nonnulls(order_id,project_id)=1), check(date_from<=date_to),
 check(date_trunc('month',date_from)=date_trunc('month',date_to)), check(salary_amount+overtime_amount>0)
);
alter table private.payroll_period_allocations enable row level security;
revoke all on private.payroll_period_allocations from public,anon,authenticated;
create index payroll_period_active on private.payroll_period_allocations(payroll_id,date_from,date_to) where released_at is null;
create index payroll_period_order_active on private.payroll_period_allocations(order_id) where released_at is null;
create unique index payroll_period_actual_entry on private.payroll_period_allocations(actual_cost_entry_id) where actual_cost_entry_id is not null;

create function private.assert_payroll_period_access(target_order uuid,target_project uuid,write_access boolean) returns void language plpgsql security definer set search_path='' as $$
begin
 if auth.uid() is null or not public.is_current_profile_active() or not public.has_permission('payroll_view') or num_nonnulls(target_order,target_project)<>1 then raise exception using errcode='42501',message='صلاحية عرض الرواتب مطلوبة';end if;
 if target_order is not null then
  if public.current_identity_role() not in ('owner','manager') or not private.production_action_allowed('production_complete') then raise exception using errcode='42501',message='صلاحية تحميل تكلفة الإنتاج مطلوبة';end if;
  if not exists(select 1 from public.production_orders o where o.id=target_order and o.project_id is null and (not write_access or o.status in ('released','in_progress'))) then raise exception 'اختر أمر إنتاج مخزون مصدرًا أو قيد التنفيذ';end if;
 else
  if not private.project_can_view(target_project) or not private.actual_cost_has_permission(case when write_access then 'project_actual_cost_create' else 'project_actual_cost_view' end) or (write_access and not private.actual_cost_has_permission('project_actual_cost_submit')) then raise exception using errcode='42501',message='صلاحية تكلفة المشروع مطلوبة';end if;
 end if;
end $$;

create function private.payroll_period_quote(target_employee uuid,from_date date,to_date date) returns jsonb language plpgsql stable set search_path='' as $$
declare p public.payroll%rowtype; e public.employees%rowtype; fixed_salary numeric; days_count int; salary_part numeric; ot_part numeric:=0; used_salary numeric; used_ot numeric; used_days int; ready boolean:=false; issue text; j uuid; expense uuid; gross numeric; ot_hours numeric:=0;
begin
 if from_date is null or to_date is null or from_date>to_date or date_trunc('month',from_date)<>date_trunc('month',to_date) then raise exception 'اختر فترة صحيحة داخل شهر واحد'; end if;
 select * into e from public.employees where id=target_employee;
 if not found or (e.hire_date is not null and from_date<e.hire_date) then raise exception 'الموظف غير موجود أو الفترة قبل تاريخ التعيين';end if;
 select * into p from public.payroll where employee_id=e.id and payroll_month=date_trunc('month',from_date)::date;
 days_count:=to_date-from_date+1;
 if p.id is null then fixed_salary:=coalesce(e.base_salary,0)+coalesce(e.housing_allowance,0)+coalesce(e.transport_allowance,0)+coalesce(e.other_allowance,0);issue:='لم يتم إنشاء مسير الشهر؛ القيمة تقديرية ولا تشمل إضافيًا غير مسجل';
 else
  fixed_salary:=coalesce(p.base_salary,0)+coalesce(p.housing_allowance,0)+coalesce(p.transport_allowance,0)+coalesce(p.other_allowance,0);
  if p.overtime_hours>0 and jsonb_array_length(p.overtime_details)=0 then issue:='الإضافي غير مؤرخ في المسير؛ سجل تفصيله قبل اعتماد التكلفة';
  else select coalesce(sum((x->>'hours')::numeric),0) into ot_hours from jsonb_array_elements(p.overtime_details) x where (x->>'date')::date between from_date and to_date;ot_part:=round(ot_hours*p.overtime_rate,2);end if;
  if issue is null and p.status not in ('approved','paid') then issue:='المسير غير معتمد؛ القيمة تقديرية';end if;
  if p.project_id is not null or p.actual_cost_entry_id is not null or coalesce(p.cost_posting_status,'not_posted')<>'not_posted' then issue:='المسير مرتبط بتكلفة مشروع بالفعل';end if;
 end if;
 select coalesce(sum(a.salary_amount),0),coalesce(sum(a.overtime_amount),0),coalesce(sum(a.date_to-a.date_from+1),0) into used_salary,used_ot,used_days from private.payroll_period_allocations a where a.payroll_id=p.id and a.released_at is null;
 salary_part:=round(fixed_salary*days_count/30,2);
 if used_days+days_count=30 then salary_part:=fixed_salary-used_salary;end if;
 if used_days+days_count>30 or used_salary+salary_part>fixed_salary or used_ot+ot_part>coalesce(p.overtime_amount,0) then issue:='الفترة تتجاوز المتاح من راتب الشهر أو الإضافي';end if;
 if exists(select 1 from private.payroll_period_allocations a where a.payroll_id=p.id and a.released_at is null and daterange(a.date_from,a.date_to,'[]') && daterange(from_date,to_date,'[]')) then issue:='الفترة متداخلة مع تحميل سابق لنفس الموظف';end if;
 if p.id is not null and issue is null then
  select l.journal_entry_id,l.account_id,l.debit into j,expense,gross from public.accounting_source_links sl join public.accounting_journal_entries je on je.id=sl.journal_entry_id and je.status='posted' and je.reversed_by_entry_id is null and not je.master_overridden join public.accounting_journal_lines l on l.journal_entry_id=je.id and l.source_line_id='payroll_expense' and l.credit=0 and l.project_id is null where sl.source_module='payroll' and sl.source_event='payroll_accrual_posted' and sl.source_record_id=p.id::text and sl.link_status='active' and sl.source_line_id is null;
  if j is null or gross<>round(p.net_salary+p.deductions+p.advances,2) or used_salary+used_ot+salary_part+ot_part>gross then issue:='قيد استحقاق الراتب غير متاح أو غير مطابق';end if;
 end if;
 if salary_part+ot_part<=0 then issue:='التكلفة يجب أن تكون أكبر من صفر';end if;
 ready:=issue is null;
 return jsonb_build_object('employee_id',e.id,'employee_name',e.full_name,'payroll_id',p.id,'payroll_status',p.status,'from',from_date,'to',to_date,'days',days_count,'monthly_salary',fixed_salary,'daily_rate',round(fixed_salary/30,2),'salary_amount',salary_part,'overtime_hours',ot_hours,'overtime_amount',ot_part,'amount',salary_part+ot_part,'ready',ready,'issue',issue,'journal_id',j,'expense_account_id',expense);
end $$;

create function public.get_payroll_period_cost_options(target_order uuid,target_project uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 perform private.assert_payroll_period_access(target_order,target_project,false);
 return jsonb_build_object('employees',coalesce((select jsonb_agg(jsonb_build_object('id',e.id,'name',e.full_name) order by e.full_name) from public.employees e where e.status='active' or exists(select 1 from public.payroll p where p.employee_id=e.id and p.status in ('approved','paid'))),'[]'::jsonb),'allocations',coalesce((select jsonb_agg(to_jsonb(a)||jsonb_build_object('employee_name',e.full_name,'journal',j.entry_number,'project_status',c.status) order by a.allocated_at desc) from private.payroll_period_allocations a join public.payroll p on p.id=a.payroll_id join public.employees e on e.id=p.employee_id join public.accounting_journal_entries j on j.id=a.journal_id left join public.project_actual_cost_entries c on c.id=a.actual_cost_entry_id where (a.order_id=target_order or a.project_id=target_project) and a.released_at is null),'[]'::jsonb));
end $$;

create function public.preview_payroll_period_cost(target_order uuid,target_project uuid,target_employee uuid,from_date date,to_date date) returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 perform private.assert_payroll_period_access(target_order,target_project,true);
 if target_order is not null and exists(select 1 from public.production_orders where id=target_order and from_date<order_date) then raise exception 'الفترة لا تسبق تاريخ أمر الإنتاج';end if;
 if target_project is not null then if exists(select 1 from public.project_cost_freezes f where f.project_id=target_project and f.active and daterange(f.freeze_from,f.freeze_to,'[]') && daterange(from_date,to_date,'[]')) then raise exception 'الفترة تتقاطع مع فترة تكلفة مشروع مقفلة';end if;end if;
 return private.payroll_period_quote(target_employee,from_date,to_date);
end $$;

create function public.submit_payroll_period_cost(target_order uuid,target_project uuid,target_employee uuid,from_date date,to_date date) returns jsonb language plpgsql security definer set search_path='' as $$
declare q jsonb; a private.payroll_period_allocations%rowtype; entry_id uuid; p uuid; actor uuid:=auth.uid();
begin
 perform private.assert_payroll_period_access(target_order,target_project,true);
 if target_order is not null then perform 1 from public.production_orders where id=target_order for update;else perform 1 from public.projects where id=target_project for update;end if;
 select id into p from public.payroll where employee_id=target_employee and payroll_month=date_trunc('month',from_date)::date for update;
 if p is null then raise exception 'اعتمد مسير الراتب أولًا';end if;
 select * into a from private.payroll_period_allocations where payroll_id=p and order_id is not distinct from target_order and project_id is not distinct from target_project and date_from=from_date and date_to=to_date and released_at is null;
 if found then return to_jsonb(a);end if;
 q:=public.preview_payroll_period_cost(target_order,target_project,target_employee,from_date,to_date);
 if not (q->>'ready')::boolean then raise exception '%',q->>'issue';end if;
 perform 1 from public.accounting_journal_entries where id=(q->>'journal_id')::uuid for update;
 q:=public.preview_payroll_period_cost(target_order,target_project,target_employee,from_date,to_date);
 if not (q->>'ready')::boolean then raise exception '%',q->>'issue';end if;
 insert into private.payroll_period_allocations(payroll_id,order_id,project_id,date_from,date_to,salary_amount,overtime_amount,journal_id,expense_account_id,allocated_by)
 values(p,target_order,target_project,from_date,to_date,(q->>'salary_amount')::numeric,(q->>'overtime_amount')::numeric,(q->>'journal_id')::uuid,(q->>'expense_account_id')::uuid,actor) returning * into a;
 if target_project is not null then
  insert into public.project_actual_cost_entries(project_id,cost_category,source_type,source_id,source_line_reference,source_revision,source_reference_key,description,quantity,unit,unit_cost,cost_date,status,submitted_by,submitted_at,created_by,updated_by,metadata)
  values(target_project,'labor','payroll_period_allocation',a.id,'main',1,'payroll_period_allocation:'||a.id||':main:1',concat('تكلفة راتب: ',q->>'employee_name',' — ',from_date,' إلى ',to_date),1,'فترة',a.amount,to_date,'submitted',actor,now(),actor,actor,q)
  returning id into entry_id;
  update private.payroll_period_allocations set actual_cost_entry_id=entry_id where id=a.id returning * into a;
 end if;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('payroll',p::text,'payroll_period_cost_allocated',actor,to_jsonb(a));
 return to_jsonb(a);
end $$;

create function public.release_payroll_period_cost(target_allocation uuid,reason text) returns void language plpgsql security definer set search_path='' as $$
declare a private.payroll_period_allocations%rowtype;
begin
 select * into a from private.payroll_period_allocations where id=target_allocation;
 if not found or a.order_id is null then raise exception 'هذا التحميل لا يمكن فكه من أمر الإنتاج';end if;
 perform private.assert_payroll_period_access(a.order_id,null,true);
 perform 1 from public.production_orders where id=a.order_id for update;
 perform private.assert_payroll_period_access(a.order_id,null,true);
 perform 1 from public.payroll where id=a.payroll_id for update;
 if btrim(coalesce(reason,''))='' then raise exception 'سبب الإلغاء مطلوب';end if;
 update private.payroll_period_allocations set released_at=now(),released_by=auth.uid(),release_reason=btrim(reason) where id=a.id and released_at is null;
 if found then insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('payroll',a.payroll_id::text,'payroll_period_cost_released',auth.uid(),jsonb_build_object('allocation_id',a.id,'reason',reason));end if;
end $$;

-- Guard the original accrued expense against edits or a second direct project assignment.
create function private.guard_allocated_payroll_period() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if exists(select 1 from private.payroll_period_allocations where payroll_id=old.id and released_at is null) then
  if tg_op='DELETE' then raise exception 'الراتب مرتبط بتحميل تكلفة';end if;
  if row(new.employee_id,new.payroll_month,new.base_salary,new.housing_allowance,new.transport_allowance,new.other_allowance,new.overtime_hours,new.overtime_rate,new.overtime_details,new.deductions,new.advances,new.bonuses,new.project_id,new.actual_cost_entry_id,new.cost_posting_status) is distinct from row(old.employee_id,old.payroll_month,old.base_salary,old.housing_allowance,old.transport_allowance,old.other_allowance,old.overtime_hours,old.overtime_rate,old.overtime_details,old.deductions,old.advances,old.bonuses,old.project_id,old.actual_cost_entry_id,old.cost_posting_status) or new.status not in ('approved','paid') then raise exception 'الراتب مرتبط بتحميل تكلفة؛ فك التحميل قبل التعديل';end if;
 end if;
 if tg_op='DELETE' then return old;end if;return new;
end $$;
create trigger guard_allocated_payroll_period before update or delete on public.payroll for each row execute function private.guard_allocated_payroll_period();

create function private.guard_payroll_period_journal() returns trigger language plpgsql security definer set search_path='' as $$
declare old_j uuid;new_j uuid;
begin
 if tg_table_name='accounting_journal_entries' then old_j:=old.id;
 else
 if tg_op<>'INSERT' then old_j:=old.journal_entry_id;end if;
 if tg_op<>'DELETE' then new_j:=new.journal_entry_id;end if;
 end if;
 if exists(select 1 from private.payroll_period_allocations where journal_id in (old_j,new_j) and released_at is null) then raise exception 'قيد استحقاق الراتب مرتبط بتحميل تكلفة';end if;
 if tg_op='DELETE' then return old;end if;return new;
end $$;
create trigger payroll_period_journal_guard before update or delete on public.accounting_journal_entries for each row execute function private.guard_payroll_period_journal();
create trigger payroll_period_line_guard before insert or update or delete on public.accounting_journal_lines for each row execute function private.guard_payroll_period_journal();
create trigger payroll_period_source_guard before update or delete on public.accounting_source_links for each row execute function private.guard_payroll_period_journal();

create function private.guard_payroll_period_project_cost() returns trigger language plpgsql security definer set search_path='' as $$
declare a private.payroll_period_allocations%rowtype;
begin
 if tg_op='DELETE' then if old.source_type='payroll_period_allocation' then raise exception 'اعكس أو ارفض تكلفة الراتب بدل حذفها';end if;return old;end if;
 if tg_op='UPDATE' and old.source_type='payroll_period_allocation' and new.source_type is distinct from old.source_type then raise exception 'مصدر تكلفة الراتب محمي';end if;
 if new.source_type<>'payroll_period_allocation' then return new;end if;
 select * into a from private.payroll_period_allocations where id=new.source_id for update;
 if not found or a.released_at is not null or a.project_id is distinct from new.project_id or new.cost_category<>'labor' or new.quantity*new.unit_cost<>a.amount or new.cost_date<>a.date_to or new.source_reference_key<>'payroll_period_allocation:'||a.id||':main:1' or (a.actual_cost_entry_id is not null and a.actual_cost_entry_id<>new.id) then raise exception 'مصدر تكلفة الراتب غير مطابق';end if;
 if tg_op='INSERT' and new.status<>'submitted' then raise exception 'تكلفة الراتب تبدأ كمرسلة للاعتماد';end if;
 if new.status='approved' and not exists(select 1 from public.accounting_journal_entries j where j.id=a.journal_id and j.status='posted' and j.reversed_by_entry_id is null and not j.master_overridden) then raise exception 'قيد الراتب غير صالح';end if;
 return new;
end $$;
create trigger guard_payroll_period_project_cost before insert or update or delete on public.project_actual_cost_entries for each row execute function private.guard_payroll_period_project_cost();
create function private.release_payroll_period_project_cost() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new.source_type='payroll_period_allocation' and new.status in ('rejected','reversed') and old.status is distinct from new.status then
  update private.payroll_period_allocations set released_at=now(),released_by=auth.uid(),release_reason=coalesce(new.rejection_reason,new.reversal_reason,new.status) where id=new.source_id and released_at is null;
 end if;return new;
end $$;
create trigger release_payroll_period_project_cost after update of status on public.project_actual_cost_entries for each row execute function private.release_payroll_period_project_cost();

revoke all on function public.get_payroll_period_cost_options(uuid,uuid),public.preview_payroll_period_cost(uuid,uuid,uuid,date,date),public.submit_payroll_period_cost(uuid,uuid,uuid,date,date),public.release_payroll_period_cost(uuid,text) from public,anon;
grant execute on function public.get_payroll_period_cost_options(uuid,uuid),public.preview_payroll_period_cost(uuid,uuid,uuid,date,date),public.submit_payroll_period_cost(uuid,uuid,uuid,date,date),public.release_payroll_period_cost(uuid,text) to authenticated;
revoke all on function private.assert_payroll_period_access(uuid,uuid,boolean),private.payroll_period_quote(uuid,date,date) from public,anon,authenticated;

CREATE OR REPLACE FUNCTION public.create_payroll_draft(target_employee uuid, target_month date, payload jsonb, command_id uuid DEFAULT gen_random_uuid())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  employee_row public.employees%rowtype;
  saved public.payroll%rowtype;
  overtime_hours numeric:=coalesce(nullif(payload->>'overtime_hours','')::numeric,0);
  overtime_rate numeric:=coalesce(nullif(payload->>'overtime_rate','')::numeric,0);
  deductions numeric:=coalesce(nullif(payload->>'deductions','')::numeric,0);
  bonuses numeric:=coalesce(nullif(payload->>'bonuses','')::numeric,0);
  advances numeric:=coalesce(nullif(payload->>'advances','')::numeric,0);
  schedule_count integer:=0;
  work_days integer:=null;
  work_minutes integer:=null;
  calendar_value bigint:=null;
begin
  if auth.uid() is null or not public.is_current_profile_active()
     or not (public.current_identity_role() in ('owner','manager') or public.has_permission('payroll_create')) then
    raise exception using errcode='42501',message='Payroll create permission required';
  end if;

  if command_id is null then
    raise exception using errcode='22023',message='Command id is required';
  end if;

  select * into saved
  from public.payroll
  where payroll.command_id=create_payroll_draft.command_id;
  if found then return to_jsonb(saved); end if;

