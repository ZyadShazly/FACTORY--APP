begin;
-- Preserve the asset-only reporting view; expand only settlement document discovery.
create or replace function private.commercial_settlement_document_rows()
returns table(document_type text,id uuid,party_type text,party_id uuid,asset_code text,event_kind text,reference text,entry_date date,due_date date,amount numeric,vat numeric,total numeric,allocated numeric,unallocated numeric,journal_id uuid)
language sql stable set search_path to ''
as $fn$
 select * from private.fa_credit_document_rows()
 union all
 select 'purchase'::text,i.id,'supplier'::text,i.supplier_id,'—'::text,'procurement'::text,i.invoice_number,i.invoice_date,i.due_date,i.subtotal-i.discount_amount,i.tax_amount,i.total_amount,
 i.total_amount-private.supplier_advance_target_remaining('supplier_invoice',i.id,i.supplier_id),
 private.supplier_advance_target_remaining('supplier_invoice',i.id,i.supplier_id),null::uuid
 from public.supplier_invoices i
 where i.status in ('approved','paid') and i.total_amount>0
 and i.currency=i.base_currency and i.exchange_rate=1
 and not exists(select 1 from private.asset_capitalizations c where c.supplier_invoice_id=i.id);
$fn$;
revoke all on function private.commercial_settlement_document_rows() from public,anon,authenticated;
CREATE OR REPLACE FUNCTION public.get_commercial_advance_workspace(party_type text, target_party uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  result jsonb;
  project_targets jsonb:='[]'::jsonb;
  normalized_allocations jsonb:='[]'::jsonb;
begin
  result:=public.get_commercial_advance_workspace_core(party_type,target_party);
  if party_type='supplier' then
    if not private.commercial_page_allowed('suppliers') then raise exception using errcode='42501',message='Commercial party permission required';end if;
    return jsonb_set(result,'{transactions}',(select coalesce(jsonb_agg(t||jsonb_build_object('has_active_allocations',coalesce((t->>'has_active_allocations')::boolean,false) or exists(select 1 from private.fa_credit_allocations_active() x where x.supplier_payment_id=(t->>'id')::uuid)) order by t->>'date' desc),'[]'::jsonb) from jsonb_array_elements(result->'transactions') t),true);
  end if;
  if party_type<>'customer' then return result; end if;

  select coalesce(jsonb_agg(jsonb_build_object(
    'type','project',
    'id',p.id,
    'date',coalesce(p.project_closed_at,p.lifecycle_changed_at,p.delivery_date::timestamptz,p.updated_at)::date,
    'label','مشروع · '||coalesce(p.project_code||' · ','')||coalesce(p.project_name,'مشروع'),
    'document_amount',p.revenue,
    'remaining_amount',private.customer_advance_target_remaining('project',p.id,target_party)
  ) order by coalesce(p.project_closed_at,p.lifecycle_changed_at,p.updated_at),p.project_code),'[]'::jsonb)
  into project_targets
  from public.projects p
  where p.customer_id=target_party
    and p.lifecycle='closed'
    and coalesce(p.revenue,0)>0
    and private.customer_advance_target_remaining('project',p.id,target_party)>0;

  result:=jsonb_set(
    result,
    '{targets}',
    coalesce(result->'targets','[]'::jsonb)||project_targets,
    true
  );

  select coalesce(jsonb_agg(
    case when allocation->>'target_type'='project'
      then jsonb_set(allocation,'{target_label}',to_jsonb('مشروع'::text),true)
      else allocation end
  ),'[]'::jsonb)
  into normalized_allocations
  from jsonb_array_elements(coalesce(result->'allocations','[]'::jsonb)) allocation;

  result:=jsonb_set(result,'{allocations}',normalized_allocations,true);
  return result;
end
$function$;
CREATE OR REPLACE FUNCTION public.get_fixed_asset_credit_settlement_workspace(party_type text, target_party uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare result jsonb;docs jsonb;sources jsonb;allocs jsonb;
begin
 if party_type not in ('supplier','customer') or not private.commercial_payment_allowed() or not private.commercial_page_allowed(case when party_type='supplier' then 'suppliers' else 'customers' end) then raise exception using errcode='42501',message='Commercial party permission required';end if;
 select coalesce(jsonb_agg(to_jsonb(d) order by d.entry_date,d.reference),'[]'::jsonb) into docs from private.commercial_settlement_document_rows() d where d.party_type=get_fixed_asset_credit_settlement_workspace.party_type and d.party_id=target_party;
 if party_type='supplier' then
 select coalesce(jsonb_agg(to_jsonb(x) order by x.date,x.id),'[]'::jsonb) into sources from (
 select p.id,p.payment_date date,p.amount,p.settlement_amount,p.note,p.settlement_amount-coalesce((select sum(a.amount) from private.fa_credit_allocations_active() a where a.supplier_payment_id=p.id),0) available
 from public.supplier_payments p where p.supplier_id=target_party and p.status='posted' and p.transaction_classification is not null and p.settlement_amount>0 and not exists(select 1 from private.asset_capitalizations c where c.supplier_payment_id=p.id)) x where x.available>0;
 else
 select coalesce(jsonb_agg(to_jsonb(x) order by x.date,x.id),'[]'::jsonb) into sources from (
 select p.id,p.receipt_date date,p.amount,p.settlement_amount,p.note,p.settlement_amount-coalesce((select sum(a.amount) from private.fa_credit_allocations_active() a where a.customer_receipt_id=p.id),0) available
 from public.customer_receipts p where p.customer_id=target_party and p.status='posted' and p.transaction_classification is not null and p.settlement_amount>0) x where x.available>0;
 end if;
 select coalesce(jsonb_agg(to_jsonb(a)||jsonb_build_object('active',coalesce(p.status='posted' or r.status='posted',false) and a.unlinked_at is null,'reference',d.reference,'source_date',coalesce(p.payment_date,r.receipt_date)) order by a.created_at desc),'[]'::jsonb) into allocs
 from private.fixed_asset_credit_allocations a join private.commercial_settlement_document_rows() d on (a.lifecycle_event_id=d.id and d.document_type='lifecycle') or (a.supplier_invoice_id=d.id and d.document_type='purchase')
 left join public.supplier_payments p on p.id=a.supplier_payment_id left join public.customer_receipts r on r.id=a.customer_receipt_id
 where d.party_type=get_fixed_asset_credit_settlement_workspace.party_type and d.party_id=target_party;
 return jsonb_build_object('documents',docs,'sources',sources,'allocations',allocs,'can_unlink',public.is_current_profile_active() and public.current_identity_role() in ('owner','manager'),'party_due',case when party_type='supplier' then private.supplier_due(target_party) else private.customer_due(target_party) end);
end $function$;
CREATE OR REPLACE FUNCTION public.link_fixed_asset_credit_settlement(document_type text, target_document uuid, source_transaction uuid, allocation_amount numeric, command_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare d record;a private.fixed_asset_credit_allocations%rowtype;p public.supplier_payments%rowtype;r public.customer_receipts%rowtype;available numeric;source_date date;
begin
 if not private.commercial_payment_allowed() or not public.is_current_profile_active() then raise exception using errcode='42501',message='Finance payment permission required';end if;
 if document_type not in ('purchase','lifecycle') or target_document is null or source_transaction is null or command_id is null or allocation_amount is null or allocation_amount::text in ('NaN','Infinity','-Infinity') or allocation_amount<=0 or allocation_amount<>round(allocation_amount,2) then raise exception using errcode='22023',message='Valid settlement allocation required';end if;
 perform private.fa_depreciation_lock();
 select * into d from private.commercial_settlement_document_rows() x where x.document_type=link_fixed_asset_credit_settlement.document_type and x.id=target_document;
 if not found then raise exception using errcode='23514',message='Posted credit document required';end if;
 if not private.commercial_page_allowed(case when d.party_type='supplier' then 'suppliers' else 'customers' end) then raise exception using errcode='42501',message='Commercial party permission required';end if;
 -- Serialize against native allocations and settlement reversals.
 if d.party_type='supplier' then
 perform 1 from public.suppliers where id=d.party_id for update;
 select * into strict p from public.supplier_payments where id=source_transaction for update;
 if p.supplier_id<>d.party_id or p.status<>'posted' or p.transaction_classification is null or exists(select 1 from private.asset_capitalizations c where c.supplier_payment_id=p.id) then raise exception using errcode='23514',message='Posted settlement for the same supplier required';end if;
 available:=p.settlement_amount-coalesce((select sum(x.amount) from private.fa_credit_allocations_active() x where x.supplier_payment_id=p.id),0);source_date:=p.payment_date;
 else
 perform 1 from public.customers where id=d.party_id for update;
 select * into strict r from public.customer_receipts where id=source_transaction for update;
 if r.customer_id<>d.party_id or r.status<>'posted' or r.transaction_classification is null then raise exception using errcode='23514',message='Posted settlement for the same customer required';end if;
 available:=r.settlement_amount-coalesce((select sum(x.amount) from private.fa_credit_allocations_active() x where x.customer_receipt_id=r.id),0);source_date:=r.receipt_date;
 end if;
 select * into a from private.fixed_asset_credit_allocations q where q.command_id=link_fixed_asset_credit_settlement.command_id;
 if found then
 if a.created_by=auth.uid() and coalesce(a.lifecycle_event_id,a.supplier_invoice_id)=target_document and coalesce(a.supplier_payment_id,a.customer_receipt_id)=source_transaction and a.amount=allocation_amount then if a.unlinked_at is not null then raise exception using errcode='23514',message='Settlement allocation was unlinked; use a new command';end if;return a.id;end if;
 raise exception using errcode='23514',message='Settlement allocation command already used';end if;
 if d.party_type='supplier' and document_type='purchase' then
   perform 1 from public.supplier_invoices i where i.id=target_document and i.supplier_id=d.party_id and i.status in ('approved','paid') for update;
   if not found then raise exception 'Posted supplier invoice required';end if;
 end if;
 select * into strict d from private.commercial_settlement_document_rows() x where x.document_type=link_fixed_asset_credit_settlement.document_type and x.id=target_document;
 if source_date<d.entry_date or allocation_amount>least(available,d.unallocated) then raise exception using errcode='23514',message='Allocation exceeds document or available settlement, or payment predates invoice';end if;
 insert into private.fixed_asset_credit_allocations(command_id,lifecycle_event_id,supplier_invoice_id,supplier_payment_id,customer_receipt_id,amount,created_by)
 values(command_id,case when document_type='lifecycle' then target_document end,case when document_type='purchase' then target_document end,case when d.party_type='supplier' then source_transaction end,case when d.party_type='customer' then source_transaction end,allocation_amount,auth.uid()) returning * into a;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('fixed_asset_credit_allocations',a.id::text,'fixed_asset_credit_settlement_linked',auth.uid(),to_jsonb(a));
 return a.id;
end $function$;
CREATE OR REPLACE FUNCTION public.unlink_fixed_asset_credit_settlement(target_allocation uuid, reason text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare a private.fixed_asset_credit_allocations%rowtype;q private.fixed_asset_credit_allocations%rowtype;d record;why text:=btrim(reason);
begin
 if not private.commercial_payment_allowed() or not public.is_current_profile_active() or public.current_identity_role() not in ('owner','manager') then raise exception using errcode='42501',message='Owner or manager payment permission required';end if;
 if why is null or length(regexp_replace(why,'[[:space:]]','','g'))<10 or length(why)>2000 then raise exception using errcode='22023',message='Decision reason requires 10 non-whitespace characters';end if;
 perform private.fa_depreciation_lock();
 select * into strict a from private.fixed_asset_credit_allocations where id=target_allocation for update;
 if a.unlinked_at is not null then return a.id;end if;
 select * into strict d from private.commercial_settlement_document_rows() x where x.id=coalesce(a.lifecycle_event_id,a.supplier_invoice_id) and x.document_type=case when a.lifecycle_event_id is not null then 'lifecycle' else 'purchase' end;
 if d.party_type='supplier' then perform 1 from public.suppliers where id=d.party_id for update;else perform 1 from public.customers where id=d.party_id for update;end if;
 update private.fixed_asset_credit_allocations set unlinked_by=auth.uid(),unlinked_at=now(),unlink_reason=why where id=a.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_asset_credit_allocations',a.id::text,'fixed_asset_credit_settlement_unlinked',auth.uid(),to_jsonb(a),to_jsonb(q));
 return a.id;
end $function$;

-- Existing settlement links use the same source pool, so neither old nor new UI can double-allocate.
create or replace function private.guard_linked_supplier_settlement()
returns trigger language plpgsql security definer set search_path to '' as $fn$
begin
 if tg_table_name='supplier_payments' then
  if (tg_op='DELETE' or (old.status='posted' and new.status is distinct from 'posted'))
   and exists(select 1 from private.fa_credit_allocations_active() a where a.supplier_payment_id=old.id)
  then raise exception using errcode='23514',message='Unlink active supplier settlement allocations first';end if;
 elsif tg_table_name='supplier_invoices' then
  if (tg_op='DELETE' or (new.status not in ('approved','paid') or new.total_amount is distinct from old.total_amount or new.supplier_id is distinct from old.supplier_id or new.currency is distinct from old.currency or new.base_currency is distinct from old.base_currency or new.exchange_rate is distinct from old.exchange_rate))
   and exists(select 1 from private.fa_credit_allocations_active() a where a.supplier_invoice_id=old.id)
  then raise exception using errcode='23514',message='Unlink active supplier settlement allocations before changing invoice';end if;
 end if;
 if tg_op='DELETE' then return old;end if;return new;
end $fn$;
revoke all on function private.guard_linked_supplier_settlement() from public,anon,authenticated;
drop trigger if exists guard_linked_supplier_settlement_payment on public.supplier_payments;
create trigger guard_linked_supplier_settlement_payment before delete or update of status on public.supplier_payments for each row execute function private.guard_linked_supplier_settlement();
drop trigger if exists guard_linked_supplier_settlement_invoice on public.supplier_invoices;
create trigger guard_linked_supplier_settlement_invoice before delete or update of status,total_amount,supplier_id,currency,base_currency,exchange_rate on public.supplier_invoices for each row execute function private.guard_linked_supplier_settlement();
commit;
