-- NEXTEP UAT | Allow payroll cost allocation by a direct amount.
-- Existing period-based allocation remains unchanged.

alter table private.payroll_period_allocations
  add column if not exists allocation_basis text not null default 'period';

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid='private.payroll_period_allocations'::regclass
      and conname='payroll_period_allocation_basis_ck'
  ) then
    alter table private.payroll_period_allocations
      add constraint payroll_period_allocation_basis_ck
      check (allocation_basis in ('period','amount'));
  end if;
end $$;

create or replace function private.payroll_amount_quote(
  target_employee uuid,
  target_month date,
  target_amount numeric,
  allocation_date date
) returns jsonb
language plpgsql stable security definer set search_path=''
as $$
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
  if allocation_date is null or allocation_date>current_date
     or date_trunc('month',allocation_date)::date<>month_start then
    raise exception 'تاريخ التحميل يجب أن يكون داخل شهر المسير وحتى اليوم';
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
end $$;

create or replace function public.preview_payroll_amount_cost(
  target_order uuid,target_project uuid,target_employee uuid,
  target_month date,target_amount numeric,allocation_date date
) returns jsonb language plpgsql security definer set search_path=''
as $$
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
end $$;

create or replace function public.submit_payroll_amount_cost(
  target_order uuid,target_project uuid,target_employee uuid,
  target_month date,target_amount numeric,allocation_date date
) returns jsonb language plpgsql security definer set search_path=''
as $$
declare
  q jsonb;
  a private.payroll_period_allocations%rowtype;
  entry_id uuid;
  p uuid;
  actor uuid:=auth.uid();
  month_start date:=date_trunc('month',target_month)::date;
begin
  perform private.assert_payroll_period_access(target_order,target_project,true);
  if target_order is not null then
    perform 1 from public.production_orders where id=target_order for update;
  else
    perform 1 from public.projects where id=target_project for update;
  end if;
  select id into p from public.payroll
    where employee_id=target_employee and payroll_month=month_start for update;
  if p is null then raise exception 'اعتمد مسير الراتب أولًا'; end if;
  select * into a from private.payroll_period_allocations
    where payroll_id=p and order_id is not distinct from target_order
      and project_id is not distinct from target_project
      and allocation_basis='amount' and date_from=allocation_date
      and date_to=allocation_date and amount=round(target_amount,2)
      and released_at is null;
  if found then return to_jsonb(a); end if;
  q:=public.preview_payroll_amount_cost(target_order,target_project,target_employee,target_month,target_amount,allocation_date);
  if not (q->>'ready')::boolean then raise exception '%',q->>'issue'; end if;
  perform 1 from public.accounting_journal_entries where id=(q->>'journal_id')::uuid for update;
  q:=public.preview_payroll_amount_cost(target_order,target_project,target_employee,target_month,target_amount,allocation_date);
  if not (q->>'ready')::boolean then raise exception '%',q->>'issue'; end if;
  insert into private.payroll_period_allocations(
    payroll_id,order_id,project_id,date_from,date_to,salary_amount,overtime_amount,
    journal_id,expense_account_id,allocated_by,allocation_basis
  ) values(
    p,target_order,target_project,allocation_date,allocation_date,
    (q->>'salary_amount')::numeric,(q->>'overtime_amount')::numeric,
    (q->>'journal_id')::uuid,(q->>'expense_account_id')::uuid,actor,'amount'
  ) returning * into a;
  if target_project is not null then
    insert into public.project_actual_cost_entries(
      project_id,cost_category,source_type,source_id,source_line_reference,source_revision,
      source_reference_key,description,quantity,unit,unit_cost,cost_date,status,
      submitted_by,submitted_at,created_by,updated_by,metadata
    ) values(
      target_project,'labor','payroll_period_allocation',a.id,'main',1,
      'payroll_period_allocation:'||a.id||':main:1',
      concat('تكلفة راتب بالمبلغ: ',q->>'employee_name',' — ',allocation_date),
      1,'مبلغ',a.amount,allocation_date,'submitted',actor,now(),actor,actor,q
    ) returning id into entry_id;
    update private.payroll_period_allocations
      set actual_cost_entry_id=entry_id where id=a.id returning * into a;
  end if;
  insert into public.audit_log(table_name,record_id,action,actor_id,new_data)
    values('payroll',p::text,'payroll_amount_cost_allocated',actor,to_jsonb(a));
  return to_jsonb(a);
end $$;

revoke all on function public.preview_payroll_amount_cost(uuid,uuid,uuid,date,numeric,date),
  public.submit_payroll_amount_cost(uuid,uuid,uuid,date,numeric,date) from public,anon;
grant execute on function public.preview_payroll_amount_cost(uuid,uuid,uuid,date,numeric,date),
  public.submit_payroll_amount_cost(uuid,uuid,uuid,date,numeric,date) to authenticated;
