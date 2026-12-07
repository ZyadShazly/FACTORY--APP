-- UAT only: wage tiers are snapshots, not references to mutable rates.
alter table public.daily_labor add column wage_tiers jsonb, add column payment_cash_bank_account_id uuid references public.accounting_accounts(id) on delete restrict;
create function private.daily_labor_tier_totals(tiers jsonb) returns jsonb language plpgsql immutable set search_path='' as $$
declare x jsonb; idx integer:=0; f integer; t integer; prev_end integer:=-1; first_start integer; rest integer; rate numeric; first_rate numeric; mins integer:=0; extra_mins integer:=0; total_rest integer:=0; amount numeric:=0; start_text text; end_text text; first_text text; 
begin
 if tiers is null or jsonb_typeof(tiers)<>'array' then raise exception using errcode='22023',message='Wage tiers must be an array';end if;
 if jsonb_array_length(tiers) not between 1 and 24 then raise exception using errcode='22023',message='Wage tiers require 1 to 24 periods';end if;
 for x in select value from jsonb_array_elements(tiers) loop
  idx:=idx+1;
  if jsonb_typeof(x)<>'object' or not (x ?& array['from','to','from_day','to_day','break_minutes','rate']) or coalesce(x->>'from','') !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' or coalesce(x->>'to','') !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' or coalesce(x->>'from_day','') !~ '^[01]$' or coalesce(x->>'to_day','') !~ '^[01]$' or coalesce(x->>'break_minutes','') !~ '^[0-9]{1,4}$' or coalesce(x->>'rate','') !~ '^[0-9]{1,9}(\.[0-9]{1,2})?$' then raise exception using errcode='22023',message='Invalid wage tier time, day, break or rate';end if;
  start_text:=x->>'from';end_text:=x->>'to';
  f:=extract(epoch from start_text::time)::integer/60+1440*(x->>'from_day')::integer;
  t:=extract(epoch from end_text::time)::integer/60+1440*(x->>'to_day')::integer;
  rest:=(x->>'break_minutes')::integer;rate:=(x->>'rate')::numeric;
  if idx=1 then first_start:=f;first_text:=start_text;first_rate:=rate;if f>=1440 then raise exception using errcode='22023',message='First wage tier must begin on work date';end if;end if;
  if f<prev_end or t<=f or t-first_start>1440 or rest>=t-f then raise exception using errcode='23514',message='Wage tier overlap, invalid duration or break';end if;
  prev_end:=t;mins:=mins+t-f-rest;total_rest:=total_rest+rest;
  if idx>1 then extra_mins:=extra_mins+t-f-rest;end if;
  amount:=amount+round((t-f-rest)*rate/60,2);
 end loop;
 return jsonb_build_object('start_time',first_text,'end_time',end_text,'break_minutes',total_rest,'total_hours',round(mins::numeric/60,2),'total_amount',amount,'first_rate',first_rate,'overtime_hours',round(extra_mins::numeric/60,2));
end $$;
create function private.daily_labor_tier_finance_allowed() returns boolean language sql stable security definer set search_path='' as $$
 select auth.uid() is not null and public.is_current_profile_active() and public.current_identity_role()<>'production' and (public.current_identity_role() in ('owner','manager','accountant') or public.has_permission('project_financials_view'))
$$;
create function private.guard_daily_labor_wage_tiers() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if tg_op='INSERT' then
  if new.payment_cash_bank_account_id is not null then raise exception using errcode='42501',message='Use protected daily labor payment';end if;
  if new.wage_tiers is not null and not private.daily_labor_tier_finance_allowed() then raise exception using errcode='42501',message='Daily labor financial permission required';end if;
  return new;
 end if;
 if new.wage_tiers is distinct from old.wage_tiers then
  if old.review_status<>'draft' and not(old.review_status='rejected' and coalesce(current_setting('app.daily_labor_correction',true),'')='on') then raise exception using errcode='23514',message='Reviewed wage tiers are immutable';end if;
  if not private.daily_labor_tier_finance_allowed() then raise exception using errcode='42501',message='Daily labor financial permission required';end if;
 end if;
 if old.payment_status<>'paid' and new.payment_status='paid' then
  if coalesce(current_setting('app.daily_labor_selected_payment',true),'')<>'on' or new.payment_cash_bank_account_id is null then raise exception using errcode='23514',message='Select daily labor cash or bank account before payment';end if;
  perform private.accounting_assert_cash_bank_posting_account(new.payment_cash_bank_account_id);
 elsif new.payment_cash_bank_account_id is distinct from old.payment_cash_bank_account_id then raise exception using errcode='42501',message='Daily labor payment account is immutable';end if;
 return new;
end $$;
create trigger guard_daily_labor_wage_tiers before insert or update on public.daily_labor for each row execute function private.guard_daily_labor_wage_tiers();
create table private.daily_labor_wage_templates(id uuid primary key default gen_random_uuid(),name text not null,tiers jsonb not null,created_by uuid not null,created_at timestamptz not null default now(),archived_at timestamptz);
alter table private.daily_labor_wage_templates enable row level security;
revoke all on private.daily_labor_wage_templates from public,anon,authenticated;
create function public.get_daily_labor_wage_templates() returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if not private.daily_labor_tier_finance_allowed() or not (public.has_permission('daily_labor_create') or public.has_permission('daily_labor_edit') or public.current_identity_role() in ('owner','manager')) then raise exception using errcode='42501',message='Daily labor template permission required';end if;
 return coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name,'tiers',tiers) order by name,created_at desc) from private.daily_labor_wage_templates where archived_at is null),'[]'::jsonb);
end $$;
create function public.save_daily_labor_wage_template(template_name text,tiers jsonb) returns uuid language plpgsql security definer set search_path='' as $$
declare x uuid;
begin
 if not private.daily_labor_tier_finance_allowed() or not (public.has_permission('daily_labor_create') or public.has_permission('daily_labor_edit') or public.current_identity_role() in ('owner','manager')) then raise exception using errcode='42501',message='Daily labor template permission required';end if;
 if nullif(btrim(template_name),'') is null or length(btrim(template_name))>100 then raise exception using errcode='22023',message='Template name required (max 100)';end if;
 perform private.daily_labor_tier_totals(tiers);
 insert into private.daily_labor_wage_templates(name,tiers,created_by) values(btrim(template_name),tiers,auth.uid()) returning id into x;return x;
end $$;
create function public.archive_daily_labor_wage_template(template_id uuid) returns void language plpgsql security definer set search_path='' as $$
begin
 if not private.daily_labor_tier_finance_allowed() or not (public.has_permission('daily_labor_edit') or public.current_identity_role() in ('owner','manager')) then raise exception using errcode='42501',message='Daily labor template permission required';end if;
 update private.daily_labor_wage_templates set archived_at=now() where id=template_id and archived_at is null;
end $$;
create function public.get_daily_labor_payment_accounts() returns table(id uuid,account_code text,name_ar text,name_en text) language sql stable security definer set search_path='' as $$
 with recursive tree as (select a.id,a.parent_id,a.account_code,a.name_ar,a.name_en,a.account_type,a.is_posting,a.is_active from public.accounting_accounts a where a.account_code in ('1.1.01','1.1.02') union all select a.id,a.parent_id,a.account_code,a.name_ar,a.name_en,a.account_type,a.is_posting,a.is_active from public.accounting_accounts a join tree t on a.parent_id=t.id)
 select t.id,t.account_code,t.name_ar,t.name_en from tree t where t.is_active and t.is_posting and t.account_type='asset' and auth.uid() is not null and public.is_current_profile_active() and public.has_permission('daily_labor_pay') order by t.account_code
$$;
CREATE OR REPLACE FUNCTION public.calculate_daily_labor()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  minutes_worked numeric;
  normal_hours numeric;
  settlement_cap numeric;
  t jsonb;
begin
  if tg_op='UPDATE' and old.review_status='approved' then
    new.total_hours:=old.total_hours;new.total_amount:=old.total_amount;
    return new;
  end if;
  if new.wage_tiers is not null then
    t:=private.daily_labor_tier_totals(new.wage_tiers);
    new.start_time:=(t->>'start_time')::time;new.end_time:=(t->>'end_time')::time;
    new.break_minutes:=(t->>'break_minutes')::integer;
    new.total_hours:=(t->>'total_hours')::numeric;
    new.total_amount:=(t->>'total_amount')::numeric;
    new.hourly_rate:=(t->>'first_rate')::numeric;
    new.overtime_hours:=(t->>'overtime_hours')::numeric;
    new.overtime_rate:=0;
    settlement_cap:=greatest(new.total_amount+coalesce(new.addition_amount,0)-coalesce(new.deduction_amount,0),0);
    new.paid_amount:=least(greatest(new.paid_amount,0),settlement_cap);
    return new;
  end if;
  minutes_worked := extract(epoch from (
    (new.work_date + new.end_time + case when new.end_time <= new.start_time then interval '1 day' else interval '0 day' end)
    - (new.work_date + new.start_time)
  )) / 60 - new.break_minutes;
  new.total_hours := greatest(round(minutes_worked / 60,2),0);
  normal_hours := greatest(new.total_hours - new.overtime_hours,0);
  new.total_amount := round(normal_hours * new.hourly_rate + new.overtime_hours * new.overtime_rate,2);
  settlement_cap := greatest(new.total_amount + coalesce(new.addition_amount,0) - coalesce(new.deduction_amount,0),0);
  new.paid_amount := least(greatest(new.paid_amount,0),settlement_cap);
  return new;
end $function$;
CREATE OR REPLACE FUNCTION public.create_daily_labor_draft(payload jsonb, command_id uuid DEFAULT gen_random_uuid())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare saved public.daily_labor%rowtype; finance_allowed boolean;
  hourly numeric:=coalesce(nullif(payload->>'hourly_rate','')::numeric,0);
  overtime numeric:=coalesce(nullif(payload->>'overtime_hours','')::numeric,0);
  overtime_rate numeric:=coalesce(nullif(payload->>'overtime_rate','')::numeric,0);
  addition numeric:=coalesce(nullif(payload->>'addition_amount','')::numeric,0);
  deduction numeric:=coalesce(nullif(payload->>'deduction_amount','')::numeric,0);
  project uuid:=nullif(payload->>'project_id','')::uuid;
begin
  if auth.uid() is null or not public.is_current_profile_active()
     or not (public.current_identity_role() in ('owner','manager') or public.has_permission('daily_labor_create')) then
    raise exception using errcode='42501',message='Daily labor create permission required';
  end if;
  if command_id is null then raise exception using errcode='22023',message='Command id is required'; end if;
  select * into saved from public.daily_labor where daily_labor.command_id=create_daily_labor_draft.command_id;
  if found then return to_jsonb(saved); end if;
  if nullif(btrim(payload->>'worker_name'),'') is null then raise exception using errcode='22023',message='Worker name is required'; end if;
  if nullif(payload->>'work_date','') is null or nullif(payload->>'start_time','') is null or nullif(payload->>'end_time','') is null then raise exception using errcode='22023',message='Work date and shift times are required'; end if;
  if coalesce(nullif(payload->>'break_minutes','')::integer,0)<0 or least(hourly,overtime,overtime_rate,addition,deduction)<0 then raise exception using errcode='22023',message='Daily labor values cannot be negative'; end if;
  finance_allowed:=public.current_identity_role() in ('owner','manager','accountant') or public.has_permission('project_financials_view');
  if not finance_allowed and greatest(hourly,overtime_rate,addition,deduction)>0 then raise exception using errcode='42501',message='Daily labor financial permission required'; end if;
  if addition>0 and nullif(btrim(payload->>'addition_reason'),'') is null then raise exception using errcode='22023',message='Addition reason is required'; end if;
  if deduction>0 and nullif(btrim(payload->>'deduction_reason'),'') is null then raise exception using errcode='22023',message='Deduction reason is required'; end if;
  if project is not null and not exists(select 1 from public.projects where id=project and lifecycle not in ('closed','cancelled')) then raise exception using errcode='23503',message='Active project required'; end if;
  insert into public.daily_labor(worker_name,phone,trade,project_id,work_date,start_time,end_time,break_minutes,
    hourly_rate,overtime_hours,overtime_rate,addition_amount,addition_reason,deduction_amount,deduction_reason,
    notes,review_status,payment_status,created_by,command_id,wage_tiers)
  values(btrim(payload->>'worker_name'),nullif(btrim(payload->>'phone'),''),nullif(btrim(payload->>'trade'),''),project,
    (payload->>'work_date')::date,(payload->>'start_time')::time,(payload->>'end_time')::time,
    coalesce(nullif(payload->>'break_minutes','')::integer,0),hourly,overtime,overtime_rate,addition,
    nullif(btrim(payload->>'addition_reason'),''),deduction,nullif(btrim(payload->>'deduction_reason'),''),
    nullif(btrim(payload->>'notes'),''),'draft','unpaid',auth.uid(),command_id,nullif(payload->'wage_tiers','null'::jsonb))
  returning * into saved;
  insert into public.audit_log(table_name,record_id,action,actor_id,new_data)
  values('daily_labor',saved.id::text,'daily_labor_draft_created',auth.uid(),to_jsonb(saved));
  return to_jsonb(saved);
end $function$;
CREATE OR REPLACE FUNCTION public.correct_daily_labor(target_shift_id uuid, correction_reason text, payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor_id uuid := auth.uid();
  actor_role text := public.current_identity_role();
  clean_reason text := nullif(btrim(correction_reason),'');
  current_row public.daily_labor%rowtype;
  result_row public.daily_labor%rowtype;
  changed text[];
  next_number integer;
begin
  if actor_id is null or not public.is_current_profile_active()
     or actor_role='production'
     or not (actor_role in ('owner','manager') or public.has_permission('daily_labor_edit')) then
    raise exception using errcode='42501',message='Daily labor correction permission required';
  end if;
  if clean_reason is null then
    raise exception using errcode='23514',message='Correction reason is required';
  end if;
  if payload is null or jsonb_typeof(payload) <> 'object' or not (payload ?& array[
    'worker_name','phone','trade','project_id','work_date','start_time','end_time',
    'break_minutes','hourly_rate','overtime_hours','overtime_rate','addition_amount',
    'addition_reason','deduction_amount','deduction_reason','notes'
  ]) then
    raise exception using errcode='22023',message='Complete corrected shift details are required';
  end if;

  select * into current_row from public.daily_labor
  where id=target_shift_id for update;
  if not found then raise exception using errcode='P0002',message='Daily labor shift was not found'; end if;
  if current_row.review_status <> 'rejected' then
    raise exception using errcode='23514',message='Only rejected daily labor shifts can be corrected';
  end if;
  if current_row.payment_status <> 'unpaid' or current_row.paid_amount <> 0 then
    raise exception using errcode='23514',message='Paid daily labor shift cannot be corrected';
  end if;
  if current_row.actual_cost_entry_id is not null or current_row.cost_posting_status <> 'not_posted' then
    raise exception using errcode='23514',message='Posted daily labor shift cannot be corrected';
  end if;
  if nullif(btrim(payload->>'worker_name'),'') is null then
    raise exception using errcode='23514',message='Worker name is required';
  end if;

  next_number := current_row.correction_count + 1;
  perform set_config('app.daily_labor_correction','on',true);
  update public.daily_labor
  set worker_name=btrim(payload->>'worker_name'),
      phone=nullif(btrim(payload->>'phone'),''),
      trade=nullif(btrim(payload->>'trade'),''),
      project_id=nullif(payload->>'project_id','')::uuid,
      work_date=(payload->>'work_date')::date,
      start_time=(payload->>'start_time')::time,
      end_time=(payload->>'end_time')::time,
      break_minutes=(payload->>'break_minutes')::integer,
      hourly_rate=(payload->>'hourly_rate')::numeric,
      overtime_hours=(payload->>'overtime_hours')::numeric,
      overtime_rate=(payload->>'overtime_rate')::numeric,
      addition_amount=(payload->>'addition_amount')::numeric,
      addition_reason=nullif(btrim(payload->>'addition_reason'),''),
      deduction_amount=(payload->>'deduction_amount')::numeric,
      deduction_reason=nullif(btrim(payload->>'deduction_reason'),''),
      notes=nullif(btrim(payload->>'notes'),''),
      wage_tiers=case when payload ? 'wage_tiers' then nullif(payload->'wage_tiers','null'::jsonb) else current_row.wage_tiers end,
      review_status='draft',reviewed_by=null,reviewed_at=null,rejection_reason=null,
      correction_count=next_number,last_correction_reason=clean_reason,
      last_corrected_by=actor_id,last_corrected_at=now()
  where id=target_shift_id returning * into result_row;

  changed := array_remove(array[
    case when current_row.worker_name is distinct from result_row.worker_name then 'worker_name' end,
    case when current_row.phone is distinct from result_row.phone then 'phone' end,
    case when current_row.trade is distinct from result_row.trade then 'trade' end,
    case when current_row.project_id is distinct from result_row.project_id then 'project_id' end,
    case when current_row.work_date is distinct from result_row.work_date then 'work_date' end,
    case when current_row.start_time is distinct from result_row.start_time then 'start_time' end,
    case when current_row.end_time is distinct from result_row.end_time then 'end_time' end,
    case when current_row.break_minutes is distinct from result_row.break_minutes then 'break_minutes' end,
    case when current_row.hourly_rate is distinct from result_row.hourly_rate then 'hourly_rate' end,
    case when current_row.overtime_hours is distinct from result_row.overtime_hours then 'overtime_hours' end,
    case when current_row.overtime_rate is distinct from result_row.overtime_rate then 'overtime_rate' end,
    case when current_row.addition_amount is distinct from result_row.addition_amount then 'addition_amount' end,
    case when current_row.addition_reason is distinct from result_row.addition_reason then 'addition_reason' end,
    case when current_row.deduction_amount is distinct from result_row.deduction_amount then 'deduction_amount' end,
    case when current_row.deduction_reason is distinct from result_row.deduction_reason then 'deduction_reason' end,
    case when current_row.notes is distinct from result_row.notes then 'notes' end,
    case when current_row.wage_tiers is distinct from result_row.wage_tiers then 'wage_tiers' end
  ],null);

  insert into public.daily_labor_corrections(
    daily_labor_id,correction_number,correction_reason,changed_fields,
    before_snapshot,after_snapshot,corrected_by
  ) values (
    target_shift_id,next_number,clean_reason,changed,
    to_jsonb(current_row),to_jsonb(result_row),actor_id
  );

  return jsonb_build_object(
    'ok',true,'shift',to_jsonb(result_row),
    'correction',jsonb_build_object('number',next_number,'reason',clean_reason,'changed_fields',changed)
  );
end $function$;
CREATE OR REPLACE FUNCTION private.accounting_daily_labor_gl_trigger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid:=coalesce(auth.uid(),new.reviewed_by,new.paid_by,new.created_by);
  accrual_date date:=coalesce(new.work_date,current_date);
  payment_date date:=coalesce(new.paid_at::date,current_date);
  labor_expense_account uuid;
  labor_payable_account uuid;
  deduction_account uuid;
  bank_account uuid;
  net_base numeric(18,2);
  deduction_base numeric(18,2);
  gross_base numeric(18,2);
  reference_value text;
  accrual_lines jsonb:='[]'::jsonb;
begin
  if old.review_status='draft'
     and new.review_status='approved'
     and old.review_status is distinct from new.review_status then

    if not private.accounting_source_event_in_scope(accrual_date) then
      return new;
    end if;

    net_base:=round(coalesce(new.net_amount,0),2);
    deduction_base:=round(coalesce(new.deduction_amount,0),2);
    gross_base:=round(net_base+deduction_base,2);

    if least(net_base,deduction_base,gross_base)<0 then
      raise exception using errcode='23514',
        message='Negative daily labor accounting values are not allowed';
    end if;
    if gross_base<=0 then
      raise exception using errcode='23514',
        message='Positive approved daily labor amount is required for accounting posting';
    end if;

    labor_expense_account:=private.accounting_resolve_mapping(
      'daily_labor_expense','global',''
    );
    reference_value:='daily_labor:'||new.id::text;

    accrual_lines:=jsonb_build_array(
      jsonb_build_object(
        'account_id',labor_expense_account,
        'debit',gross_base,
        'credit',0,
        'description','تكلفة عمالة يومية — '||new.worker_name,
        'project_id',new.project_id,
        'source_line_id','daily_labor_expense',
        'reference',reference_value
      )
    );

    if net_base>0 then
      labor_payable_account:=private.accounting_resolve_mapping(
        'daily_labor_payable','global',''
      );
      accrual_lines:=accrual_lines||jsonb_build_array(jsonb_build_object(
        'account_id',labor_payable_account,
        'debit',0,
        'credit',net_base,
        'description','عمالة يومية مستحقة — '||new.worker_name,
        'project_id',new.project_id,
        'source_line_id','daily_labor_payable',
        'reference',reference_value
      ));
    end if;

    if deduction_base>0 then
      deduction_account:=private.accounting_resolve_mapping(
        'daily_labor_deductions_clearing','global',''
      );
      accrual_lines:=accrual_lines||jsonb_build_array(jsonb_build_object(
        'account_id',deduction_account,
        'debit',0,
        'credit',deduction_base,
        'description',coalesce(nullif(btrim(new.deduction_reason),''),'خصومات عمالة يومية'),
        'project_id',new.project_id,
        'source_line_id','daily_labor_deduction',
        'reference',reference_value
      ));
    end if;

    perform private.accounting_post_source_journal(
      'daily_labor',
      'daily_labor_accrual_posted',
      new.id::text,
      accrual_date,
      'استحقاق عمالة يومية — '||new.worker_name,
      reference_value,
      new.project_id,
      accrual_lines,
      actor
    );

    return new;
  end if;

  if old.payment_status<>'paid'
     and new.payment_status='paid'
     and old.payment_status is distinct from new.payment_status then

    -- No orphan payment GL for shifts approved before accounting activation.
    if not exists(
      select 1
      from public.accounting_source_links l
      where lower(btrim(l.source_module))='daily_labor'
        and lower(btrim(l.source_event))='daily_labor_accrual_posted'
        and l.source_record_id=new.id::text
        and l.source_line_id is null
        and l.source_revision=1
        and l.link_status='active'
    ) then
      return new;
    end if;

    net_base:=round(coalesce(new.net_amount,0),2);

    if net_base<0 then
      raise exception using errcode='23514',
        message='Negative daily labor payment amount is not allowed';
    end if;
    if net_base=0 then
      return new;
    end if;

    if not private.accounting_source_event_in_scope(payment_date) then
      return new;
    end if;

    labor_payable_account:=private.accounting_resolve_mapping(
      'daily_labor_payable','global',''
    );
    bank_account:=private.accounting_assert_cash_bank_posting_account(new.payment_cash_bank_account_id);
    reference_value:=coalesce(
      nullif(btrim(new.payment_reference),''),
      'daily_labor_payment:'||new.id::text
    );

    perform private.accounting_post_source_journal(
      'daily_labor',
      'daily_labor_payment_posted',
      new.id::text,
      payment_date,
      'صرف عمالة يومية — '||new.worker_name,
      reference_value,
      new.project_id,
      jsonb_build_array(
        jsonb_build_object(
          'account_id',labor_payable_account,
          'debit',net_base,
          'credit',0,
          'description','تسوية عمالة يومية مستحقة — '||new.worker_name,
          'project_id',new.project_id,
          'source_line_id','daily_labor_payable',
          'reference',reference_value
        ),
        jsonb_build_object(
          'account_id',bank_account,
          'debit',0,
          'credit',net_base,
          'description','صرف عمالة يومية — '||new.worker_name,
          'project_id',new.project_id,
          'source_line_id','cash_bank',
          'reference',reference_value
        )
      ),
      coalesce(auth.uid(),new.paid_by)
    );

    return new;
  end if;

  return new;
end
$function$;
CREATE OR REPLACE FUNCTION public.pay_daily_labor_from_account(target_shift_id uuid, cash_bank_account uuid, reference text DEFAULT NULL::text, notes text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor_id uuid := auth.uid();
  current_row public.daily_labor%rowtype;
  result_row public.daily_labor%rowtype;
begin
  if actor_id is null or not public.is_current_profile_active()
     or not public.has_permission('daily_labor_pay') then
    raise exception using errcode='42501',message='Daily labor payment permission required';
  end if;

  select * into current_row from public.daily_labor
  where id=target_shift_id for update;
  if not found then raise exception using errcode='P0002',message='Daily labor shift was not found'; end if;
  if current_row.review_status <> 'approved' then
    raise exception using errcode='23514',message='Daily labor shift must be approved before payment';
  end if;
  if current_row.payment_status='paid' and current_row.payment_cash_bank_account_id=cash_bank_account then return jsonb_build_object('ok',true,'shift',to_jsonb(current_row)); end if;
  if current_row.payment_status='paid' then
    raise exception using errcode='23514',message='Daily labor shift is already paid';
  end if;
  if current_row.net_amount <= 0 then
    raise exception using errcode='23514',message='Net settlement must be greater than zero';
  end if;

  perform private.accounting_assert_cash_bank_posting_account(cash_bank_account);
  if current_row.paid_amount<>0 then raise exception using errcode='23514',message='Legacy partial payment requires reconciliation'; end if;
  if not private.accounting_source_event_in_scope(current_date) or not exists(select 1 from public.accounting_source_links l where l.source_module='daily_labor' and l.source_event='daily_labor_accrual_posted' and l.source_record_id=current_row.id::text and l.link_status='active') then raise exception using errcode='23514',message='Daily labor payment requires posted accrual and active accounting';end if;
  perform set_config('app.daily_labor_payment','on',true);
  perform set_config('app.daily_labor_selected_payment','on',true);
  update public.daily_labor
  set payment_status='paid',paid_amount=net_amount,
      payment_reference=nullif(btrim($3),''),
      payment_notes=nullif(btrim($4),''),
      payment_cash_bank_account_id=cash_bank_account,
      paid_by=actor_id,paid_at=now()
  where id=target_shift_id returning * into result_row;

  perform set_config('app.daily_labor_selected_payment','off',true);
  return jsonb_build_object('ok',true,'shift',to_jsonb(result_row));
end $function$;
revoke all on function public.get_daily_labor_wage_templates(),public.save_daily_labor_wage_template(text,jsonb),public.archive_daily_labor_wage_template(uuid),public.get_daily_labor_payment_accounts(),public.pay_daily_labor_from_account(uuid,uuid,text,text) from public,anon;
grant execute on function public.get_daily_labor_wage_templates(),public.save_daily_labor_wage_template(text,jsonb),public.archive_daily_labor_wage_template(uuid),public.get_daily_labor_payment_accounts(),public.pay_daily_labor_from_account(uuid,uuid,text,text) to authenticated;
revoke all on function private.daily_labor_tier_totals(jsonb),private.daily_labor_tier_finance_allowed(),private.guard_daily_labor_wage_tiers() from public,anon,authenticated;
-- Calculator is called as an ordinary trigger on direct RLS writes as well; retain restricted helper via definer.
alter function public.calculate_daily_labor() security definer;
revoke execute on function public.calculate_daily_labor() from public,anon,authenticated;
notify pgrst,'reload schema';
