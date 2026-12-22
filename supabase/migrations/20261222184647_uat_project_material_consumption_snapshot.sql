CREATE OR REPLACE FUNCTION public.get_project_actual_cost_snapshot(target_project uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
  select case when auth.uid() is not null and private.project_can_view(target_project) and private.actual_cost_has_permission('project_actual_cost_view') then
    jsonb_build_object(
      'material_movements',coalesce((
      select jsonb_agg(to_jsonb(m) order by m.posted_at desc,m.id) from (
        select im.id,im.movement_number,im.movement_type,im.inventory_item_id,
          i.name item_name,i.sku,coalesce(c.unit,i.unit) unit,w.name warehouse_name,
          im.quantity_delta,im.unit_cost,im.value_delta,im.actual_cost_entry_id,
          im.reversed_movement_id,im.posted_at,im.reason
        from public.inventory_movements im
        join public.inventory_items i on i.id=im.inventory_item_id
        join public.inventory_warehouses w on w.id=im.warehouse_id
        left join public.inventory_movements original on original.id=im.reversed_movement_id and original.project_id=im.project_id
        left join public.project_actual_cost_entries c on c.id=coalesce(im.actual_cost_entry_id,original.actual_cost_entry_id) and c.project_id=target_project
        where im.project_id=target_project
          and im.movement_type in ('project_issue','project_issue_reversal')
      ) m
    ),'[]'::jsonb),
      'entries',coalesce((select jsonb_agg(to_jsonb(c) order by c.cost_date desc,c.created_at desc) from public.project_actual_cost_entries c where c.project_id=target_project),'[]'::jsonb),
      'approved_total',coalesce((select sum(c.amount) from public.project_actual_cost_entries c where c.project_id=target_project and c.status='approved'),0),
      'submitted_total',coalesce((select sum(c.amount) from public.project_actual_cost_entries c where c.project_id=target_project and c.status='submitted'),0),
      'by_category',coalesce((select jsonb_object_agg(x.cost_category,x.total) from (select cost_category,sum(amount) total from public.project_actual_cost_entries where project_id=target_project and status='approved' group by cost_category) x),'{}'::jsonb)
    ) else null end
$function$
;
