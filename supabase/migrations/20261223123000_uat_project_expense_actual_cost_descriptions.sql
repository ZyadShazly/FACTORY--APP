CREATE OR REPLACE FUNCTION public.prepare_operational_source_actual_cost(target_source_type text, target_source_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid := auth.uid();
  role_name text := public.current_identity_role();
  p_project uuid;
  p_amount numeric;
  p_date date;
  p_description text;
  p_category text;
  p_source_category text;
  p_quantity numeric := 1;
  p_unit text := 'وحدة';
  p_unit_cost numeric;
  existing_entry uuid;
  p_review_status text;
  p_cost_status text;
  p_gross numeric;
  p_addition numeric;
  p_deduction numeric;
  p_metadata jsonb := jsonb_build_object('operational_source',true);
  saved public.project_actual_cost_entries%rowtype;
begin
  if actor is null or not public.is_current_profile_active()
     or role_name not in ('owner','manager','accountant') then
    raise exception using errcode='42501',message='Owner, manager, or accountant role required';
  end if;

  if target_source_type='material_purchase' then
    select project_id,round(qty*unit_cost,2),coalesce(purchase_date,current_date),
           coalesce(note,'شراء خامات للمشروع'),qty,
           coalesce((select unit from public.materials where id=material_id),'وحدة'),unit_cost,
           actual_cost_entry_id
      into p_project,p_amount,p_date,p_description,p_quantity,p_unit,p_unit_cost,existing_entry
    from public.material_purchases where id=target_source_id for update;
    p_category := 'material';
  elsif target_source_type='daily_labor' then
    select project_id,net_amount,work_date,
           concat('عمالة يومية: ',worker_name,coalesce(' - '||trade,''),' - صافي التسوية'),
           1,'يوم',net_amount,actual_cost_entry_id,review_status,cost_posting_status,
           total_amount,addition_amount,deduction_amount
      into p_project,p_amount,p_date,p_description,p_quantity,p_unit,p_unit_cost,
           existing_entry,p_review_status,p_cost_status,p_gross,p_addition,p_deduction
    from public.daily_labor where id=target_source_id for update;
    if not found then raise exception using errcode='P0002',message='Daily labor shift was not found'; end if;
    if p_review_status<>'approved' then raise exception using errcode='23514',message='Daily labor shift must be approved before Actual Cost submission'; end if;
    if coalesce(p_cost_status,'not_posted')<>'not_posted' then raise exception using errcode='23514',message='Daily labor shift is already in the Actual Cost workflow'; end if;
    p_category := 'labor';
    p_metadata := p_metadata || jsonb_build_object(
      'settlement_basis','net_amount','gross_amount',p_gross,
      'addition_amount',p_addition,'deduction_amount',p_deduction
    );
  elsif target_source_type='payroll_allocation' then
    select project_id,net_salary,payroll_month,
           concat('توزيع راتب: ',coalesce((select full_name from public.employees where id=employee_id),'موظف'),' - ',to_char(payroll_month,'YYYY-MM')),
           1,'شهر',net_salary,actual_cost_entry_id
      into p_project,p_amount,p_date,p_description,p_quantity,p_unit,p_unit_cost,existing_entry
    from public.payroll where id=target_source_id and status in ('approved','paid') for update;
    p_category := 'labor';
  elsif target_source_type='approved_expense' then
    select e.project_id,e.amount,e.expense_date,coalesce(nullif(btrim(e.notes),''),concat('مصروف مشروع: ',e.category)),
           e.category,1,'مصروف',e.amount,e.actual_cost_entry_id
      into p_project,p_amount,p_date,p_description,p_source_category,
           p_quantity,p_unit,p_unit_cost,existing_entry
    from public.expenses e where e.id=target_source_id for update;
    p_category := case
      when lower(coalesce(p_source_category,'')) like '%نقل%'
        or lower(coalesce(p_source_category,'')) like '%transport%'
      then 'transport'
      else 'other'
    end;
  else
    raise exception using errcode='22023',message='Unsupported operational source type';
  end if;

  if p_project is null then raise exception using errcode='23514',message='Source must be linked to a project'; end if;
  if p_amount is null or p_amount<=0 then raise exception using errcode='23514',message='Source amount must be greater than zero'; end if;
  if existing_entry is not null then raise exception using errcode='23514',message='Source is already linked to an Actual Cost entry'; end if;
  if not private.project_can_view(p_project) then raise exception using errcode='42501',message='Project access denied'; end if;
  perform private.actual_cost_assert_mutable(p_project,p_date);

  perform set_config('app.operational_actual_cost','on',true);
  if target_source_type='daily_labor' then perform set_config('app.daily_labor_actual_cost','on',true); end if;

  insert into public.project_actual_cost_entries(
    project_id,cost_category,source_type,source_id,source_line_reference,source_revision,source_reference_key,
    description,quantity,unit,unit_cost,cost_date,status,submitted_by,submitted_at,created_by,updated_by,metadata
  ) values (
    p_project,p_category,target_source_type,target_source_id,'main',1,
    target_source_type||':'||target_source_id::text||':main:1',p_description,p_quantity,p_unit,p_unit_cost,p_date,
    'submitted',actor,now(),actor,actor,p_metadata
  ) returning * into saved;

  if target_source_type='material_purchase' then
    update public.material_purchases set actual_cost_entry_id=saved.id,cost_posting_status='submitted' where id=target_source_id;
  elsif target_source_type='daily_labor' then
    update public.daily_labor set actual_cost_entry_id=saved.id,cost_posting_status='submitted' where id=target_source_id;
  elsif target_source_type='payroll_allocation' then
    update public.payroll set actual_cost_entry_id=saved.id,cost_posting_status='submitted' where id=target_source_id;
  else
    update public.expenses set actual_cost_entry_id=saved.id,cost_posting_status='submitted' where id=target_source_id;
  end if;

  return to_jsonb(saved);
end
$function$
;

update public.project_actual_cost_entries p
set description=coalesce(nullif(btrim(e.notes),''),p.description)
from public.expenses e
where p.source_type='approved_expense'
  and p.source_id=e.id
  and nullif(btrim(e.notes),'') is not null;
