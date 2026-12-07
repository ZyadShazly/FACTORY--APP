-- UAT explicit payroll payment account. Legacy paid rows remain untouched.
alter table public.payroll add column payment_cash_bank_account_id uuid references public.accounting_accounts(id) on delete restrict;
create function private.guard_payroll_payment_account() returns trigger language plpgsql set search_path='' as $$
begin
 if tg_op='INSERT' then
  if new.payment_cash_bank_account_id is not null then raise exception using errcode='42501',message='Use protected payroll payment selection'; end if;
  return new;
 end if;
 if old.status='approved' and new.status='paid' then
  if coalesce(new.net_salary,0)>0 then
   if coalesce(current_setting('app.payroll_selected_payment',true),'')<>'on' or new.payment_cash_bank_account_id is null then raise exception using errcode='23514',message='Select payroll cash or bank account before payment'; end if;
   perform private.accounting_assert_cash_bank_posting_account(new.payment_cash_bank_account_id);
  elsif new.payment_cash_bank_account_id is not null then raise exception using errcode='23514',message='Zero net payroll does not require a payment account'; end if;
 elsif new.payment_cash_bank_account_id is distinct from old.payment_cash_bank_account_id then
  raise exception using errcode='42501',message='Payroll payment account is immutable outside payment';
 end if;
 return new;
end $$;
create trigger guard_payroll_payment_account before insert or update on public.payroll for each row execute function private.guard_payroll_payment_account();
create function public.get_payroll_payment_accounts() returns table(id uuid,account_code text,name_ar text,name_en text) language sql stable security definer set search_path='' as $$
 with recursive tree as (
 select a.id,a.parent_id,a.account_code,a.name_ar,a.name_en,a.account_type,a.is_posting,a.is_active from public.accounting_accounts a where a.account_code in ('1.1.01','1.1.02')
 union all select a.id,a.parent_id,a.account_code,a.name_ar,a.name_en,a.account_type,a.is_posting,a.is_active from public.accounting_accounts a join tree t on a.parent_id=t.id
 )
 select t.id,t.account_code,t.name_ar,t.name_en from tree t where t.is_active and t.is_posting and t.account_type='asset' and auth.uid() is not null and public.is_current_profile_active() and public.has_permission('payroll_mark_paid') order by t.account_code
$$;
create function public.mark_payroll_paid_from_account(target_payroll_id uuid,cash_bank_account uuid) returns jsonb language plpgsql security definer set search_path='' as $$
declare p public.payroll%rowtype; actor uuid:=auth.uid();
begin
 if actor is null or not public.is_current_profile_active() or not public.has_permission('payroll_mark_paid') then raise exception using errcode='42501',message='Payroll payment permission required'; end if;
 select * into p from public.payroll where id=target_payroll_id for update;
 if not found then raise exception using errcode='P0002',message='Payroll not found'; end if;
 if p.status='paid' and p.payment_cash_bank_account_id is not distinct from cash_bank_account then return jsonb_build_object('ok',true,'payroll',to_jsonb(p)); end if;
 if p.status<>'approved' then raise exception using errcode='23514',message='Only approved payroll can be paid'; end if;
 if p.net_salary>0 then
  perform private.accounting_assert_cash_bank_posting_account(cash_bank_account);
  if not private.accounting_source_event_in_scope(current_date) or not exists(select 1 from public.accounting_source_links l where l.source_module='payroll' and l.source_event='payroll_accrual_posted' and l.source_record_id=p.id::text and l.link_status='active') then raise exception using errcode='23514',message='Payroll payment requires a posted accrual and active accounting'; end if;
 elsif cash_bank_account is not null then raise exception using errcode='23514',message='Zero net payroll does not require a payment account'; end if;
 perform set_config('app.payroll_workflow_rpc','on',true);
 perform set_config('app.payroll_selected_payment','on',true);
 update public.payroll set status='paid',paid_at=now(),payment_cash_bank_account_id=cash_bank_account where id=p.id returning * into p;
 perform set_config('app.payroll_selected_payment','off',true);
 return jsonb_build_object('ok',true,'payroll',to_jsonb(p));
end $$;
CREATE OR REPLACE FUNCTION private.accounting_payroll_gl_trigger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid:=coalesce(auth.uid(),new.approved_by);
  accrual_date date:=greatest(
    new.payroll_month,
    least(
      (new.payroll_month+interval '1 month - 1 day')::date,
      coalesce(new.approved_at::date,current_date)
    )
  );
  payment_date date:=coalesce(new.paid_at::date,current_date);
  payroll_expense_account uuid;
  payroll_payable_account uuid;
  employee_advance_account uuid;
  deduction_account uuid;
  bank_account uuid;
  net_base numeric(18,2);
  deduction_base numeric(18,2);
  advance_base numeric(18,2);
  gross_base numeric(18,2);
  reference_value text;
  accrual_lines jsonb:='[]'::jsonb;
begin
  if old.status in ('draft','rejected')
     and new.status='approved'
     and old.status is distinct from new.status then

    if not private.accounting_source_event_in_scope(accrual_date) then
      if coalesce(new.advances,0)>0 then raise exception using errcode='23514',message='Salary advance recovery requires active accounting'; end if;
      return new;
    end if;

    net_base:=round(coalesce(new.net_salary,0),2);
    deduction_base:=round(coalesce(new.deductions,0),2);
    advance_base:=round(coalesce(new.advances,0),2);
    gross_base:=round(net_base+deduction_base+advance_base,2);

    if least(net_base,deduction_base,advance_base,gross_base)<0 then
      raise exception using errcode='23514',
        message='Negative payroll accounting values are not allowed';
    end if;
    if gross_base<=0 then
      raise exception using errcode='23514',
        message='Positive approved payroll amount is required for accounting posting';
    end if;

    payroll_expense_account:=private.accounting_resolve_mapping(
      'payroll_expense','global',''
    );
    reference_value:='payroll:'||new.id::text;

    accrual_lines:=jsonb_build_array(
      jsonb_build_object(
        'account_id',payroll_expense_account,
        'debit',gross_base,
        'credit',0,
        'description','تكلفة راتب معتمد',
        'partner_type','employee',
        'partner_id',new.employee_id,
        'project_id',new.project_id,
        'source_line_id','payroll_expense',
        'reference',reference_value
      )
    );

    if net_base>0 then
      payroll_payable_account:=private.accounting_resolve_mapping(
        'payroll_payable','global',''
      );
      accrual_lines:=accrual_lines||jsonb_build_array(jsonb_build_object(
        'account_id',payroll_payable_account,
        'debit',0,
        'credit',net_base,
        'description','صافي راتب مستحق',
        'partner_type','employee',
        'partner_id',new.employee_id,
        'project_id',new.project_id,
        'source_line_id','payroll_payable',
        'reference',reference_value
      ));
    end if;

    if advance_base>0 then
      employee_advance_account:=private.allocate_salary_advance_payroll(new.id,new.employee_id,advance_base,accrual_date,actor);
      accrual_lines:=accrual_lines||jsonb_build_array(jsonb_build_object(
        'account_id',employee_advance_account,
        'debit',0,
        'credit',advance_base,
        'description',coalesce(nullif(btrim(new.advance_reason),''),'استرداد سلفة موظف'),
        'partner_type','employee',
        'partner_id',new.employee_id,
        'project_id',new.project_id,
        'source_line_id','employee_advance_recovery',
        'reference',reference_value
      ));
    end if;

    if deduction_base>0 then
      deduction_account:=private.accounting_resolve_mapping(
        'payroll_deductions_clearing','global',''
      );
      accrual_lines:=accrual_lines||jsonb_build_array(jsonb_build_object(
        'account_id',deduction_account,
        'debit',0,
        'credit',deduction_base,
        'description',coalesce(nullif(btrim(new.deduction_reason),''),'خصومات راتب'),
        'partner_type','employee',
        'partner_id',new.employee_id,
        'project_id',new.project_id,
        'source_line_id','payroll_deduction',
        'reference',reference_value
      ));
    end if;

    perform private.accounting_post_source_journal(
      'payroll',
      'payroll_accrual_posted',
      new.id::text,
      accrual_date,
      'استحقاق راتب — '||to_char(new.payroll_month,'YYYY-MM'),
      reference_value,
      new.project_id,
      accrual_lines,
      actor
    );

    return new;
  end if;

  if old.status='approved'
     and new.status='paid'
     and old.status is distinct from new.status then

    -- Do not create an orphan payment for payroll that was approved before
    -- accounting activation/enablement and therefore has no GL accrual.
    if not exists(
      select 1
      from public.accounting_source_links l
      where lower(btrim(l.source_module))='payroll'
        and lower(btrim(l.source_event))='payroll_accrual_posted'
        and l.source_record_id=new.id::text
        and l.source_line_id is null
        and l.source_revision=1
        and l.link_status='active'
    ) then
      return new;
    end if;

    net_base:=round(coalesce(new.net_salary,0),2);

    if net_base<0 then
      raise exception using errcode='23514',
        message='Negative payroll payment amount is not allowed';
    end if;

    if net_base=0 then
      return new;
    end if;

    if not private.accounting_source_event_in_scope(payment_date) then
      return new;
    end if;

    payroll_payable_account:=private.accounting_resolve_mapping(
      'payroll_payable','global',''
    );
    bank_account:=private.accounting_assert_cash_bank_posting_account(new.payment_cash_bank_account_id);
    reference_value:='payroll_payment:'||new.id::text;

    perform private.accounting_post_source_journal(
      'payroll',
      'payroll_payment_posted',
      new.id::text,
      payment_date,
      'صرف راتب — '||to_char(new.payroll_month,'YYYY-MM'),
      reference_value,
      new.project_id,
      jsonb_build_array(
        jsonb_build_object(
          'account_id',payroll_payable_account,
          'debit',net_base,
          'credit',0,
          'description','تسوية راتب مستحق',
          'partner_type','employee',
          'partner_id',new.employee_id,
          'project_id',new.project_id,
          'source_line_id','payroll_payable',
          'reference',reference_value
        ),
        jsonb_build_object(
          'account_id',bank_account,
          'debit',0,
          'credit',net_base,
          'description','صرف راتب',
          'partner_type','employee',
          'partner_id',new.employee_id,
          'project_id',new.project_id,
          'source_line_id','cash_bank',
          'reference',reference_value
        )
      ),
      coalesce(auth.uid(),new.approved_by)
    );

    return new;
  end if;

  return new;
end
$function$;
revoke all on function public.mark_payroll_paid_from_account(uuid,uuid),public.get_payroll_payment_accounts() from public,anon;
grant execute on function public.mark_payroll_paid_from_account(uuid,uuid),public.get_payroll_payment_accounts() to authenticated;
revoke all on function private.guard_payroll_payment_account() from public,anon,authenticated;
notify pgrst,'reload schema';
