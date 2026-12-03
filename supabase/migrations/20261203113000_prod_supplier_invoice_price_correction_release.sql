-- Production release: safe moving-average supplier invoice price correction.
begin;

create table if not exists private.supplier_invoice_price_corrections (
  id uuid primary key default gen_random_uuid(),
  supplier_invoice_id uuid not null references public.supplier_invoices(id) on delete restrict,
  purchase_order_id uuid not null references public.purchase_orders(id) on delete restrict,
  command_id uuid not null,
  supplier_id uuid not null,
  old_unit_price numeric(18,4) not null,
  replacement_unit_price numeric(18,4) not null,
  quantity numeric(18,4) not null,
  delta_amount numeric(18,2) not null,
  old_pool_unit_cost numeric(18,4) not null,
  new_pool_unit_cost numeric(18,4) not null,
  currency text not null,
  reason text not null,
  actor_id uuid not null references public.profiles(id) on delete restrict,
  created_at timestamptz not null default now(),
  result_payload jsonb,
  unique (supplier_invoice_id, command_id)
);

revoke all on table private.supplier_invoice_price_corrections from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.correct_supplier_invoice_unit_price(target_invoice uuid, replacement_unit_price numeric, reason text, request_id uuid)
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
  receipt_row public.inventory_movements%rowtype;
  source_layer public.inventory_fifo_layers%rowtype;
  updated_inv public.supplier_invoices%rowtype;
  prior_result jsonb;
  correction_id uuid;
  receipt_count integer := 0;
  invoice_line_count integer := 0;
  po_item_count integer := 0;
  layer_count integer := 0;
  issue_count integer := 0;
  unsupported_movement_count integer := 0;
  issue_qty numeric := 0;
  pool_qty numeric := 0;
  pool_value numeric := 0;
  pool_remaining numeric := 0;
  balance_qty numeric := 0;
  balance_value numeric := 0;
  issue_cost_total numeric := 0;
  new_pool_value numeric := 0;
  old_pool_unit_cost numeric := 0;
  new_pool_unit_cost numeric := 0;
  total_delta numeric := 0;
  allocated_delta numeric := 0;
  issue_delta numeric := 0;
  issue_existing_total numeric := 0;
  issue_target_total numeric := 0;
  invoice_subtotal numeric := 0;
  invoice_discount numeric := 0;
  invoice_tax numeric := 0;
  invoice_total numeric := 0;
  po_subtotal numeric := 0;
  po_discount numeric := 0;
  po_tax numeric := 0;
  po_total numeric := 0;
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
  lines_payload jsonb;
  adjustments_payload jsonb := '[]'::jsonb;
  issue_row record;
  original_cost public.project_actual_cost_entries%rowtype;
  adjustment_id uuid;
  issue_index integer := 0;
  old_invoice_snapshot jsonb;
  result_payload jsonb;
begin
  if actor is null
     or not public.is_current_profile_active()
     or public.current_identity_role() <> 'owner' then
    raise exception using errcode='42501', message='Active Owner role required';
  end if;
  if request_id is null then
    raise exception using errcode='22023', message='Idempotency request ID is required';
  end if;
  if replacement_unit_price is null or replacement_unit_price < 0 then
    raise exception using errcode='22023', message='A valid non-negative replacement unit price is required';
  end if;
  if nullif(btrim(coalesce(reason,'')),'') is null then
    raise exception using errcode='22023', message='Correction reason is required';
  end if;

  select * into inv
  from public.supplier_invoices
  where id=target_invoice
  for update;
  if not found then
    raise exception using errcode='P0002', message='Supplier invoice not found';
  end if;

  select result_payload into prior_result
  from private.supplier_invoice_price_corrections
  where supplier_invoice_id=target_invoice and command_id=request_id;
  if found and prior_result is not null then
    return prior_result || jsonb_build_object('already_applied',true);
  end if;

  if inv.status <> 'approved' then
    raise exception using errcode='23514', message='Only an approved supplier invoice can be price-corrected';
  end if;
  if upper(coalesce(inv.currency,'')) <> 'EGP'
     or upper(coalesce(inv.base_currency,'')) <> 'EGP'
     or coalesce(inv.exchange_rate,0) <> 1 then
    raise exception using errcode='23514', message='This protected correction path currently supports EGP invoices with a 1:1 base-currency rate only';
  end if;
  if exists (
    select 1 from public.supplier_advance_allocations a
    where a.target_type='supplier_invoice'
      and a.target_id=inv.id
      and a.status='active'
  ) then
    raise exception using errcode='23514', message='Reverse or release the active supplier advance allocation before correcting this invoice';
  end if;

  select * into po
  from public.purchase_orders
  where id=inv.purchase_order_id
  for update;
  if not found or po.status <> 'invoiced' then
    raise exception using errcode='23514', message='The linked purchase order must remain in invoiced status';
  end if;
  if upper(coalesce(po.currency,'')) <> 'EGP'
     or upper(coalesce(po.base_currency,'')) <> 'EGP'
     or coalesce(po.exchange_rate,0) <> 1 then
    raise exception using errcode='23514', message='The linked purchase order must use EGP with a 1:1 base-currency rate';
  end if;

  select count(*) into invoice_line_count
  from public.supplier_invoice_lines
  where supplier_invoice_id=inv.id;
  select count(*) into po_item_count
  from public.purchase_order_items
  where purchase_order_id=po.id;
  if invoice_line_count <> 1 or po_item_count <> 1 then
    raise exception using errcode='23514', message='This correction workflow requires one invoice line and one purchase-order item; no records were changed';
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
  if not found then
    raise exception using errcode='23503', message='The invoice line is not linked to the expected purchase-order item';
  end if;

  if invoice_line.quantity <= 0
     or invoice_line.quantity <> po_item.quantity
     or invoice_line.quantity <> po_item.received_quantity
     or invoice_line.unit_price <> po_item.unit_price
     or invoice_line.discount_amount <> 0
     or invoice_line.tax_amount <> 0
     or po_item.discount_amount <> 0
     or po_item.tax_amount <> 0 then
    raise exception using errcode='23514', message='Invoice/PO quantity, price, discount, or tax does not match the supported full-receipt correction contract';
  end if;

  if replacement_unit_price = invoice_line.unit_price then
    return jsonb_build_object(
      'status','no_change',
      'invoice_id',inv.id,
      'current_unit_price',invoice_line.unit_price,
      'replacement_unit_price',replacement_unit_price,
      'currency','EGP'
    );
  end if;
  if replacement_unit_price < invoice_line.unit_price then
    raise exception using errcode='23514', message='This price-correction workflow supports price increases only; a price decrease requires a supplier credit-note workflow';
  end if;

  select count(*) into receipt_count
  from public.inventory_movements im
  join public.goods_receipt_items gri on gri.id=im.goods_receipt_item_id
  join public.goods_receipts gr on gr.id=gri.goods_receipt_id
  where gr.purchase_order_id=po.id
    and gri.purchase_order_item_id=po_item.id
    and im.movement_type='receipt'
    and not exists (
      select 1 from public.inventory_movements reversal
      where reversal.reversed_movement_id=im.id
    );
  if receipt_count <> 1 then
    raise exception using errcode='23514', message='Exactly one active inventory receipt for this PO item is required';
  end if;

  select im.* into receipt_row
  from public.inventory_movements im
  join public.goods_receipt_items gri on gri.id=im.goods_receipt_item_id
  join public.goods_receipts gr on gr.id=gri.goods_receipt_id
  where gr.purchase_order_id=po.id
    and gri.purchase_order_item_id=po_item.id
    and im.movement_type='receipt'
    and not exists (
      select 1 from public.inventory_movements reversal
      where reversal.reversed_movement_id=im.id
    )
  limit 1;

  if receipt_row.quantity_delta <> invoice_line.quantity
     or receipt_row.unit_cost <> invoice_line.unit_price then
    raise exception using errcode='23514', message='The active receipt quantity or unit cost does not match the invoice line';
  end if;

  select count(*) into layer_count
  from public.inventory_fifo_layers
  where source_movement_id=receipt_row.id;
  if layer_count <> 1 then
    raise exception using errcode='23514', message='Exactly one FIFO layer for the receipt is required';
  end if;

  select * into source_layer
  from public.inventory_fifo_layers
  where source_movement_id=receipt_row.id
  for update;

  if source_layer.original_quantity <> invoice_line.quantity
     or source_layer.remaining_quantity <> 0
     or source_layer.unit_cost <> invoice_line.unit_price then
    raise exception using errcode='23514', message='The invoice receipt FIFO layer must be fully consumed and match the current invoice price';
  end if;

  select
    coalesce(sum(l.original_quantity),0),
    coalesce(sum(l.original_quantity*l.unit_cost),0),
    coalesce(sum(l.remaining_quantity),0)
  into pool_qty,pool_value,pool_remaining
  from public.inventory_fifo_layers l
  join public.inventory_movements source on source.id=l.source_movement_id
  where l.inventory_item_id=receipt_row.inventory_item_id
    and l.warehouse_id=receipt_row.warehouse_id
    and source.movement_type in ('receipt','opening_balance','adjustment_in','production_receipt','production_return','transfer_in')
    and not exists (
      select 1 from public.inventory_movements reversal
      where reversal.reversed_movement_id=source.id
    );

  select
    coalesce(max(b.quantity_on_hand),0),
    coalesce(max(b.inventory_value),0)
  into balance_qty,balance_value
  from public.inventory_balances b
  where b.inventory_item_id=receipt_row.inventory_item_id
    and b.warehouse_id=receipt_row.warehouse_id;

  select
    coalesce(sum(abs(m.quantity_delta)),0),
    count(*)
  into issue_qty,issue_count
  from public.inventory_movements m
  where m.inventory_item_id=receipt_row.inventory_item_id
    and m.warehouse_id=receipt_row.warehouse_id
    and m.movement_type='project_issue'
    and not exists (
      select 1 from public.inventory_movements reversal
      where reversal.reversed_movement_id=m.id
    );

  select count(*) into unsupported_movement_count
  from public.inventory_movements m
  where m.inventory_item_id=receipt_row.inventory_item_id
    and m.warehouse_id=receipt_row.warehouse_id
    and m.quantity_delta <> 0
    and m.movement_type not in ('receipt','receipt_reversal','project_issue','project_issue_reversal');

  if pool_qty <= 0
     or pool_remaining <> 0
     or balance_qty <> 0
     or balance_value <> 0
     or issue_count=0
     or issue_qty <> pool_qty
     or unsupported_movement_count <> 0 then
    raise exception using errcode='23514', message='Safe moving-average correction requires the complete inventory pool to be fully issued to projects with zero stock remaining; no records were changed';
  end if;

  select coalesce(sum(base_cost.amount + coalesce(adjustments.amount,0)),0)
  into issue_cost_total
  from public.inventory_movements m
  join public.project_actual_cost_entries base_cost on base_cost.id=m.actual_cost_entry_id
  left join lateral (
    select sum(adj.amount) as amount
    from public.project_actual_cost_entries adj
    where adj.source_type='manual_adjustment'
      and adj.status='approved'
      and adj.metadata->>'inventory_issue_movement_id'=m.id::text
  ) adjustments on true
  where m.inventory_item_id=receipt_row.inventory_item_id
    and m.warehouse_id=receipt_row.warehouse_id
    and m.movement_type='project_issue'
    and not exists (
      select 1 from public.inventory_movements reversal
      where reversal.reversed_movement_id=m.id
    );

  if abs(round(issue_cost_total-pool_value,2)) > 0.01 then
    raise exception using errcode='23514', message='Posted project costs do not reconcile to the active moving-average inventory pool; manual review is required';
  end if;

  new_pool_value := round(pool_value + ((replacement_unit_price-source_layer.unit_cost)*invoice_line.quantity),2);
  total_delta := round(new_pool_value-issue_cost_total,2);
  old_pool_unit_cost := round(pool_value/pool_qty,4);
  new_pool_unit_cost := round(new_pool_value/pool_qty,4);
  if total_delta <= 0 then
    raise exception using errcode='23514', message='The requested correction produces no positive project-cost adjustment';
  end if;

  inventory_account := private.accounting_resolve_mapping('inventory','global','');
  grni_account := private.accounting_resolve_mapping('grni','global','');
  ap_account := private.accounting_resolve_mapping('accounts_payable','global','');
  project_cost_account := private.accounting_resolve_mapping('project_material_cost','global','');

  select count(*) into journal_line_count
  from public.accounting_source_links l
  join public.accounting_journal_entries je on je.id=l.journal_entry_id
  where l.source_module='procurement'
    and l.source_event='goods_receipt_inventory_posted'
    and l.source_record_id=receipt_row.id::text
    and l.source_line_id is null
    and l.source_revision=1
    and l.link_status='active'
    and je.status='posted';
  if journal_line_count <> 1 then
    raise exception using errcode='23514', message='A single active posted receipt journal is required';
  end if;
  select l.journal_entry_id into receipt_journal_id
  from public.accounting_source_links l
  join public.accounting_journal_entries je on je.id=l.journal_entry_id
  where l.source_module='procurement'
    and l.source_event='goods_receipt_inventory_posted'
    and l.source_record_id=receipt_row.id::text
    and l.source_line_id is null
    and l.source_revision=1
    and l.link_status='active'
    and je.status='posted'
  limit 1;

  select count(*) into journal_line_count
  from public.accounting_source_links l
  join public.accounting_journal_entries je on je.id=l.journal_entry_id
  where l.source_module='procurement'
    and l.source_event='supplier_invoice_approved'
    and l.source_record_id=inv.id::text
    and l.source_line_id is null
    and l.source_revision=1
    and l.link_status='active'
    and je.status='posted';
  if journal_line_count <> 1 then
    raise exception using errcode='23514', message='A single active posted supplier-invoice journal is required';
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

  insert into private.supplier_invoice_price_corrections(
    supplier_invoice_id,purchase_order_id,command_id,supplier_id,
    old_unit_price,replacement_unit_price,quantity,delta_amount,
    old_pool_unit_cost,new_pool_unit_cost,currency,reason,actor_id
  ) values (
    inv.id,po.id,request_id,inv.supplier_id,invoice_line.unit_price,
    replacement_unit_price,invoice_line.quantity,total_delta,
    old_pool_unit_cost,new_pool_unit_cost,'EGP',btrim(reason),actor
  )
  returning id into correction_id;

  old_invoice_snapshot := to_jsonb(inv);

  update public.purchase_order_items
  set unit_price=replacement_unit_price
  where id=po_item.id;

  select
    coalesce(sum(quantity*unit_price),0),
    coalesce(sum(discount_amount),0),
    coalesce(sum(tax_amount),0),
    coalesce(sum(line_total),0)
  into po_subtotal,po_discount,po_tax,po_total
  from public.purchase_order_items
  where purchase_order_id=po.id;

  update public.purchase_orders
  set subtotal=po_subtotal,
      discount_amount=po_discount,
      tax_amount=po_tax,
      total_amount=po_total,
      base_total_amount=round(po_total*exchange_rate,2),
      updated_at=now()
  where id=po.id;

  update public.supplier_invoice_lines
  set unit_price=replacement_unit_price
  where id=invoice_line.id;

  select
    coalesce(sum(quantity*unit_price),0),
    coalesce(sum(discount_amount),0),
    coalesce(sum(tax_amount),0),
    coalesce(sum(line_total),0)
  into invoice_subtotal,invoice_discount,invoice_tax,invoice_total
  from public.supplier_invoice_lines
  where supplier_invoice_id=inv.id;

  update public.supplier_invoices
  set subtotal=invoice_subtotal,
      discount_amount=invoice_discount,
      tax_amount=invoice_tax,
      total_amount=invoice_total,
      base_total_amount=round(invoice_total*exchange_rate,2),
      notes=concat_ws(E'\n',nullif(notes,''),'تصحيح سعر معتمد: '||invoice_line.unit_price::text||' إلى '||replacement_unit_price::text||' جنيه. السبب: '||btrim(reason)),
      updated_at=now()
  where id=inv.id
  returning * into updated_inv;

  update public.inventory_fifo_layers
  set unit_cost=replacement_unit_price
  where id=source_layer.id;

  update public.inventory_fifo_consumptions
  set unit_cost=replacement_unit_price,
      amount=round(quantity*replacement_unit_price,2)
  where layer_id=source_layer.id;

  new_document_amount := round(invoice_line.quantity*replacement_unit_price,4);
  new_base_amount := round(new_document_amount*inv.exchange_rate,2);

  select count(*) into journal_line_count
  from public.accounting_journal_lines
  where journal_entry_id=receipt_journal_id;
  if journal_line_count <> 2 then
    raise exception using errcode='23514', message='Receipt journal must contain exactly two lines for this correction';
  end if;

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
    raise exception using errcode='23514', message='Receipt journal account mapping does not match Inventory and GRNI';
  end if;

  perform public.owner_edit_posted_accounting_journal(
    receipt_journal_id,
    jsonb_build_object('lines',lines_payload),
    'تصحيح سعر فاتورة المورد '||inv.invoice_number||' وربط قيمة الاستلام بالسعر الجديد'
  );

  select count(*) into journal_line_count
  from public.accounting_journal_lines
  where journal_entry_id=invoice_journal_id;
  if journal_line_count <> 2 then
    raise exception using errcode='23514', message='Supplier invoice journal must contain exactly two lines for this correction';
  end if;

  select jsonb_agg(jsonb_build_object(
    'account_id',jl.account_id,
    'debit',case when jl.account_id=grni_account then new_base_amount else jl.debit end,
    'credit',case when jl.account_id=ap_account then new_base_amount else jl.credit end,
    'description',jl.description,
    'partner_type',jl.partner_type,
    'partner_id',jl.partner_id,
    'project_id',jl.project_id,
    'department_id',jl.department_id,
    'cost_center_reference',jl.cost_center_reference,
    'source_line_id',jl.source_line_id,
    'reference',jl.reference,
    'transaction_currency',jl.transaction_currency,
    'foreign_amount',case when jl.account_id in (grni_account,ap_account) then invoice_total else jl.foreign_amount end,
    'exchange_rate',coalesce(jl.exchange_rate,inv.exchange_rate)
  ) order by jl.line_number)
  into lines_payload
  from public.accounting_journal_lines jl
  where jl.journal_entry_id=invoice_journal_id
    and jl.account_id in (grni_account,ap_account);
  if jsonb_array_length(coalesce(lines_payload,'[]'::jsonb)) <> 2 then
    raise exception using errcode='23514', message='Supplier invoice journal account mapping does not match GRNI and Accounts Payable';
  end if;

  perform public.owner_edit_posted_accounting_journal(
    invoice_journal_id,
    jsonb_build_object('lines',lines_payload),
    'تصحيح إجمالي فاتورة المورد '||inv.invoice_number||' إلى '||invoice_total::text||' جنيه'
  );

  for issue_row in
    select m.*,e.milestone_id,e.budget_item_id,e.amount as original_cost_amount
    from public.inventory_movements m
    join public.project_actual_cost_entries e on e.id=m.actual_cost_entry_id
    where m.inventory_item_id=receipt_row.inventory_item_id
      and m.warehouse_id=receipt_row.warehouse_id
      and m.movement_type='project_issue'
      and not exists (
        select 1 from public.inventory_movements reversal
        where reversal.reversed_movement_id=m.id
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
      raise exception using errcode='23514', message='Every active project issue must have one approved EGP Actual Cost source row';
    end if;

    select coalesce(sum(adj.amount),0)
    into issue_existing_total
    from public.project_actual_cost_entries adj
    where adj.source_type='manual_adjustment'
      and adj.status='approved'
      and adj.metadata->>'inventory_issue_movement_id'=issue_row.id::text;

    issue_existing_total := round(original_cost.amount + issue_existing_total,2);

    if issue_index < issue_count then
      issue_delta := round(total_delta*abs(issue_row.quantity_delta)/pool_qty,2);
      allocated_delta := allocated_delta + issue_delta;
    else
      issue_delta := round(total_delta-allocated_delta,2);
    end if;

    if issue_delta < 0 then
      raise exception using errcode='23514', message='A negative project cost adjustment is not supported by the current Actual Cost model';
    end if;

    issue_target_total := round(issue_existing_total + issue_delta,2);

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
    order by l.created_at desc
    limit 1;

    if issue_journal_id is null then
      raise exception using errcode='23514', message='An active posted project-issue journal is required for every active issue';
    end if;

    select count(*) into journal_line_count
    from public.accounting_journal_lines
    where journal_entry_id=issue_journal_id;
    if journal_line_count <> 2 then
      raise exception using errcode='23514', message='Every project-issue journal must contain exactly two lines';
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
      raise exception using errcode='23514', message='Project-issue journal must map to Project Material Cost and Inventory';
    end if;

    if issue_delta > 0 then
      perform private.actual_cost_assert_mutable(issue_row.project_id,current_date);

      insert into public.project_actual_cost_entries(
        project_id,milestone_id,budget_item_id,cost_category,source_type,
        source_id,source_line_reference,source_revision,source_reference_key,
        description,quantity,unit,unit_cost,currency,cost_date,status,
        submitted_by,submitted_at,approved_by,approved_at,created_by,updated_by,metadata
      ) values (
        issue_row.project_id,issue_row.milestone_id,issue_row.budget_item_id,
        'material','manual_adjustment',
        inv.id,
        'movement:'||issue_row.id::text||':correction:'||correction_id::text,
        1,
        'supplier_invoice_price_correction:'||correction_id::text||':'||issue_row.id::text,
        'فرق تكلفة مواد من تصحيح فاتورة المورد رقم '||inv.invoice_number,
        1,'تسوية',issue_delta,'EGP',current_date,'approved',
        actor,now(),actor,now(),actor,actor,
        jsonb_build_object(
          'supplier_invoice_price_correction_id',correction_id,
          'supplier_invoice_id',inv.id,
          'inventory_issue_movement_id',issue_row.id,
          'original_actual_cost_entry_id',original_cost.id,
          'allocation_method','moving_average_pool',
          'pool_unit_cost_after',new_pool_unit_cost,
          'adjustment_amount',issue_delta
        )
      ) returning id into adjustment_id;
    else
      adjustment_id := null;
    end if;

    if issue_delta > 0 then
      perform public.owner_edit_posted_accounting_journal(
        issue_journal_id,
        jsonb_build_object('lines',lines_payload),
        'إعادة تقييم تكلفة صرف المشروع بسبب تصحيح فاتورة المورد '||inv.invoice_number
      );
    end if;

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

  if issue_index <> issue_count or round(allocated_delta + issue_delta,2) <> total_delta then
    raise exception using errcode='23514', message='Project cost revaluation allocation did not reconcile to the invoice price difference';
  end if;

  perform set_config('app.project_workspace_rpc','on',true);
  update public.projects p
  set actual_cost=private.project_approved_actual_cost(p.id),
      updated_by=actor
  where p.id in (
    select distinct m.project_id
    from public.inventory_movements m
    where m.inventory_item_id=receipt_row.inventory_item_id
      and m.warehouse_id=receipt_row.warehouse_id
      and m.movement_type='project_issue'
      and not exists (
        select 1 from public.inventory_movements reversal
        where reversal.reversed_movement_id=m.id
      )
  );

  select * into updated_inv
  from public.supplier_invoices
  where id=inv.id;

  result_payload := jsonb_build_object(
    'status','corrected',
    'invoice_id',inv.id,
    'invoice_number',inv.invoice_number,
    'purchase_order_id',po.id,
    'supplier_id',inv.supplier_id,
    'currency','EGP',
    'old_unit_price',invoice_line.unit_price,
    'replacement_unit_price',replacement_unit_price,
    'quantity',invoice_line.quantity,
    'old_invoice_total',inv.total_amount,
    'new_invoice_total',invoice_total,
    'total_delta',total_delta,
    'old_pool_unit_cost',old_pool_unit_cost,
    'new_pool_unit_cost',new_pool_unit_cost,
    'project_adjustments',adjustments_payload,
    'receipt_journal_id',receipt_journal_id,
    'invoice_journal_id',invoice_journal_id
  );

  update private.supplier_invoice_price_corrections
  set result_payload=result_payload
  where id=correction_id;

  insert into public.audit_log(
    table_name,record_id,action,actor_id,old_data,new_data,metadata
  ) values (
    'supplier_invoices',inv.id::text,'supplier_invoice_price_corrected',actor,
    old_invoice_snapshot,to_jsonb(updated_inv),
    jsonb_build_object(
      'correction_id',correction_id,
      'purchase_order_id',po.id,
      'old_unit_price',invoice_line.unit_price,
      'replacement_unit_price',replacement_unit_price,
      'delta_amount',total_delta,
      'currency','EGP',
      'reason',btrim(reason),
      'project_adjustments',adjustments_payload
    )
  );

  return result_payload;
end
$function$
;

revoke all on function public.correct_supplier_invoice_unit_price(uuid,numeric,text,uuid) from public, anon;
grant execute on function public.correct_supplier_invoice_unit_price(uuid,numeric,text,uuid) to authenticated;

CREATE OR REPLACE FUNCTION public.reverse_inventory_movement(target_movement uuid, reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  actor uuid := auth.uid();
  original public.inventory_movements%rowtype;
  saved public.inventory_movements%rowtype;
  reversal_type text;
  reversal_unit_cost numeric(18,4);
  corrected_issue_value numeric(18,2);
  layer_cost numeric(18,4);
  adjustment_entry record;
begin
  if actor is null or public.current_identity_role()<>'owner' then
    raise exception using errcode='42501',message='Owner role required';
  end if;
  if btrim(coalesce(reason,''))='' then
    raise exception using errcode='22023',message='Reversal reason required';
  end if;

  select * into original
  from public.inventory_movements
  where id=target_movement
  for update;

  if not found or original.movement_type not in ('receipt','project_issue','production_issue') then
    raise exception using errcode='23514',message='Reversible posted movement required';
  end if;
  if exists(select 1 from public.inventory_movements where reversed_movement_id=original.id) then
    raise exception using errcode='23514',message='Movement already reversed';
  end if;

  reversal_unit_cost:=original.unit_cost;

  if original.movement_type='project_issue' and original.actual_cost_entry_id is not null then
    select
      coalesce(
        (select base_cost.amount
         from public.project_actual_cost_entries base_cost
         where base_cost.id=original.actual_cost_entry_id),
        abs(original.value_delta)
      )
      + coalesce(
        (select sum(adj.amount)
         from public.project_actual_cost_entries adj
         where adj.source_type='manual_adjustment'
           and adj.status='approved'
           and adj.metadata->>'inventory_issue_movement_id'=original.id::text),
        0
      )
    into corrected_issue_value;

    corrected_issue_value:=coalesce(corrected_issue_value,abs(original.value_delta));

    perform public.reverse_project_actual_cost(original.actual_cost_entry_id,reason);

    for adjustment_entry in
      select id
      from public.project_actual_cost_entries
      where source_type='manual_adjustment'
        and status='approved'
        and metadata->>'inventory_issue_movement_id'=original.id::text
      order by created_at,id
    loop
      perform public.reverse_project_actual_cost(adjustment_entry.id,reason);
    end loop;

    if abs(original.quantity_delta)>0 then
      reversal_unit_cost:=round(corrected_issue_value/abs(original.quantity_delta),4);
    end if;

  elsif original.movement_type='receipt' then
    select l.unit_cost into layer_cost
    from public.inventory_fifo_layers l
    where l.source_movement_id=original.id
    for update;
    reversal_unit_cost:=coalesce(layer_cost,original.unit_cost);
  end if;

  reversal_type:=case original.movement_type
    when 'receipt' then 'receipt_reversal'
    when 'project_issue' then 'project_issue_reversal'
    else 'production_issue_reversal'
  end;

  insert into public.inventory_movements(
    movement_type,inventory_item_id,warehouse_id,location_id,quantity_delta,
    unit_cost,project_id,reversed_movement_id,reason,posted_by,metadata
  ) values (
    reversal_type,original.inventory_item_id,original.warehouse_id,original.location_id,
    -original.quantity_delta,reversal_unit_cost,original.project_id,original.id,reason,
    actor,jsonb_build_object(
      'reversal_of',original.id,
      'source_movement_type',original.movement_type,
      'revalued_unit_cost',reversal_unit_cost
    )
  ) returning * into saved;

  return to_jsonb(saved);
end
$function$
;

revoke all on function public.reverse_inventory_movement(uuid,text) from public, anon;
grant execute on function public.reverse_inventory_movement(uuid,text) to authenticated;

commit;
