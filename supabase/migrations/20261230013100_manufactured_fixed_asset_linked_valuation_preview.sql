-- Read-only first stage of internally manufactured fixed assets.
-- No changes to journals, assets, stock, or project costs. No posting endpoint.
begin;
create or replace function public.preview_manufactured_fixed_asset(selected_sources jsonb default '[]'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  catalog jsonb;
  result_rows jsonb := '[]'::jsonb;
  selection jsonb;
  source_row jsonb;
  source_key text;
  seen text[] := array[]::text[];
  qty numeric;
  max_qty numeric;
  amount numeric;
  stock_amount numeric := 0;
  project_amount numeric := 0;
  seen_count integer := 0;
begin
  if auth.uid() is null or not public.is_current_profile_active()
     or public.current_identity_role() is distinct from 'owner'
     or not private.fixed_asset_post_allowed() then
    raise exception using errcode='42501', message='Owner asset posting permission required for manufacture preview';
  end if;
  if selected_sources is null or jsonb_typeof(selected_sources) <> 'array'
     or jsonb_array_length(selected_sources) > 100 then
    raise exception using errcode='22023', message='Select up to 100 source rows';
  end if;

  -- Direct, unreversed project material issues only. The historical actual-cost
  -- entry and inventory value must agree; approved, source-linked supplier
  -- valuation corrections are added exactly once and reconciled to the ledger. Do not infer
  -- missing costs from bank differences or free-text expenses.
  with project_sources as (
    select 'project:'||m.id::text as source_key, 'project'::text as kind,
      i.name as item_name, i.sku, i.unit,
      p.project_name as source_name, m.movement_number as source_reference,
      j.entry_number as journal_reference, abs(m.quantity_delta) as available_quantity,
      round(e.amount+correction.amount,2) as available_amount, e.cost_date as source_date,
      m.project_id, m.id as movement_id, e.id as actual_cost_entry_id,
      j.id as journal_id, d.account_id as source_account_id
    from public.inventory_movements m
    join public.inventory_items i on i.id=m.inventory_item_id
    join public.project_actual_cost_entries e on e.id=m.actual_cost_entry_id
    join public.projects p on p.id=m.project_id and e.project_id=p.id
    join public.accounting_source_links l on l.source_module='inventory'
      and l.source_event='project_inventory_issue_posted'
      and l.source_record_id=m.id::text and l.source_line_id is null
      and l.link_status='active'
    join public.accounting_journal_entries j on j.id=l.journal_entry_id
      and j.status='posted' and j.reversal_of_entry_id is null
      and j.reversed_by_entry_id is null
    join lateral (
      select coalesce(sum(adj.amount),0) as amount
      from public.project_actual_cost_entries adj
      where adj.project_id=e.project_id and adj.status='approved'
        and adj.cost_category='material' and adj.source_type='manual_adjustment'
        and adj.metadata->>'inventory_issue_movement_id'=m.id::text
        and adj.metadata->>'original_actual_cost_entry_id'=e.id::text
        and (adj.metadata ? 'supplier_invoice_price_correction_id'
             or adj.metadata ? 'supplier_invoice_restore_reconciliation_id')
    ) correction on true
    join lateral (
      select jl.account_id, sum(jl.debit-jl.credit) as debit_amount
      from public.accounting_journal_lines jl
      join public.accounting_accounts a on a.id=jl.account_id
      where jl.journal_entry_id=j.id and jl.project_id=p.id
        and jl.source_line_id='project_material_cost'
        and a.account_type in ('expense','cost_of_sales')
      group by jl.account_id
    ) d on d.debit_amount=e.amount+correction.amount
    where m.movement_type='project_issue' and m.quantity_delta<0
      and m.production_order_id is null
      and e.status='approved' and e.cost_category='material'
      and e.source_type='warehouse_issue_line'
      and e.amount>0 and e.amount=round(abs(m.value_delta),2)
      and e.amount+correction.amount>0
      and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id)
      and private.project_can_view(p.id)
  ), stock_sources as (
    select 'stock:'||b.inventory_item_id::text||':'||b.warehouse_id::text as source_key,
      'stock'::text as kind, i.name as item_name, i.sku, i.unit,
      w.name as source_name, w.code as source_reference,
      null::text as journal_reference, b.quantity_on_hand as available_quantity,
      round(b.inventory_value,2) as available_amount, b.updated_at::date as source_date,
      null::uuid as project_id, null::uuid as movement_id, null::uuid as actual_cost_entry_id,
      null::uuid as journal_id, null::uuid as source_account_id
    from public.inventory_balances b
    join public.inventory_items i on i.id=b.inventory_item_id
    join public.inventory_warehouses w on w.id=b.warehouse_id
    join public.inventory_valuation_settings v on v.id=true
      and v.valuation_method='moving_average' and v.effective_from<=current_date
    where i.active and b.quantity_on_hand>0 and b.inventory_value>0
  ), sources as (
    select * from project_sources union all select * from stock_sources
  )
  select coalesce(jsonb_agg(to_jsonb(s) order by s.kind,s.item_name,s.source_name,s.source_key),'[]'::jsonb)
  into catalog from sources s;

  for selection in select value from jsonb_array_elements(selected_sources)
  loop
    if jsonb_typeof(selection) <> 'object' or jsonb_typeof(selection->'quantity') <> 'number' then
      raise exception using errcode='22023', message='Source and numeric quantity required';
    end if;
    source_key:=selection->>'source_key';
    qty:=(selection->>'quantity')::numeric;
    if source_key is null or source_key=any(seen) or qty is null or qty<=0
       or qty::text in ('NaN','Infinity','-Infinity') or qty<>round(qty,4) then
      raise exception using errcode='22023', message='Duplicate source or invalid quantity';
    end if;
    seen:=array_append(seen,source_key);
    select value into source_row from jsonb_array_elements(catalog) where value->>'source_key'=source_key;
    if not found then raise exception using errcode='22023',message='Source no longer eligible; refresh sources'; end if;
    max_qty:=(source_row->>'available_quantity')::numeric;
    if qty>max_qty then raise exception using errcode='23514',message='Selected quantity exceeds source quantity';end if;
    amount:=round((source_row->>'available_amount')::numeric*qty/max_qty,2);
    if amount<=0 then raise exception using errcode='22023',message='Selected quantity has zero cost';end if;
    result_rows:=result_rows||jsonb_build_array(source_row||jsonb_build_object(
      'selected_quantity',qty,'selected_amount',amount,
      'historical_unit_cost',round((source_row->>'available_amount')::numeric/max_qty,8)));
    if source_row->>'kind'='stock' then stock_amount:=stock_amount+amount;
    else project_amount:=project_amount+amount; end if;
    seen_count:=seen_count+1;
  end loop;
  return jsonb_build_object('sources',catalog,'selected',result_rows,
    'stock_amount',stock_amount,'project_amount',project_amount,
    'gross_material_cost',stock_amount+project_amount,'bank_effect',0,
    'preview_only',true,'selection_count',seen_count,
    'stock_valuation',(select valuation_method from public.inventory_valuation_settings where id=true));
end
$$;
revoke all on function public.preview_manufactured_fixed_asset(jsonb) from public,anon,authenticated;
grant execute on function public.preview_manufactured_fixed_asset(jsonb) to authenticated;
comment on function public.preview_manufactured_fixed_asset(jsonb) is
  'Read-only, owner-gated manufacture source preview. Not a capitalization, inventory adjustment, depreciation or payment.';
commit;
