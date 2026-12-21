-- Keep the user-entered expense statement visible in the journal header and lines.
begin;

create or replace function private.accounting_expense_gl_trigger()
returns trigger
language plpgsql
security definer
set search_path=''
as $function$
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

commit;
