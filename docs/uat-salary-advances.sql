-- UAT salary advance lifecycle. Separate account and private subledger; historical records unchanged.
insert into public.accounting_accounts(account_code,name_ar,name_en,parent_id,account_type,normal_balance,is_posting,is_active,description)
select '1.1.11','سلف الرواتب','Salary Advances',id,'asset','debit',true,true,'سلف راتب مستقلة عن عهد المصروفات' from public.accounting_accounts where account_code='1.1';
insert into public.accounting_account_mappings(mapping_key,scope_type,scope_value,account_id,is_active)
select 'salary_advances_receivable','global','',id,true from public.accounting_accounts where account_code='1.1.11';
create table private.salary_advances(
 id uuid primary key default gen_random_uuid(), employee_id uuid not null references public.employees(id) on delete restrict,
 amount numeric(18,2) not null check(amount>0), issued_on date not null, cash_account uuid not null references public.accounting_accounts(id),
 advance_account uuid not null references public.accounting_accounts(id), notes text not null, command_id uuid not null unique,
 created_by uuid not null references public.profiles(id), created_at timestamptz not null default now(),
 cancelled_at timestamptz, cancellation_reason text, cancelled_by uuid references public.profiles(id), reversal_journal_id uuid references public.accounting_journal_entries(id)
);
create table private.salary_advance_recoveries(
 id uuid primary key default gen_random_uuid(), advance_id uuid not null references private.salary_advances(id) on delete restrict,
 amount numeric(18,2) not null check(amount>0), recovered_on date not null, payroll_id uuid references public.payroll(id) on delete restrict,
 cash_account uuid references public.accounting_accounts(id), notes text, command_id uuid unique, created_by uuid not null references public.profiles(id),
 created_at timestamptz not null default now(), cancelled_at timestamptz, cancellation_reason text, cancelled_by uuid references public.profiles(id), reversal_journal_id uuid references public.accounting_journal_entries(id),
 check((payroll_id is not null and cash_account is null and command_id is null) or (payroll_id is null and cash_account is not null and command_id is not null)),
 unique(advance_id,payroll_id)
);
create index salary_advances_employee_idx on private.salary_advances(employee_id,issued_on,id);
create index salary_advance_recoveries_advance_idx on private.salary_advance_recoveries(advance_id);
alter table private.salary_advances enable row level security;
alter table private.salary_advance_recoveries enable row level security;
revoke all on private.salary_advances,private.salary_advance_recoveries from public,anon,authenticated;
create function private.salary_advance_remaining(a uuid) returns numeric language sql stable set search_path='' as $$
 select case when s.cancelled_at is not null then 0 else s.amount-coalesce((select sum(r.amount) from private.salary_advance_recoveries r where r.advance_id=s.id and r.cancelled_at is null),0) end from private.salary_advances s where s.id=a
$$;
create function private.salary_advance_lock(e uuid) returns void language sql set search_path='' as $$
 select pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('salary-advance:'||e::text,0))
$$;
create function private.salary_advance_finance_assert() returns void language plpgsql stable set search_path='' as $$
begin if auth.uid() is null or not public.is_current_profile_active() or not private.commercial_payment_allowed() then raise exception using errcode='42501',message='Salary advance finance permission required'; end if; end $$;
create function private.salary_advance_date_assert(d date) returns void language plpgsql stable set search_path='' as $$
begin if d is null or d>current_date or not private.accounting_source_event_in_scope(d) then raise exception using errcode='23514',message='Salary advance requires an active accounting date no later than today'; end if; perform private.accounting_assert_date_open(d); end $$;
create function public.record_salary_advance(target_employee uuid,advance_amount numeric,issued_on date,cash_bank_account uuid,advance_notes text,command_id uuid) returns jsonb language plpgsql security definer set search_path='' as $$
declare s private.salary_advances%rowtype; a uuid; v numeric(18,2);
begin
 perform private.salary_advance_finance_assert();
 if target_employee is null or command_id is null or cash_bank_account is null or advance_amount is null or advance_amount::text in ('NaN','Infinity','-Infinity') or advance_amount<=0 or round(advance_amount,2)<>advance_amount or nullif(btrim(advance_notes),'') is null then raise exception using errcode='22023',message='Employee, positive two-decimal amount, cash account, reason and command are required'; end if;
 v:=advance_amount;
 perform private.salary_advance_lock(target_employee);
 select * into s from private.salary_advances x where x.command_id=record_salary_advance.command_id;
 if found then
 if row(s.employee_id,s.amount,s.issued_on,s.cash_account,s.notes) is distinct from row(target_employee,v,issued_on,cash_bank_account,btrim(advance_notes)) then raise exception using errcode='23514',message='Salary advance command payload mismatch'; end if;
 return to_jsonb(s); end if;
 perform private.salary_advance_date_assert(issued_on);
 if not exists(select 1 from public.employees e where e.id=target_employee and e.status='active') then raise exception using errcode='23503',message='Active employee required'; end if;
 perform private.accounting_assert_cash_bank_posting_account(cash_bank_account);
 a:=private.accounting_resolve_mapping('salary_advances_receivable','global','');
 if a=private.accounting_resolve_mapping('employee_advances_receivable','global','') or not exists(select 1 from public.accounting_accounts x where x.id=a and x.account_type='asset' and not x.is_contra) then raise exception using errcode='23514',message='Salary advance account must be a separate asset'; end if;
 insert into private.salary_advances(employee_id,amount,issued_on,cash_account,advance_account,notes,command_id,created_by) values(target_employee,v,issued_on,cash_bank_account,a,btrim(advance_notes),command_id,auth.uid()) returning * into s;
 perform private.accounting_post_source_journal('salary_advances','salary_advance_issued',s.id::text,issued_on,'صرف سلفة راتب',s.id::text,null,jsonb_build_array(jsonb_build_object('account_id',a,'debit',v,'credit',0,'partner_type','employee','partner_id',target_employee,'source_line_id','salary_advance'),jsonb_build_object('account_id',cash_bank_account,'debit',0,'credit',v,'partner_type','employee','partner_id',target_employee,'source_line_id','cash')),auth.uid());
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('salary_advances',s.id::text,'salary_advance_issued',auth.uid(),to_jsonb(s));
 return to_jsonb(s);
end $$;
create function private.allocate_salary_advance_payroll(p uuid,e uuid,v numeric,d date,actor uuid) returns uuid language plpgsql security definer set search_path='' as $$
declare s record; a uuid; left_amount numeric:=v; portion numeric;
begin
 perform private.salary_advance_lock(e);
 perform private.salary_advance_date_assert(d);
 a:=private.accounting_resolve_mapping('salary_advances_receivable','global','');
 if a=private.accounting_resolve_mapping('employee_advances_receivable','global','') then raise exception using errcode='23514',message='Salary advance account must be separate'; end if;
 if exists(select 1 from private.salary_advance_recoveries r where r.payroll_id=p) then raise exception using errcode='23514',message='Payroll salary advance already allocated'; end if;
 for s in select x.id,x.advance_account,private.salary_advance_remaining(x.id) remaining from private.salary_advances x where x.employee_id=e and x.cancelled_at is null and x.issued_on<=d order by x.issued_on,x.created_at,x.id loop
 exit when left_amount<=0;
 if s.remaining<=0 then continue; end if;
 if s.advance_account<>a then raise exception using errcode='23514',message='Salary advance account mapping changed; reconcile before recovery'; end if;
 portion:=least(s.remaining,left_amount);
 insert into private.salary_advance_recoveries(advance_id,amount,recovered_on,payroll_id,created_by) values(s.id,portion,d,p,actor);
 left_amount:=left_amount-portion;
 end loop;
 if left_amount>0 then raise exception using errcode='23514',message='Salary advance recovery exceeds employee outstanding balance'; end if;
 return a;
end $$;
create function public.repay_salary_advance(target_advance uuid,repayment_amount numeric,repaid_on date,cash_bank_account uuid,repayment_notes text,command_id uuid) returns jsonb language plpgsql security definer set search_path='' as $$
declare s private.salary_advances%rowtype; r private.salary_advance_recoveries%rowtype; v numeric(18,2);
begin
 perform private.salary_advance_finance_assert();
 if repayment_amount is null or repayment_amount::text in ('NaN','Infinity','-Infinity') or repayment_amount<=0 or round(repayment_amount,2)<>repayment_amount or cash_bank_account is null or command_id is null or nullif(btrim(repayment_notes),'') is null then raise exception using errcode='22023',message='Positive two-decimal amount, account, reason and command required'; end if;
 v:=repayment_amount;
 select * into s from private.salary_advances where id=target_advance;
 if not found then raise exception using errcode='P0002',message='Salary advance not found'; end if;
 perform private.salary_advance_lock(s.employee_id);
 select * into s from private.salary_advances where id=target_advance for update;
 select * into r from private.salary_advance_recoveries x where x.command_id=repay_salary_advance.command_id;
 if found then
 if row(r.advance_id,r.amount,r.recovered_on,r.cash_account,r.notes) is distinct from row(target_advance,v,repaid_on,cash_bank_account,btrim(repayment_notes)) then raise exception using errcode='23514',message='Salary advance command payload mismatch'; end if;
 return to_jsonb(r); end if;
 perform private.salary_advance_date_assert(repaid_on);
 if s.cancelled_at is not null or repaid_on<s.issued_on or v>private.salary_advance_remaining(s.id) then raise exception using errcode='23514',message='Repayment exceeds outstanding salary advance or invalid date'; end if;
 perform private.accounting_assert_cash_bank_posting_account(cash_bank_account);
 insert into private.salary_advance_recoveries(advance_id,amount,recovered_on,cash_account,notes,command_id,created_by) values(s.id,v,repaid_on,cash_bank_account,btrim(repayment_notes),command_id,auth.uid()) returning * into r;
 perform private.accounting_post_source_journal('salary_advances','salary_advance_cash_repaid',r.id::text,repaid_on,'سداد سلفة راتب نقدًا',s.id::text,null,jsonb_build_array(jsonb_build_object('account_id',cash_bank_account,'debit',v,'credit',0,'partner_type','employee','partner_id',s.employee_id,'source_line_id','cash'),jsonb_build_object('account_id',s.advance_account,'debit',0,'credit',v,'partner_type','employee','partner_id',s.employee_id,'source_line_id','salary_advance')),auth.uid());
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('salary_advance_recoveries',r.id::text,'salary_advance_cash_repaid',auth.uid(),to_jsonb(r));
 return to_jsonb(r);
end $$;
create function public.reverse_salary_advance(target_id uuid,target_kind text,reason text) returns jsonb language plpgsql security definer set search_path='' as $$
declare s private.salary_advances%rowtype; r private.salary_advance_recoveries%rowtype; rev uuid;
begin
 perform private.salary_advance_finance_assert();
 if nullif(btrim(reason),'') is null or target_kind not in ('issue','repayment') then raise exception using errcode='22023',message='Salary advance reversal reason required'; end if;
 if target_kind='repayment' then select * into r from private.salary_advance_recoveries where id=target_id; if not found or r.payroll_id is not null then raise exception using errcode='23514',message='Only cash repayments can be reversed here'; end if; select * into s from private.salary_advances where id=r.advance_id;
 else select * into s from private.salary_advances where id=target_id; end if;
 if s.id is null then raise exception using errcode='P0002',message='Salary advance not found'; end if;
 perform private.salary_advance_lock(s.employee_id);
 select * into s from private.salary_advances where id=s.id for update;
 if target_kind='issue' and s.cancelled_at is not null then return to_jsonb(s); end if;
 if target_kind='repayment' then select * into r from private.salary_advance_recoveries where id=target_id for update; if r.cancelled_at is not null then return to_jsonb(r); end if; end if;
 perform private.salary_advance_date_assert(current_date);
 if target_kind='issue' then
 if exists(select 1 from private.salary_advance_recoveries x where x.advance_id=s.id and x.cancelled_at is null) then raise exception using errcode='23514',message='Reverse active recoveries before cancelling salary advance'; end if;
 rev:=private.accounting_reverse_source_journal('salary_advances','salary_advance_issued',s.id::text,current_date,reason,auth.uid());
 if rev is null then raise exception using errcode='23514',message='Salary advance journal missing'; end if;
 update private.salary_advances set cancelled_at=now(),cancelled_by=auth.uid(),cancellation_reason=btrim(reason),reversal_journal_id=rev where id=s.id returning * into s;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('salary_advances',s.id::text,'salary_advance_cancelled',auth.uid(),to_jsonb(s));
 return to_jsonb(s);
 else
 if s.cancelled_at is not null then raise exception using errcode='23514',message='Salary advance already cancelled'; end if;
 rev:=private.accounting_reverse_source_journal('salary_advances','salary_advance_cash_repaid',r.id::text,current_date,reason,auth.uid());
 if rev is null then raise exception using errcode='23514',message='Salary advance repayment journal missing'; end if;
 update private.salary_advance_recoveries set cancelled_at=now(),cancelled_by=auth.uid(),cancellation_reason=btrim(reason),reversal_journal_id=rev where id=r.id returning * into r;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('salary_advance_recoveries',r.id::text,'salary_advance_repayment_reversed',auth.uid(),to_jsonb(r));
 return to_jsonb(r);
 end if;
end $$;
create function public.get_salary_advance_workspace() returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 perform private.salary_advance_finance_assert();
 return jsonb_build_object('advances',coalesce((select jsonb_agg(to_jsonb(s)||jsonb_build_object('employee_name',e.full_name,'remaining',private.salary_advance_remaining(s.id)) order by s.created_at desc) from private.salary_advances s join public.employees e on e.id=s.employee_id),'[]'::jsonb),'recoveries',coalesce((select jsonb_agg(to_jsonb(r) order by r.created_at desc) from private.salary_advance_recoveries r),'[]'::jsonb),'employees',coalesce((select jsonb_agg(jsonb_build_object('id',e.id,'full_name',e.full_name) order by e.full_name) from public.employees e where status='active'),'[]'::jsonb),'accounts',coalesce((select jsonb_agg(to_jsonb(a) order by a.account_code) from public.get_cash_bank_posting_accounts() a),'[]'::jsonb));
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
    bank_account:=private.accounting_resolve_mapping(
      'default_cash_bank','global',''
    );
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
revoke all on function public.record_salary_advance(uuid,numeric,date,uuid,text,uuid),public.repay_salary_advance(uuid,numeric,date,uuid,text,uuid),public.reverse_salary_advance(uuid,text,text),public.get_salary_advance_workspace() from public,anon;
grant execute on function public.record_salary_advance(uuid,numeric,date,uuid,text,uuid),public.repay_salary_advance(uuid,numeric,date,uuid,text,uuid),public.reverse_salary_advance(uuid,text,text),public.get_salary_advance_workspace() to authenticated;
revoke all on function private.salary_advance_remaining(uuid),private.salary_advance_lock(uuid),private.salary_advance_finance_assert(),private.salary_advance_date_assert(date),private.allocate_salary_advance_payroll(uuid,uuid,numeric,date,uuid) from public,anon,authenticated;
notify pgrst,'reload schema';
