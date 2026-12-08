CREATE OR REPLACE FUNCTION public.approve_fixed_asset_depreciation(target_run uuid, reason text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r private.fixed_asset_depreciation_runs%rowtype;q private.fixed_asset_depreciation_runs%rowtype;why text:=btrim(reason);
begin
 if not private.fixed_asset_post_allowed() then raise exception using errcode='42501',message='Fixed asset posting permission required';end if;
 if why is null or length(regexp_replace(why,'[[:space:]]','','g'))<10 or length(why)>2000 then raise exception using errcode='22023',message='Decision reason requires 10 non-whitespace characters';end if;
 perform private.fa_depreciation_lock();select * into strict r from private.fixed_asset_depreciation_runs where id=target_run for update;
 if r.created_by=auth.uid() then raise exception using errcode='42501',message='Preparer cannot approve own depreciation run';end if;
 if r.status in ('approved','posted') and r.approved_by=auth.uid() and r.approval_reason=why then return r.id;end if;
 if r.status<>'draft' then raise exception using errcode='23514',message='Draft depreciation run required';end if;
 perform private.fa_assert_run_current(r);
 update private.fixed_asset_depreciation_runs set status='approved',approved_by=auth.uid(),approved_at=now(),approval_reason=why where id=r.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_asset_depreciation_runs',r.id::text,'fixed_asset_depreciation_approved',auth.uid(),to_jsonb(r),to_jsonb(q));return r.id;
end $function$;

CREATE OR REPLACE FUNCTION public.cancel_asset_maintenance(target_id uuid, reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  actor uuid := auth.uid();
  saved public.asset_maintenance_orders%rowtype;
  asset_row public.assets%rowtype;
begin
  if actor is null or not public.has_permission('assets_manage') then
    raise exception 'assets_manage permission required' using errcode = '42501';
  end if;
  if length(regexp_replace(coalesce(reason,''),'[[:space:]]','','g'))<10 or length(btrim(reason))>2000 then raise exception using errcode='22023',message='Decision reason requires 10 non-whitespace characters';end if;
  select * into saved from public.asset_maintenance_orders where id = target_id for update;
  if not found then raise exception 'Maintenance order not found'; end if;
  if saved.status <> 'open' then raise exception 'Only an open maintenance order may be cancelled'; end if;
  select * into asset_row from public.assets where id = saved.asset_id for update;
  if asset_row.operational_status <> 'under_maintenance' or asset_row.available_quantity <> 0 or asset_row.assigned_quantity <> 0 then
    raise exception 'Asset maintenance balance or state is inconsistent';
  end if;
  update public.asset_maintenance_orders set status = 'cancelled', cancellation_reason = btrim(reason),
    cancelled_at = now(), cancelled_by = actor, updated_at = now()
  where id = target_id returning * into saved;
  insert into public.asset_movements(asset_id, movement_type, quantity, available_delta, reason, metadata, actor_id)
  values(asset_row.id, 'reversed', asset_row.total_quantity, asset_row.total_quantity, btrim(reason),
    jsonb_build_object('maintenance_order_id', saved.id, 'maintenance_code', saved.maintenance_code, 'reverses', 'maintenance_started'), actor);
  perform set_config('app.asset_maintenance_rpc', 'on', true);
  update public.assets set operational_status = saved.previous_operational_status, updated_at = now(), updated_by = actor where id = asset_row.id;
  return jsonb_build_object('ok', true, 'maintenance', to_jsonb(saved));
end
$function$;

CREATE OR REPLACE FUNCTION public.cancel_depreciation_policy_request(target_request uuid, reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r private.depreciation_policy_requests%rowtype;q private.depreciation_policy_requests%rowtype;why text:=btrim(reason);
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 if why is null or length(regexp_replace(why,'[[:space:]]','','g'))<10 or length(why)>2000 then raise exception using errcode='22023',message='Decision reason requires 10 non-whitespace characters';end if;
 select * into r from private.depreciation_policy_requests where id=target_request for update;if not found then raise exception 'Policy request not found';end if;
 if r.requested_by<>auth.uid() and not private.depreciation_policy_review_allowed() then raise exception using errcode='42501',message='Policy cancellation permission required';end if;
 if r.status='cancelled' then return;end if;
 if r.applied_at is not null or r.status not in ('pending','approved') then raise exception using errcode='23514',message='Applied or rejected policy request cannot be cancelled';end if;
 update private.depreciation_policy_requests set status='cancelled',cancelled_by=auth.uid(),cancelled_at=now(),cancellation_reason=why where id=r.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('depreciation_policy_requests',r.id::text,'depreciation_policy_cancelled',auth.uid(),to_jsonb(r),to_jsonb(q));
end $function$;

CREATE OR REPLACE FUNCTION public.cancel_fixed_asset_depreciation(target_run uuid, reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r private.fixed_asset_depreciation_runs%rowtype;q private.fixed_asset_depreciation_runs%rowtype;why text:=btrim(reason);
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 if why is null or length(regexp_replace(why,'[[:space:]]','','g'))<10 or length(why)>2000 then raise exception using errcode='22023',message='Decision reason requires 10 non-whitespace characters';end if;
 perform private.fa_depreciation_lock();select * into strict r from private.fixed_asset_depreciation_runs where id=target_run for update;
 if r.status='cancelled' then return;end if;
 if r.status='posted' then raise exception using errcode='23514',message='Posted depreciation is protected; dedicated correction required';end if;
 if not private.fixed_asset_post_allowed() and (r.created_by<>auth.uid() or r.status<>'draft') then raise exception using errcode='42501',message='Depreciation cancellation permission required';end if;
 update private.fixed_asset_depreciation_runs set status='cancelled',cancelled_by=auth.uid(),cancelled_at=now(),cancellation_reason=why where id=r.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_asset_depreciation_runs',r.id::text,'fixed_asset_depreciation_cancelled',auth.uid(),to_jsonb(r),to_jsonb(q));
end $function$;

CREATE OR REPLACE FUNCTION public.cancel_fixed_asset_estimate(target_revision uuid, reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r private.fixed_asset_estimate_revisions%rowtype;q private.fixed_asset_estimate_revisions%rowtype;why text:=btrim(reason);
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 if why is null or length(regexp_replace(why,'[[:space:]]','','g'))<10 or length(why)>2000 then raise exception using errcode='22023',message='Decision reason requires 10 non-whitespace characters';end if;
 perform private.fa_depreciation_lock();select * into strict r from private.fixed_asset_estimate_revisions where id=target_revision for update;
 if r.status='cancelled' then return;end if;
 if r.status not in ('pending','approved') or (r.status='approved' and r.effective_month<=current_date) then raise exception using errcode='23514',message='Effective or rejected estimate cannot be cancelled';end if;
 if not private.fixed_asset_post_allowed() and (r.requested_by<>auth.uid() or r.status<>'pending') then raise exception using errcode='42501',message='Estimate cancellation permission required';end if;
 update private.fixed_asset_estimate_revisions set status='cancelled',cancelled_by=auth.uid(),cancelled_at=now(),cancellation_reason=why where id=r.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_asset_estimate_revisions',r.id::text,'fixed_asset_estimate_cancelled',auth.uid(),to_jsonb(r),to_jsonb(q));
end $function$;

CREATE OR REPLACE FUNCTION public.cancel_fixed_asset_lifecycle(target_event uuid, reason text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r private.fixed_asset_lifecycle_events%rowtype;q private.fixed_asset_lifecycle_events%rowtype;why text:=btrim(reason);
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 if why is null or length(regexp_replace(why,'[[:space:]]','','g'))<10 or length(why)>2000 then raise exception using errcode='22023',message='Decision reason requires 10 non-whitespace characters';end if;
 perform private.fa_depreciation_lock();select * into strict r from private.fixed_asset_lifecycle_events where id=target_event for update;
 if r.status='cancelled' and r.cancelled_by=auth.uid() and r.cancellation_reason=why then return r.id;end if;
 if r.status not in ('pending','approved') or (not private.fixed_asset_post_allowed() and (r.status<>'pending' or r.requested_by<>auth.uid())) then raise exception using errcode='23514',message='Only unposted lifecycle requests may be cancelled by authorized users';end if;
 update private.fixed_asset_lifecycle_events set status='cancelled',cancelled_by=auth.uid(),cancelled_at=now(),cancellation_reason=why where id=r.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_asset_lifecycle_events',r.id::text,'fixed_asset_lifecycle_cancelled',auth.uid(),to_jsonb(r),to_jsonb(q));return r.id;
end $function$;

CREATE OR REPLACE FUNCTION public.complete_asset_maintenance(target_id uuid, payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  actor uuid := auth.uid();
  saved public.asset_maintenance_orders%rowtype;
  asset_row public.assets%rowtype;
  result_status text := payload->>'outcome_status';
  cost numeric;
begin
  if actor is null or not public.has_permission('assets_manage') then
    raise exception 'assets_manage permission required' using errcode = '42501';
  end if;
  if result_status not in ('working', 'needs_maintenance', 'damaged') then raise exception 'Valid maintenance outcome is required'; end if;
  if nullif(btrim(payload->>'actual_cost'),'') is null then raise exception using errcode='22023',message='Actual maintenance cost must be entered explicitly';end if;
  if btrim(payload->>'actual_cost') !~ '^[0-9]+(\.[0-9]{1,2})?$' then raise exception using errcode='22023',message='Actual maintenance cost must be a nonnegative currency amount';end if;
  cost:=(payload->>'actual_cost')::numeric;
  if cost>=10000000000000000 then raise exception using errcode='22023',message='Actual maintenance cost exceeds allowed amount';end if;
  select * into saved from public.asset_maintenance_orders where id = target_id for update;
  if not found then raise exception 'Maintenance order not found'; end if;
  if saved.status <> 'open' then raise exception 'Only an open maintenance order may be completed'; end if;
  select * into asset_row from public.assets where id = saved.asset_id for update;
  if asset_row.operational_status <> 'under_maintenance' or asset_row.available_quantity <> 0 or asset_row.assigned_quantity <> 0 then
    raise exception 'Asset maintenance balance or state is inconsistent';
  end if;
  update public.asset_maintenance_orders set
    status = 'completed', actual_cost = cost, outcome_status = result_status,
    completion_notes = nullif(btrim(payload->>'completion_notes'), ''),
    completed_at = now(), completed_by = actor, updated_at = now()
  where id = target_id returning * into saved;
  insert into public.asset_movements(asset_id, movement_type, quantity, available_delta, reason, metadata, actor_id)
  values(asset_row.id, 'maintenance_completed', asset_row.total_quantity, asset_row.total_quantity,
    coalesce(saved.completion_notes, 'Maintenance completed'),
    jsonb_build_object('maintenance_order_id', saved.id, 'maintenance_code', saved.maintenance_code, 'actual_cost', cost, 'outcome_status', result_status), actor);
  perform set_config('app.asset_maintenance_rpc', 'on', true);
  update public.assets set operational_status = result_status, updated_at = now(), updated_by = actor where id = asset_row.id;
  return jsonb_build_object('ok', true, 'maintenance', to_jsonb(saved));
end
$function$;

CREATE OR REPLACE FUNCTION public.prepare_fixed_asset_depreciation(target_month date, expected_fingerprint text, command_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r private.fixed_asset_depreciation_runs%rowtype; calc jsonb;
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 if command_id is null or expected_fingerprint is null then raise exception using errcode='22023',message='Preview identity required';end if;
 perform private.fa_depreciation_lock();
 select * into r from private.fixed_asset_depreciation_runs q where q.command_id=prepare_fixed_asset_depreciation.command_id;
 if found then if r.created_by=auth.uid() and r.period_month=target_month and r.fingerprint=expected_fingerprint then if r.status='cancelled' then raise exception using errcode='23514',message='Cancelled depreciation command; refresh preview and save again';end if;return r.id;end if;raise exception using errcode='23514',message='Depreciation command already used';end if;
 if exists(select 1 from private.fixed_asset_depreciation_runs where period_month=target_month and status<>'cancelled') then raise exception using errcode='23514',message='Existing depreciation run for month; review or cancel it';end if;
 calc:=private.fa_calculate_depreciation_month(target_month);perform private.fa_assert_month_open(target_month);
 if calc->>'fingerprint'<>expected_fingerprint then raise exception using errcode='23514',message='Depreciation preview changed; refresh before saving';end if;
 if (calc->>'asset_count')::integer=0 then raise exception using errcode='23514',message='No eligible depreciable assets';end if;
 if exists(select 1 from jsonb_array_elements(calc->'rows') v where not (v->>'charge_configured')::boolean) then raise exception using errcode='23514',message='Configure depreciation charge destination for every eligible asset before saving';end if;
 insert into private.fixed_asset_depreciation_runs(command_id,period_month,period_end,fingerprint,asset_count,total_amount,created_by) values(command_id,target_month,(calc->>'period_end')::date,expected_fingerprint,(calc->>'asset_count')::integer,(calc->>'total_amount')::numeric,auth.uid()) returning * into r;
 insert into private.fixed_asset_depreciation_lines(run_id,fixed_asset_id,estimate_revision_id,expense_account_id,accumulated_account_id,amount,opening_nbv,closing_nbv,residual_amount,detail)
 select r.id,(v->>'fixed_asset_id')::uuid,(v->>'estimate_revision_id')::uuid,(v->>'expense_account_id')::uuid,(v->>'accumulated_account_id')::uuid,(v->>'amount')::numeric,(v->>'opening_nbv')::numeric,(v->>'closing_nbv')::numeric,(v->>'residual_amount')::numeric,v from jsonb_array_elements(calc->'rows') v;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('fixed_asset_depreciation_runs',r.id::text,'fixed_asset_depreciation_prepared',auth.uid(),to_jsonb(r));return r.id;
end $function$;

CREATE OR REPLACE FUNCTION public.review_depreciation_policy_request(target_request uuid, approve boolean, review_reason text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r private.depreciation_policy_requests%rowtype;q private.depreciation_policy_requests%rowtype;c private.fixed_asset_categories%rowtype;b private.depreciation_profiles%rowtype;p private.depreciation_profiles%rowtype;why text:=btrim(review_reason);cat_id uuid;
begin
 if not private.depreciation_policy_review_allowed() then raise exception using errcode='42501',message='Depreciation policy review permission required';end if;
 if approve is null or why is null or length(regexp_replace(why,'[[:space:]]','','g'))<10 or length(why)>2000 then raise exception using errcode='22023',message='Decision reason requires 10 non-whitespace characters';end if;
 select category_id into cat_id from private.depreciation_policy_requests where id=target_request;if not found then raise exception 'Policy request not found';end if;
 select * into c from private.fixed_asset_categories where id=cat_id for update;
 select * into r from private.depreciation_policy_requests where id=target_request for update;
 if r.requested_by=auth.uid() then raise exception using errcode='42501',message='Requester cannot approve or reject own depreciation request';end if;
 if r.status<>'pending' then
 if r.decided_by=auth.uid() and r.status=(case when approve then 'approved' else 'rejected' end) and r.decision_reason=why then return r.id;end if;
 raise exception using errcode='23514',message='Policy request is no longer pending';end if;
 if approve then
 if r.baseline_profile_id<>c.default_profile_id or r.baseline_category_updated_at<>c.updated_at then raise exception using errcode='23514',message='Category policy changed; submit a new request';end if;
 select * into b from private.depreciation_profiles where id=c.default_profile_id for share;
 select * into p from private.depreciation_profiles where id=r.requested_profile_id for share;
 perform private.fixed_asset_validate_category(c,b);perform private.fixed_asset_validate_category(c,p);
 if p.method=b.method then raise exception using errcode='23514',message='Method exception is no longer required';end if;
 end if;
 update private.depreciation_policy_requests set status=case when approve then 'approved' else 'rejected' end,decided_by=auth.uid(),decided_at=now(),decision_reason=why where id=r.id;
 if approve and r.request_kind='category_change' then
 update private.fixed_asset_categories set default_profile_id=r.requested_profile_id,updated_at=now() where id=c.id;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data,metadata) values('fixed_asset_categories',c.id::text,'depreciation_category_method_changed',auth.uid(),to_jsonb(c),(select to_jsonb(x) from private.fixed_asset_categories x where x.id=c.id),jsonb_build_object('request_id',r.id,'scope','new_preparations_only'));
 end if;
 select * into q from private.depreciation_policy_requests where id=r.id;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('depreciation_policy_requests',r.id::text,'depreciation_policy_reviewed',auth.uid(),to_jsonb(r),to_jsonb(q));
 return q.id;
end $function$;

CREATE OR REPLACE FUNCTION public.review_fixed_asset_estimate(target_revision uuid, approve boolean, reason text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r private.fixed_asset_estimate_revisions%rowtype;q private.fixed_asset_estimate_revisions%rowtype;f private.fixed_assets%rowtype;cat private.fixed_asset_categories%rowtype;why text:=btrim(reason);
begin
 if not private.fixed_asset_post_allowed() then raise exception using errcode='42501',message='Fixed asset posting permission required';end if;
 if approve is null or why is null or length(regexp_replace(why,'[[:space:]]','','g'))<10 or length(why)>2000 then raise exception using errcode='22023',message='Decision reason requires 10 non-whitespace characters';end if;
 perform private.fa_depreciation_lock();select * into strict r from private.fixed_asset_estimate_revisions where id=target_revision for update;
 if r.requested_by=auth.uid() then raise exception using errcode='42501',message='Requester cannot review own estimate';end if;
 if r.status=(case when approve then 'approved' else 'rejected' end) and r.decided_by=auth.uid() and r.decision_reason=why then return r.id;end if;
 if r.status<>'pending' then raise exception using errcode='23514',message='Pending estimate revision required';end if;
 if approve then
 select * into strict f from private.fixed_assets where id=r.fixed_asset_id;
 select * into strict cat from private.fixed_asset_categories where id=f.category_id for share;
 if f.status<>'active' or r.effective_month<=current_date or cat.updated_at is distinct from (r.category_policy_snapshot->>'updated_at')::timestamptz then raise exception using errcode='23514',message='Estimate is stale or effective date passed; submit new request';end if;
 if exists(select 1 from private.fixed_asset_depreciation_runs where status='posted' and period_month>=r.effective_month) then raise exception using errcode='23514',message='Estimate cannot change posted depreciation';end if;
 end if;
 update private.fixed_asset_estimate_revisions set status=case when approve then 'approved' else 'rejected' end,decided_by=auth.uid(),decided_at=now(),decision_reason=why where id=r.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_asset_estimate_revisions',r.id::text,'fixed_asset_estimate_reviewed',auth.uid(),to_jsonb(r),to_jsonb(q));return r.id;
end $function$;

CREATE OR REPLACE FUNCTION public.review_fixed_asset_lifecycle(target_event uuid, approve boolean, reason text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r private.fixed_asset_lifecycle_events%rowtype;q private.fixed_asset_lifecycle_events%rowtype;why text:=btrim(reason);
begin
 if not private.fixed_asset_post_allowed() then raise exception using errcode='42501',message='Fixed asset posting permission required';end if;
 if approve is null or why is null or length(regexp_replace(why,'[[:space:]]','','g'))<10 or length(why)>2000 then raise exception using errcode='22023',message='Decision reason requires 10 non-whitespace characters';end if;
 perform private.fa_depreciation_lock();select * into strict r from private.fixed_asset_lifecycle_events where id=target_event for update;
 if r.requested_by=auth.uid() then raise exception using errcode='42501',message='Requester cannot review own lifecycle event';end if;
 if r.status=(case when approve then 'approved' else 'rejected' end) and r.decided_by=auth.uid() and r.decision_reason=why then return r.id;end if;
 if r.status<>'pending' then raise exception using errcode='23514',message='Pending lifecycle event required';end if;
 if approve and r.snapshot<>private.fa_lifecycle_plan(r.fixed_asset_id,r.event_kind,r.entry_date,r.amount,r.vat,r.cash_account_id,r.maintenance_order_id,r.reference) then raise exception using errcode='23514',message='Lifecycle request is stale; cancel and reprepare';end if;
 update private.fixed_asset_lifecycle_events set status=case when approve then 'approved' else 'rejected' end,decided_by=auth.uid(),decided_at=now(),decision_reason=why where id=r.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_asset_lifecycle_events',r.id::text,'fixed_asset_lifecycle_reviewed',auth.uid(),to_jsonb(r),to_jsonb(q));return r.id;
end $function$;