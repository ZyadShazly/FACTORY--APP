-- Keep classified commercial cash documents synchronized with owner journal edits.
-- No historical rows are modified by this migration.
create or replace function private.sync_classified_cash_journal_edit(
  target_entry uuid, previous_lines jsonb, previous_description text
) returns void
language plpgsql
set search_path to ''
as $sync$
declare
  j public.accounting_journal_entries%rowtype;
  src jsonb;
  line public.accounting_journal_lines%rowtype;
  source_id uuid;
  party_id uuid;
  is_customer boolean;
  party_kind text;
  old_bank uuid;
  bank_id uuid;
  settlement_account uuid;
  advance_account uuid;
  cash_count integer:=0;
  settlement_count integer:=0;
  advance_count integer:=0;
  total_amount numeric:=0;
  settlement numeric:=0;
  advance numeric:=0;
  prior_cash_description text;
  cash_description text;
  new_note text;
  classification text;
  active_allocations boolean;
  prior_flag text;
  role_key text;
  old_settlement numeric;
  outstanding numeric;
begin
  select * into strict j from public.accounting_journal_entries where id=target_entry;
  if j.entry_origin <> 'system' or j.source_event not in ('customer_receipt_classified','supplier_payment_classified')
     or j.source_event is null then return; end if;
  is_customer:=j.source_event='customer_receipt_classified';
  party_kind:=case when is_customer then 'customer' else 'supplier' end;
  if j.source_module is distinct from (case when is_customer then 'customers' else 'suppliers' end)
     or j.source_record_id is null
     or not exists(select 1 from public.accounting_source_links sl
       where sl.journal_entry_id=j.id and sl.source_module=j.source_module
       and sl.source_event=j.source_event and sl.source_record_id=j.source_record_id and sl.link_status='active')
  then raise exception using errcode='23514',message='Active commercial source link required'; end if;
  source_id:=j.source_record_id::uuid;
  if is_customer then
    select to_jsonb(r) into src from public.customer_receipts r where r.id=source_id for update;
    party_id:=(src->>'customer_id')::uuid;
  else
    select to_jsonb(r) into src from public.supplier_payments r where r.id=source_id for update;
    party_id:=(src->>'supplier_id')::uuid;
  end if;
  if src is null or src->>'status' is distinct from 'posted' or party_id is null
  then raise exception using errcode='23514',message='Posted linked cash document required'; end if;
  old_bank:=nullif(src->>'cash_bank_account_id','')::uuid;
  if old_bank is null then
    select (v->>'account_id')::uuid into old_bank from jsonb_array_elements(previous_lines) v
    where (is_customer and coalesce((v->>'debit')::numeric,0)>0)
       or (not is_customer and coalesce((v->>'credit')::numeric,0)>0) limit 1;
  end if;
  settlement_account:=private.accounting_resolve_mapping(case when is_customer then 'accounts_receivable' else 'accounts_payable' end,'global','');
  advance_account:=private.accounting_resolve_mapping(case when is_customer then 'customer_advances' else 'supplier_advances' end,'global','');
  if settlement_account=advance_account then
    raise exception using errcode='23514',message='Settlement and advance accounts must be distinct';
  end if;
  for line in select * from public.accounting_journal_lines where journal_entry_id=j.id order by line_number loop
    if (is_customer and line.debit>0 and line.credit=0) or
       (not is_customer and line.credit>0 and line.debit=0) then
      cash_count:=cash_count+1;
      bank_id:=private.accounting_assert_cash_bank_posting_account(line.account_id);
      total_amount:=case when is_customer then line.debit else line.credit end;
      cash_description:=line.description;
      if line.partner_id is not null or line.partner_type is not null then
        raise exception using errcode='23514',message='Cash line must not contain a commercial partner';
      end if;
      update public.accounting_journal_lines set source_line_id='cash' where id=line.id;
    elsif (is_customer and line.credit>0 and line.debit=0) or
          (not is_customer and line.debit>0 and line.credit=0) then
      if (line.partner_id is not null and line.partner_id<>party_id) or
         (line.partner_type is not null and line.partner_type<>party_kind) then
        raise exception using errcode='23514',message='Linked commercial partner cannot be changed from its journal';
      end if;
      if line.account_id=settlement_account or exists(
        select 1 from jsonb_array_elements(previous_lines) v
        where v->>'source_line_id'='settlement' and v->>'account_id'=line.account_id::text
      ) then
        settlement_count:=settlement_count+1;
        settlement:=settlement+case when is_customer then line.credit else line.debit end;
        role_key:='settlement';
      elsif line.account_id=advance_account or exists(
        select 1 from jsonb_array_elements(previous_lines) v
        where v->>'source_line_id'='advance' and v->>'account_id'=line.account_id::text
      ) then
        advance_count:=advance_count+1;
        advance:=advance+case when is_customer then line.credit else line.debit end;
        role_key:='advance';
      else
        raise exception using errcode='23514',message='Use the linked settlement or advance account for this commercial document';
      end if;
      update public.accounting_journal_lines set source_line_id=role_key,partner_type=party_kind,partner_id=party_id where id=line.id;
    else
      raise exception using errcode='23514',message='Invalid classified cash journal line';
    end if;
  end loop;
  if cash_count<>1 or settlement_count>1 or advance_count>1 or total_amount<=0 or total_amount<>settlement+advance then
    raise exception using errcode='23514',message='One cash line and a balanced commercial breakdown are required';
  end if;
  classification:=case when settlement=0 then 'advance' when advance=0 then 'settlement' else 'mixed' end;
  if classification is distinct from src->>'transaction_classification' then
    raise exception using errcode='23514',message='Reverse and recreate the document to change its commercial classification';
  end if;
  old_settlement:=coalesce((src->>'settlement_amount')::numeric,0);
  if is_customer then
    active_allocations:=exists(select 1 from public.customer_advance_allocations a where a.receipt_id=source_id and a.status='allocated')
      or exists(select 1 from private.fa_credit_allocations_active() a where a.customer_receipt_id=source_id);
    outstanding:=private.customer_due(party_id);
  else
    active_allocations:=exists(select 1 from public.supplier_advance_allocations a where a.payment_id=source_id and a.status='allocated')
      or exists(select 1 from private.fa_credit_allocations_active() a where a.supplier_payment_id=source_id);
    outstanding:=private.supplier_due(party_id);
  end if;
  active_allocations:=active_allocations or coalesce((src->>'allocated_advance_amount')::numeric,0)>0;
  if active_allocations and (
    total_amount is distinct from (src->>'amount')::numeric
    or settlement is distinct from old_settlement
    or advance is distinct from (src->>'advance_amount')::numeric
    or bank_id is distinct from old_bank
    or j.entry_date is distinct from (case when is_customer then src->>'receipt_date' else src->>'payment_date' end)::date
  ) then
    raise exception using errcode='23514',message='Unlink active allocations before changing the linked cash amount, date, or account';
  end if;
  if settlement>old_settlement+coalesce(outstanding,0) then
    raise exception using errcode='23514',message='Settlement exceeds the outstanding commercial balance';
  end if;
  select v->>'description' into prior_cash_description from jsonb_array_elements(previous_lines) v
  where (is_customer and coalesce((v->>'debit')::numeric,0)>0)
     or (not is_customer and coalesce((v->>'credit')::numeric,0)>0)
  limit 1;
  new_note:=src->>'note';
  if cash_description is distinct from prior_cash_description then new_note:=cash_description;
  elsif j.description is distinct from previous_description then new_note:=j.description;
  end if;
  prior_flag:=coalesce(current_setting('app.commercial_advance_rpc',true),'');
  perform set_config('app.commercial_advance_rpc','on',true);
  if is_customer then
    update public.customer_receipts set amount=total_amount,settlement_amount=settlement,advance_amount=advance,
      receipt_date=j.entry_date,cash_bank_account_id=bank_id,note=new_note
    where id=source_id;
  else
    update public.supplier_payments set amount=total_amount,settlement_amount=settlement,advance_amount=advance,
      payment_date=j.entry_date,cash_bank_account_id=bank_id,note=new_note
    where id=source_id;
  end if;
  perform set_config('app.commercial_advance_rpc',prior_flag,true);
end;
$sync$;
revoke all on function private.sync_classified_cash_journal_edit(uuid,jsonb,text) from public,anon,authenticated;

CREATE OR REPLACE FUNCTION public.owner_edit_posted_accounting_journal(target_id uuid, payload jsonb, edit_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid:=auth.uid();
  current_row public.accounting_journal_entries%rowtype;
  saved public.accounting_journal_entries%rowtype;
  before_header jsonb;
  before_lines jsonb;
  after_header jsonb;
  after_lines jsonb;
  new_date date;
  new_revision integer;
begin
  if actor is null
     or not public.is_current_profile_active()
     or public.current_identity_role()<>'owner' then
    raise exception using errcode='42501',message='Owner role required to edit a posted journal';
  end if;
  if nullif(btrim(edit_reason),'') is null then
    raise exception using errcode='22023',message='Edit reason is required';
  end if;

  select * into current_row
  from public.accounting_journal_entries
  where id=target_id
  for update;

  if not found then
    raise exception using errcode='P0002',message='Accounting journal was not found';
  end if;
  if current_row.status<>'posted' then
    raise exception using errcode='23514',message='Only a currently posted journal can be master-edited';
  end if;

  perform private.accounting_assert_date_open(current_row.entry_date);

  new_date:=case
    when payload ? 'entry_date' then nullif(payload->>'entry_date','')::date
    else current_row.entry_date
  end;
  perform private.accounting_assert_date_open(new_date);

  before_header:=to_jsonb(current_row);
  before_lines:=private.accounting_lines_json(target_id);

  if payload ? 'lines' then
    perform private.accounting_replace_lines(target_id,payload->'lines',true,before_lines);
  end if;

  new_revision:=current_row.revision_number+1;

  update public.accounting_journal_entries
  set entry_date=new_date,
      reference=case when payload ? 'reference' then nullif(btrim(payload->>'reference'),'') else reference end,
      description=case when payload ? 'description' then btrim(coalesce(payload->>'description','')) else description end,
      project_id=case when payload ? 'project_id' then nullif(payload->>'project_id','')::uuid else project_id end,
      revision_number=new_revision,
      master_overridden=true,
      last_edited_by=actor,
      last_edited_at=now(),
      last_edit_reason=btrim(edit_reason),
      updated_at=now()
  where id=target_id
  returning * into saved;

  if btrim(saved.description)='' then
    raise exception using errcode='22023',message='Journal description is required';
  end if;

  perform private.accounting_assert_entry_balanced(target_id);

  perform private.sync_classified_cash_journal_edit(target_id,before_lines,current_row.description);

  after_header:=to_jsonb(saved);
  after_lines:=private.accounting_lines_json(target_id);

  insert into public.accounting_journal_revisions(
    journal_entry_id,revision_number,header_before,lines_before,
    header_after,lines_after,edit_reason,edited_by
  ) values(
    target_id,new_revision,before_header,before_lines,
    after_header,after_lines,btrim(edit_reason),actor
  );

  insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data,metadata)
  values(
    'accounting_journal_entries',target_id::text,'accounting_posted_journal_master_edited',actor,
    before_header||jsonb_build_object('lines',before_lines),
    after_header||jsonb_build_object('lines',after_lines),
    jsonb_build_object('entry_number',saved.entry_number,'revision_number',new_revision,'reason',btrim(edit_reason))
  );

  return private.accounting_journal_snapshot(target_id);
end
$function$
;
