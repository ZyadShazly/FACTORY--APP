begin;
CREATE OR REPLACE FUNCTION public.release_production_order(target_order uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare actor uuid:=auth.uid(); saved public.production_orders%rowtype;
begin
  if not private.production_action_allowed('production_release') then
    raise exception using errcode='42501',message='Production release access required';
  end if;
  if not exists(
    select 1 from public.production_material_requirements
    where production_order_id=target_order
  ) then raise exception 'At least one material requirement is required'; end if;
  if exists(select 1 from public.production_orders where id=target_order and status='planned' and project_id is null) then
    perform 1 from public.production_orders where id=target_order for update;
    if not exists(select 1 from private.production_loss_policies where order_id=target_order) then raise exception 'اعتمد نسبة هالك المنتج التام قبل إصدار الأمر (يمكن اعتماد صفر).'; end if;
  end if;
  update public.production_orders
  set status='released',released_at=coalesce(released_at,now()),released_by=coalesce(released_by,actor)
  where id=target_order and status='planned'
  returning * into saved;
  if not found then raise exception 'Planned production order required'; end if;
  insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata)
  values(
    'production_orders',saved.id::text,'production_order_released',actor,
    to_jsonb(saved),jsonb_build_object(
      'production_mode',case when saved.project_id is null then 'stock' else 'project' end
    )
  );
  return to_jsonb(saved);
end $function$;
commit;