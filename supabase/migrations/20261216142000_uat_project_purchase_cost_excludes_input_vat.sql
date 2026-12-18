-- Input VAT is posted separately to vat_input. Project cost uses net after discount, in base currency.
-- No changes to existing invoices, costs, or accounting journals.
CREATE OR REPLACE FUNCTION public.approve_supplier_invoice_impl_20260907(payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  actor uuid:=auth.uid();
  inv public.supplier_invoices%rowtype;
  item jsonb;
  line_id uuid;
  entry jsonb;
  po public.purchase_orders%rowtype;
  po_item public.purchase_order_items%rowtype;
  received numeric;
  line_total_value numeric;
  base_line_total numeric;
  line_net_value numeric;
  base_project_cost numeric;
  qty_variance boolean:=false;
  price_variance boolean:=false;
  effective_base_currency text;
  effective_rate numeric;
  effective_rate_date date;
begin
  if not private.procurement_allowed('invoice') then raise exception 'Owner or manager role required'; end if;

  select * into po from public.purchase_orders where id=(payload->>'purchase_order_id')::uuid for update;
  if not found or po.status not in('fully_received','partially_received') then raise exception 'Received purchase order required'; end if;
  if po.project_id is not null then
    if not (private.actual_cost_has_permission('project_actual_cost_create') and private.actual_cost_has_permission('project_actual_cost_submit') and private.actual_cost_has_permission('project_actual_cost_approve')) then
      raise exception using errcode='42501',message='Project invoice approval requires project actual cost create, submit and approve permissions';
    end if;
    if not private.project_can_view(po.project_id) then raise exception using errcode='42501',message='Project invoice approval requires access to the assigned project'; end if;
  end if;

  effective_base_currency:=nullif(po.base_currency,'');
  effective_rate:=po.exchange_rate;
  effective_rate_date:=po.rate_date;
  if effective_base_currency is null or effective_rate is null or effective_rate_date is null then
    raise exception 'Purchase order currency contract is incomplete; repair metadata explicitly before invoice approval';
  end if;
  if effective_rate<=0 then raise exception 'A positive exchange rate is required before invoice approval'; end if;
  if po.currency=effective_base_currency and effective_rate<>1 then raise exception 'Exchange rate must equal 1 when document and base currencies match'; end if;

  insert into public.supplier_invoices(
    invoice_number,supplier_id,purchase_order_id,project_id,invoice_date,due_date,
    currency,base_currency,exchange_rate,rate_date,base_total_amount,status,notes,created_by
  ) values(
    payload->>'invoice_number',po.supplier_id,po.id,po.project_id,(payload->>'invoice_date')::date,
    nullif(payload->>'due_date','')::date,po.currency,effective_base_currency,effective_rate,effective_rate_date,
    0,'submitted',payload->>'notes',actor
  ) returning * into inv;

  for item in select * from jsonb_array_elements(coalesce(payload->'items','[]'::jsonb)) loop
    select * into po_item from public.purchase_order_items
    where id=(item->>'purchase_order_item_id')::uuid and purchase_order_id=po.id;
    if not found then raise exception 'Invoice line purchase order mismatch'; end if;

    select coalesce(sum(gri.accepted_quantity),0) into received
    from public.goods_receipt_items gri
    join public.goods_receipts gr on gr.id=gri.goods_receipt_id
    where gr.purchase_order_id=po.id and gr.status='confirmed' and gri.purchase_order_item_id=po_item.id;

    if (item->>'quantity')::numeric>received then qty_variance:=true; end if;
    if (item->>'unit_price')::numeric<>po_item.unit_price then price_variance:=true; end if;

    line_total_value:=round(
      ((item->>'quantity')::numeric*(item->>'unit_price')::numeric)
      -coalesce((item->>'discount_amount')::numeric,0)
      +coalesce((item->>'tax_amount')::numeric,0),2
    );
    if line_total_value<0 then raise exception 'Invoice line total cannot be negative'; end if;
    base_line_total:=round(line_total_value*effective_rate,2);
    line_net_value:=round((item->>'quantity')::numeric*(item->>'unit_price')::numeric-coalesce((item->>'discount_amount')::numeric,0),2);
    base_project_cost:=round(line_net_value*effective_rate,2);
    if line_net_value<0 then raise exception using errcode='23514',message='Supplier invoice net line amount cannot be negative'; end if;

    insert into public.supplier_invoice_lines(
      supplier_invoice_id,purchase_order_item_id,goods_receipt_item_id,description,quantity,unit_price,
      discount_amount,tax_amount,budget_item_id,milestone_id,cost_center_reference
    ) values(
      inv.id,po_item.id,nullif(item->>'goods_receipt_item_id','')::uuid,item->>'description',
      (item->>'quantity')::numeric,(item->>'unit_price')::numeric,
      coalesce((item->>'discount_amount')::numeric,0),coalesce((item->>'tax_amount')::numeric,0),
      coalesce(nullif(item->>'budget_item_id','')::uuid,po_item.budget_item_id),
      coalesce(nullif(item->>'milestone_id','')::uuid,po_item.milestone_id),
      coalesce(item->>'cost_center_reference',po_item.cost_center_reference)
    ) returning id into line_id;

    if po.project_id is not null and base_project_cost>0 then
      entry:=public.save_project_actual_cost(jsonb_build_object(
        'project_id',po.project_id,'cost_category','purchase_invoice','source_type','purchase_invoice_line',
        'source_id',line_id,'source_line_reference','main','source_revision',1,
        'source_reference_key','purchase_invoice_line:'||line_id::text||':main:1',
        'description',item->>'description','quantity',1,'unit','سطر فاتورة','unit_cost',base_project_cost,
        'cost_date',(payload->>'invoice_date')::date,
        'budget_item_id',coalesce(nullif(item->>'budget_item_id','')::uuid,po_item.budget_item_id),
        'milestone_id',coalesce(nullif(item->>'milestone_id','')::uuid,po_item.milestone_id),
        'metadata',jsonb_build_object(
          'supplier_invoice_id',inv.id,'po_item_id',po_item.id,'document_amount',line_net_value,
          'document_gross_amount',line_total_value,'document_input_tax',coalesce((item->>'tax_amount')::numeric,0),
          'document_currency',po.currency,'base_amount',base_project_cost,'base_gross_amount',base_line_total,'cost_basis','net_excluding_input_vat','base_currency',effective_base_currency,
          'exchange_rate',effective_rate,'rate_date',effective_rate_date
        )
      ));
      perform public.submit_project_actual_cost((entry->>'id')::uuid);
      perform public.approve_project_actual_cost((entry->>'id')::uuid);
      update public.supplier_invoice_lines set actual_cost_entry_id=(entry->>'id')::uuid where id=line_id;
    end if;
  end loop;

  if not exists(select 1 from public.supplier_invoice_lines where supplier_invoice_id=inv.id) then
    raise exception 'Invoice lines required';
  end if;

  update public.supplier_invoices s
  set subtotal=x.subtotal,
      discount_amount=x.discount_amount,
      tax_amount=x.tax_amount,
      total_amount=x.total_amount,
      base_total_amount=round(x.total_amount*effective_rate,2),
      status='approved',
      match_status=case
        when qty_variance and price_variance then 'both_variance'
        when qty_variance then 'quantity_variance'
        when price_variance then 'price_variance'
        else 'matched'
      end,
      approved_by=actor,approved_at=now(),updated_at=now()
  from(
    select coalesce(sum(quantity*unit_price),0) subtotal,
           coalesce(sum(discount_amount),0) discount_amount,
           coalesce(sum(tax_amount),0) tax_amount,
           coalesce(sum(line_total),0) total_amount
    from public.supplier_invoice_lines where supplier_invoice_id=inv.id
  ) x
  where s.id=inv.id
  returning s.* into inv;

  update public.purchase_orders set status='invoiced',updated_at=now() where id=po.id;
  return to_jsonb(inv);
end
$function$;

CREATE OR REPLACE FUNCTION public.prepare_purchase_line_project_costs(target_invoice_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  actor uuid:=auth.uid();
  invoice public.supplier_invoices%rowtype;
  line record;
  allocation record;
  line_base_amount numeric(18,2);
  total_allocated numeric(18,2);
  entry jsonb;
  results jsonb:='[]'::jsonb;
  created_count integer:=0;
begin
  if actor is null or public.current_identity_role() not in ('owner','manager','accountant') then
    raise exception 'Owner, manager, or accountant role required';
  end if;
  select * into invoice from public.supplier_invoices
  where id=target_invoice_id for update;
  if not found or invoice.status not in ('approved','paid') then
    raise exception 'Approved supplier invoice required';
  end if;

  for line in
    select sil.* from public.supplier_invoice_lines sil
    where sil.supplier_invoice_id=target_invoice_id order by sil.id
  loop
    if exists(select 1 from public.purchase_line_project_allocations a
      where a.supplier_invoice_line_id=line.id and a.actual_cost_entry_id is not null) then
      continue;
    end if;
    select coalesce(sum(a.allocated_amount),0) into total_allocated
    from public.purchase_line_project_allocations a where a.supplier_invoice_line_id=line.id;
    if total_allocated=0 then continue; end if;
    line_base_amount:=round(round(line.quantity*line.unit_price-coalesce(line.discount_amount,0),2)*invoice.exchange_rate,2);
    if round(total_allocated,2)<>line_base_amount then
      raise exception 'Project allocations must equal invoice line net amount excluding input VAT in base currency for line %',line.id;
    end if;

    for allocation in
      select a.* from public.purchase_line_project_allocations a
      where a.supplier_invoice_line_id=line.id order by a.id
    loop
      entry:=public.save_project_actual_cost(jsonb_build_object(
        'project_id',allocation.project_id,'cost_category','purchase_invoice',
        'source_type','purchase_invoice_allocation','source_id',line.id,
        'source_line_reference',allocation.id::text,'source_revision',1,
        'source_reference_key','purchase_invoice_allocation:'||allocation.id::text||':1',
        'description',line.description,'quantity',1,'unit','حصة فاتورة شراء',
        'unit_cost',allocation.allocated_amount,'cost_date',invoice.invoice_date,
        'budget_item_id',line.budget_item_id,'milestone_id',line.milestone_id,
        'metadata',jsonb_build_object('supplier_invoice_id',target_invoice_id,
          'invoice_line_id',line.id,'allocation_id',allocation.id,
          'exchange_rate',invoice.exchange_rate,'base_currency',invoice.base_currency,'cost_basis','net_excluding_input_vat')
      ));
      perform public.submit_project_actual_cost((entry->>'id')::uuid);
      update public.purchase_line_project_allocations
        set actual_cost_entry_id=(entry->>'id')::uuid,cost_posting_status='submitted'
        where id=allocation.id;
      results:=results||jsonb_build_array(entry);
      created_count:=created_count+1;
    end loop;
  end loop;
  return jsonb_build_object('invoice_id',target_invoice_id,'entries',results,'created_count',created_count);
end
$function$;

CREATE OR REPLACE FUNCTION public.save_purchase_invoice_project_allocations(target_invoice_id uuid, target_allocations jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  actor uuid:=auth.uid();
  invoice public.supplier_invoices%rowtype;
  source_po public.purchase_orders%rowtype;
  line record;
  item jsonb;
  allocation jsonb;
  project_id_value uuid;
  allocation_amount numeric(18,2);
  line_total_allocated numeric(18,2);
  allocation_id uuid;
  line_allocations jsonb;
  result jsonb;
begin
  if actor is null or public.current_identity_role() not in ('owner','manager','accountant') then
    raise exception 'Owner, manager, or accountant role required';
  end if;
  if coalesce(jsonb_typeof(target_allocations),'')<>'array' or coalesce(jsonb_array_length(target_allocations),0)=0 then
    raise exception 'Invoice line project allocations are required';
  end if;
  if (select count(*) from jsonb_array_elements(target_allocations)) <>
     (select count(distinct (value->>'purchase_order_item_id')::uuid) from jsonb_array_elements(target_allocations)) then
    raise exception 'Duplicate purchase order item allocation payload';
  end if;
  select * into invoice from public.supplier_invoices
  where id=target_invoice_id for update;
  if not found or invoice.status not in ('approved','paid') then
    raise exception 'Approved supplier invoice required';
  end if;
  select * into source_po from public.purchase_orders where id=invoice.purchase_order_id;
  if source_po.project_id is not null then
    raise exception 'Use the existing direct-project cost workflow for project purchase orders';
  end if;
  if exists(select 1 from public.purchase_line_project_allocations a
    join public.supplier_invoice_lines sil on sil.id=a.supplier_invoice_line_id
    where sil.supplier_invoice_id=target_invoice_id and a.actual_cost_entry_id is not null) then
    if (select count(*) from public.purchase_line_project_allocations a
        join public.supplier_invoice_lines sil on sil.id=a.supplier_invoice_line_id
        where sil.supplier_invoice_id=target_invoice_id) <>
       (select coalesce(sum(jsonb_array_length(value->'allocations')),0)
        from jsonb_array_elements(target_allocations))
       or exists(
         select 1 from jsonb_array_elements(target_allocations) payload_line
         cross join jsonb_array_elements(payload_line->'allocations') expected
         where not exists(
           select 1 from public.supplier_invoice_lines sil
           join public.purchase_line_project_allocations a on a.supplier_invoice_line_id=sil.id
           where sil.supplier_invoice_id=target_invoice_id
             and sil.purchase_order_item_id=(payload_line->>'purchase_order_item_id')::uuid
             and a.project_id=(expected->>'project_id')::uuid
             and a.allocated_amount=round((expected->>'allocated_amount')::numeric,2)
             and a.actual_cost_entry_id is not null
         )
       ) then
      raise exception 'Invoice already has different submitted project allocations; reverse them before changing amounts';
    end if;
    select coalesce(jsonb_agg(to_jsonb(cost_entry) order by cost_entry.id),'[]'::jsonb)
    into result
    from public.purchase_line_project_allocations a
    join public.supplier_invoice_lines sil on sil.id=a.supplier_invoice_line_id
    join public.project_actual_cost_entries cost_entry on cost_entry.id=a.actual_cost_entry_id
    where sil.supplier_invoice_id=target_invoice_id;
    return jsonb_build_object('invoice_id',target_invoice_id,'entries',result,
      'created_count',jsonb_array_length(result),'allocations_saved',true,'idempotent_replay',true);
  end if;
  delete from public.purchase_line_project_allocations a
  using public.supplier_invoice_lines sil
  where a.supplier_invoice_line_id=sil.id and sil.supplier_invoice_id=target_invoice_id;

  for line in
    select sil.* from public.supplier_invoice_lines sil
    where sil.supplier_invoice_id=target_invoice_id order by sil.id
  loop
    select value into item from jsonb_array_elements(target_allocations)
    where (value->>'purchase_order_item_id')::uuid=line.purchase_order_item_id
    limit 1;
    if item is null then
      raise exception 'Every invoice line must have a project allocation';
    end if;
    line_allocations:=item->'allocations';
    if jsonb_typeof(line_allocations) is distinct from 'array' then
      raise exception 'Invoice line project allocations must be an array';
    end if;
    if jsonb_array_length(line_allocations)=0 and round(round(line.quantity*line.unit_price-coalesce(line.discount_amount,0),2)*invoice.exchange_rate,2)<>0 then
      raise exception 'Every positive net invoice line must include at least one project';
    end if;
    line_total_allocated:=0;
    for allocation in select * from jsonb_array_elements(line_allocations)
    loop
      project_id_value:=(allocation->>'project_id')::uuid;
      allocation_amount:=round((allocation->>'allocated_amount')::numeric,2);
      if allocation_amount<=0 then raise exception 'Allocated project amounts must be positive'; end if;
      perform 1 from public.projects
      where id=project_id_value and lifecycle not in ('closed','cancelled') for update;
      if not found or not private.project_can_view(project_id_value) then
        raise exception 'Project is unavailable or access denied';
      end if;
      insert into public.purchase_line_project_allocations(
        supplier_invoice_line_id,project_id,allocation_method,allocation_value,allocated_amount,created_by
      ) values(
        line.id,project_id_value,'fixed_amount',allocation_amount,allocation_amount,actor
      ) returning id into allocation_id;
      line_total_allocated:=line_total_allocated+allocation_amount;
    end loop;
    if round(line_total_allocated,2)<>round(
      round(line.quantity*line.unit_price-coalesce(line.discount_amount,0),2)*invoice.exchange_rate,2
    ) then
      raise exception 'Project allocations must equal invoice line net amount excluding input VAT in base currency for PO item %',line.purchase_order_item_id;
    end if;
  end loop;

  result:=public.prepare_purchase_line_project_costs(target_invoice_id);
  return result||jsonb_build_object('allocations_saved',true);
end
$function$;
