-- Consistent PR decision auditing; project invoice approval requires the independent cost permissions.
CREATE OR REPLACE FUNCTION public.decide_purchase_request(target_id uuid, approve boolean, reason text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  actor uuid:=auth.uid();
  role_name text:=public.current_identity_role();
  saved public.purchase_requests%rowtype;
  variances jsonb;
  previous jsonb;
begin
  if not private.procurement_allowed(case when approve then 'approve_request' else 'reject_request' end) then raise exception using errcode='42501',message='Procurement decision permission required'; end if;
  select * into saved from public.purchase_requests where id=target_id for update;
  if not found or saved.status<>'submitted' then raise exception 'Submitted request required'; end if;

  previous:=to_jsonb(saved);
  if approve then
    variances:=private.purchase_request_budget_variances(target_id);
    if jsonb_array_length(variances)>0 then
      if role_name<>'owner' then
        raise exception using errcode='23514',message='Purchase request exceeds the approved project budget; Owner override is required';
      end if;
      if btrim(coalesce(reason,''))='' then
        raise exception using errcode='23514',message='Owner override reason is required for an over-budget purchase request';
      end if;
      update public.purchase_requests
      set status='approved',approved_by=actor,approved_at=now(),rejection_reason=null,
          budget_override_reason=btrim(reason),budget_override_by=actor,budget_override_at=now(),updated_at=now()
      where id=target_id returning * into saved;
      insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata)
      values('purchase_requests',saved.id::text,'purchase_request_budget_override',actor,to_jsonb(saved),
             jsonb_build_object('reason',btrim(reason),'variances',variances,'policy','owner_break_glass'));
    else
      update public.purchase_requests
      set status='approved',approved_by=actor,approved_at=now(),rejection_reason=null,updated_at=now()
      where id=target_id returning * into saved;
    end if;
  else
    if btrim(coalesce(reason,''))='' then raise exception 'Rejection reason required'; end if;
    update public.purchase_requests set status='rejected',rejected_by=actor,rejected_at=now(),rejection_reason=reason,updated_at=now()
    where id=target_id returning * into saved;
  end if;
  insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data,metadata)
  values('purchase_requests',saved.id::text,case when approve then 'purchase_request_approved' else 'purchase_request_rejected' end,actor,previous,to_jsonb(saved),jsonb_build_object('source','procurement_workflow','actor_role',role_name,'reason',nullif(btrim(coalesce(reason,'')),''),'policy_version',(select version_no from private.procurement_policy_versions order by version_no desc limit 1)));
  return to_jsonb(saved)||jsonb_build_object('budget_variances',coalesce(variances,'[]'::jsonb));
end
$function$;

CREATE OR REPLACE FUNCTION public.approve_supplier_invoice(payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
DECLARE
  po_id uuid;
  invoice_no text;
  existing public.supplier_invoices%rowtype;
BEGIN
  IF not private.procurement_allowed('invoice') THEN
    RAISE EXCEPTION USING errcode='42501', message='Procurement invoice approval permission required';
  END IF;
  po_id := nullif(payload->>'purchase_order_id','')::uuid;
  invoice_no := btrim(coalesce(payload->>'invoice_number',''));
  IF po_id IS NULL THEN RAISE EXCEPTION USING errcode='22023', message='Purchase order is required'; END IF;
  IF invoice_no='' THEN RAISE EXCEPTION USING errcode='22023', message='Invoice number is required'; END IF;
  PERFORM 1 FROM public.purchase_orders WHERE id=po_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING errcode='P0002', message='Purchase order was not found'; END IF;
  SELECT * INTO existing FROM public.supplier_invoices
    WHERE purchase_order_id=po_id AND btrim(coalesce(invoice_number,''))=invoice_no
      AND status NOT IN ('cancelled','reversed','rejected')
    ORDER BY created_at DESC LIMIT 1;
  IF FOUND THEN RETURN to_jsonb(existing) || jsonb_build_object('idempotent_replay',true); END IF;
  IF EXISTS (SELECT 1 FROM public.purchase_orders WHERE id=po_id AND project_id IS NOT NULL)
     AND NOT (private.actual_cost_has_permission('project_actual_cost_create') AND private.actual_cost_has_permission('project_actual_cost_submit') AND private.actual_cost_has_permission('project_actual_cost_approve')) THEN
    RAISE EXCEPTION USING errcode='42501',message='Project invoice approval requires project actual cost create, submit and approve permissions';
  END IF;
  IF EXISTS (SELECT 1 FROM public.purchase_orders WHERE id=po_id AND project_id IS NOT NULL AND NOT private.project_can_view(project_id)) THEN
    RAISE EXCEPTION USING errcode='42501',message='Project invoice approval requires access to the assigned project';
  END IF;
  RETURN public.approve_supplier_invoice_impl_20260907(payload);
END
$function$;
