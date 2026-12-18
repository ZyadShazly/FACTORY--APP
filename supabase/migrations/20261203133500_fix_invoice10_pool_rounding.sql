-- Fix pool valuation rounding: round each receipt layer to cents before summing, matching posted FIFO and journal amounts.
-- Owner-only, idempotent reconciliation for the specifically verified restored supplier invoice #10 receipt valuation.
-- It does not change invoice/PO prices or inventory quantities and edits existing posted journals in place.

CREATE OR REPLACE FUNCTION public.reconcile_restored_supplier_invoice_valuation(target_invoice uuid, reason text, request_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  actor uuid := auth.uid();
  inv public.supplier_invoices%rowtype;
  po public.purchase_orders%rowtype;
  invoice_line public.supplier_invoice_lines%rowtype;
  po_item public.purchase_order_items%rowtype;
  original_receipt public.inventory_movements%rowtype;
  restored_receipt public.inventory_movements%rowtype;
  receipt_reversal public.inventory_movements%rowtype;
  source_layer public.inventory_fifo_layers%rowtype;
  original_cost public.project_actual_cost_entries%rowtype;
  restored_cost public.project_actual_cost_entries%rowtype;
  prior_result jsonb;
  correction_id uuid;
  receipt_count integer := 0;
  restored_receipt_count integer := 0;
  layer_count integer := 0;
  issue_count integer := 0;
  unsupported_movement_count integer := 0;
  issue_cost_entry_count integer := 0;
  reversed_cost_entry_count integer := 0;
  pool_qty numeric := 0;
  pool_value numeric := 0;
  pool_remaining numeric := 0;
  issue_qty numeric := 0;
  issue_cost_total numeric := 0;
  layer_consumed_qty numeric := 0;
  layer_consumed_amount numeric := 0;
  balance_qty numeric := 0;
  balance_value numeric := 0;
  old_pool_unit_cost numeric := 0;
  new_pool_unit_cost numeric := 0;
  new_pool_value numeric := 0;
  total_delta numeric := 0;
  allocated_delta numeric := 0;
  issue_delta numeric := 0;
  issue_existing_total numeric := 0;
  issue_target_total numeric := 0;
  invoice_total numeric := 0;
  new_document_amount numeric := 0;
  new_base_amount numeric := 0;
  inventory_account uuid;
  grni_account uuid;
  ap_account uuid;
  project_cost_account uuid;
  receipt_journal_id uuid;
  invoice_journal_id uuid;
  issue_journal_id uuid;
  journal_line_count integer := 0;
  receipt_link_count integer := 0;
  invoice_link_count integer := 0;
  issue_link_count integer := 0;
  debit_total numeric := 0;
  credit_total numeric := 0;
  lines_payload jsonb;
  adjustments_payload jsonb := '[]'::jsonb;
  issue_row record;
  adjustment_id uuid;
  issue_index integer := 0;
  old_cost_snapshot jsonb;
begin
  if actor is null
     or not public.is_current_profile_active()
     or public.current_identity_role() <> 'owner' then
    raise exception using errcode='42501', message='Active Owner role required';
  end if;

  if request_id is null then
    raise exception using errcode='22023', message='Idempotency request ID is required';
  end if;
  if nullif(btrim(coalesce(reason,'')),'') is null then
    raise exception using errcode='22023', message='A reconciliation reason is required';
  end if;

  if target_invoice <> 'ee34b7c4-9c4a-4621-8027-0ee4382d2a5c'::uuid then
    raise exception using errcode='22023', message='This protected reconciliation is scoped to the verified restored supplier invoice #10 only';
  end if;

  select * into inv
  from public.supplier_invoices
  where id=target_invoice
  for update;
  if not found then
    raise exception using errcode='P0002', message='Supplier invoice #10 was not found in this database';
  end if;

  select c.result_payload into prior_result
  from private.supplier_invoice_price_corrections c
  where c.supplier_invoice_id=target_invoice
    and c.command_id=request_id;
  if found then
    if prior_result is null then
      raise exception using errcode='23514', message='A reconciliation with this request ID exists but has no completed result; manual review is required';
    end if;
    return prior_result || jsonb_build_object('already_applied',true);
  end if;

  if exists (
    select 1 from private.supplier_invoice_price_corrections c
    where c.supplier_invoice_id=target_invoice
  ) then
    raise exception using errcode='23514', message='This invoice already has a price correction audit; a second valuation reconciliation is blocked';
  end if;

  if inv.invoice_number <> '10'
     or inv.status <> 'approved'
     or upper(coalesce(inv.currency,'')) <> 'EGP'
     or upper(coalesce(inv.base_currency,'')) <> 'EGP'
     or coalesce(inv.exchange_rate,0) <> 1 then
    raise exception using errcode='23514', message='Invoice #10 must be approved and denominated in EGP at 1:1';
  end if;

  if exists (
    select 1 from public.supplier_advance_allocations a
    where a.target_type='supplier_invoice'
      and a.target_id=inv.id
      and a.status='active'
  ) then
    raise exception using errcode='23514', message='Release the active supplier advance allocation before reconciling this invoice';
  end if;

  select * into po
  from public.purchase_orders
  where id=inv.purchase_order_id
  for update;
  if not found or po.status <> 'invoiced'
     or upper(coalesce(po.currency,'')) <> 'EGP'
     or upper(coalesce(po.base_currency,'')) <> 'EGP'
     or coalesce(po.exchange_rate,0) <> 1 then
    raise exception using errcode='23514', message='The linked purchase order must remain invoiced in EGP at 1:1';
  end if;

  if (select count(*) from public.supplier_invoice_lines l where l.supplier_invoice_id=inv.id) <> 1
     or (select count(*) from public.purchase_order_items i where i.purchase_order_id=po.id) <> 1 then
    raise exception using errcode='23514', message='Invoice #10 must contain exactly one invoice line and one PO item';
  end if;

  select * into invoice_line
  from public.supplier_invoice_lines
  where supplier_invoice_id=inv.id
  for update;

  select * into po_item
  from public.purchase_order_items
  where id=invoice_line.purchase_order_item_id
    and purchase_order_id=po.id
  for update;

  if not found
     or invoice_line.id <> 'f845524d-8894-4783-8809-97ecb256e4f0'::uuid
     or po_item.id <> 'f7654f64-6612-485a-827d-5a0d3f946c6b'::uuid
     or invoice_line.description <> 'خشب موسكي 3/4 بوصة طول 4.80 متر'
     or invoice_line.quantity <> 73
     or po_item.quantity <> 73
     or po_item.received_quantity <> 73
     or invoice_line.unit_price <> 163.892
     or po_item.unit_price <> invoice_line.unit_price
     or invoice_line.discount_amount <> 0
     or invoice_line.tax_amount <> 0
     or po_item.discount_amount <> 0
     or po_item.tax_amount <> 0 then
    raise exception using errcode='23514', message='The invoice/PO values differ from the verified 73-piece Musky document; no records were changed';
  end if;

  invoice_total := round(invoice_line.quantity*invoice_line.unit_price,2);
  if round(inv.total_amount,2) <> invoice_total
     or round(po.total_amount,2) <> invoice_total then
    raise exception using errcode='23514', message='Invoice and PO totals must both equal the approved invoice value';
  end if;

  select count(*) into receipt_count
  from public.inventory_movements m
  join public.goods_receipt_items gri on gri.id=m.goods_receipt_item_id
  join public.goods_receipts gr on gr.id=gri.goods_receipt_id
  where gr.purchase_order_id=po.id
    and gri.purchase_order_item_id=po_item.id
    and m.movement_type='receipt'
    and exists (
      select 1 from public.inventory_movements r
      where r.reversed_movement_id=m.id
        and r.movement_type='receipt_reversal'
    );

  if receipt_count <> 1 then
    raise exception using errcode='23514', message='Exactly one original reversed goods receipt is required';
  end if;

  select m.* into original_receipt
  from public.inventory_movements m
  join public.goods_receipt_items gri on gri.id=m.goods_receipt_item_id
  join public.goods_receipts gr on gr.id=gri.goods_receipt_id
  where gr.purchase_order_id=po.id
    and gri.purchase_order_item_id=po_item.id
    and m.movement_type='receipt'
    and exists (
      select 1 from public.inventory_movements r
      where r.reversed_movement_id=m.id
        and r.movement_type='receipt_reversal'
    )
  limit 1
  for update;

  select r.* into receipt_reversal
  from public.inventory_movements r
  where r.reversed_movement_id=original_receipt.id
    and r.movement_type='receipt_reversal'
  for update;
  if not found
     or original_receipt.quantity_delta <> 73
     or receipt_reversal.quantity_delta <> -73 then
    raise exception using errcode='23514', message='The original receipt/reversal quantities do not reconcile';
  end if;

  select count(*) into restored_receipt_count
  from public.inventory_movements m
  where m.movement_type='receipt'
    and m.metadata->>'source'='corrective_restore'
    and m.metadata->>'restores_original_receipt_movement'=original_receipt.id::text
    and m.metadata->>'restores_reversal_id'=receipt_reversal.id::text
    and not exists (
      select 1 from public.inventory_movements r
      where r.reversed_movement_id=m.id
    );
  if restored_receipt_count <> 1 then
    raise exception using errcode='23514', message='Exactly one active corrective restore tied to the original receipt is required';
  end if;

  select m.* into restored_receipt
  from public.inventory_movements m
  where m.movement_type='receipt'
    and m.metadata->>'source'='corrective_restore'
    and m.metadata->>'restores_original_receipt_movement'=original_receipt.id::text
    and m.metadata->>'restores_reversal_id'=receipt_reversal.id::text
    and not exists (
      select 1 from public.inventory_movements r
      where r.reversed_movement_id=m.id
    )
  limit 1
  for update;

  if restored_receipt.quantity_delta <> 73
     or restored_receipt.inventory_item_id <> original_receipt.inventory_item_id
     or restored_receipt.warehouse_id <> original_receipt.warehouse_id
     or restored_receipt.goods_receipt_item_id is not null then
    raise exception using errcode='23514', message='The corrective restore does not match the original received item/quantity';
  end if;

  select count(*) into layer_count
  from public.inventory_fifo_layers l
  where l.source_movement_id=restored_receipt.id;
  if layer_count <> 1 then
    raise exception using errcode='23514', message='Exactly one FIFO layer for the corrective restore is required';
  end if;

  select * into source_layer
  from public.inventory_fifo_layers l
  where l.source_movement_id=restored_receipt.id
  for update;

  if source_layer.inventory_item_id <> restored_receipt.inventory_item_id
     or source_layer.warehouse_id <> restored_receipt.warehouse_id
     or source_layer.original_quantity <> 73
     or source_layer.remaining_quantity <> 0
     or source_layer.unit_cost <> 151.5068
     or restored_receipt.unit_cost <> source_layer.unit_cost
     or round(restored_receipt.value_delta,2) <> 11060.00 then
    raise exception using errcode='23514', message='The restored FIFO layer is not in the verified pre-reconciliation state';
  end if;

  select coalesce(sum(c.quantity),0),coalesce(sum(c.amount),0)
  into layer_consumed_qty,layer_consumed_amount
  from public.inventory_fifo_consumptions c
  where c.layer_id=source_layer.id;

  if layer_consumed_qty <> source_layer.original_quantity
     or round(layer_consumed_amount,2) <> round(source_layer.original_quantity*source_layer.unit_cost,2) then
    raise exception using errcode='23514', message='The restored receipt layer must be fully consumed in FIFO records';
  end if;

  select
    coalesce(sum(l.original_quantity),0),
    coalesce(sum(round(l.original_quantity*l.unit_cost,2)),0),
    coalesce(sum(l.remaining_quantity),0)
  into pool_qty,pool_value,pool_remaining
  from public.inventory_fifo_layers l
  join public.inventory_movements src on src.id=l.source_movement_id
  where l.inventory_item_id=restored_receipt.inventory_item_id
    and l.warehouse_id=restored_receipt.warehouse_id
    and src.movement_type in ('receipt','opening_balance','adjustment_in','production_receipt','production_return','transfer_in')
    and not exists (
      select 1 from public.inventory_movements r
      where r.reversed_movement_id=src.id
    );

  pool_value := round(pool_value,2);

  select
    coalesce(max(b.quantity_on_hand),0),
    coalesce(max(b.inventory_value),0)
  into balance_qty,balance_value
  from public.inventory_balances b
  where b.inventory_item_id=restored_receipt.inventory_item_id
    and b.warehouse_id=restored_receipt.warehouse_id;

  select coalesce(sum(abs(m.quantity_delta)),0),count(*)
  into issue_qty,issue_count
  from public.inventory_movements m
  where m.inventory_item_id=restored_receipt.inventory_item_id
    and m.warehouse_id=restored_receipt.warehouse_id
    and m.movement_type='project_issue'
    and not exists (
      select 1 from public.inventory_movements r
      where r.reversed_movement_id=m.id
    );

  select count(*) into unsupported_movement_count
  from public.inventory_movements m
  where m.inventory_item_id=restored_receipt.inventory_item_id
    and m.warehouse_id=restored_receipt.warehouse_id
    and m.quantity_delta <> 0
    and m.movement_type not in ('receipt','receipt_reversal','project_issue','project_issue_reversal');

  select count(*) into issue_cost_entry_count
  from public.inventory_movements m
  join public.project_actual_cost_entries e on e.id=m.actual_cost_entry_id
  where m.inventory_item_id=restored_receipt.inventory_item_id
    and m.warehouse_id=restored_receipt.warehouse_id
    and m.movement_type='project_issue'
    and not exists (
      select 1 from public.inventory_movements r
      where r.reversed_movement_id=m.id
    )
    and e.source_type='warehouse_issue_line'
    and e.project_id=m.project_id
    and e.currency='EGP'
    and e.status in ('approved','reversed');

  select count(*) into reversed_cost_entry_count
  from public.inventory_movements m
  join public.project_actual_cost_entries e on e.id=m.actual_cost_entry_id
  where m.inventory_item_id=restored_receipt.inventory_item_id
    and m.warehouse_id=restored_receipt.warehouse_id
    and m.movement_type='project_issue'
    and not exists (
      select 1 from public.inventory_movements r
      where r.reversed_movement_id=m.id
    )
    and e.status='reversed';

  if pool_qty <> 204
     or pool_remaining <> 0
     or balance_qty <> 0
     or balance_value <> 0
     or issue_count <> 4
     or issue_qty <> pool_qty
     or unsupported_movement_count <> 0
     or issue_cost_entry_count <> issue_count
     or reversed_cost_entry_count <> 1 then
    raise exception using errcode='23514', message='The complete Musky pool must still be fully issued across the four verified project issues, with exactly one stale reversed cost row';
  end if;

  if not exists (
    select 1
    from public.inventory_movements m
    join public.project_actual_cost_entries e on e.id=m.actual_cost_entry_id
    where m.id='3fc3b789-0c26-4321-bf44-a00598fb0690'::uuid
      and m.movement_type='project_issue'
      and m.project_id='198a62dd-80e1-4ff0-b602-e85f3a1ee254'::uuid
      and m.quantity_delta=-37
      and e.id='00742493-b0ca-483d-8aec-5a9f32459791'::uuid
      and e.status='reversed'
      and e.reversal_reason='مرتجع'
      and not exists (
        select 1 from public.inventory_movements r where r.reversed_movement_id=m.id
      )
  ) then
    raise exception using errcode='23514', message='The confirmed 37-piece Project 01 issue no longer matches its verified stale cost record';
  end if;

  select coalesce(sum(e.amount + coalesce(adj.amount,0)),0)
  into issue_cost_total
  from public.inventory_movements m
  join public.project_actual_cost_entries e on e.id=m.actual_cost_entry_id
  left join lateral (
    select sum(a.amount) amount
    from public.project_actual_cost_entries a
    where a.source_type='manual_adjustment'
      and a.status='approved'
      and a.metadata->>'inventory_issue_movement_id'=m.id::text
  ) adj on true
  where m.inventory_item_id=restored_receipt.inventory_item_id
    and m.warehouse_id=restored_receipt.warehouse_id
    and m.movement_type='project_issue'
    and not exists (
      select 1 from public.inventory_movements r
      where r.reversed_movement_id=m.id
    );

  if abs(round(issue_cost_total-pool_value,2)) > 0.01 then
    raise exception using errcode='23514', message='Current project issue costs do not reconcile to the active Musky inventory pool';
  end if;

  old_pool_unit_cost := round(pool_value/pool_qty,4);
  new_pool_value := round(pool_value + round((invoice_line.unit_price-source_layer.unit_cost)*invoice_line.quantity,2),2);
  total_delta := round(new_pool_value-issue_cost_total,2);
  new_pool_unit_cost := round(new_pool_value/pool_qty,4);

  if total_delta <> 904.12 or new_pool_value <> 30844.12 or total_delta <= 0 then
    raise exception using errcode='23514', message='The invoice #10 valuation difference is not the verified EGP 904.12; manual review is required';
  end if;

  inventory_account := private.accounting_resolve_mapping('inventory','global','');
  grni_account := private.accounting_resolve_mapping('grni','global','');
  ap_account := private.accounting_resolve_mapping('accounts_payable','global','');
  project_cost_account := private.accounting_resolve_mapping('project_material_cost','global','');

  select count(*) into receipt_link_count
  from public.accounting_source_links l
  join public.accounting_journal_entries je on je.id=l.journal_entry_id
  where l.source_module='procurement'
    and l.source_event='goods_receipt_inventory_restored'
    and l.source_record_id=restored_receipt.id::text
    and l.source_line_id is null
    and l.source_revision=1
    and l.link_status='active'
    and je.status='posted';

  if receipt_link_count <> 1 then
    raise exception using errcode='23514', message='Exactly one active posted restored-receipt journal is required';
  end if;

  select l.journal_entry_id into receipt_journal_id
  from public.accounting_source_links l
  join public.accounting_journal_entries je on je.id=l.journal_entry_id
  where l.source_module='procurement'
    and l.source_event='goods_receipt_inventory_restored'
    and l.source_record_id=restored_receipt.id::text
    and l.source_line_id is null
    and l.source_revision=1
    and l.link_status='active'
    and je.status='posted'
  limit 1;

  select count(*) into invoice_link_count
  from public.accounting_source_links l
  join public.accounting_journal_entries je on je.id=l.journal_entry_id
  where l.source_module='procurement'
    and l.source_event='supplier_invoice_approved'
    and l.source_record_id=inv.id::text
    and l.source_line_id is null
    and l.source_revision=1
    and l.link_status='active'
    and je.status='posted';

  if invoice_link_count <> 1 then
    raise exception using errcode='23514', message='Exactly one active posted supplier-invoice journal is required';
  end if;

  select l.journal_entry_id into invoice_journal_id
  from public.accounting_source_links l
  join public.accounting_journal_entries je on je.id=l.journal_entry_id
  where l.source_module='procurement'
    and l.source_event='supplier_invoice_approved'
    and l.source_record_id=inv.id::text
    and l.source_line_id is null
    and l.source_revision=1
    and l.link_status='active'
    and je.status='posted'
  limit 1;

  select count(*),coalesce(sum(jl.debit),0),coalesce(sum(jl.credit),0)
  into journal_line_count,debit_total,credit_total
  from public.accounting_journal_lines jl
  where jl.journal_entry_id=receipt_journal_id;

  if journal_line_count <> 2
     or debit_total <> 11060
     or credit_total <> 11060
     or not exists (
       select 1 from public.accounting_journal_lines jl
       where jl.journal_entry_id=receipt_journal_id
         and jl.account_id=inventory_account and jl.debit=11060 and jl.credit=0
     )
     or not exists (
       select 1 from public.accounting_journal_lines jl
       where jl.journal_entry_id=receipt_journal_id
         and jl.account_id=grni_account and jl.credit=11060 and jl.debit=0
     ) then
    raise exception using errcode='23514', message='The restored-receipt journal must be the verified Inventory/GRNI entry for EGP 11,060';
  end if;

  select count(*),coalesce(sum(jl.debit),0),coalesce(sum(jl.credit),0)
  into journal_line_count,debit_total,credit_total
  from public.accounting_journal_lines jl
  where jl.journal_entry_id=invoice_journal_id;

  if journal_line_count <> 2
     or debit_total <> invoice_total
     or credit_total <> invoice_total
     or not exists (
       select 1 from public.accounting_journal_lines jl
       where jl.journal_entry_id=invoice_journal_id
         and jl.account_id=grni_account and jl.debit=invoice_total and jl.credit=0
     )
     or not exists (
       select 1 from public.accounting_journal_lines jl
       where jl.journal_entry_id=invoice_journal_id
         and jl.account_id=ap_account and jl.credit=invoice_total and jl.debit=0
     ) then
    raise exception using errcode='23514', message='The approved invoice journal must already be the verified GRNI/AP entry for EGP 11,964.12';
  end if;

  insert into private.supplier_invoice_price_corrections(
    supplier_invoice_id,purchase_order_id,command_id,supplier_id,
    old_unit_price,replacement_unit_price,quantity,delta_amount,
    old_pool_unit_cost,new_pool_unit_cost,currency,reason,actor_id
  ) values (
    inv.id,po.id,request_id,inv.supplier_id,source_layer.unit_cost,
    invoice_line.unit_price,invoice_line.quantity,total_delta,
    old_pool_unit_cost,new_pool_unit_cost,'EGP',btrim(reason),actor
  )
  returning id into correction_id;

  -- Revalue only the previously restored receipt layer and its FIFO consumption records.
  update public.inventory_fifo_layers
  set unit_cost=invoice_line.unit_price
  where id=source_layer.id;

  update public.inventory_fifo_consumptions
  set unit_cost=invoice_line.unit_price,
      amount=round(quantity*invoice_line.unit_price,2)
  where layer_id=source_layer.id;

  -- Reconcile the existing restored-receipt journal. No new receipt or inventory movement is created.
  new_document_amount := round(invoice_line.quantity*invoice_line.unit_price,4);
  new_base_amount := round(new_document_amount*inv.exchange_rate,2);

  select jsonb_agg(jsonb_build_object(
    'account_id',jl.account_id,
    'debit',case when jl.account_id=inventory_account then new_base_amount else jl.debit end,
    'credit',case when jl.account_id=grni_account then new_base_amount else jl.credit end,
    'description',jl.description,
    'partner_type',jl.partner_type,
    'partner_id',jl.partner_id,
    'project_id',jl.project_id,
    'department_id',jl.department_id,
    'cost_center_reference',jl.cost_center_reference,
    'source_line_id',jl.source_line_id,
    'reference',jl.reference,
    'transaction_currency',jl.transaction_currency,
    'foreign_amount',case when jl.account_id in (inventory_account,grni_account) then new_document_amount else jl.foreign_amount end,
    'exchange_rate',coalesce(jl.exchange_rate,inv.exchange_rate)
  ) order by jl.line_number)
  into lines_payload
  from public.accounting_journal_lines jl
  where jl.journal_entry_id=receipt_journal_id
    and jl.account_id in (inventory_account,grni_account);

  if jsonb_array_length(coalesce(lines_payload,'[]'::jsonb)) <> 2 then
    raise exception using errcode='23514', message='Restored-receipt journal account mapping does not match Inventory and GRNI';
  end if;

  perform public.owner_edit_posted_accounting_journal(
    receipt_journal_id,
    jsonb_build_object('lines',lines_payload),
    'تسوية تقييم الاستلام المستعاد المرتبط بفاتورة المورد رقم 10'
  );

  -- Restore the one Actual Cost row that had been marked returned even though its issue and GL journal remain active.
  select * into original_cost
  from public.project_actual_cost_entries
  where id='00742493-b0ca-483d-8aec-5a9f32459791'::uuid
  for update;

  old_cost_snapshot := to_jsonb(original_cost);

  update public.project_actual_cost_entries
  set status='approved',
      approved_by=actor,
      approved_at=coalesce(approved_at,now()),
      reversed_by=null,
      reversed_at=null,
      reversal_reason=null,
      updated_by=actor,
      updated_at=now(),
      metadata=coalesce(metadata,'{}'::jsonb) || jsonb_build_object(
        'restored_after_confirmed_project_use',true,
        'restoration_reason',btrim(reason),
        'restored_by',actor,
        'restored_at',now()
      )
  where id=original_cost.id
  returning * into restored_cost;

  insert into public.audit_log(
    table_name,record_id,action,actor_id,old_data,new_data,metadata
  ) values (
    'project_actual_cost_entries',original_cost.id::text,
    'project_actual_cost_restored_after_confirmed_use',actor,
    old_cost_snapshot,to_jsonb(restored_cost),
    jsonb_build_object(
      'inventory_movement_id','3fc3b789-0c26-4321-bf44-a00598fb0690',
      'journal_entry_id','0d9afb18-de5a-4136-96eb-9d146fde7c1a',
      'reason',btrim(reason),
      'no_duplicate_journal_created',true
    )
  );

  -- Allocate the EGP 904.12 pool variance over the four existing issue JEs by quantity.
  for issue_row in
    select m.*,e.milestone_id,e.budget_item_id,e.amount as original_cost_amount
    from public.inventory_movements m
    join public.project_actual_cost_entries e on e.id=m.actual_cost_entry_id
    where m.inventory_item_id=restored_receipt.inventory_item_id
      and m.warehouse_id=restored_receipt.warehouse_id
      and m.movement_type='project_issue'
      and not exists (
        select 1 from public.inventory_movements r
        where r.reversed_movement_id=m.id
      )
    order by m.posted_at,m.id
  loop
    issue_index := issue_index+1;

    select * into original_cost
    from public.project_actual_cost_entries
    where id=issue_row.actual_cost_entry_id
    for update;

    if not found
       or original_cost.status <> 'approved'
       or original_cost.source_type <> 'warehouse_issue_line'
       or original_cost.project_id is distinct from issue_row.project_id
       or upper(coalesce(original_cost.currency,'')) <> 'EGP' then
      raise exception using errcode='23514', message='Each active project issue must have one approved EGP Actual Cost row before revaluation';
    end if;

    select coalesce(sum(adj.amount),0)
    into issue_existing_total
    from public.project_actual_cost_entries adj
    where adj.source_type='manual_adjustment'
      and adj.status='approved'
      and adj.metadata->>'inventory_issue_movement_id'=issue_row.id::text;

    issue_existing_total := round(original_cost.amount+issue_existing_total,2);

    if issue_index < issue_count then
      issue_delta := round(total_delta*abs(issue_row.quantity_delta)/pool_qty,2);
      allocated_delta := allocated_delta+issue_delta;
    else
      issue_delta := round(total_delta-allocated_delta,2);
    end if;

    if issue_delta <= 0 then
      raise exception using errcode='23514', message='A positive valuation adjustment is required for every active project issue in this reconciliation';
    end if;

    issue_target_total := round(issue_existing_total+issue_delta,2);

    select count(*) into issue_link_count
    from public.accounting_source_links l
    join public.accounting_journal_entries je on je.id=l.journal_entry_id
    where l.source_module='inventory'
      and l.source_event='project_inventory_issue_posted'
      and l.source_record_id=issue_row.id::text
      and l.source_line_id is null
      and l.source_revision=1
      and l.link_status='active'
      and je.status='posted';

    if issue_link_count <> 1 then
      raise exception using errcode='23514', message='Exactly one active posted journal is required for each project issue';
    end if;

    select l.journal_entry_id into issue_journal_id
    from public.accounting_source_links l
    join public.accounting_journal_entries je on je.id=l.journal_entry_id
    where l.source_module='inventory'
      and l.source_event='project_inventory_issue_posted'
      and l.source_record_id=issue_row.id::text
      and l.source_line_id is null
      and l.source_revision=1
      and l.link_status='active'
      and je.status='posted'
    limit 1;

    select count(*),coalesce(sum(jl.debit),0),coalesce(sum(jl.credit),0)
    into journal_line_count,debit_total,credit_total
    from public.accounting_journal_lines jl
    where jl.journal_entry_id=issue_journal_id;

    if journal_line_count <> 2
       or debit_total <> issue_existing_total
       or credit_total <> issue_existing_total
       or not exists (
         select 1 from public.accounting_journal_lines jl
         where jl.journal_entry_id=issue_journal_id
           and jl.account_id=project_cost_account
           and jl.debit=issue_existing_total
           and jl.credit=0
           and jl.project_id=issue_row.project_id
       )
       or not exists (
         select 1 from public.accounting_journal_lines jl
         where jl.journal_entry_id=issue_journal_id
           and jl.account_id=inventory_account
           and jl.credit=issue_existing_total
           and jl.debit=0
           and jl.project_id=issue_row.project_id
       ) then
      raise exception using errcode='23514', message='A project issue journal does not match its current Actual Cost amount and account mappings';
    end if;

    select jsonb_agg(jsonb_build_object(
      'account_id',jl.account_id,
      'debit',case when jl.account_id=project_cost_account then issue_target_total else jl.debit end,
      'credit',case when jl.account_id=inventory_account then issue_target_total else jl.credit end,
      'description',jl.description,
      'partner_type',jl.partner_type,
      'partner_id',jl.partner_id,
      'project_id',jl.project_id,
      'department_id',jl.department_id,
      'cost_center_reference',jl.cost_center_reference,
      'source_line_id',jl.source_line_id,
      'reference',jl.reference,
      'transaction_currency',jl.transaction_currency,
      'foreign_amount',jl.foreign_amount,
      'exchange_rate',jl.exchange_rate
    ) order by jl.line_number)
    into lines_payload
    from public.accounting_journal_lines jl
    where jl.journal_entry_id=issue_journal_id
      and jl.account_id in (project_cost_account,inventory_account);

    if jsonb_array_length(coalesce(lines_payload,'[]'::jsonb)) <> 2 then
      raise exception using errcode='23514', message='Project issue journal account mapping does not match Project Material Cost and Inventory';
    end if;

    perform private.actual_cost_assert_mutable(issue_row.project_id,current_date);

    perform public.owner_edit_posted_accounting_journal(
      issue_journal_id,
      jsonb_build_object('lines',lines_payload),
      'إعادة تقييم تكلفة صرف مشروع من تسوية فاتورة المورد رقم 10'
    );

    insert into public.project_actual_cost_entries(
      project_id,milestone_id,budget_item_id,cost_category,source_type,
      source_id,source_line_reference,source_revision,source_reference_key,
      description,quantity,unit,unit_cost,currency,cost_date,status,
      submitted_by,submitted_at,approved_by,approved_at,created_by,updated_by,metadata
    ) values (
      issue_row.project_id,issue_row.milestone_id,issue_row.budget_item_id,
      'material','manual_adjustment',
      inv.id,
      'movement:'||issue_row.id::text||':restore-valuation:'||correction_id::text,
      1,
      'supplier_invoice_restore_valuation:'||correction_id::text||':'||issue_row.id::text,
      'فرق تقييم خشب موسكي من تسوية فاتورة المورد رقم 10',
      1,'تسوية',issue_delta,'EGP',current_date,'approved',
      actor,now(),actor,now(),actor,actor,
      jsonb_build_object(
        'supplier_invoice_restore_reconciliation_id',correction_id,
        'supplier_invoice_id',inv.id,
        'inventory_issue_movement_id',issue_row.id,
        'original_actual_cost_entry_id',original_cost.id,
        'allocation_method','moving_average_pool',
        'pool_unit_cost_before',old_pool_unit_cost,
        'pool_unit_cost_after',new_pool_unit_cost,
        'adjustment_amount',issue_delta,
        'journal_updated_in_place',true
      )
    )
    returning id into adjustment_id;

    adjustments_payload := adjustments_payload || jsonb_build_array(jsonb_build_object(
      'movement_id',issue_row.id,
      'movement_number',issue_row.movement_number,
      'project_id',issue_row.project_id,
      'quantity',abs(issue_row.quantity_delta),
      'previous_project_cost',issue_existing_total,
      'new_project_cost',issue_target_total,
      'adjustment_amount',issue_delta,
      'actual_cost_adjustment_id',adjustment_id,
      'journal_entry_id',issue_journal_id
    ));
  end loop;

  if issue_index <> issue_count or round(allocated_delta+issue_delta,2) <> total_delta then
    raise exception using errcode='23514', message='Moving-average valuation allocation did not reconcile to the full EGP 904.12';
  end if;

  perform set_config('app.project_workspace_rpc','on',true);
  update public.projects p
  set actual_cost=private.project_approved_actual_cost(p.id),
      updated_by=actor,
      updated_at=now()
  where p.id in (
    select distinct m.project_id
    from public.inventory_movements m
    where m.inventory_item_id=restored_receipt.inventory_item_id
      and m.warehouse_id=restored_receipt.warehouse_id
      and m.movement_type='project_issue'
      and not exists (
        select 1 from public.inventory_movements r
        where r.reversed_movement_id=m.id
      )
  );

  -- The invoice/PO and AP journal stay unchanged; only the restored GRNI valuation is aligned.
  perform private.accounting_assert_entry_balanced(receipt_journal_id);
  perform private.accounting_assert_entry_balanced(invoice_journal_id);

  update private.supplier_invoice_price_corrections c
  set result_payload=jsonb_build_object(
    'status','reconciled',
    'invoice_id',inv.id,
    'invoice_number',inv.invoice_number,
    'purchase_order_id',po.id,
    'currency','EGP',
    'invoice_total',invoice_total,
    'restore_movement_id',restored_receipt.id,
    'old_restore_value',11060.00,
    'new_restore_value',new_base_amount,
    'valuation_delta',total_delta,
    'old_pool_unit_cost',old_pool_unit_cost,
    'new_pool_unit_cost',new_pool_unit_cost,
    'pool_quantity',pool_qty,
    'project_adjustments',adjustments_payload,
    'restored_actual_cost_entry_id',restored_cost.id,
    'restored_receipt_journal_id',receipt_journal_id,
    'unchanged_invoice_journal_id',invoice_journal_id,
    'inventory_quantity_changed',false,
    'new_journals_created',0
  )
  where c.id=correction_id
  returning c.result_payload into prior_result;

  insert into public.audit_log(
    table_name,record_id,action,actor_id,old_data,new_data,metadata
  ) values (
    'supplier_invoices',inv.id::text,'supplier_invoice_restore_valuation_reconciled',actor,
    to_jsonb(inv),
    prior_result,
    jsonb_build_object(
      'correction_id',correction_id,
      'purchase_order_id',po.id,
      'reason',btrim(reason),
      'inventory_quantity_changed',false,
      'new_journals_created',0,
      'updated_existing_journals',jsonb_build_array(receipt_journal_id,invoice_journal_id)
    )
  );

  return prior_result;
end;
$function$
;

revoke all on function public.reconcile_restored_supplier_invoice_valuation(uuid,text,uuid) from public,anon;
grant execute on function public.reconcile_restored_supplier_invoice_valuation(uuid,text,uuid) to authenticated;

comment on function public.reconcile_restored_supplier_invoice_valuation(uuid,text,uuid)
is 'Owner-only, idempotent reconciliation of the specifically verified restored supplier invoice #10 receipt valuation; no inventory quantity movement or new journal entries are created.';
