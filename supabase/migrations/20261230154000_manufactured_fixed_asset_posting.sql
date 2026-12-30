-- Manufactured fixed-asset capitalization; additive source type, no historical rewrite.
-- Current-stock consumption uses current business date and moving average.
begin;
alter table private.asset_capitalizations drop constraint asset_capitalizations_source_kind_check,
  add constraint asset_capitalizations_source_kind_check check(source_kind in ('purchase','opening','manufactured'));
alter table private.asset_capitalizations drop constraint asset_capitalizations_check2,
  add constraint asset_capitalizations_check2 check(
   (source_kind='opening' and purchase_order_id is null and supplier_id is null and recoverable_vat=0 and in_service_date is not null)
   or (source_kind='purchase' and opening_accumulated=0 and supplier_id is not null)
   or (source_kind='manufactured' and opening_accumulated=0 and recoverable_vat=0 and purchase_order_id is null
       and purchase_order_item_id is null and goods_receipt_id is null and goods_receipt_item_id is null
       and supplier_invoice_id is null and supplier_payment_id is null and supplier_id is null and payment_account_id is null
       and in_service_date is not null));
create table private.manufactured_asset_sources(
 id uuid primary key default gen_random_uuid(),
 capitalization_id uuid not null references private.asset_capitalizations(id) on delete restrict,
 source_key text not null,
 kind text not null check(kind in ('stock','project')),
 quantity numeric not null check(quantity>0 and quantity<'Infinity'::numeric),
 amount numeric(18,2) not null check(amount>0),
 original_movement_id uuid references public.inventory_movements(id) on delete restrict,
 original_cost_entry_id uuid references public.project_actual_cost_entries(id) on delete restrict,
 original_journal_id uuid references public.accounting_journal_entries(id) on delete restrict,
 stock_movement_id uuid unique references public.inventory_movements(id) deferrable initially deferred,
 adjustment_id uuid unique references public.project_actual_cost_entries(id) deferrable initially deferred,
 inventory_item_id uuid references public.inventory_items(id),
 warehouse_id uuid references public.inventory_warehouses(id),
 snapshot jsonb not null,
 created_by uuid not null,
 created_at timestamptz not null default now(),
 unique(capitalization_id,source_key),
 check((kind='stock' and stock_movement_id is not null and inventory_item_id is not null and warehouse_id is not null
       and original_movement_id is null and original_cost_entry_id is null and original_journal_id is null and adjustment_id is null)
    or (kind='project' and original_movement_id is not null and original_cost_entry_id is not null and original_journal_id is not null
       and adjustment_id is not null and stock_movement_id is null))
);
alter table private.manufactured_asset_sources enable row level security;
revoke all on private.manufactured_asset_sources from public,anon,authenticated;
create index manufactured_asset_source_movement_idx on private.manufactured_asset_sources(original_movement_id);
create index manufactured_asset_source_cost_idx on private.manufactured_asset_sources(original_cost_entry_id);
create index manufactured_asset_source_journal_idx on private.manufactured_asset_sources(original_journal_id);
alter table public.inventory_movements drop constraint inventory_movements_movement_type_check,
 add constraint inventory_movements_movement_type_check check(movement_type in ('receipt','project_issue','production_issue','production_receipt','receipt_reversal','project_issue_reversal','production_issue_reversal','adjustment_in','adjustment_out','transfer_in','transfer_out','production_return','waste_out','damage_out','opening_balance','sale_issue','sale_issue_reversal','rental_issue','rental_return','rental_cancellation','asset_manufacture_issue'));
alter table public.inventory_movements drop constraint inventory_movements_direction_check,
 add constraint inventory_movements_direction_check check(
 (movement_type in ('receipt','production_receipt','project_issue_reversal','production_issue_reversal','adjustment_in','transfer_in','production_return','opening_balance','sale_issue_reversal','rental_return','rental_cancellation') and quantity_delta>0)
 or (movement_type in ('project_issue','production_issue','receipt_reversal','adjustment_out','transfer_out','waste_out','damage_out','sale_issue','rental_issue','asset_manufacture_issue') and quantity_delta<0));
alter table public.project_actual_cost_entries drop constraint project_actual_cost_entries_quantity_check,
 add constraint project_actual_cost_entries_quantity_check check(
 (source_type<>'manufactured_asset_reclassification' and quantity>=0)
 or (source_type='manufactured_asset_reclassification' and quantity=-1 and status='approved' and cost_category='manual_adjustment'));

-- Only introduce the new movement kind into the existing FIFO layer bookkeeping.
CREATE OR REPLACE FUNCTION private.inventory_fifo_prepare_outbound_trigger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  activation_date date;
  method text;
  layer record;
  remaining_to_consume numeric;
  take_quantity numeric;
  total_value numeric:=0;
  allocations jsonb:='[]'::jsonb;
begin
  if new.movement_type not in ('production_issue','adjustment_out','transfer_out','waste_out','damage_out','sale_issue','rental_issue','asset_manufacture_issue') then
    return new;
  end if;
  if coalesce(new.metadata->>'fifo_layers_managed','false')='true' then return new; end if;
  select s.effective_from,s.valuation_method into activation_date,method
  from public.inventory_valuation_settings s where s.id=true;
  if activation_date is null or new.posted_at::date<activation_date then return new; end if;

  remaining_to_consume:=abs(new.quantity_delta);
  for layer in
    select * from public.inventory_fifo_layers
    where inventory_item_id=new.inventory_item_id and warehouse_id=new.warehouse_id
      and remaining_quantity>0
    order by received_at,id for update
  loop
    exit when remaining_to_consume<=0;
    take_quantity:=least(layer.remaining_quantity,remaining_to_consume);
    total_value:=total_value+round(take_quantity*layer.unit_cost,2);
    allocations:=allocations||jsonb_build_array(jsonb_build_object(
      'layer_id',layer.id,'quantity',take_quantity,'unit_cost',layer.unit_cost,
      'amount',round(take_quantity*layer.unit_cost,2)
    ));
    update public.inventory_fifo_layers
    set remaining_quantity=remaining_quantity-take_quantity where id=layer.id;
    remaining_to_consume:=remaining_to_consume-take_quantity;
  end loop;
  if remaining_to_consume>0.0001 then
    raise exception 'Inventory valuation layers are short; reconcile opening stock before outbound movement';
  end if;
  if method='fifo' then
    new.unit_cost:=round(total_value/abs(new.quantity_delta),8);
  end if;
  new.metadata:=coalesce(new.metadata,'{}'::jsonb)||jsonb_build_object('_fifo_layer_consumptions',allocations);
  return new;
end
$function$
;
CREATE OR REPLACE FUNCTION private.inventory_fifo_record_outbound_trigger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare allocation jsonb;
begin
  if new.movement_type not in ('production_issue','adjustment_out','transfer_out','waste_out','damage_out','sale_issue','rental_issue','asset_manufacture_issue') then
    return new;
  end if;
  for allocation in
    select * from jsonb_array_elements(coalesce(new.metadata->'_fifo_layer_consumptions','[]'::jsonb))
  loop
    insert into public.inventory_fifo_consumptions(
      issue_movement_id,layer_id,quantity,unit_cost,amount
    ) values(
      new.id,(allocation->>'layer_id')::uuid,(allocation->>'quantity')::numeric,
      (allocation->>'unit_cost')::numeric,(allocation->>'amount')::numeric
    );
  end loop;
  return new;
end
$function$
;
create function private.guard_manufactured_asset_movement() returns trigger
language plpgsql security definer set search_path='' as $$
begin
 if new.reversed_movement_id is not null and exists(select 1 from private.manufactured_asset_sources s
   where new.reversed_movement_id in (s.original_movement_id,s.stock_movement_id)) then
   raise exception 'Movement linked to a manufactured asset; dedicated correction required';
 end if;
 if new.movement_type='asset_manufacture_issue' and not exists(
   select 1 from private.manufactured_asset_sources s where s.stock_movement_id=new.id and s.kind='stock'
    and s.inventory_item_id=new.inventory_item_id and s.warehouse_id=new.warehouse_id
    and s.quantity=-new.quantity_delta and s.amount=round(-new.quantity_delta*new.unit_cost,2)
    and s.created_by=auth.uid() and new.posted_by=auth.uid()
    and new.project_id is null and new.production_order_id is null
    and coalesce(new.metadata->>'fifo_layers_managed','false')<>'true') then
    raise exception using errcode='42501', message='Manufactured asset stock issue requires linked source approval';
 end if;
 return new;
end $$;
revoke all on function private.guard_manufactured_asset_movement() from public,anon,authenticated;
create trigger aa_manufactured_asset_movement_guard before insert on public.inventory_movements
 for each row execute function private.guard_manufactured_asset_movement();
create function private.guard_manufactured_asset_cost() returns trigger
language plpgsql security definer set search_path='' as $$
begin
 if tg_op<>'INSERT' then
   if old.source_type='manufactured_asset_reclassification' or exists(
      select 1 from private.manufactured_asset_sources s where s.original_cost_entry_id=old.id
        or s.original_movement_id::text=old.metadata->>'inventory_issue_movement_id') then
     raise exception 'Cost source linked to manufactured asset; dedicated correction required';
   end if;
 end if;
 if tg_op<>'DELETE' then
   if new.source_type='manufactured_asset_reclassification' and (tg_op<>'INSERT' or not exists(
    select 1 from private.manufactured_asset_sources s where s.adjustment_id=new.id
      and s.id=new.source_id and s.created_by=auth.uid()
      and s.snapshot->>'project_id'=new.project_id::text and new.quantity=-1 and new.unit_cost=s.amount
      and new.status='approved' and new.cost_category='manual_adjustment')) then
      raise exception using errcode='42501',message='Asset reclassification requires linked source approval';
   end if;
   if new.source_type='manual_adjustment' and exists(select 1 from private.manufactured_asset_sources s
       where s.original_movement_id::text=new.metadata->>'inventory_issue_movement_id') then
       raise exception 'Correction affects a capitalized source; dedicated correction required';
   end if;
   return new;
 end if;
 return old;
end $$;
revoke all on function private.guard_manufactured_asset_cost() from public,anon,authenticated;
create trigger manufactured_asset_cost_guard before insert or update or delete on public.project_actual_cost_entries
 for each row execute function private.guard_manufactured_asset_cost();
create function private.guard_manufactured_asset_original_journal() returns trigger
language plpgsql security definer set search_path='' as $$
declare journal_id uuid;
begin
 if tg_table_name='accounting_journal_entries' then journal_id:=old.id;
 elsif tg_op='INSERT' then journal_id:=new.journal_entry_id;else journal_id:=old.journal_entry_id;end if;
 if exists(select 1 from private.manufactured_asset_sources s where s.original_journal_id=journal_id
   or (tg_table_name='accounting_journal_lines' and tg_op='UPDATE' and s.original_journal_id=(to_jsonb(new)->>'journal_entry_id')::uuid)) then
   raise exception 'Original source journal is protected by manufactured asset capitalization';
 end if;
 if tg_op='DELETE' then return old;end if; return new;
end $$;
revoke all on function private.guard_manufactured_asset_original_journal() from public,anon,authenticated;
create trigger manufactured_asset_original_journal_guard before update or delete on public.accounting_journal_entries
 for each row execute function private.guard_manufactured_asset_original_journal();
create trigger manufactured_asset_original_line_guard before insert or update or delete on public.accounting_journal_lines
 for each row execute function private.guard_manufactured_asset_original_journal();
CREATE OR REPLACE FUNCTION public.preview_manufactured_fixed_asset(selected_sources jsonb DEFAULT '[]'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
      j.entry_number as journal_reference, abs(m.quantity_delta)-used.quantity as available_quantity,
      round(e.amount+correction.amount-used.amount,2) as available_amount, e.cost_date as source_date,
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
      select coalesce(sum(u.quantity),0) quantity,coalesce(sum(u.amount),0) amount
      from private.manufactured_asset_sources u where u.original_movement_id=m.id
    ) used on true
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
      and e.amount+correction.amount>used.amount
      and abs(m.quantity_delta)>used.quantity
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
$function$
;
create function public.post_manufactured_fixed_asset(
  target_fixed_asset uuid, selected_sources jsonb, recognition_date date,
  expected_amount numeric, source_reference text, evidence_reference text, verified boolean
) returns uuid language plpgsql security definer set search_path='' as $$
declare
 f private.fixed_assets%rowtype;c private.asset_capitalizations%rowtype;
 req jsonb; preview jsonb; source_row jsonb; selection jsonb; key_value text;
 source_id uuid; movement_id uuid; item_id uuid; wh_id uuid; project_id_value uuid;
 qty numeric; amount numeric; total numeric; residual numeric; j uuid; cost_account uuid;
 credit_account uuid; source_entry uuid; source_journal uuid; lines jsonb:='[]'::jsonb;
 actor uuid:=auth.uid(); entry_date date:=recognition_date;
begin
 if actor is null or not public.is_current_profile_active() or public.current_identity_role() is distinct from 'owner'
   or not private.fixed_asset_post_allowed() then raise exception using errcode='42501',message='Owner posting permission required';end if;
 if verified is distinct from true or nullif(btrim(source_reference),'') is null or length(source_reference)>200
    or nullif(btrim(evidence_reference),'') is null or length(evidence_reference)>2000
    or entry_date is null or entry_date>current_date or expected_amount is null or expected_amount<=0
    or expected_amount::text in ('NaN','Infinity','-Infinity') or expected_amount<>round(expected_amount,2)
    or selected_sources is null or jsonb_typeof(selected_sources)<>'array'
    or jsonb_array_length(selected_sources) not between 1 and 100 then
    raise exception using errcode='22023',message='Verified source evidence, date, selection and amount required';
 end if;
 perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('manufactured_fixed_asset_post',0));
 f:=private.fixed_asset_recognition_lock(target_fixed_asset);
 req:=jsonb_build_object('sources',selected_sources,'date',entry_date,'amount',expected_amount,
   'reference',btrim(source_reference),'evidence',btrim(evidence_reference));
 select * into c from private.asset_capitalizations where fixed_asset_id=f.id;
 if found then
   if c.source_kind='manufactured' and c.request_payload=req then return c.id;end if;
   raise exception 'Asset already recognized';
 end if;
 if f.status<>'draft' then raise exception 'Prepared draft required';end if;
 perform private.accounting_assert_date_open(entry_date);
 -- Source locks are taken before recalculating the preview.
 for selection in select value from jsonb_array_elements(selected_sources) order by value->>'source_key' loop
   key_value:=selection->>'source_key';
   if key_value like 'stock:%' then
     if entry_date<>current_date then raise exception 'Stock capitalization must use current business date';end if;
     item_id:=split_part(key_value,':',2)::uuid;wh_id:=split_part(key_value,':',3)::uuid;
     perform 1 from public.inventory_balances where inventory_item_id=item_id and warehouse_id=wh_id for update;
     if not found then raise exception 'Stock balance not found';end if;
   elsif key_value like 'project:%' then
     movement_id:=split_part(key_value,':',2)::uuid;
     select actual_cost_entry_id into source_entry from public.inventory_movements where id=movement_id for update;
     if source_entry is null then raise exception 'Project issue not found';end if;
     perform 1 from public.project_actual_cost_entries where id=source_entry or metadata->>'original_actual_cost_entry_id'=source_entry::text for update;
     perform 1 from public.accounting_journal_entries a join public.accounting_source_links l on l.journal_entry_id=a.id
       where l.source_module='inventory' and l.source_event='project_inventory_issue_posted' and l.source_record_id=movement_id::text for update of a;
   else raise exception 'Unsupported capitalization source';end if;
 end loop;
 preview:=public.preview_manufactured_fixed_asset(selected_sources);
 total:=(preview->>'gross_material_cost')::numeric;
 if total<>expected_amount or total<=0 then raise exception 'Source value changed; recalculate before posting';end if;
 if exists(select 1 from jsonb_array_elements(preview->'selected') s where s->>'kind'='project' and (s->>'source_date')::date>entry_date) then
   raise exception 'Recognition date precedes source cost';
 end if;
 cost_account:=private.fixed_asset_snapshot_account(f,false);
 residual:=round(total*(f.profile_snapshot->>'residual_percent')::numeric/100,2);
 insert into private.asset_capitalizations(fixed_asset_id,source_kind,request_payload,source_reference,gross_cost,
   residual_amount,recognition_date,in_service_date,created_by,ready_by,ready_at)
 values(f.id,'manufactured',req,btrim(source_reference),total,residual,entry_date,entry_date,actor,actor,now()) returning * into c;
 lines:=jsonb_build_array(jsonb_build_object('account_id',cost_account,'debit',total,'credit',0,'description','أصل مصنع داخليًا'));
 for source_row in select value from jsonb_array_elements(preview->'selected') loop
   source_id:=gen_random_uuid(); movement_id:=gen_random_uuid();
   key_value:=source_row->>'source_key';qty:=(source_row->>'selected_quantity')::numeric;amount:=(source_row->>'selected_amount')::numeric;
   if source_row->>'kind'='stock' then
     item_id:=split_part(key_value,':',2)::uuid;wh_id:=split_part(key_value,':',3)::uuid;
     credit_account:=private.accounting_resolve_mapping('inventory','global','');
     insert into private.manufactured_asset_sources(id,capitalization_id,source_key,kind,quantity,amount,stock_movement_id,inventory_item_id,warehouse_id,snapshot,created_by)
     values(source_id,c.id,key_value,'stock',qty,amount,movement_id,item_id,wh_id,source_row,actor);
     insert into public.inventory_movements(id,movement_type,inventory_item_id,warehouse_id,quantity_delta,unit_cost,reason,posted_by,metadata)
     values(movement_id,'asset_manufacture_issue',item_id,wh_id,-qty,amount/qty,'رسملة أصل مصنع داخليًا',actor,jsonb_build_object('manufacture_source_id',source_id));
     if not exists(select 1 from public.inventory_movements m where m.id=movement_id and -m.value_delta=amount) then raise exception 'Stock value mismatch';end if;
     lines:=lines||jsonb_build_array(jsonb_build_object('account_id',credit_account,'debit',0,'credit',amount,'source_line_id',source_id::text,'description','خامات من المخزون'));
   else
     source_entry:=(source_row->>'actual_cost_entry_id')::uuid;source_journal:=(source_row->>'journal_id')::uuid;
     project_id_value:=(source_row->>'project_id')::uuid;credit_account:=(source_row->>'source_account_id')::uuid;
     if private.project_approved_actual_cost(project_id_value)<amount then raise exception 'Reclassification exceeds project actual cost';end if;
     insert into private.manufactured_asset_sources(id,capitalization_id,source_key,kind,quantity,amount,original_movement_id,original_cost_entry_id,original_journal_id,adjustment_id,snapshot,created_by)
     values(source_id,c.id,key_value,'project',qty,amount,(source_row->>'movement_id')::uuid,source_entry,source_journal,movement_id,source_row,actor);
     insert into public.project_actual_cost_entries(id,project_id,cost_category,source_type,source_id,source_line_reference,
        source_reference_key,description,quantity,unit,unit_cost,cost_date,status,submitted_by,submitted_at,approved_by,approved_at,created_by,updated_by,metadata)
     values(movement_id,project_id_value,'manual_adjustment','manufactured_asset_reclassification',source_id,'capitalization',
       'manufactured_asset:'||source_id::text,'إعادة تصنيف خامات إلى أصل مصنع',-1,'تسوية',amount,entry_date,'approved',
       actor,now(),actor,now(),actor,actor,jsonb_build_object('manufactured_asset_source_id',source_id,'original_cost_entry_id',source_entry));
     perform public.refresh_project_actual_cost(project_id_value);
     lines:=lines||jsonb_build_array(jsonb_build_object('account_id',credit_account,'debit',0,'credit',amount,'project_id',project_id_value,'source_line_id',source_id::text,'description','إعادة تصنيف تكلفة مشروع'));
   end if;
 end loop;
 j:=private.accounting_post_source_journal('fixed_assets','asset_manufacture_posted',c.id::text,entry_date,
   'رسملة أصل مصنع داخليًا',btrim(source_reference),null,lines,actor);
 update private.asset_capitalizations set recognition_journal_id=j where id=c.id;
 update private.fixed_assets set status='active' where id=f.id;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data)
 values('fixed_assets',f.id::text,'fixed_asset_manufactured_recognized',actor,jsonb_build_object('capitalization',c.id,'journal',j,'cost',total,'request',req));
 return c.id;
end $$;
revoke all on function public.post_manufactured_fixed_asset(uuid,jsonb,date,numeric,text,text,boolean) from public,anon,authenticated;
grant execute on function public.post_manufactured_fixed_asset(uuid,jsonb,date,numeric,text,text,boolean) to authenticated;
commit;