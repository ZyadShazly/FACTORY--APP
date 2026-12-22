BEGIN;
-- Production release: exact UAT function bodies plus verified schema deltas. No UAT rows copied.
set local lock_timeout='5s';
set local statement_timeout='120s';
lock table public.accounting_journal_entries,public.accounting_journal_lines in share row exclusive mode;
create temporary table nextep_release_financial_before on commit drop as
select (select md5(coalesce(string_agg((to_jsonb(e)-'description'-'updated_at')::text,'|' order by e.id),'')) from public.accounting_journal_entries e) entries,
(select md5(coalesce(string_agg((to_jsonb(l)-'description'-'updated_at')::text,'|' order by l.id),'')) from public.accounting_journal_lines l) lines;
do $$ begin
if to_regclass('private.payroll_period_allocations') is not null or to_regclass('private.project_revenue_recognitions') is not null or to_regclass('private.project_wip_events') is not null then raise exception 'Unexpected partial schema, stop release'; end if;
if (select count(*) from public.accounting_accounts where account_code in ('4.1','1.1.08','5.3') and is_active and is_posting)<>3 then raise exception 'Missing project revenue mapping accounts'; end if;
end $$;
alter table public.payroll add column overtime_details jsonb not null default '[]'::jsonb;


create table private.payroll_period_allocations (
 id uuid primary key default gen_random_uuid(),
 payroll_id uuid not null references public.payroll(id) on delete restrict,
 order_id uuid references public.production_orders(id) on delete restrict,
 project_id uuid references public.projects(id) on delete restrict,
 date_from date not null, date_to date not null,
 salary_amount numeric(18,2) not null check(salary_amount>=0),
 overtime_amount numeric(18,2) not null check(overtime_amount>=0),
 amount numeric(18,2) generated always as (salary_amount+overtime_amount) stored,
 journal_id uuid references public.accounting_journal_entries(id) on delete restrict,
 expense_account_id uuid references public.accounting_accounts(id) on delete restrict,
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



alter table private.payroll_period_allocations add column allocation_basis text not null default 'period', add column original_amount numeric, add column reconciled_amount numeric, add column reconciliation_difference numeric, add column reconciled_at timestamptz, add column reconciled_by uuid, add constraint payroll_period_allocation_basis_ck check(allocation_basis in ('period','amount'));

insert into public.accounting_mapping_definitions(
  mapping_key,label_ar,label_en,module,expected_account_types,suggested_account_code,
  description,required_for_auto_posting,is_active,sort_order
) values
(
  'project_revenue','إيرادات المشروعات','Project Revenue','projects',
  array['revenue']::text[],'4.1',
  'الإيراد الصافي عند اعتماد تسليم المشروع أو مرحلة قابلة للفوترة.',true,true,86
),(
  'project_wip','إنتاج تحت التشغيل للمشروعات','Project WIP','projects',
  array['asset']::text[],'1.1.08',
  'رصيد التكلفة المتراكمة للمشروع قبل التسليم.',true,true,87
),(
  'project_cost_of_revenue','تكلفة إيراد المشروعات','Project Cost of Revenue','projects',
  array['cost_of_sales','expense']::text[],'5.3',
  'الحساب المقابل لتجميع وإخراج تكلفة المشروع من WIP.',true,true,88
)
on conflict (mapping_key) do update set
  label_ar=excluded.label_ar,label_en=excluded.label_en,module=excluded.module,
  expected_account_types=excluded.expected_account_types,
  suggested_account_code=excluded.suggested_account_code,
  description=excluded.description,required_for_auto_posting=excluded.required_for_auto_posting,
  is_active=true,sort_order=excluded.sort_order;

insert into public.accounting_account_mappings(
  id,mapping_key,scope_type,scope_value,account_id,is_active,created_at,updated_at
)
select gen_random_uuid(),'project_revenue','global','',a.id,true,now(),now()
from public.accounting_accounts a
where a.account_code='4.1' and not exists(
  select 1 from public.accounting_account_mappings m
  where lower(btrim(m.mapping_key))='project_revenue'
    and lower(btrim(m.scope_type))='global'
    and lower(btrim(m.scope_value))=''
    and m.is_active
);

insert into public.accounting_account_mappings(
  id,mapping_key,scope_type,scope_value,account_id,is_active,created_at,updated_at
)
select gen_random_uuid(),'project_wip','global','',a.id,true,now(),now()
from public.accounting_accounts a
where a.account_code='1.1.08' and not exists(
  select 1 from public.accounting_account_mappings m
  where lower(btrim(m.mapping_key))='project_wip'
    and lower(btrim(m.scope_type))='global'
    and lower(btrim(m.scope_value))=''
    and m.is_active
);

insert into public.accounting_account_mappings(
  id,mapping_key,scope_type,scope_value,account_id,is_active,created_at,updated_at
)
select gen_random_uuid(),'project_cost_of_revenue','global','',a.id,true,now(),now()
from public.accounting_accounts a
where a.account_code='5.3' and not exists(
  select 1 from public.accounting_account_mappings m
  where lower(btrim(m.mapping_key))='project_cost_of_revenue'
    and lower(btrim(m.scope_type))='global'
    and lower(btrim(m.scope_value))=''
    and m.is_active
);

create table if not exists private.project_revenue_recognitions(
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references public.projects(id) on delete restrict,
  customer_id uuid not null references public.customers(id) on delete restrict,
  recognition_date date not null,
  recognition_type text not null default 'delivery'
    check (recognition_type in ('delivery','milestone','adjustment')),
  net_amount numeric(18,2) not null check(net_amount>0),
  tax_rate numeric(7,4) not null default 0 check(tax_rate between 0 and 100),
  tax_amount numeric(18,2) generated always as(round(net_amount*tax_rate/100,2)) stored,
  gross_amount numeric(18,2) generated always as(net_amount+round(net_amount*tax_rate/100,2)) stored,
  source_reference text not null unique,
  command_id uuid not null unique,
  journal_entry_id uuid references public.accounting_journal_entries(id) on delete restrict,
  status text not null default 'posted' check(status in ('posted','reversed')),
  reversed_by uuid references public.profiles(id) on delete restrict,
  reversed_at timestamptz,
  reversal_reason text,
  created_by uuid not null references public.profiles(id) on delete restrict,
  created_at timestamptz not null default now()
);

create index if not exists project_revenue_recognitions_project_idx
  on private.project_revenue_recognitions(project_id,recognition_date);

create table if not exists private.project_wip_events(
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references public.projects(id) on delete restrict,
  event_type text not null check(event_type in ('accumulate','release')),
  event_date date not null,
  amount numeric(18,2) not null check(amount>0),
  source_reference text not null unique,
  command_id uuid not null unique,
  journal_entry_id uuid references public.accounting_journal_entries(id) on delete restrict,
  recognition_id uuid references private.project_revenue_recognitions(id) on delete restrict,
  reason text not null check(length(btrim(reason))>=3),
  status text not null default 'posted' check(status in ('posted','reversed')),
  reversed_by uuid references public.profiles(id) on delete restrict,
  reversed_at timestamptz,
  reversal_reason text,
  created_by uuid not null references public.profiles(id) on delete restrict,
  created_at timestamptz not null default now()
);

create index if not exists project_wip_events_project_idx
  on private.project_wip_events(project_id,event_date);

alter table private.project_revenue_recognitions enable row level security;
alter table private.project_wip_events enable row level security;
revoke all on private.project_revenue_recognitions,private.project_wip_events from public,anon,authenticated;



CREATE OR REPLACE FUNCTION private.validate_payroll_overtime_details()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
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
end $function$;

CREATE OR REPLACE FUNCTION private.assert_payroll_period_access(target_order uuid, target_project uuid, write_access boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if auth.uid() is null or not public.is_current_profile_active() or not public.has_permission('payroll_view') or num_nonnulls(target_order,target_project)<>1 then raise exception using errcode='42501',message='صلاحية عرض الرواتب مطلوبة';end if;
 if target_order is not null then
  if public.current_identity_role() not in ('owner','manager') or not private.production_action_allowed('production_complete') then raise exception using errcode='42501',message='صلاحية تحميل تكلفة الإنتاج مطلوبة';end if;
  if not exists(select 1 from public.production_orders o where o.id=target_order and o.project_id is null and (not write_access or o.status in ('released','in_progress'))) then raise exception 'اختر أمر إنتاج مخزون مصدرًا أو قيد التنفيذ';end if;
 else
  if not private.project_can_view(target_project) or not private.actual_cost_has_permission(case when write_access then 'project_actual_cost_create' else 'project_actual_cost_view' end) or (write_access and not private.actual_cost_has_permission('project_actual_cost_submit')) then raise exception using errcode='42501',message='صلاحية تكلفة المشروع مطلوبة';end if;
 end if;
end $function$;

CREATE OR REPLACE FUNCTION private.payroll_period_quote(target_employee uuid, from_date date, to_date date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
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
  if p.project_id is not null or p.actual_cost_entry_id is not null or coalesce(p.cost_posting_status,'not_posted')<>'not_posted' then issue:='المسير مرتبط بتكلفة مشروع بالفعل';end if;
 end if;
 select coalesce(sum(a.salary_amount),0),coalesce(sum(a.overtime_amount),0),coalesce(sum(a.date_to-a.date_from+1),0) into used_salary,used_ot,used_days from private.payroll_period_allocations a where a.payroll_id=p.id and a.released_at is null;
 salary_part:=round(fixed_salary*days_count/30,2);
 if used_days+days_count=30 then salary_part:=fixed_salary-used_salary;end if;
 if used_days+days_count>30 or used_salary+salary_part>fixed_salary or used_ot+ot_part>coalesce(p.overtime_amount,0) then issue:='الفترة تتجاوز المتاح من راتب الشهر أو الإضافي';end if;
 if exists(select 1 from private.payroll_period_allocations a where a.payroll_id=p.id and a.released_at is null and daterange(a.date_from,a.date_to,'[]') && daterange(from_date,to_date,'[]')) then issue:='الفترة متداخلة مع تحميل سابق لنفس الموظف';end if;
 if p.id is not null and issue is null and p.status in ('approved','paid') then
  select l.journal_entry_id,l.account_id,l.debit into j,expense,gross from public.accounting_source_links sl join public.accounting_journal_entries je on je.id=sl.journal_entry_id and je.status='posted' and je.reversed_by_entry_id is null and not je.master_overridden join public.accounting_journal_lines l on l.journal_entry_id=je.id and l.source_line_id='payroll_expense' and l.credit=0 and l.project_id is null where sl.source_module='payroll' and sl.source_event='payroll_accrual_posted' and sl.source_record_id=p.id::text and sl.link_status='active' and sl.source_line_id is null;
  if j is null or gross<>round(p.net_salary+p.deductions+p.advances,2) or used_salary+used_ot+salary_part+ot_part>gross then issue:='قيد استحقاق الراتب غير متاح أو غير مطابق';end if;
 end if;
 if salary_part+ot_part<=0 then issue:='التكلفة يجب أن تكون أكبر من صفر';end if;
 ready:=issue is null;
 return jsonb_build_object('employee_id',e.id,'employee_name',e.full_name,'payroll_id',p.id,'payroll_status',p.status,'from',from_date,'to',to_date,'days',days_count,'monthly_salary',fixed_salary,'daily_rate',round(fixed_salary/30,2),'salary_amount',salary_part,'overtime_hours',ot_hours,'overtime_amount',ot_part,'amount',salary_part+ot_part,'ready',ready,'issue',issue,'journal_id',j,'expense_account_id',expense);
end $function$;

CREATE OR REPLACE FUNCTION public.get_payroll_period_cost_options(target_order uuid, target_project uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 perform private.assert_payroll_period_access(target_order,target_project,false);
 return jsonb_build_object('employees',coalesce((select jsonb_agg(jsonb_build_object('id',e.id,'name',e.full_name) order by e.full_name) from public.employees e where e.status='active' or exists(select 1 from public.payroll p where p.employee_id=e.id and p.status in ('approved','paid'))),'[]'::jsonb),'allocations',coalesce((select jsonb_agg(to_jsonb(a)||jsonb_build_object('employee_name',e.full_name,'journal',j.entry_number,'project_status',c.status) order by a.allocated_at desc) from private.payroll_period_allocations a join public.payroll p on p.id=a.payroll_id join public.employees e on e.id=p.employee_id join public.accounting_journal_entries j on j.id=a.journal_id left join public.project_actual_cost_entries c on c.id=a.actual_cost_entry_id where (a.order_id=target_order or a.project_id=target_project) and a.released_at is null),'[]'::jsonb));
end $function$;

CREATE OR REPLACE FUNCTION public.preview_payroll_period_cost(target_order uuid, target_project uuid, target_employee uuid, from_date date, to_date date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 perform private.assert_payroll_period_access(target_order,target_project,true);
 if target_order is not null and exists(select 1 from public.production_orders where id=target_order and from_date<order_date) then raise exception 'الفترة لا تسبق تاريخ أمر الإنتاج';end if;
 if target_project is not null then if exists(select 1 from public.project_cost_freezes f where f.project_id=target_project and f.active and daterange(f.freeze_from,f.freeze_to,'[]') && daterange(from_date,to_date,'[]')) then raise exception 'الفترة تتقاطع مع فترة تكلفة مشروع مقفلة';end if;end if;
 return private.payroll_period_quote(target_employee,from_date,to_date);
end $function$;

CREATE OR REPLACE FUNCTION public.submit_payroll_period_cost(target_order uuid, target_project uuid, target_employee uuid, from_date date, to_date date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare q jsonb; a private.payroll_period_allocations%rowtype; entry_id uuid; p uuid; actor uuid:=auth.uid();
begin
 perform private.assert_payroll_period_access(target_order,target_project,true);
 if target_order is not null then perform 1 from public.production_orders where id=target_order for update;else perform 1 from public.projects where id=target_project for update;end if;
 select id into p from public.payroll where employee_id=target_employee and payroll_month=date_trunc('month',from_date)::date for update;
 if p is null then raise exception 'لا يوجد مسير راتب محفوظ لهذا الموظف والشهر؛ أنشئ مسودة المسير واحفظها أولًا. لا يلزم اعتمادها لتحميل التكلفة التقديرية';end if;
 select * into a from private.payroll_period_allocations where payroll_id=p and order_id is not distinct from target_order and project_id is not distinct from target_project and date_from=from_date and date_to=to_date and released_at is null;
 if found then return to_jsonb(a);end if;
 q:=public.preview_payroll_period_cost(target_order,target_project,target_employee,from_date,to_date);
 if not (q->>'ready')::boolean then raise exception '%',q->>'issue';end if;
 if (q->>'journal_id') is not null then perform 1 from public.accounting_journal_entries where id=(q->>'journal_id')::uuid for update; end if;
 q:=public.preview_payroll_period_cost(target_order,target_project,target_employee,from_date,to_date);
 if not (q->>'ready')::boolean then raise exception '%',q->>'issue';end if;
 insert into private.payroll_period_allocations(payroll_id,order_id,project_id,date_from,date_to,salary_amount,overtime_amount,journal_id,expense_account_id,allocated_by)
 values(p,target_order,target_project,from_date,to_date,(q->>'salary_amount')::numeric,(q->>'overtime_amount')::numeric,nullif(q->>'journal_id','')::uuid,nullif(q->>'expense_account_id','')::uuid,actor) returning * into a;
 if target_project is not null then
  insert into public.project_actual_cost_entries(project_id,cost_category,source_type,source_id,source_line_reference,source_revision,source_reference_key,description,quantity,unit,unit_cost,cost_date,status,submitted_by,submitted_at,created_by,updated_by,metadata)
  values(target_project,'labor','payroll_period_allocation',a.id,'main',1,'payroll_period_allocation:'||a.id||':main:1',concat('تكلفة راتب: ',q->>'employee_name',' — ',from_date,' إلى ',to_date),1,'فترة',a.amount,to_date,'submitted',actor,now(),actor,actor,q)
  returning id into entry_id;
  update private.payroll_period_allocations set actual_cost_entry_id=entry_id where id=a.id returning * into a;
 end if;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('payroll',p::text,'payroll_period_cost_allocated',actor,to_jsonb(a));
 return to_jsonb(a);
end $function$;

CREATE OR REPLACE FUNCTION public.release_payroll_period_cost(target_allocation uuid, reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
end $function$;

CREATE OR REPLACE FUNCTION private.guard_allocated_payroll_period()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if exists(select 1 from private.payroll_period_allocations where payroll_id=old.id and released_at is null and journal_id is not null) then
  if tg_op='DELETE' then raise exception 'الراتب مرتبط بتحميل تكلفة'; end if;
  if row(new.employee_id,new.payroll_month,new.base_salary,new.housing_allowance,new.transport_allowance,new.other_allowance,new.overtime_hours,new.overtime_rate,new.overtime_details,new.deductions,new.advances,new.bonuses,new.project_id,new.actual_cost_entry_id,new.cost_posting_status) is distinct from row(old.employee_id,old.payroll_month,old.base_salary,old.housing_allowance,old.transport_allowance,old.other_allowance,old.overtime_hours,old.overtime_rate,old.overtime_details,old.deductions,old.advances,old.bonuses,old.project_id,old.actual_cost_entry_id,old.cost_posting_status) or new.status not in ('approved','paid') then
   raise exception 'الراتب مرتبط بتحميل تكلفة؛ فك التحميل قبل التعديل';
  end if;
 end if;
 if tg_op='DELETE' then return old; end if;
 return new;
end $function$;

CREATE OR REPLACE FUNCTION private.guard_payroll_period_journal()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare old_j uuid;new_j uuid;
begin
 if tg_table_name='accounting_journal_entries' then old_j:=old.id;
 else
 if tg_op<>'INSERT' then old_j:=old.journal_entry_id;end if;
 if tg_op<>'DELETE' then new_j:=new.journal_entry_id;end if;
 end if;
 if exists(select 1 from private.payroll_period_allocations where journal_id in (old_j,new_j) and released_at is null) then raise exception 'قيد استحقاق الراتب مرتبط بتحميل تكلفة';end if;
 if tg_op='DELETE' then return old;end if;return new;
end $function$;

CREATE OR REPLACE FUNCTION private.guard_payroll_period_project_cost()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
end $function$;

CREATE OR REPLACE FUNCTION private.release_payroll_period_project_cost()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if new.source_type='payroll_period_allocation' and new.status in ('rejected','reversed') and old.status is distinct from new.status then
  update private.payroll_period_allocations set released_at=now(),released_by=auth.uid(),release_reason=coalesce(new.rejection_reason,new.reversal_reason,new.status) where id=new.source_id and released_at is null;
 end if;return new;
end $function$;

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

  if target_month is null or date_trunc('month',target_month)::date<>target_month then
    raise exception using errcode='22023',message='Payroll month must be the first day of a month';
  end if;

  if least(overtime_hours,overtime_rate,deductions,bonuses,advances)<0 then
    raise exception using errcode='22023',message='Payroll values cannot be negative';
  end if;
  if deductions>0 and nullif(btrim(payload->>'deduction_reason'),'') is null then
    raise exception using errcode='22023',message='Deduction reason is required';
  end if;
  if advances>0 and nullif(btrim(payload->>'advance_reason'),'') is null then
    raise exception using errcode='22023',message='Advance reason is required';
  end if;
  if bonuses>0 and nullif(btrim(payload->>'bonus_reason'),'') is null then
    raise exception using errcode='22023',message='Bonus reason is required';
  end if;
  if bonuses>0 and not (public.current_identity_role() in ('owner','manager') or public.has_permission('payroll_bonus_manage')) then
    raise exception using errcode='42501',message='Payroll bonus permission required';
  end if;

  select * into employee_row
  from public.employees
  where id=target_employee and status='active'
  for update;
  if not found then
    raise exception using errcode='23503',message='Active employee required';
  end if;

  calendar_value := public.current_payroll_calendar_version();

  select count(*) filter(where c.schedule_id is not null),
         count(*) filter(where c.required_minutes>0),
         coalesce(sum(c.required_minutes),0)
    into schedule_count,work_days,work_minutes
  from private.resolve_work_calendar_for_payroll(
    target_employee,
    target_month,
    (target_month+interval '1 month - 1 day')::date,
    calendar_value
  ) c;

  if schedule_count=0 then
    work_days:=null;
    work_minutes:=null;
    -- Preserve the version used for the calendar lookup even without a schedule.
  end if;

  insert into public.payroll(
    employee_id,payroll_month,base_salary,housing_allowance,transport_allowance,other_allowance,
    overtime_hours,overtime_rate,overtime_details,deductions,deduction_reason,bonuses,bonus_reason,advances,advance_reason,
    notes,status,created_by,command_id,scheduled_work_days,scheduled_minutes,calendar_version,calendar_stale
  )
  values(
    employee_row.id,target_month,coalesce(employee_row.base_salary,0),coalesce(employee_row.housing_allowance,0),
    coalesce(employee_row.transport_allowance,0),coalesce(employee_row.other_allowance,0),
    overtime_hours,overtime_rate,coalesce(payload->'overtime_details','[]'::jsonb),deductions,nullif(btrim(payload->>'deduction_reason'),''),
    bonuses,nullif(btrim(payload->>'bonus_reason'),''),
    advances,nullif(btrim(payload->>'advance_reason'),''),
    nullif(btrim(payload->>'notes'),''),'draft',auth.uid(),command_id,
    work_days,work_minutes,calendar_value,false
  )
  returning * into saved;

  insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata)
  values(
    'payroll',saved.id::text,'payroll_draft_created',auth.uid(),to_jsonb(saved),
    jsonb_build_object(
      'salary_source','employee_master_snapshot',
      'calendar_autocalculated',schedule_count>0,
      'calendar_version',calendar_value,
      'scheduled_work_days',work_days,
      'scheduled_minutes',work_minutes
    )
  );

  return to_jsonb(saved);
end
$function$;

CREATE OR REPLACE FUNCTION public.update_payroll_review(target_payroll_id uuid, payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$ declare actor_id uuid:=auth.uid(); current_row public.payroll%rowtype; updated_row public.payroll%rowtype; deduction_value numeric(14,2); advance_value numeric(14,2); bonus_value numeric(14,2); overtime_hours_value numeric(10,2); overtime_rate_value numeric(14,2); attended_value numeric(6,2); absence_value numeric(6,2); attendance_source_value text; deduction_text text; advance_text text; bonus_text text; schedule_count integer; work_days integer; work_minutes integer; calendar_value bigint; begin if actor_id is null or not public.payroll_review_allowed() then raise exception using errcode='42501',message='Payroll review permission required'; end if; select * into current_row from public.payroll where id=target_payroll_id for update; if not found then raise exception using errcode='P0002',message='Payroll record was not found'; end if; if current_row.status not in ('draft','rejected') then raise exception using errcode='23514',message='Only draft or rejected payroll can be recalculated'; end if; deduction_value:=greatest(coalesce((payload->>'deductions')::numeric,current_row.deductions),0); advance_value:=greatest(coalesce((payload->>'advances')::numeric,current_row.advances),0); bonus_value:=greatest(coalesce((payload->>'bonuses')::numeric,current_row.bonuses),0); overtime_hours_value:=greatest(coalesce((payload->>'overtime_hours')::numeric,current_row.overtime_hours),0); overtime_rate_value:=greatest(coalesce((payload->>'overtime_rate')::numeric,current_row.overtime_rate),0); attended_value:=nullif(payload->>'attended_days','')::numeric; absence_value:=nullif(payload->>'absence_days','')::numeric; attendance_source_value:=nullif(btrim(payload->>'attendance_source'),''); deduction_text:=nullif(btrim(payload->>'deduction_reason'),''); advance_text:=nullif(btrim(payload->>'advance_reason'),''); bonus_text:=nullif(btrim(payload->>'bonus_reason'),''); if deduction_value>0 and deduction_text is null then raise exception using errcode='23514',message='Deduction reason is required'; end if; if advance_value>0 and advance_text is null then raise exception using errcode='23514',message='Advance reason is required'; end if; if bonus_value>0 and bonus_text is null then raise exception using errcode='23514',message='Bonus reason is required'; end if; if bonus_value is distinct from current_row.bonuses and not public.has_permission('payroll_bonus_manage') then raise exception using errcode='42501',message='Payroll bonus permission required'; end if; if attended_value is null then raise exception using errcode='23514',message='Attendance days are required'; end if; if absence_value is null then raise exception using errcode='23514',message='Absence days are required'; end if; if attended_value<0 or absence_value<0 then raise exception using errcode='23514',message='Attendance values cannot be negative'; end if; if attendance_source_value is null then raise exception using errcode='23514',message='Attendance source is required'; end if; calendar_value:=public.current_payroll_calendar_version(); select count(*) filter(where c.schedule_id is not null),count(*) filter(where c.required_minutes>0),coalesce(sum(c.required_minutes),0) into schedule_count,work_days,work_minutes from private.resolve_work_calendar_for_payroll(current_row.employee_id,date_trunc('month',current_row.payroll_month)::date,(date_trunc('month',current_row.payroll_month)+interval '1 month - 1 day')::date,calendar_value) c; if schedule_count=0 then raise exception using errcode='23514',message='Approved work calendar is required'; end if; if attended_value+absence_value<>work_days then raise exception using errcode='23514',message='Attendance and absence must equal scheduled work days'; end if; perform set_config('app.payroll_workflow_rpc','on',true); update public.payroll set overtime_hours=overtime_hours_value,overtime_rate=overtime_rate_value,overtime_details=coalesce(payload->'overtime_details',current_row.overtime_details),deductions=deduction_value,advances=advance_value,bonuses=bonus_value,deduction_reason=deduction_text,advance_reason=advance_text,bonus_reason=bonus_text,notes=nullif(btrim(payload->>'notes'),''),scheduled_work_days=work_days,scheduled_minutes=work_minutes,attended_days=attended_value,absence_days=absence_value,attendance_source=attendance_source_value,attendance_reviewed_by=actor_id,attendance_reviewed_at=now(),calendar_version=calendar_value,calendar_stale=false,calendar_recalculated_by=actor_id,calendar_recalculated_at=now(),calendar_stale_acknowledged_by=null,calendar_stale_acknowledged_at=null,status='draft',rejection_reason=null,rejected_by=null,rejected_at=null,review_updated_by=actor_id,review_updated_at=now() where id=target_payroll_id returning * into updated_row; return jsonb_build_object('ok',true,'payroll',to_jsonb(updated_row)); end $function$;

CREATE OR REPLACE FUNCTION private.production_linked_labor_cost(target_order uuid, posting_date date)
 RETURNS numeric
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
declare n integer; valid_n integer; total numeric;
begin
 select count(*),sum(a.amount) into n,total from private.production_daily_labor_allocations a where a.order_id=target_order and a.released_at is null;
 if n=0 then total:=null; end if;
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
 if exists(select 1 from private.payroll_period_allocations a where a.order_id=target_order and a.released_at is null and (a.date_to>posting_date or not exists(select 1 from public.accounting_journal_entries j where j.id=a.journal_id and j.status='posted' and j.reversed_by_entry_id is null and not j.master_overridden))) then raise exception 'تحميل الراتب غير صالح لتاريخ إتمام الإنتاج';end if;
 if exists(select 1 from private.payroll_period_allocations a where a.order_id=target_order and a.released_at is null) then return coalesce(total,0)+(select sum(a.amount) from private.payroll_period_allocations a where a.order_id=target_order and a.released_at is null);end if;
 return total;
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

    if labor_base>0 and coalesce(new.metadata->>'actual_linked_labor_cost',new.metadata->>'actual_daily_labor_cost') is not null then
      select absorption_lines||coalesce(jsonb_agg(jsonb_build_object('account_id',a.expense_account_id,'debit',0,'credit',a.amount,'description','تحميل استحقاق عمالة يومية فعلي على الإنتاج','source_line_id','labor_clearing','reference',reference_value||':'||a.shift_id::text) order by a.shift_id),'[]'::jsonb)
      into absorption_lines from private.production_daily_labor_allocations a where a.order_id=production_order.id and a.released_at is null;
      select absorption_lines||coalesce(jsonb_agg(jsonb_build_object('account_id',a.expense_account_id,'debit',0,'credit',a.amount,'description','تحميل حصة استحقاق راتب على الإنتاج','source_line_id','labor_clearing','reference',reference_value||':'||a.id::text) order by a.id),'[]'::jsonb) into absorption_lines from private.payroll_period_allocations a where a.order_id=production_order.id and a.released_at is null;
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
    'actual_labor_linked',(select sum(z.amount) from (select a.amount from private.production_daily_labor_allocations a where a.order_id=o.id and a.released_at is null union all select a.amount from private.payroll_period_allocations a where a.order_id=o.id and a.released_at is null) z),
    'monthly_labor_linked',(select sum(a.amount) from private.payroll_period_allocations a where a.order_id=o.id and a.released_at is null),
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

CREATE OR REPLACE FUNCTION private.release_cancelled_production_labor()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if new.status='cancelled' and old.status is distinct from new.status then perform 1 from public.daily_labor d where d.id in (select a.shift_id from private.production_daily_labor_allocations a where a.order_id=new.id and a.released_at is null) order by d.id for update; update private.production_daily_labor_allocations set released_at=now(),released_by=auth.uid(),release_reason='Production order cancelled' where order_id=new.id and released_at is null; perform 1 from public.payroll p where p.id in (select a.payroll_id from private.payroll_period_allocations a where a.order_id=new.id and a.released_at is null) order by p.id for update; update private.payroll_period_allocations set released_at=now(),released_by=auth.uid(),release_reason='Production order cancelled' where order_id=new.id and released_at is null;end if;return new;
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
    'actual_daily_labor_cost',(select sum(a.amount) from private.production_daily_labor_allocations a where a.order_id=order_row.id and a.released_at is null),
    'actual_monthly_salary_cost',(select sum(a.amount) from private.payroll_period_allocations a where a.order_id=order_row.id and a.released_at is null),
    'actual_linked_labor_cost',actual_labor,
    'effective_labor_cost',effective_labor,
    'actual_variable_overhead_cost',actual_overhead,
    'effective_overhead_cost',effective_overhead,
    'cost_basis','actual_material_plus_order_labor_overhead'
  );
  return new;
end
$function$;

CREATE OR REPLACE FUNCTION private.project_revenue_allowed(target_project uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select auth.uid() is not null
    and public.is_current_profile_active()
    and public.current_identity_role() in ('owner','manager','accountant')
    and private.project_can_view(target_project)
    and private.project_has_permission('project_financials_view')
$function$;

CREATE OR REPLACE FUNCTION private.project_wip_balance(target_project uuid)
 RETURNS numeric
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select greatest(0,
    coalesce(sum(case when event_type='accumulate' and status='posted' then amount else 0 end),0)
    - coalesce(sum(case when event_type='release' and status='posted' then amount else 0 end),0)
  )::numeric(18,2)
  from private.project_wip_events
  where project_id=target_project
$function$;

CREATE OR REPLACE FUNCTION public.get_project_revenue_workspace(target_project uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare p public.projects%rowtype; result jsonb;
begin
  if not private.project_revenue_allowed(target_project) then
    raise exception using errcode='42501',message='Project revenue access required';
  end if;
  select * into p from public.projects where id=target_project;
  if not found then raise exception 'Project not found'; end if;
  select jsonb_build_object(
    'project_id',p.id,
    'project_code',p.project_code,
    'lifecycle',p.lifecycle,
    'legacy_revenue',coalesce(p.revenue,0),
    'contract_net',coalesce((select q.sale_price from private.project_quotations q where q.project_id=p.id and q.status='contracted' order by q.version_no desc limit 1),p.revenue,0),
    'recognized_net',coalesce((select sum(r.net_amount) from private.project_revenue_recognitions r where r.project_id=p.id and r.status='posted'),0),
    'recognized_tax',coalesce((select sum(r.tax_amount) from private.project_revenue_recognitions r where r.project_id=p.id and r.status='posted'),0),
    'recognized_gross',coalesce((select sum(r.gross_amount) from private.project_revenue_recognitions r where r.project_id=p.id and r.status='posted'),0),
    'wip_approved_cost',coalesce((select sum(c.amount) from public.project_actual_cost_entries c where c.project_id=p.id and c.status='approved'),0),
    'wip_accumulated',coalesce((select sum(w.amount) from private.project_wip_events w where w.project_id=p.id and w.event_type='accumulate' and w.status='posted'),0),
    'wip_released',coalesce((select sum(w.amount) from private.project_wip_events w where w.project_id=p.id and w.event_type='release' and w.status='posted'),0),
    'wip_available',private.project_wip_balance(p.id),
    'recognitions',coalesce((select jsonb_agg(to_jsonb(r) order by r.recognition_date,r.created_at) from private.project_revenue_recognitions r where r.project_id=p.id),'[]'::jsonb),
    'wip_events',coalesce((select jsonb_agg(to_jsonb(w) order by w.event_date,w.created_at) from private.project_wip_events w where w.project_id=p.id),'[]'::jsonb),
    'capabilities',jsonb_build_object(
      'recognize',p.lifecycle='closed',
      'accumulate_wip',p.lifecycle not in ('closed','cancelled'),
      'release_wip',p.lifecycle='closed',
      'reverse',public.current_identity_role() in ('owner','manager')
    )
  ) into result;
  return result;
end $function$;

CREATE OR REPLACE FUNCTION public.post_project_wip(target_project uuid, target_amount numeric, event_date date, reason text, command_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare p public.projects%rowtype; saved private.project_wip_events%rowtype; actor uuid:=auth.uid();
  wip_account uuid; cost_account uuid; journal_id uuid;
begin
  if not private.project_revenue_allowed(target_project) then raise exception using errcode='42501',message='Project WIP posting access required'; end if;
  if command_id is null or target_amount is null or target_amount<=0 or target_amount<>round(target_amount,2)
     or event_date is null or nullif(btrim(reason),'') is null then
    raise exception 'Valid WIP amount, date, reason, and command id are required';
  end if;
  select * into saved from private.project_wip_events e where e.command_id=post_project_wip.command_id;
  if found then return to_jsonb(saved); end if;
  select * into p from public.projects where id=target_project for update;
  if not found then raise exception 'Project not found'; end if;
  if p.lifecycle in ('closed','cancelled') then raise exception 'Open project required for WIP accumulation'; end if;
  if target_amount>greatest(0,coalesce((select sum(c.amount) from public.project_actual_cost_entries c where c.project_id=p.id and c.status='approved'),0)-coalesce((select sum(w.amount) from private.project_wip_events w where w.project_id=p.id and w.event_type='accumulate' and w.status='posted'),0)) then
    raise exception 'WIP amount exceeds approved project cost not yet accumulated';
  end if;
  insert into private.project_wip_events(project_id,event_type,event_date,amount,source_reference,command_id,reason,created_by)
  values(target_project,'accumulate',event_date,target_amount,'project_wip_accumulate:'||command_id::text,command_id,btrim(reason),actor)
  returning * into saved;
  wip_account:=private.accounting_resolve_mapping('project_wip','global','');
  cost_account:=private.accounting_resolve_mapping('project_cost_of_revenue','global','');
  journal_id:=private.accounting_post_source_journal(
    'projects','project_wip_accumulated',saved.id::text,event_date,
    'تجميع تكلفة مشروع تحت التشغيل — '||p.project_code,
    saved.source_reference,target_project,
    jsonb_build_array(
      jsonb_build_object('account_id',wip_account,'debit',target_amount,'credit',0,'description','إنتاج تحت التشغيل للمشروع','project_id',target_project,'source_line_id','project_wip'),
      jsonb_build_object('account_id',cost_account,'debit',0,'credit',target_amount,'description','إعادة تصنيف تكلفة المشروع إلى WIP','project_id',target_project,'source_line_id','project_cost_clearing')
    ),actor);
  update private.project_wip_events set journal_entry_id=journal_id where id=saved.id returning * into saved;
  return to_jsonb(saved);
end $function$;

CREATE OR REPLACE FUNCTION public.release_project_wip(target_project uuid, target_amount numeric, event_date date, reason text, command_id uuid, recognition_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare p public.projects%rowtype; saved private.project_wip_events%rowtype; actor uuid:=auth.uid();
  wip_account uuid; cost_account uuid; journal_id uuid; available numeric;
begin
  if not private.project_revenue_allowed(target_project) then raise exception using errcode='42501',message='Project WIP release access required'; end if;
  if command_id is null or target_amount is null or target_amount<=0 or target_amount<>round(target_amount,2)
     or event_date is null or nullif(btrim(reason),'') is null then
    raise exception 'Valid WIP release amount, date, reason, and command id are required';
  end if;
  select * into saved from private.project_wip_events e where e.command_id=release_project_wip.command_id;
  if found then return to_jsonb(saved); end if;
  select * into p from public.projects where id=target_project for update;
  if not found then raise exception 'Project not found'; end if;
  if p.lifecycle<>'closed' then raise exception 'Closed project required for WIP release'; end if;
  available:=private.project_wip_balance(target_project);
  if target_amount>available then raise exception 'WIP release exceeds available project WIP'; end if;
  insert into private.project_wip_events(project_id,event_type,event_date,amount,source_reference,command_id,recognition_id,reason,created_by)
  values(target_project,'release',event_date,target_amount,'project_wip_release:'||command_id::text,command_id,recognition_id,btrim(reason),actor)
  returning * into saved;
  wip_account:=private.accounting_resolve_mapping('project_wip','global','');
  cost_account:=private.accounting_resolve_mapping('project_cost_of_revenue','global','');
  journal_id:=private.accounting_post_source_journal(
    'projects','project_wip_released',saved.id::text,event_date,
    'إخراج تكلفة مشروع من WIP — '||p.project_code,
    saved.source_reference,target_project,
    jsonb_build_array(
      jsonb_build_object('account_id',cost_account,'debit',target_amount,'credit',0,'description','تكلفة إيراد المشروع عند التسليم','project_id',target_project,'source_line_id','project_cost_of_revenue'),
      jsonb_build_object('account_id',wip_account,'debit',0,'credit',target_amount,'description','إقفال WIP للمشروع','project_id',target_project,'source_line_id','project_wip')
    ),actor);
  update private.project_wip_events set journal_entry_id=journal_id where id=saved.id returning * into saved;
  return to_jsonb(saved);
end $function$;

CREATE OR REPLACE FUNCTION public.recognize_project_revenue(target_project uuid, recognition_date date, target_net_amount numeric DEFAULT NULL::numeric, target_tax_rate numeric DEFAULT NULL::numeric, recognition_type text DEFAULT 'delivery'::text, reason text DEFAULT 'اعتماد تسليم المشروع'::text, command_id uuid DEFAULT gen_random_uuid(), release_wip_amount numeric DEFAULT NULL::numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare p public.projects%rowtype;q private.project_quotations%rowtype;saved private.project_revenue_recognitions%rowtype;
  actor uuid:=auth.uid(); net_amount numeric; tax_pct numeric; recognized numeric; contract_net numeric;
  ar_account uuid; revenue_account uuid; vat_account uuid; journal_id uuid; wip jsonb; result jsonb;
begin
  if not private.project_revenue_allowed(target_project) then raise exception using errcode='42501',message='Project revenue posting access required'; end if;
  if command_id is null or target_project is null or target_tax_rate is not null and (target_tax_rate<0 or target_tax_rate>100)
     or recognition_date is null or recognition_type not in ('delivery','milestone','adjustment')
     or nullif(btrim(reason),'') is null then
    raise exception 'Valid revenue recognition inputs are required';
  end if;
  select * into saved from private.project_revenue_recognitions r where r.command_id=recognize_project_revenue.command_id;
  if found then return to_jsonb(saved); end if;
  select * into p from public.projects where id=target_project for update;
  if not found then raise exception 'Project not found'; end if;
  if p.lifecycle<>'closed' then raise exception 'Closed project required for project revenue recognition'; end if;
  select * into q from private.project_quotations where project_id=p.id and status='contracted' order by version_no desc limit 1;
  contract_net:=coalesce(q.sale_price,p.revenue,0);
  recognized:=coalesce((select sum(r.net_amount) from private.project_revenue_recognitions r where r.project_id=p.id and r.status='posted'),0);
  net_amount:=coalesce(target_net_amount,greatest(0,contract_net-recognized));
  tax_pct:=coalesce(target_tax_rate,q.tax_rate,0);
  if net_amount<=0 or net_amount<>round(net_amount,2) then raise exception 'Positive remaining project revenue is required'; end if;
  if recognized+net_amount>contract_net then raise exception 'Project revenue exceeds contracted value'; end if;
  insert into private.project_revenue_recognitions(project_id,customer_id,recognition_date,recognition_type,net_amount,tax_rate,source_reference,command_id,created_by)
  values(p.id,p.customer_id,recognition_date,recognition_type,net_amount,tax_pct,'project_revenue:'||command_id::text,command_id,actor)
  returning * into saved;
  ar_account:=private.accounting_resolve_mapping('accounts_receivable','global','');
  revenue_account:=private.accounting_resolve_mapping('project_revenue','global','');
  if saved.tax_amount>0 then vat_account:=private.accounting_resolve_mapping('vat_output','global',''); end if;
  journal_id:=private.accounting_post_source_journal(
    'projects','project_revenue_recognized',saved.id::text,recognition_date,
    'إثبات إيراد مشروع — '||p.project_code,btrim(reason),p.id,
    jsonb_build_array(
      jsonb_build_object('account_id',ar_account,'debit',saved.gross_amount,'credit',0,'description','ذمة عميل عن إيراد مشروع','partner_type','customer','partner_id',p.customer_id,'project_id',p.id,'source_line_id','project_receivable'),
      jsonb_build_object('account_id',revenue_account,'debit',0,'credit',saved.net_amount,'description','إيراد مشروع عند التسليم','partner_type','customer','partner_id',p.customer_id,'project_id',p.id,'source_line_id','project_revenue')
    ) || case when saved.tax_amount>0 then jsonb_build_array(jsonb_build_object('account_id',vat_account,'debit',0,'credit',saved.tax_amount,'description','ضريبة مخرجات على إيراد المشروع','partner_type','customer','partner_id',p.customer_id,'project_id',p.id,'source_line_id','vat_output')) else '[]'::jsonb end,
    actor);
  update private.project_revenue_recognitions set journal_entry_id=journal_id where id=saved.id returning * into saved;
  if release_wip_amount is null then release_wip_amount:=private.project_wip_balance(p.id); end if;
  if release_wip_amount>0 then
    wip:=public.release_project_wip(p.id,release_wip_amount,recognition_date,'إخراج WIP مع إثبات إيراد المشروع',gen_random_uuid(),saved.id);
  end if;
  result:=to_jsonb(saved)||jsonb_build_object('wip_release',coalesce(wip,'null'::jsonb));
  return result;
end $function$;

CREATE OR REPLACE FUNCTION public.reverse_project_revenue(target_id uuid, reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare saved private.project_revenue_recognitions%rowtype; actor uuid:=auth.uid();
begin
  if actor is null or public.current_identity_role() not in ('owner','manager') then raise exception using errcode='42501',message='Owner or manager role required'; end if;
  if nullif(btrim(reason),'') is null then raise exception 'Revenue reversal reason required'; end if;
  select * into saved from private.project_revenue_recognitions where id=target_id for update;
  if not found or saved.status<>'posted' then raise exception 'Posted project revenue not found'; end if;
  perform private.accounting_reverse_source_journal('projects','project_revenue_recognized',saved.id::text,current_date,btrim(reason),actor);
  update private.project_revenue_recognitions set status='reversed',reversed_by=actor,reversed_at=now(),reversal_reason=btrim(reason) where id=saved.id returning * into saved;
  return to_jsonb(saved);
end $function$;

CREATE OR REPLACE FUNCTION private.customer_due(target_customer uuid)
 RETURNS numeric
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select greatest(0,
    coalesce((select sum(s.total) from public.sales s where s.customer_id=target_customer and coalesce(s.status,'posted')<>'cancelled'),0)
    + coalesce((select sum(r.rental_fee) from public.rentals r where r.customer_id=target_customer and coalesce(r.status,'active')<>'cancelled'),0)
    + coalesce((select sum(x.project_amount) from (
        select p.id,case when exists(select 1 from private.project_revenue_recognitions pr where pr.project_id=p.id and pr.status='posted')
          then (select sum(pr.gross_amount) from private.project_revenue_recognitions pr where pr.project_id=p.id and pr.status='posted')
          else p.revenue end project_amount
        from public.projects p where p.customer_id=target_customer and p.lifecycle='closed' and coalesce(p.revenue,0)>0
      ) x),0)
    + coalesce((select sum(e.amount+e.vat) from private.fixed_asset_lifecycle_events e where e.customer_id=target_customer and e.status='posted'),0)
    - coalesce((select sum(case when cr.transaction_classification is null then cr.amount else cr.settlement_amount+cr.allocated_advance_amount end) from public.customer_receipts cr where cr.customer_id=target_customer and cr.status='posted'),0)
    - coalesce((select sum(ca.amount) from public.customer_adjustments ca where ca.customer_id=target_customer and ca.status='posted'),0)
  )
$function$;

CREATE OR REPLACE FUNCTION private.customer_advance_target_remaining(target_type text, target_id uuid, target_customer uuid)
 RETURNS numeric
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select greatest(0,coalesce(case
    when target_type='sale' then (select s.total from public.sales s where s.id=target_id and s.customer_id=target_customer and s.status='posted')
    when target_type='rental' then (select r.rental_fee from public.rentals r where r.id=target_id and r.customer_id=target_customer and r.status<>'cancelled')
    when target_type='project' then (select case when exists(select 1 from private.project_revenue_recognitions pr where pr.project_id=p.id and pr.status='posted') then (select sum(pr.gross_amount) from private.project_revenue_recognitions pr where pr.project_id=p.id and pr.status='posted') else p.revenue end from public.projects p where p.id=target_id and p.customer_id=target_customer and p.lifecycle='closed')
  end,0)-coalesce((select sum(a.amount) from public.customer_advance_allocations a where a.target_type=customer_advance_target_remaining.target_type and a.target_id=customer_advance_target_remaining.target_id and a.status='allocated'),0))
$function$;

CREATE OR REPLACE FUNCTION public.close_project_secure(target_project uuid, close_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare closed jsonb; p public.projects%rowtype; revenue jsonb;
begin
  closed:=public.transition_project_lifecycle(target_project,'closed',close_reason);
  select * into p from public.projects where id=target_project;
  if coalesce(p.revenue,0)>0 or exists(select 1 from private.project_quotations q where q.project_id=p.id and q.status='contracted') then
    revenue:=public.recognize_project_revenue(target_project,current_date,null,null,'delivery','إثبات إيراد عند إغلاق المشروع',gen_random_uuid(),null);
  end if;
  return closed||jsonb_build_object('revenue_recognition',coalesce(revenue,'null'::jsonb));
end $function$;

CREATE OR REPLACE FUNCTION private.payroll_amount_quote(target_employee uuid, target_month date, target_amount numeric, allocation_date date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  p public.payroll%rowtype;
  e public.employees%rowtype;
  month_start date:=date_trunc('month',target_month)::date;
  fixed_salary numeric:=0;
  overtime_total numeric:=0;
  used_salary numeric:=0;
  used_ot numeric:=0;
  remaining_salary numeric:=0;
  remaining_ot numeric:=0;
  salary_part numeric:=0;
  ot_part numeric:=0;
  gross numeric;
  j uuid;
  expense uuid;
  issue text;
begin
  if target_amount is null or target_amount<=0 or target_amount<>round(target_amount,2) then
    raise exception 'أدخل مبلغًا صحيحًا أكبر من صفر وبمنزلتين عشريتين كحد أقصى';
  end if;
  if allocation_date is null or date_trunc('month',allocation_date)::date<>month_start then
    raise exception 'تاريخ التحميل يجب أن يكون داخل شهر المسير';
  end if;
  select * into e from public.employees where id=target_employee;
  if not found or (e.hire_date is not null and allocation_date<e.hire_date) then
    raise exception 'الموظف غير موجود أو تاريخ التحميل قبل تاريخ التعيين';
  end if;
  select * into p from public.payroll
    where employee_id=e.id and payroll_month=month_start;
  if p.id is null then
    fixed_salary:=coalesce(e.base_salary,0)+coalesce(e.housing_allowance,0)
      +coalesce(e.transport_allowance,0)+coalesce(e.other_allowance,0);
    issue:='لم يتم إنشاء مسير الشهر؛ لا يمكن اعتماد تحميل بالمبلغ قبل المسير';
  else
    fixed_salary:=coalesce(p.base_salary,0)+coalesce(p.housing_allowance,0)
      +coalesce(p.transport_allowance,0)+coalesce(p.other_allowance,0);
    overtime_total:=coalesce(p.overtime_amount,0);
    if p.overtime_hours>0 and jsonb_array_length(p.overtime_details)=0 then
      issue:='الإضافي غير مؤرخ في المسير؛ سجل تفصيله قبل اعتماد التكلفة';
    end if;
    if issue is null and p.status not in ('approved','paid') then
      issue:='المسير غير معتمد؛ لا يمكن اعتماد تحميل بالمبلغ';
    end if;
    if p.project_id is not null or p.actual_cost_entry_id is not null
       or coalesce(p.cost_posting_status,'not_posted')<>'not_posted' then
      issue:='المسير مرتبط بتكلفة مشروع بالفعل';
    end if;
  end if;

  select coalesce(sum(a.salary_amount),0),coalesce(sum(a.overtime_amount),0)
    into used_salary,used_ot
    from private.payroll_period_allocations a
    where a.payroll_id=p.id and a.released_at is null;
  remaining_salary:=greatest(fixed_salary-used_salary,0);
  remaining_ot:=greatest(overtime_total-used_ot,0);
  salary_part:=least(target_amount,remaining_salary);
  ot_part:=target_amount-salary_part;
  if ot_part>remaining_ot then
    issue:=coalesce(issue,'المبلغ يتجاوز المتاح من راتب الشهر أو الإضافي');
  end if;
  if exists(
    select 1 from private.payroll_period_allocations a
    where a.payroll_id=p.id and a.released_at is null
      and a.allocation_basis='period'
      and daterange(a.date_from,a.date_to,'[]') @> allocation_date
  ) then
    issue:='التاريخ داخل فترة راتب محملة سابقًا؛ استخدم تاريخًا غير محمل أو فك التحميل السابق';
  end if;
  if p.id is not null and issue is null then
    select l.journal_entry_id,l.account_id,l.debit into j,expense,gross
    from public.accounting_source_links sl
    join public.accounting_journal_entries je
      on je.id=sl.journal_entry_id and je.status='posted'
      and je.reversed_by_entry_id is null and not je.master_overridden
    join public.accounting_journal_lines l
      on l.journal_entry_id=je.id and l.source_line_id='payroll_expense'
      and l.credit=0 and l.project_id is null
    where sl.source_module='payroll' and sl.source_event='payroll_accrual_posted'
      and sl.source_record_id=p.id::text and sl.link_status='active'
      and sl.source_line_id is null;
    if j is null or gross is null or salary_part+ot_part+used_salary+used_ot>gross then
      issue:='قيد استحقاق الراتب غير متاح أو غير مطابق';
    end if;
  end if;
  return jsonb_build_object(
    'basis','amount','employee_id',e.id,'employee_name',e.full_name,
    'payroll_id',p.id,'payroll_status',p.status,'month',month_start,
    'from',allocation_date,'to',allocation_date,'days',1,
    'monthly_salary',fixed_salary,'daily_rate',round(fixed_salary/30,2),
    'requested_amount',target_amount,'salary_amount',salary_part,
    'overtime_hours',case when p.id is null then 0 else p.overtime_hours end,
    'overtime_amount',ot_part,'amount',salary_part+ot_part,
    'ready',issue is null,'issue',issue,'journal_id',j,'expense_account_id',expense
  );
end $function$;

CREATE OR REPLACE FUNCTION public.preview_payroll_amount_cost(target_order uuid, target_project uuid, target_employee uuid, target_month date, target_amount numeric, allocation_date date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform private.assert_payroll_period_access(target_order,target_project,true);
  if target_order is not null and exists(
    select 1 from public.production_orders where id=target_order and allocation_date<order_date
  ) then raise exception 'تاريخ التحميل لا يسبق تاريخ أمر الإنتاج'; end if;
  if target_project is not null and exists(
    select 1 from public.project_cost_freezes f where f.project_id=target_project and f.active
      and f.freeze_from<=allocation_date and f.freeze_to>=allocation_date
  ) then raise exception 'تاريخ التحميل داخل فترة تكلفة مشروع مقفلة'; end if;
  return private.payroll_amount_quote(target_employee,target_month,target_amount,allocation_date);
end $function$;

CREATE OR REPLACE FUNCTION public.submit_payroll_amount_cost(target_order uuid, target_project uuid, target_employee uuid, target_month date, target_amount numeric, allocation_date date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare q jsonb; a private.payroll_period_allocations%rowtype; entry_id uuid; p uuid; actor uuid:=auth.uid(); month_start date:=date_trunc('month',target_month)::date;
begin
 perform private.assert_payroll_period_access(target_order,target_project,true);
 if target_order is not null then perform 1 from public.production_orders where id=target_order for update;else perform 1 from public.projects where id=target_project for update;end if;
 select id into p from public.payroll where employee_id=target_employee and payroll_month=month_start for update;
 if p is null then raise exception 'لا يوجد مسير راتب محفوظ لهذا الموظف والشهر؛ أنشئ مسودة المسير واحفظها أولًا. لا يلزم اعتمادها لتحميل التكلفة التقديرية';end if;
 select * into a from private.payroll_period_allocations where payroll_id=p and order_id is not distinct from target_order and project_id is not distinct from target_project and allocation_basis='amount' and date_from=allocation_date and date_to=allocation_date and amount=round(target_amount,2) and released_at is null;
 if found then return to_jsonb(a); end if;
 q:=public.preview_payroll_amount_cost(target_order,target_project,target_employee,target_month,target_amount,allocation_date);
 if not (q->>'ready')::boolean then raise exception '%',q->>'issue'; end if;
 if (q->>'journal_id') is not null then perform 1 from public.accounting_journal_entries where id=(q->>'journal_id')::uuid for update; end if;
 q:=public.preview_payroll_amount_cost(target_order,target_project,target_employee,target_month,target_amount,allocation_date);
 if not (q->>'ready')::boolean then raise exception '%',q->>'issue'; end if;
 insert into private.payroll_period_allocations(payroll_id,order_id,project_id,date_from,date_to,salary_amount,overtime_amount,journal_id,expense_account_id,allocated_by,allocation_basis)
 values(p,target_order,target_project,allocation_date,allocation_date,(q->>'salary_amount')::numeric,(q->>'overtime_amount')::numeric,nullif(q->>'journal_id','')::uuid,nullif(q->>'expense_account_id','')::uuid,actor,'amount') returning * into a;
 if target_project is not null then
  insert into public.project_actual_cost_entries(project_id,cost_category,source_type,source_id,source_line_reference,source_revision,source_reference_key,description,quantity,unit,unit_cost,cost_date,status,submitted_by,submitted_at,created_by,updated_by,metadata)
  values(target_project,'labor','payroll_period_allocation',a.id,'main',1,'payroll_period_allocation:'||a.id||':main:1',concat('تكلفة راتب بالمبلغ: ',q->>'employee_name',' — ',allocation_date),1,'مبلغ',a.amount,allocation_date,'submitted',actor,now(),actor,actor,q) returning id into entry_id;
  update private.payroll_period_allocations set actual_cost_entry_id=entry_id where id=a.id returning * into a;
 end if;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('payroll',p::text,'payroll_amount_cost_allocated',actor,to_jsonb(a));
 return to_jsonb(a);
end $function$;

CREATE OR REPLACE FUNCTION public.preview_payroll_period_reconciliation(target_allocation uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  a private.payroll_period_allocations%rowtype;
  p public.payroll%rowtype;
  q jsonb;
  current_amount numeric;
  difference numeric;
begin
  select * into a
  from private.payroll_period_allocations
  where id=target_allocation;

  if not found then
    raise exception 'تحميل تكلفة الراتب غير موجود';
  end if;

  perform private.assert_payroll_period_access(a.order_id,a.project_id,false);

  select * into p from public.payroll where id=a.payroll_id;
  if not found then
    raise exception 'مسير الراتب غير موجود';
  end if;

  q := private.payroll_period_quote(p.employee_id,a.date_from,a.date_to);
  current_amount := round(coalesce((q->>'amount')::numeric,0),2);
  difference := round(current_amount-coalesce(a.amount,0),2);

  return jsonb_build_object(
    'allocation_id',a.id,
    'payroll_id',a.payroll_id,
    'employee_id',p.employee_id,
    'employee_name',q->>'employee_name',
    'payroll_status',p.status,
    'date_from',a.date_from,
    'date_to',a.date_to,
    'days',(a.date_to-a.date_from+1),
    'estimated_amount',round(coalesce(a.amount,0),2),
    'current_amount',current_amount,
    'difference',difference,
    'has_difference',difference<>0,
    'allocation_basis',a.allocation_basis,
    'allocation_status',case when a.released_at is null then 'active' else 'released' end,
    'journal_id',a.journal_id,
    'actual_cost_entry_id',a.actual_cost_entry_id,
    'action_required',case
      when a.released_at is not null then 'released_allocation'
      when p.status not in ('approved','paid') then 'payroll_not_approved'
      when difference=0 then 'none'
      else 'controlled_reconciliation_required'
    end
  );
end;
$function$;

CREATE OR REPLACE FUNCTION public.reconcile_payroll_period_cost(target_allocation uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare a private.payroll_period_allocations%rowtype; p public.payroll%rowtype; c public.project_actual_cost_entries%rowtype; fixed_salary numeric; salary_part numeric; ot_hours numeric:=0; ot_part numeric:=0; used_salary numeric; used_ot numeric; used_days integer; days_count integer; old_amount numeric; new_amount numeric; diff numeric; actor uuid:=auth.uid();
begin
 select * into a from private.payroll_period_allocations where id=target_allocation for update; if not found then raise exception 'تحميل تكلفة الراتب غير موجود'; end if;
 perform private.assert_payroll_period_access(a.order_id,a.project_id,true);
 if a.released_at is not null then raise exception 'لا يمكن تسوية تحميل تم عكسه'; end if;
 if a.allocation_basis<>'period' then raise exception 'التسوية التلقائية متاحة لتحميل الفترة فقط'; end if;
 select * into p from public.payroll where id=a.payroll_id; if not found then raise exception 'مسير الراتب غير موجود'; end if;
 if p.status not in ('approved','paid') then raise exception 'اعتمد المسير أولًا قبل التسوية'; end if;
 if a.journal_id is null then raise exception 'قيد استحقاق الراتب غير مرتبط بعد'; end if;
 if a.actual_cost_entry_id is null then raise exception 'تكلفة المشروع غير مرتبطة'; end if;
 days_count:=a.date_to-a.date_from+1; fixed_salary:=coalesce(p.base_salary,0)+coalesce(p.housing_allowance,0)+coalesce(p.transport_allowance,0)+coalesce(p.other_allowance,0); salary_part:=round(fixed_salary*days_count/30,2);
 select coalesce(sum((x->>'hours')::numeric),0) into ot_hours from jsonb_array_elements(coalesce(p.overtime_details,'[]'::jsonb)) x where (x->>'date')::date between a.date_from and a.date_to;
 ot_part:=round(ot_hours*coalesce(p.overtime_rate,0),2);
 select coalesce(sum(x.salary_amount),0),coalesce(sum(x.overtime_amount),0),coalesce(sum(x.date_to-x.date_from+1),0) into used_salary,used_ot,used_days from private.payroll_period_allocations x where x.payroll_id=a.payroll_id and x.released_at is null and x.id<>a.id;
 if used_days+days_count>30 or used_salary+salary_part>fixed_salary or used_ot+ot_part>coalesce(p.overtime_amount,0) then raise exception 'التسوية تتجاوز المتاح من راتب الشهر أو الإضافي'; end if;
 old_amount:=round(coalesce(a.amount,0),2); new_amount:=round(salary_part+ot_part,2); diff:=round(new_amount-old_amount,2);
 select * into c from public.project_actual_cost_entries where id=a.actual_cost_entry_id for update; if not found then raise exception 'قيد تكلفة المشروع غير موجود'; end if; if c.status in ('rejected','reversed') then raise exception 'لا يمكن تسوية تكلفة مرفوضة أو معكوسة'; end if;
 update private.payroll_period_allocations set original_amount=coalesce(original_amount,old_amount),salary_amount=salary_part,overtime_amount=ot_part,reconciled_amount=new_amount,reconciliation_difference=diff,reconciled_at=now(),reconciled_by=actor where id=a.id;
 update public.project_actual_cost_entries set quantity=1,unit_cost=new_amount,notes=concat_ws(' | ',nullif(notes,''),'تمت تسوية تكلفة الراتب من ',old_amount,' إلى ',new_amount),metadata=metadata || jsonb_build_object('payroll_reconciliation',jsonb_build_object('old_amount',old_amount,'new_amount',new_amount,'difference',diff,'reconciled_at',now(),'reconciled_by',actor)),updated_by=actor,updated_at=now() where id=c.id;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('payroll_period_allocations',a.id::text,'payroll_period_cost_reconciled',actor,jsonb_build_object('allocation_id',a.id,'old_amount',old_amount,'new_amount',new_amount,'difference',diff,'payroll_id',a.payroll_id,'project_id',a.project_id,'actual_cost_entry_id',a.actual_cost_entry_id));
 return jsonb_build_object('allocation_id',a.id,'old_amount',old_amount,'new_amount',new_amount,'difference',diff,'changed',diff<>0,'journal_id',a.journal_id,'actual_cost_entry_id',a.actual_cost_entry_id);
end $function$;

CREATE OR REPLACE FUNCTION private.reconcile_payroll_period_estimates()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare a private.payroll_period_allocations%rowtype; j uuid; expense uuid; fixed_salary numeric; salary_part numeric; ot_hours numeric; ot_part numeric; used_salary numeric; used_ot numeric; used_days integer; days_count integer; old_amount numeric; new_amount numeric; diff numeric; actor uuid:=auth.uid();
begin
 if new.status in ('approved','paid') and old.status is distinct from new.status then
  select l.journal_entry_id,l.account_id into j,expense from public.accounting_source_links sl join public.accounting_journal_entries je on je.id=sl.journal_entry_id and je.status='posted' join public.accounting_journal_lines l on l.journal_entry_id=je.id and l.source_line_id='payroll_expense' and l.credit=0 where sl.source_module='payroll' and sl.source_event='payroll_accrual_posted' and sl.source_record_id=new.id::text and sl.link_status='active' and sl.source_line_id is null limit 1;
  if j is null then return new; end if;
  fixed_salary:=coalesce(new.base_salary,0)+coalesce(new.housing_allowance,0)+coalesce(new.transport_allowance,0)+coalesce(new.other_allowance,0);
  for a in select * from private.payroll_period_allocations where payroll_id=new.id and journal_id is null and released_at is null order by date_from,id for update loop
   days_count:=a.date_to-a.date_from+1; salary_part:=round(fixed_salary*days_count/30,2);
   select coalesce(sum((x->>'hours')::numeric),0) into ot_hours from jsonb_array_elements(coalesce(new.overtime_details,'[]'::jsonb)) x where (x->>'date')::date between a.date_from and a.date_to;
   ot_part:=round(ot_hours*coalesce(new.overtime_rate,0),2);
   select coalesce(sum(x.salary_amount),0),coalesce(sum(x.overtime_amount),0),coalesce(sum(x.date_to-x.date_from+1),0) into used_salary,used_ot,used_days from private.payroll_period_allocations x where x.payroll_id=new.id and x.released_at is null and x.id<>a.id;
   if used_days+days_count>30 or used_salary+salary_part>fixed_salary or used_ot+ot_part>coalesce(new.overtime_amount,0) then raise exception 'تغيير الراتب يجعل تحميل الفترة يتجاوز المتاح من المسير'; end if;
   old_amount:=round(coalesce(a.amount,0),2); new_amount:=round(salary_part+ot_part,2); diff:=round(new_amount-old_amount,2);
   update private.payroll_period_allocations set original_amount=coalesce(original_amount,old_amount),salary_amount=salary_part,overtime_amount=ot_part,reconciled_amount=new_amount,reconciliation_difference=diff,reconciled_at=now(),reconciled_by=actor,journal_id=j,expense_account_id=expense where id=a.id;
   if a.actual_cost_entry_id is not null then update public.project_actual_cost_entries set quantity=1,unit_cost=new_amount,notes=concat_ws(' | ',nullif(notes,''),'أعيد احتساب تكلفة الراتب من ',old_amount,' إلى ',new_amount),metadata=metadata || jsonb_build_object('payroll_reconciliation',jsonb_build_object('old_amount',old_amount,'new_amount',new_amount,'difference',diff,'reconciled_at',now(),'reconciled_by',actor)),updated_by=actor,updated_at=now() where id=a.actual_cost_entry_id; end if;
   insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('payroll_period_allocations',a.id::text,'payroll_period_cost_reconciled',actor,jsonb_build_object('allocation_id',a.id,'old_amount',old_amount,'new_amount',new_amount,'difference',diff,'payroll_id',new.id,'actual_cost_entry_id',a.actual_cost_entry_id));
  end loop;
  update private.payroll_period_allocations set journal_id=j,expense_account_id=expense where payroll_id=new.id and journal_id is null and released_at is null;
 end if;
 return new;
end $function$;

create trigger validate_payroll_overtime_details before insert or update on public.payroll for each row execute function private.validate_payroll_overtime_details();
create trigger guard_allocated_payroll_period before update or delete on public.payroll for each row execute function private.guard_allocated_payroll_period();
create trigger payroll_period_journal_guard before update or delete on public.accounting_journal_entries for each row execute function private.guard_payroll_period_journal();
create trigger payroll_period_line_guard before insert or update or delete on public.accounting_journal_lines for each row execute function private.guard_payroll_period_journal();
create trigger payroll_period_source_guard before update or delete on public.accounting_source_links for each row execute function private.guard_payroll_period_journal();
create trigger guard_payroll_period_project_cost before insert or update or delete on public.project_actual_cost_entries for each row execute function private.guard_payroll_period_project_cost();
create trigger release_payroll_period_project_cost after update of status on public.project_actual_cost_entries for each row execute function private.release_payroll_period_project_cost();
create trigger reconcile_payroll_period_estimates after update of status on public.payroll for each row execute function private.reconcile_payroll_period_estimates();

revoke all on function private.accounting_production_receipt_gl_trigger() from public, anon, authenticated;
revoke all on function private.align_production_receipt_with_quality() from public, anon, authenticated;
revoke all on function private.assert_payroll_period_access(target_order uuid, target_project uuid, write_access boolean) from public, anon, authenticated;
revoke all on function private.customer_advance_target_remaining(target_type text, target_id uuid, target_customer uuid) from public, anon, authenticated;
revoke all on function private.customer_due(target_customer uuid) from public, anon, authenticated;
revoke all on function private.guard_allocated_payroll_period() from public, anon, authenticated;
revoke all on function private.guard_payroll_period_journal() from public, anon, authenticated;
revoke all on function private.guard_payroll_period_project_cost() from public, anon, authenticated;
revoke all on function private.payroll_amount_quote(target_employee uuid, target_month date, target_amount numeric, allocation_date date) from public, anon, authenticated;
revoke all on function private.payroll_period_quote(target_employee uuid, from_date date, to_date date) from public, anon, authenticated;
revoke all on function private.production_cost_sheet_data(target_order uuid) from public, anon, authenticated;
revoke all on function private.production_linked_labor_cost(target_order uuid, posting_date date) from public, anon, authenticated;
revoke all on function private.project_revenue_allowed(target_project uuid) from public, anon, authenticated;
revoke all on function private.project_wip_balance(target_project uuid) from public, anon, authenticated;
revoke all on function private.reconcile_payroll_period_estimates() from public, anon, authenticated;
revoke all on function private.release_cancelled_production_labor() from public, anon, authenticated;
revoke all on function private.release_payroll_period_project_cost() from public, anon, authenticated;
revoke all on function private.validate_payroll_overtime_details() from public, anon, authenticated;
revoke all on function public.close_project_secure(target_project uuid, close_reason text) from public, anon;
grant execute on function public.close_project_secure(target_project uuid, close_reason text) to authenticated, service_role;
revoke all on function public.create_payroll_draft(target_employee uuid, target_month date, payload jsonb, command_id uuid) from public, anon;
grant execute on function public.create_payroll_draft(target_employee uuid, target_month date, payload jsonb, command_id uuid) to authenticated, service_role;
revoke all on function public.get_payroll_period_cost_options(target_order uuid, target_project uuid) from public, anon;
grant execute on function public.get_payroll_period_cost_options(target_order uuid, target_project uuid) to authenticated, service_role;
revoke all on function public.get_project_revenue_workspace(target_project uuid) from public, anon;
grant execute on function public.get_project_revenue_workspace(target_project uuid) to authenticated, service_role;
revoke all on function public.post_project_wip(target_project uuid, target_amount numeric, event_date date, reason text, command_id uuid) from public, anon;
grant execute on function public.post_project_wip(target_project uuid, target_amount numeric, event_date date, reason text, command_id uuid) to authenticated, service_role;
revoke all on function public.preview_payroll_amount_cost(target_order uuid, target_project uuid, target_employee uuid, target_month date, target_amount numeric, allocation_date date) from public, anon;
grant execute on function public.preview_payroll_amount_cost(target_order uuid, target_project uuid, target_employee uuid, target_month date, target_amount numeric, allocation_date date) to authenticated, service_role;
revoke all on function public.preview_payroll_period_cost(target_order uuid, target_project uuid, target_employee uuid, from_date date, to_date date) from public, anon;
grant execute on function public.preview_payroll_period_cost(target_order uuid, target_project uuid, target_employee uuid, from_date date, to_date date) to authenticated, service_role;
revoke all on function public.preview_payroll_period_reconciliation(target_allocation uuid) from public, anon;
grant execute on function public.preview_payroll_period_reconciliation(target_allocation uuid) to authenticated, service_role;
revoke all on function public.recognize_project_revenue(target_project uuid, recognition_date date, target_net_amount numeric, target_tax_rate numeric, recognition_type text, reason text, command_id uuid, release_wip_amount numeric) from public, anon;
grant execute on function public.recognize_project_revenue(target_project uuid, recognition_date date, target_net_amount numeric, target_tax_rate numeric, recognition_type text, reason text, command_id uuid, release_wip_amount numeric) to authenticated, service_role;
revoke all on function public.reconcile_payroll_period_cost(target_allocation uuid) from public, anon;
grant execute on function public.reconcile_payroll_period_cost(target_allocation uuid) to authenticated, service_role;
revoke all on function public.release_payroll_period_cost(target_allocation uuid, reason text) from public, anon;
grant execute on function public.release_payroll_period_cost(target_allocation uuid, reason text) to authenticated, service_role;
revoke all on function public.release_project_wip(target_project uuid, target_amount numeric, event_date date, reason text, command_id uuid, recognition_id uuid) from public, anon;
grant execute on function public.release_project_wip(target_project uuid, target_amount numeric, event_date date, reason text, command_id uuid, recognition_id uuid) to authenticated, service_role;
revoke all on function public.reverse_project_revenue(target_id uuid, reason text) from public, anon;
grant execute on function public.reverse_project_revenue(target_id uuid, reason text) to authenticated, service_role;
revoke all on function public.submit_payroll_amount_cost(target_order uuid, target_project uuid, target_employee uuid, target_month date, target_amount numeric, allocation_date date) from public, anon;
grant execute on function public.submit_payroll_amount_cost(target_order uuid, target_project uuid, target_employee uuid, target_month date, target_amount numeric, allocation_date date) to authenticated, service_role;
revoke all on function public.submit_payroll_period_cost(target_order uuid, target_project uuid, target_employee uuid, from_date date, to_date date) from public, anon;
grant execute on function public.submit_payroll_period_cost(target_order uuid, target_project uuid, target_employee uuid, from_date date, to_date date) to authenticated, service_role;
revoke all on function public.update_payroll_review(target_payroll_id uuid, payload jsonb) from public, anon;
grant execute on function public.update_payroll_review(target_payroll_id uuid, payload jsonb) to authenticated, service_role;

CREATE OR REPLACE FUNCTION private.accounting_expense_gl_trigger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid:=coalesce(auth.uid(),new.created_by,new.cancelled_by);
  event_date date:=coalesce(new.expense_date,current_date);
  expense_account uuid;
  vat_account uuid;
  bank_account uuid;
  net_base numeric(18,2);
  tax_base numeric(18,2);
  gross_base numeric(18,2);
  reference_value text;
  expense_label text;
  lines jsonb:='[]'::jsonb;
begin
  if tg_op='INSERT' then
    if new.cancelled_at is not null then return new; end if;
    if not private.accounting_source_event_in_scope(event_date) then return new; end if;

    gross_base:=round(coalesce(new.amount,0),2);
    tax_base:=round(coalesce(new.tax_amount,0),2);
    net_base:=round(gross_base-tax_base,2);

    if gross_base<=0 or net_base<=0 or tax_base<0
       or gross_base<>round(net_base+tax_base,2) then
      raise exception using errcode='23514',
        message='Expense net, tax and gross amounts are inconsistent';
    end if;

    expense_account:=case when new.expense_account_id is null then private.accounting_resolve_mapping('expense_default','global','') else private.accounting_assert_expense_posting_account(new.expense_account_id) end;
    bank_account:=case
      when new.cash_bank_account_id is null
        then private.accounting_resolve_mapping('default_cash_bank','global','')
      else private.accounting_assert_cash_bank_posting_account(new.cash_bank_account_id)
    end;
    reference_value:='expense:'||new.id::text;
    expense_label:=coalesce(nullif(btrim(new.notes),''),nullif(btrim(new.category),''),'مصروف');

    lines:=jsonb_build_array(
      jsonb_build_object(
        'account_id',expense_account,'debit',net_base,'credit',0,
        'description',expense_label,'project_id',new.project_id,
        'source_line_id','expense','reference',reference_value
      )
    );

    if tax_base>0 then
      vat_account:=private.accounting_resolve_mapping('vat_input','global','');
      lines:=lines||jsonb_build_array(
        jsonb_build_object(
          'account_id',vat_account,'debit',tax_base,'credit',0,
          'description','ضريبة قيمة مضافة مدخلات — '||expense_label,
          'project_id',new.project_id,'source_line_id','vat_input',
          'reference',reference_value
        )
      );
    end if;

    lines:=lines||jsonb_build_array(
      jsonb_build_object(
        'account_id',bank_account,'debit',0,'credit',gross_base,
        'description','سداد مصروف — '||expense_label,'project_id',new.project_id,
        'source_line_id','cash_bank','reference',reference_value
      )
    );

    perform private.accounting_post_source_journal(
      'expenses','expense_posted',new.id::text,event_date,
      expense_label,reference_value,new.project_id,lines,actor
    );

    return new;
  end if;

  if tg_op='UPDATE'
     and old.cancelled_at is null
     and new.cancelled_at is not null then
    perform private.accounting_reverse_source_journal(
      'expenses','expense_posted',new.id::text,
      coalesce(new.cancelled_at::date,current_date),
      coalesce(nullif(btrim(new.cancellation_reason),''),'إلغاء المصروف'),
      coalesce(auth.uid(),new.cancelled_by)
    );
    return new;
  end if;

  return new;
end
$function$;

-- Replace generic source-generated statements only; keep manually customized text and restore the original guard after the audited backfill.
CREATE OR REPLACE FUNCTION private.guard_production_overhead_journal()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  old_j uuid;
  new_j uuid;
  description_only_update boolean:=false;
begin
  if tg_table_name='accounting_journal_entries' then
    old_j:=old.id;
    if tg_op='UPDATE' then
      description_only_update:=
        (to_jsonb(old)-'description'-'updated_at') =
        (to_jsonb(new)-'description'-'updated_at');
    end if;
  else
    if tg_op<>'INSERT' then old_j:=old.journal_entry_id; end if;
    if tg_op<>'DELETE' then new_j:=new.journal_entry_id; end if;
    if tg_op='UPDATE' then
      description_only_update:=
        (to_jsonb(old)-'description'-'updated_at') =
        (to_jsonb(new)-'description'-'updated_at');
    end if;
  end if;

  if exists(
    select 1
    from private.production_overhead_pools p
    join private.production_overhead_allocations a
      on a.expense_id=p.expense_id
     and a.released_at is null
    where p.journal_id in (old_j,new_j)
  ) then
    if tg_op='UPDATE' and description_only_update then return new; end if;
    raise exception 'Production overhead allocated journal is protected';
  end if;

  if tg_op='DELETE' then return old; end if;
  return new;
end
$function$;
create temporary table nextep_expense_header_backfill on commit drop as
select je.id journal_entry_id, e.id expense_id, e.category, je.description old_description, btrim(e.notes) new_description
from public.accounting_journal_entries je join public.expenses e on e.id::text=je.source_record_id
where je.source_module='expenses' and je.source_event='expense_posted' and nullif(btrim(e.notes),'') is not null
and je.description='مصروف — '||e.category and je.description is distinct from btrim(e.notes)
and exists(select 1 from public.accounting_periods ap where je.entry_date between ap.period_start and ap.period_end and ap.status='open');
create temporary table nextep_expense_line_backfill on commit drop as
select l.id line_id,l.journal_entry_id,l.description old_description,
case l.source_line_id when 'expense' then b.new_description when 'cash_bank' then 'سداد مصروف — '||b.new_description when 'vat_input' then 'ضريبة قيمة مضافة مدخلات — '||b.new_description end new_description
from public.accounting_journal_lines l join nextep_expense_header_backfill b on b.journal_entry_id=l.journal_entry_id
where (l.source_line_id='expense' and l.description=b.category) or (l.source_line_id='cash_bank' and l.description='سداد مصروف') or (l.source_line_id='vat_input' and l.description='ضريبة قيمة مضافة مدخلات');
update public.accounting_journal_entries e set description=b.new_description,updated_at=now() from nextep_expense_header_backfill b where e.id=b.journal_entry_id;
update public.accounting_journal_lines l set description=b.new_description,updated_at=now() from nextep_expense_line_backfill b where l.id=b.line_id and l.description is distinct from b.new_description;
insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data,metadata)
select 'accounting_journal_entries',b.journal_entry_id::text,'expense_description_backfill',null,jsonb_build_object('description',b.old_description,'lines',coalesce((select jsonb_agg(jsonb_build_object('id',l.line_id,'description',l.old_description)) from nextep_expense_line_backfill l where l.journal_entry_id=b.journal_entry_id),'[]'::jsonb)),jsonb_build_object('description',b.new_description,'lines',coalesce((select jsonb_agg(jsonb_build_object('id',l.line_id,'description',l.new_description)) from nextep_expense_line_backfill l where l.journal_entry_id=b.journal_entry_id),'[]'::jsonb)),jsonb_build_object('expense_id',b.expense_id,'scope','generic_descriptions_only','amounts_changed',false,'accounts_changed',false) from nextep_expense_header_backfill b;
CREATE OR REPLACE FUNCTION private.guard_production_overhead_journal()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare old_j uuid;new_j uuid;
begin
 if tg_table_name='accounting_journal_entries' then old_j:=old.id;
 else
  if tg_op<>'INSERT' then old_j:=old.journal_entry_id;end if;
  if tg_op<>'DELETE' then new_j:=new.journal_entry_id;end if;
 end if;
 if exists(select 1 from private.production_overhead_pools p join private.production_overhead_allocations a on a.expense_id=p.expense_id and a.released_at is null where p.journal_id in (old_j,new_j)) then raise exception 'Production overhead allocated journal is protected';end if;
 if tg_op='DELETE' then return old;end if;return new;
end $function$;


do $$ declare oldrow record; current_entries text; current_lines text; begin
select * into oldrow from nextep_release_financial_before;
select md5(coalesce(string_agg((to_jsonb(e)-'description'-'updated_at')::text,'|' order by e.id),'')) into current_entries from public.accounting_journal_entries e;
select md5(coalesce(string_agg((to_jsonb(l)-'description'-'updated_at')::text,'|' order by l.id),'')) into current_lines from public.accounting_journal_lines l;
if current_entries is distinct from oldrow.entries or current_lines is distinct from oldrow.lines then raise exception 'Financial data changed unexpectedly; release rolled back'; end if;
end $$;
notify pgrst,'reload schema';
COMMIT;
