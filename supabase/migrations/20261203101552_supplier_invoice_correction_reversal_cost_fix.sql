-- Preserve corrected moving-average cost when a later project issue or receipt is reversed.
begin;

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
