-- HISTORICAL UAT CHANGE RECORD ONLY. Do not automatically execute or replay.
-- This is not in the automatic migrations directory. Review individual differences,
-- migration history, privileges and recovery procedure before adapting for production.
-- Never deploy the UAT-only frontend configuration to production.

-- Applied UAT migration 20261206143750 uat_align_purchase_request_and_profile_schema
-- UAT-only additive schema alignment; no application rows are modified.
SET LOCAL lock_timeout = '5s';
DO $guard$
BEGIN
  IF EXISTS (SELECT 1 FROM public.profiles WHERE permissions IS NULL) THEN
    RAISE EXCEPTION 'Unexpected null permissions: review data before changing constraints';
  END IF;
END
$guard$;
ALTER TABLE public.purchase_requests
  ADD COLUMN IF NOT EXISTS completed_at timestamptz,
  ADD COLUMN IF NOT EXISTS converted_at timestamptz;
ALTER TABLE public.profiles
  ALTER COLUMN permissions SET DEFAULT '{}'::jsonb,
  ALTER COLUMN permissions SET NOT NULL;

-- Applied UAT migration 20261206144600 uat_restore_administrative_hierarchy_and_profile_scope
SET LOCAL lock_timeout='5s';
create or replace function public.enforce_administrative_hierarchy()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  actor_role text := public.current_identity_role();
  denial_reason constant text := 'لا يمكن لمدير النظام إدارة مدير نظام آخر.';
  requested jsonb := case when tg_op = 'DELETE' then null else to_jsonb(new) end;
  event_action text := case
    when tg_op = 'DELETE' then 'profile_delete_attempt'
    when new.role is distinct from old.role then 'role_change_attempt'
    else 'privilege_change_attempt'
  end;
begin
  if actor_role <> 'manager' then
    if tg_op = 'DELETE' then return old; end if;
    return new;
  end if;

  if old.role not in ('owner', 'manager')
     and (tg_op = 'DELETE' or new.role not in ('owner', 'manager')) then
    if tg_op = 'DELETE' then return old; end if;
    return new;
  end if;

  -- A no-op keeps the denied attempt and its audit event in the same committed
  -- transaction. Raising after the insert would roll the audit row back.
  perform public.log_identity_security_event(
    old.id,
    event_action,
    to_jsonb(old),
    requested,
    jsonb_build_object(
      'allowed', false,
      'reason', denial_reason,
      'source', 'administrative_hierarchy_trigger',
      'actor_role', actor_role
    )
  );
  return null;
end
$$;

revoke all on function public.enforce_administrative_hierarchy() from public, anon, authenticated;

drop trigger if exists enforce_administrative_hierarchy on public.profiles;
create trigger enforce_administrative_hierarchy
before update or delete on public.profiles
for each row execute function public.enforce_administrative_hierarchy();

-- RLS establishes the authenticated administrative scope. The trigger above
-- enforces the target hierarchy and preserves a durable audit row for a denied
-- direct REST attempt.
drop policy if exists profiles_administration_scope on public.profiles;
create policy profiles_administration_scope
on public.profiles
as restrictive
for update
to authenticated
using (
  auth.uid() = id
  or public.current_identity_role() in ('owner', 'manager')
)
with check (
  auth.uid() = id
  or public.current_identity_role() = 'owner'
  or (
    public.current_identity_role() = 'manager'
    and role in ('accountant', 'production')
  )
);


create or replace function public.admin_delete_profile(target_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  actor_id uuid := auth.uid();
  actor_profile public.profiles%rowtype;
  target_profile public.profiles%rowtype;
  denial_reason text;
  owner_count integer;
  active_owner_count integer;
  active_manager_count integer;
begin
  lock table public.profiles in share row exclusive mode;
  select * into actor_profile from public.profiles where id = actor_id;
  select * into target_profile from public.profiles where id = target_user_id;

  if actor_profile.id is null or actor_profile.status <> 'active'
     or actor_profile.role not in ('owner', 'manager') then
    denial_reason := 'Only an active owner or manager can delete profiles';
  elsif target_profile.id is null then
    denial_reason := 'Target profile was not found';
  elsif actor_id = target_user_id then
    denial_reason := 'Users cannot delete their own profile';
  elsif actor_profile.role = 'manager' and target_profile.role in ('owner', 'manager') then
    denial_reason := 'لا يمكن لمدير النظام إدارة مدير نظام آخر.';
  end if;

  if denial_reason is null and target_profile.role = 'owner' then
    select count(*) into owner_count from public.profiles where role = 'owner';
    select count(*) into active_owner_count from public.profiles where role = 'owner' and status = 'active';
    if owner_count <= 1 then
      denial_reason := 'The last owner cannot be deleted';
    elsif target_profile.status = 'active' and active_owner_count <= 1 then
      denial_reason := 'The last active owner cannot be deleted';
    end if;
  end if;

  if denial_reason is null and target_profile.role = 'manager' and target_profile.status = 'active' then
    select count(*) into active_owner_count from public.profiles where role = 'owner' and status = 'active';
    select count(*) into active_manager_count from public.profiles where role = 'manager' and status = 'active';
    if active_owner_count = 0 and active_manager_count <= 1 then
      denial_reason := 'The last active manager is required while no active owner exists';
    end if;
  end if;

  if denial_reason is not null then
    perform public.log_identity_security_event(
      target_user_id,
      'profile_delete_attempt',
      case when target_profile.id is null then null else to_jsonb(target_profile) end,
      null,
      jsonb_build_object('allowed', false, 'reason', denial_reason, 'actor_role', actor_profile.role)
    );
    return jsonb_build_object('ok', false, 'error', denial_reason);
  end if;

  perform public.log_identity_security_event(
    target_user_id,
    'profile_delete_attempt',
    to_jsonb(target_profile),
    null,
    jsonb_build_object('allowed', true, 'actor_role', actor_profile.role)
  );
  delete from public.profiles where id = target_user_id;
  return jsonb_build_object('ok', true, 'deleted_user_id', target_user_id);
end
$$;

revoke all on function public.admin_delete_profile(uuid) from public, anon;
grant execute on function public.admin_delete_profile(uuid) to authenticated;


REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.profiles FROM anon;
REVOKE ALL ON FUNCTION public.enforce_administrative_hierarchy() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.admin_delete_profile(uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.admin_delete_profile(uuid) TO authenticated;
CREATE POLICY production_profile_scope ON public.profiles AS RESTRICTIVE FOR ALL TO authenticated USING (public.current_app_role() <> 'production' OR id = auth.uid()) WITH CHECK (public.current_app_role() <> 'production' OR id = auth.uid());


-- Applied UAT migration 20261206145111 uat_guard_supplier_invoice_approval_and_retry
SET LOCAL lock_timeout = '5s';
CREATE OR REPLACE FUNCTION public.approve_supplier_invoice(payload jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $function$
DECLARE
  po_id uuid;
  invoice_no text;
  existing public.supplier_invoices%rowtype;
BEGIN
  IF auth.uid() IS NULL OR coalesce(public.current_identity_role(),'') NOT IN ('owner','manager') THEN
    RAISE EXCEPTION USING errcode='42501', message='Active owner or manager role required';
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
  RETURN public.approve_supplier_invoice_impl_20260907(payload);
END
$function$;
REVOKE ALL ON FUNCTION public.approve_supplier_invoice(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.approve_supplier_invoice(jsonb) TO authenticated;

-- Applied UAT migration 20261206145555 uat_reject_missing_asset_confirmation_secrets
SET LOCAL lock_timeout='5s';
CREATE OR REPLACE FUNCTION public.asset_confirmation_preview(target_id uuid, secret text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare assignment public.asset_assignments%rowtype;
begin
  if secret is null or btrim(secret) = '' then
    return jsonb_build_object('status','invalid');
  end if;
  select * into assignment from public.asset_assignments where id=target_id for update;
  if assignment.id is null then return jsonb_build_object('status','not_found'); end if;
  if assignment.confirmed_at is not null or assignment.status='issued' then return jsonb_build_object('status','already_confirmed'); end if;
  if assignment.status='cancelled' then return jsonb_build_object('status','cancelled'); end if;
  if assignment.status<>'pending_receiver_confirmation' then return jsonb_build_object('status','not_pending'); end if;
  if assignment.confirmation_invalidated_at is not null then return jsonb_build_object('status','replaced','reason',assignment.confirmation_invalidation_reason); end if;
  if assignment.confirmation_token_hash is null then return jsonb_build_object('status','pending_without_link'); end if;
  if assignment.confirmation_used_at is not null then return jsonb_build_object('status','already_used'); end if;
  if assignment.confirmation_expires_at is null or assignment.confirmation_expires_at<=now() then return jsonb_build_object('status','expired','expired_at',assignment.confirmation_expires_at); end if;
  if assignment.confirmation_locked_until>now() then return jsonb_build_object('status','rate_limited','locked_until',assignment.confirmation_locked_until); end if;
  if assignment.confirmation_token_hash is distinct from encode(extensions.digest(secret,'sha256'),'hex') then
    update public.asset_assignments set confirmation_failed_attempts=confirmation_failed_attempts+1,
      confirmation_locked_until=case when confirmation_failed_attempts+1>=5 then now()+interval '15 minutes' else null end where id=assignment.id;
    return jsonb_build_object('status','invalid','attempts_remaining',greatest(4-assignment.confirmation_failed_attempts,0));
  end if;
  update public.asset_assignments set confirmation_opened_at=coalesce(confirmation_opened_at,now()) where id=assignment.id;
  return jsonb_build_object('status','valid','assignment_code',assignment.assignment_code,
    'receiver_name',public.mask_asset_receiver_name(assignment.receiver_name_snapshot),'receiver_phone',public.mask_asset_phone(assignment.receiver_phone_snapshot),
    'expires_at',assignment.confirmation_expires_at,'confirmation_method','bearer_link','identity_verified',false,
    'authenticated_confirmation_available',auth.uid() is not null and assignment.receiver_profile_id=auth.uid(),
    'items',(select jsonb_agg(jsonb_build_object('name',asset.name,'quantity',item.quantity,'unit',asset.unit))
      from public.asset_assignment_items item join public.assets asset on asset.id=item.asset_id where item.assignment_id=assignment.id));
end $function$
;

CREATE OR REPLACE FUNCTION public.asset_return_confirmation_preview(target_id uuid, secret text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare event public.asset_return_events%rowtype; assignment public.asset_assignments%rowtype;
begin
  if secret is null or btrim(secret) = '' then
    return jsonb_build_object('status','invalid');
  end if;
  select * into event from public.asset_return_events where id=target_id for update;
  if event.id is null then return jsonb_build_object('status','not_found'); end if;
  if event.confirmed_at is not null or event.status='confirmed' then return jsonb_build_object('status','already_confirmed'); end if;
  if event.status='cancelled' then return jsonb_build_object('status','cancelled'); end if;
  if event.status<>'pending_receiver_confirmation' then return jsonb_build_object('status','not_pending'); end if;
  if event.confirmation_invalidated_at is not null then return jsonb_build_object('status','replaced','reason',event.confirmation_invalidation_reason); end if;
  if event.confirmation_token_hash is null then return jsonb_build_object('status','pending_without_link'); end if;
  if event.confirmation_used_at is not null then return jsonb_build_object('status','already_used'); end if;
  if event.confirmation_expires_at is null or event.confirmation_expires_at<=now() then return jsonb_build_object('status','expired','expired_at',event.confirmation_expires_at); end if;
  if event.confirmation_locked_until>now() then return jsonb_build_object('status','rate_limited','locked_until',event.confirmation_locked_until); end if;
  if event.confirmation_token_hash is distinct from encode(extensions.digest(secret,'sha256'),'hex') then
    update public.asset_return_events set confirmation_failed_attempts=confirmation_failed_attempts+1,
      confirmation_locked_until=case when confirmation_failed_attempts+1>=5 then now()+interval '15 minutes' else null end where id=event.id;
    return jsonb_build_object('status','invalid','attempts_remaining',greatest(4-event.confirmation_failed_attempts,0));
  end if;
  update public.asset_return_events set confirmation_opened_at=coalesce(confirmation_opened_at,now()) where id=event.id;
  select * into assignment from public.asset_assignments where id=event.assignment_id;
  return jsonb_build_object('status','valid','assignment_code',assignment.assignment_code,
    'receiver_name',public.mask_asset_receiver_name(assignment.receiver_name_snapshot),'receiver_phone',public.mask_asset_phone(assignment.receiver_phone_snapshot),
    'expires_at',event.confirmation_expires_at,'confirmation_method','bearer_link','identity_verified',false,
    'authenticated_confirmation_available',auth.uid() is not null and assignment.receiver_profile_id=auth.uid(),
    'items',(select jsonb_agg(jsonb_build_object('name',asset.name,'quantity',return_item.quantity,'unit',asset.unit,'condition',return_item.condition_at_return))
      from public.asset_return_items return_item join public.asset_assignment_items item on item.id=return_item.assignment_item_id
      join public.assets asset on asset.id=item.asset_id where return_item.return_event_id=event.id));
end $function$
;

