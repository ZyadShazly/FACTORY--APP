begin;
-- Count gains sourced from already booked project costs, not a return or an unidentified gain.
create table private.inventory_count_project_batches(
 session_id uuid primary key references public.inventory_count_sessions(id) on delete restrict,
 request_payload jsonb not null, journal_id uuid unique references public.accounting_journal_entries(id),
 created_by uuid not null, created_at timestamptz not null default now()
);
create table private.inventory_count_project_sources(
 id uuid primary key default gen_random_uuid(),
 session_id uuid not null references private.inventory_count_project_batches(session_id) on delete restrict,
 original_movement_id uuid not null references public.inventory_movements(id),
 original_cost_entry_id uuid not null references public.project_actual_cost_entries(id),
 original_journal_id uuid not null references public.accounting_journal_entries(id),
 inventory_item_id uuid not null references public.inventory_items(id),
 warehouse_id uuid not null references public.inventory_warehouses(id),
 quantity numeric not null check(quantity>0 and quantity<'Infinity'::numeric),
 amount numeric(18,2) not null check(amount>0),
 stock_movement_id uuid not null unique references public.inventory_movements(id) deferrable initially deferred,
 adjustment_id uuid not null unique references public.project_actual_cost_entries(id) deferrable initially deferred,
 snapshot jsonb not null, created_by uuid not null,
 unique(session_id,original_movement_id)
);
alter table private.inventory_count_project_batches enable row level security;
alter table private.inventory_count_project_sources enable row level security;
revoke all on private.inventory_count_project_batches,private.inventory_count_project_sources from public,anon,authenticated;
create index inventory_count_project_sources_movement_idx on private.inventory_count_project_sources(original_movement_id);
create index inventory_count_project_sources_cost_idx on private.inventory_count_project_sources(original_cost_entry_id);
create index inventory_count_project_sources_journal_idx on private.inventory_count_project_sources(original_journal_id);
alter table public.inventory_movements drop constraint inventory_movements_movement_type_check,
 add constraint inventory_movements_movement_type_check check(movement_type in ('receipt','project_issue','production_issue','production_receipt','receipt_reversal','project_issue_reversal','production_issue_reversal','adjustment_in','adjustment_out','transfer_in','transfer_out','production_return','waste_out','damage_out','opening_balance','sale_issue','sale_issue_reversal','rental_issue','rental_return','rental_cancellation','asset_manufacture_issue','count_project_cost_in'));
alter table public.inventory_movements drop constraint inventory_movements_direction_check,
 add constraint inventory_movements_direction_check check(
 (movement_type in ('receipt','production_receipt','project_issue_reversal','production_issue_reversal','adjustment_in','transfer_in','production_return','opening_balance','sale_issue_reversal','rental_return','rental_cancellation','count_project_cost_in') and quantity_delta>0)
 or (movement_type in ('project_issue','production_issue','receipt_reversal','adjustment_out','transfer_out','waste_out','damage_out','sale_issue','rental_issue','asset_manufacture_issue') and quantity_delta<0));
alter table public.project_actual_cost_entries drop constraint project_actual_cost_entries_quantity_check,
 add constraint project_actual_cost_entries_quantity_check check(
 (source_type not in ('manufactured_asset_reclassification','inventory_count_reclassification') and quantity>=0)
 or (source_type in ('manufactured_asset_reclassification','inventory_count_reclassification') and quantity=-1 and status='approved' and cost_category='manual_adjustment'));
CREATE OR REPLACE FUNCTION private.inventory_fifo_receipt_layer_trigger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare activation_date date; source_movement uuid; source_layer record;
begin
  if new.movement_type not in ('receipt','production_receipt','adjustment_in','transfer_in','production_return','opening_balance','count_project_cost_in') then return new; end if;
  select s.effective_from into activation_date
  from public.inventory_valuation_settings s where s.id=true;
  if activation_date is null or new.posted_at::date < activation_date then return new; end if;

  if new.movement_type='transfer_in' then
    source_movement:=nullif(new.metadata->>'source_movement_id','')::uuid;
    if source_movement is null then
      raise exception 'Transfer-in movement is missing its source movement reference';
    end if;
    for source_layer in
      select c.quantity,l.id as original_layer_id,l.unit_cost,l.received_at,l.layer_type
      from public.inventory_fifo_consumptions c
      join public.inventory_fifo_layers l on l.id=c.layer_id
      where c.issue_movement_id=source_movement
      order by l.received_at,l.id
    loop
      insert into public.inventory_fifo_layers(
        inventory_item_id,warehouse_id,source_movement_id,source_key,layer_type,
        received_at,original_quantity,remaining_quantity,unit_cost
      ) values(
        new.inventory_item_id,new.warehouse_id,new.id,
        'transfer:'||new.id::text||':'||source_layer.original_layer_id::text,
        source_layer.layer_type,source_layer.received_at,source_layer.quantity,
        source_layer.quantity,source_layer.unit_cost
      ) on conflict(source_key) do nothing;
    end loop;
    return new;
  end if;

  insert into public.inventory_fifo_layers(
    inventory_item_id,warehouse_id,source_movement_id,source_key,layer_type,
    received_at,original_quantity,remaining_quantity,unit_cost
  ) values(
    new.inventory_item_id,new.warehouse_id,new.id,'movement:'||new.id::text,
    case when new.movement_type='opening_balance' then 'opening_balance' else 'receipt' end,
    new.posted_at,abs(new.quantity_delta),abs(new.quantity_delta),new.unit_cost
  ) on conflict(source_key) do nothing;
  return new;
end
$function$
;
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
      from (select quantity,amount,original_movement_id from private.manufactured_asset_sources
        union all select quantity,amount,original_movement_id from private.inventory_count_project_sources) u where u.original_movement_id=m.id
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

create function private.guard_inventory_count_project_movement() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new.reversed_movement_id is not null and exists(select 1 from private.inventory_count_project_sources s
   where new.reversed_movement_id in(s.original_movement_id,s.stock_movement_id)) then
   raise exception 'Movement protected by inventory count reclassification';
 end if;
 if new.movement_type='count_project_cost_in' and not exists(
  select 1 from private.inventory_count_project_sources s where s.stock_movement_id=new.id
    and s.inventory_item_id=new.inventory_item_id and s.warehouse_id=new.warehouse_id
    and s.quantity=new.quantity_delta and s.amount=round(new.quantity_delta*new.unit_cost,2)
    and s.created_by=auth.uid() and new.posted_by=auth.uid()
    and new.project_id is null and new.production_order_id is null
    and coalesce(new.metadata->>'fifo_layers_managed','false')<>'true') then
  raise exception using errcode='42501',message='Count reclassification requires approved source';
 end if;
 return new;
end $$;
revoke all on function private.guard_inventory_count_project_movement() from public,anon,authenticated;
create trigger aa_inventory_count_project_movement_guard before insert on public.inventory_movements for each row execute function private.guard_inventory_count_project_movement();
create function private.guard_inventory_count_project_cost() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if tg_op<>'INSERT' then
  if old.source_type='inventory_count_reclassification' or exists(select 1 from private.inventory_count_project_sources s where s.original_cost_entry_id=old.id or s.original_movement_id::text=old.metadata->>'inventory_issue_movement_id') then
    raise exception 'Cost protected by inventory count reclassification';
  end if;
 end if;
 if tg_op<>'DELETE' then
  if new.source_type='inventory_count_reclassification' and (tg_op<>'INSERT' or not exists(
    select 1 from private.inventory_count_project_sources s where s.adjustment_id=new.id and s.id=new.source_id
    and s.created_by=auth.uid() and s.snapshot->>'project_id'=new.project_id::text
    and new.quantity=-1 and new.unit_cost=s.amount and new.status='approved' and new.cost_category='manual_adjustment')) then
    raise exception using errcode='42501',message='Count cost reclassification requires approved source';
  end if;
  if new.source_type='manual_adjustment' and exists(select 1 from private.inventory_count_project_sources s where s.original_movement_id::text=new.metadata->>'inventory_issue_movement_id') then
    raise exception 'Correction affects count-reclassified source';
  end if;
  return new;
 end if;
 return old;
end $$;
revoke all on function private.guard_inventory_count_project_cost() from public,anon,authenticated;
create trigger inventory_count_project_cost_guard before insert or update or delete on public.project_actual_cost_entries for each row execute function private.guard_inventory_count_project_cost();
create function private.guard_inventory_count_project_journal() returns trigger language plpgsql security definer set search_path='' as $$
declare journal_id uuid; target_journal uuid;
begin
 if tg_table_name='accounting_journal_entries' then journal_id:=old.id;
 elsif tg_op='INSERT' then journal_id:=new.journal_entry_id;else journal_id:=old.journal_entry_id;end if;
 if tg_table_name='accounting_journal_lines' and tg_op='UPDATE' then target_journal:=new.journal_entry_id;end if;
 if exists(select 1 from private.inventory_count_project_sources s where s.original_journal_id in(journal_id,target_journal))
 or exists(select 1 from private.inventory_count_project_batches b where b.journal_id in(journal_id,target_journal)) then
  raise exception 'Journal protected by inventory count reclassification';
 end if;
 if tg_op='DELETE' then return old;end if;return new;
end $$;
revoke all on function private.guard_inventory_count_project_journal() from public,anon,authenticated;
create trigger inventory_count_project_journal_guard before update or delete on public.accounting_journal_entries for each row execute function private.guard_inventory_count_project_journal();
create trigger inventory_count_project_line_guard before insert or update or delete on public.accounting_journal_lines for each row execute function private.guard_inventory_count_project_journal();

create function public.post_inventory_count_project_reclassification(target_session uuid,selected_sources jsonb,expected_amount numeric,posting_reason text,verified boolean)
returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid:=auth.uid(); session_row public.inventory_count_sessions%rowtype;
 line record; sel jsonb; src jsonb; preview jsonb; req jsonb; old_batch private.inventory_count_project_batches%rowtype;
 movement_id uuid; source_entry uuid; source_id uuid; stock_id uuid; adjustment_id uuid; item_id uuid;
 project_id_value uuid; inventory_account uuid; j uuid; qty numeric; amount numeric; total numeric;
 current_qty numeric; selected_qty numeric; posted_count integer:=0;
 lines jsonb:='[]'::jsonb;
begin
 if actor is null or not public.is_current_profile_active() or public.current_identity_role() is distinct from 'owner'
  or not private.inventory_manage_allowed() or not private.fixed_asset_post_allowed() then
  raise exception using errcode='42501',message='Owner inventory and posting permission required';
 end if;
 if verified is distinct from true or nullif(btrim(posting_reason),'') is null or length(posting_reason)>2000
  or expected_amount is null or expected_amount<=0 or expected_amount::text in ('NaN','Infinity','-Infinity')
  or expected_amount<>round(expected_amount,2) or selected_sources is null or jsonb_typeof(selected_sources)<>'array'
  or jsonb_array_length(selected_sources) not between 1 and 100 then
  raise exception 'Verified count, source selection, amount and evidence required';
 end if;
 perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('manufactured_fixed_asset_post',0));
 select * into session_row from public.inventory_count_sessions where id=target_session for update;
 if not found then raise exception 'Inventory count session not found';end if;
 req:=jsonb_build_object('sources',selected_sources,'amount',expected_amount,'reason',btrim(posting_reason));
 select * into old_batch from private.inventory_count_project_batches where session_id=target_session;
 if found then
  if old_batch.request_payload=req and old_batch.journal_id is not null then return jsonb_build_object('session_id',target_session,'journal_id',old_batch.journal_id,'status','posted');end if;
  raise exception 'Count already reclassified';
 end if;
 if session_row.status not in ('draft','submitted') then raise exception 'Open count session required';end if;
 perform private.accounting_assert_date_open(current_date);
 if not exists(select 1 from public.inventory_valuation_settings v where v.id=true and v.effective_from<=current_date) then raise exception 'Active inventory valuation required';end if;
 if not exists(select 1 from public.inventory_count_lines l where l.session_id=target_session and l.variance_quantity>0)
 or exists(select 1 from public.inventory_count_lines l where l.session_id=target_session and l.variance_quantity<0) then
  raise exception 'Use a separate count session containing gains only';
 end if;
 -- Match and lock the same source records as asset manufacture, before repricing.
 for sel in select value from jsonb_array_elements(selected_sources) order by value->>'source_key' loop
  if coalesce(sel->>'source_key','') not like 'project:%' then raise exception 'Only existing project issue sources allowed';end if;
  movement_id:=split_part(sel->>'source_key',':',2)::uuid;
  select actual_cost_entry_id into source_entry from public.inventory_movements where id=movement_id for update;
  if source_entry is null then raise exception 'Project issue not found';end if;
  perform 1 from public.project_actual_cost_entries where id=source_entry or metadata->>'original_actual_cost_entry_id'=source_entry::text for update;
  perform 1 from public.accounting_journal_entries a join public.accounting_source_links l on l.journal_entry_id=a.id
   where l.source_module='inventory' and l.source_event='project_inventory_issue_posted' and l.source_record_id=movement_id::text for update of a;
 end loop;
 preview:=public.preview_manufactured_fixed_asset(selected_sources);
 total:=(preview->>'project_amount')::numeric;
 if total<>expected_amount or total<=0 then raise exception 'Source value changed; calculate again';end if;
 if exists(select 1 from jsonb_array_elements(preview->'selected') s where s->>'kind'<>'project' or (s->>'source_date')::date>current_date) then raise exception 'Invalid source date or type';end if;
 -- Ensure every selected quantity is a real positive count difference and all differences match.
 if exists(select 1 from jsonb_array_elements(preview->'selected') s join public.inventory_movements m on m.id=(s->>'movement_id')::uuid
   where not exists(select 1 from public.inventory_count_lines l where l.session_id=target_session and l.inventory_item_id=m.inventory_item_id and l.variance_quantity>0)) then raise exception 'Selected source does not match a count gain';end if;
 for line in select * from public.inventory_count_lines l where l.session_id=target_session order by l.inventory_item_id for update loop
  insert into public.inventory_balances(inventory_item_id,warehouse_id) values(line.inventory_item_id,session_row.warehouse_id) on conflict do nothing;
  select quantity_on_hand into current_qty from public.inventory_balances where inventory_item_id=line.inventory_item_id and warehouse_id=session_row.warehouse_id for update;
  if current_qty<>line.system_quantity then raise exception 'Stock changed; recount before posting';end if;
  select coalesce(sum((s->>'selected_quantity')::numeric),0) into selected_qty from jsonb_array_elements(preview->'selected') s
   join public.inventory_movements m on m.id=(s->>'movement_id')::uuid where m.inventory_item_id=line.inventory_item_id;
  if selected_qty<>line.variance_quantity then raise exception 'Source quantities must exactly match each count difference';end if;
 end loop;
 inventory_account:=private.accounting_resolve_mapping('inventory','global','');
 insert into private.inventory_count_project_batches(session_id,request_payload,created_by) values(target_session,req,actor);
 lines:=jsonb_build_array(jsonb_build_object('account_id',inventory_account,'debit',total,'credit',0,'description','تسوية جرد بتكلفة خامات محملة على المشاريع'));
 for src in select value from jsonb_array_elements(preview->'selected') loop
  source_id:=gen_random_uuid();stock_id:=gen_random_uuid();adjustment_id:=gen_random_uuid();movement_id:=(src->>'movement_id')::uuid;
  select inventory_item_id into item_id from public.inventory_movements where id=movement_id;
  qty:=(src->>'selected_quantity')::numeric;amount:=(src->>'selected_amount')::numeric;
  project_id_value:=(src->>'project_id')::uuid;
  if private.project_approved_actual_cost(project_id_value)<amount then raise exception 'Reclassification exceeds project actual cost';end if;
  insert into private.inventory_count_project_sources(id,session_id,original_movement_id,original_cost_entry_id,original_journal_id,inventory_item_id,warehouse_id,quantity,amount,stock_movement_id,adjustment_id,snapshot,created_by)
   values(source_id,target_session,movement_id,(src->>'actual_cost_entry_id')::uuid,(src->>'journal_id')::uuid,item_id,session_row.warehouse_id,qty,amount,stock_id,adjustment_id,src,actor);
  insert into public.inventory_movements(id,movement_type,inventory_item_id,warehouse_id,quantity_delta,unit_cost,reason,posted_by,metadata)
   values(stock_id,'count_project_cost_in',item_id,session_row.warehouse_id,qty,amount/qty,'تسوية جرد — إعادة تصنيف تكلفة خامات',actor,jsonb_build_object('count_project_source_id',source_id,'count_session_id',target_session));
  if not exists(select 1 from public.inventory_movements m where m.id=stock_id and m.value_delta=amount) then raise exception 'Stock value mismatch; choose quantities with exact rounding';end if;
  insert into public.project_actual_cost_entries(id,project_id,cost_category,source_type,source_id,source_line_reference,source_reference_key,description,quantity,unit,unit_cost,cost_date,status,submitted_by,submitted_at,approved_by,approved_at,created_by,updated_by,metadata)
   values(adjustment_id,project_id_value,'manual_adjustment','inventory_count_reclassification',source_id,'count_reclassification','inventory_count_project:'||source_id::text,'تسوية جرد — إعادة تصنيف تكلفة خامات',-1,'تسوية',amount,current_date,'approved',actor,now(),actor,now(),actor,actor,jsonb_build_object('count_project_source_id',source_id,'original_cost_entry_id',(src->>'actual_cost_entry_id')::uuid,'count_session_id',target_session));
  perform public.refresh_project_actual_cost(project_id_value);
  lines:=lines||jsonb_build_array(jsonb_build_object('account_id',(src->>'source_account_id')::uuid,'debit',0,'credit',amount,'project_id',project_id_value,'source_line_id',source_id::text,'description','إعادة تصنيف تكلفة خامات بالجرد'));
  posted_count:=posted_count+1;
 end loop;
 j:=private.accounting_post_source_journal('inventory','inventory_count_project_reclassification_posted',target_session::text,current_date,'تسوية جرد وإعادة تصنيف تكلفة خامات',btrim(posting_reason),null,lines,actor);
 update private.inventory_count_project_batches set journal_id=j where session_id=target_session;
 update public.inventory_count_sessions set status='posted',submitted_by=coalesce(submitted_by,actor),submitted_at=coalesce(submitted_at,now()),posted_by=actor,posted_at=now() where id=target_session;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data)
  values('inventory_count_sessions',target_session::text,'inventory_count_project_reclassification_posted',actor,jsonb_build_object('journal',j,'request',req,'amount',total));
 return jsonb_build_object('session_id',target_session,'journal_id',j,'status','posted','amount',total,'posted_lines',posted_count);
end $$;
revoke all on function public.post_inventory_count_project_reclassification(uuid,jsonb,numeric,text,boolean) from public,anon,authenticated;
grant execute on function public.post_inventory_count_project_reclassification(uuid,jsonb,numeric,text,boolean) to authenticated;
commit;