-- UAT: depreciation method consistency and independently approved exceptions.
-- Additive only. No historical asset, category, profile or journal data is rewritten.
create table private.depreciation_policy_requests(
 id uuid primary key default gen_random_uuid(),
 command_id uuid not null unique,
 request_kind text not null check(request_kind in ('asset_exception','category_change')),
 category_id uuid not null references private.fixed_asset_categories(id) on delete restrict,
 operational_asset_id uuid references public.assets(id) on delete restrict,
 quantity numeric(18,4),
 baseline_category_updated_at timestamptz not null,
 baseline_profile_id uuid not null references private.depreciation_profiles(id) on delete restrict,
 requested_profile_id uuid not null references private.depreciation_profiles(id) on delete restrict,
 baseline_snapshot jsonb not null, requested_snapshot jsonb not null,
 reason text not null check(length(btrim(reason)) between 10 and 2000),
 evidence_reference text not null check(length(btrim(evidence_reference)) between 1 and 500),
 status text not null default 'pending' check(status in ('pending','approved','rejected','cancelled')),
 requested_by uuid not null references public.profiles(id) on delete restrict,
 requested_at timestamptz not null default now(),
 decided_by uuid references public.profiles(id) on delete restrict, decided_at timestamptz, decision_reason text,
 applied_at timestamptz, consumed_fixed_asset_id uuid unique references private.fixed_assets(id) on delete restrict,
 cancelled_by uuid references public.profiles(id) on delete restrict, cancelled_at timestamptz, cancellation_reason text,
 check(baseline_profile_id<>requested_profile_id),
 check((request_kind='asset_exception' and operational_asset_id is not null and quantity is not null and quantity>0 and quantity<'Infinity'::numeric) or (request_kind='category_change' and operational_asset_id is null and quantity is null)),
 check((decided_by is null and decided_at is null and decision_reason is null and status in ('pending','cancelled')) or (decided_by is not null and decided_by<>requested_by and decided_at is not null and decision_reason is not null and status in ('approved','rejected','cancelled'))),
 check((status='cancelled' and cancelled_by is not null and cancelled_at is not null and cancellation_reason is not null and applied_at is null) or (status<>'cancelled' and cancelled_by is null and cancelled_at is null and cancellation_reason is null)),
 check(applied_at is null or status='approved'),
 check((request_kind='category_change' and consumed_fixed_asset_id is null) or (request_kind='asset_exception' and ((applied_at is null and consumed_fixed_asset_id is null) or (applied_at is not null and consumed_fixed_asset_id is not null))))
);
create unique index depreciation_policy_open_category_uq on private.depreciation_policy_requests(category_id) where request_kind='category_change' and status='pending';
create unique index depreciation_policy_open_asset_uq on private.depreciation_policy_requests(operational_asset_id,category_id,requested_profile_id,quantity) where request_kind='asset_exception' and status in ('pending','approved') and applied_at is null;
create index depreciation_policy_category_idx on private.depreciation_policy_requests(category_id);
create index depreciation_policy_asset_idx on private.depreciation_policy_requests(operational_asset_id);
create index depreciation_policy_baseline_idx on private.depreciation_policy_requests(baseline_profile_id);
create index depreciation_policy_requested_idx on private.depreciation_policy_requests(requested_profile_id);
alter table private.depreciation_policy_requests enable row level security;
revoke all on private.depreciation_policy_requests from public,anon,authenticated;
create function private.depreciation_policy_review_allowed() returns boolean language sql stable security definer set search_path='' as $$
select private.fixed_asset_post_allowed()
$$;
create function public.get_depreciation_policy_workspace() returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if not private.fixed_asset_access(false) then raise exception using errcode='42501',message='Fixed asset financial permission required';end if;
 return jsonb_build_object('actor_id',auth.uid(),'can_request',private.fixed_asset_access(true),'can_review',private.depreciation_policy_review_allowed(),
 'requests',coalesce((select jsonb_agg(to_jsonb(r)||jsonb_build_object('category_code',c.code,'category_name',c.name,'asset_code',a.asset_code,'asset_name',a.name,'current_policy',c.default_profile_id,'stale',r.baseline_profile_id<>c.default_profile_id or r.baseline_category_updated_at<>c.updated_at or p.archived_at is not null or not c.is_active) order by r.requested_at desc) from private.depreciation_policy_requests r join private.fixed_asset_categories c on c.id=r.category_id join private.depreciation_profiles p on p.id=r.requested_profile_id left join public.assets a on a.id=r.operational_asset_id),'[]'::jsonb));
end $$;
create function public.request_depreciation_policy(request_kind text,target_category uuid,target_asset uuid,target_profile uuid,asset_quantity numeric,reason text,evidence_reference text,command_id uuid) returns uuid language plpgsql security definer set search_path='' as $$
declare c private.fixed_asset_categories%rowtype; b private.depreciation_profiles%rowtype; p private.depreciation_profiles%rowtype; a public.assets%rowtype; r private.depreciation_policy_requests%rowtype; used numeric; why text:=btrim(reason); evidence text:=btrim(evidence_reference);
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 if command_id is null or request_kind is null or request_kind not in ('asset_exception','category_change') or why is null or length(why) not between 10 and 2000 or evidence is null or length(evidence) not between 1 and 500 then raise exception using errcode='22023',message='Detailed depreciation justification and evidence required';end if;
 perform pg_advisory_xact_lock(hashtextextended('depreciation_policy:'||command_id::text,0));
 select * into r from private.depreciation_policy_requests q where q.command_id=request_depreciation_policy.command_id;
 if found then
 if r.requested_by=auth.uid() and r.request_kind=request_depreciation_policy.request_kind and r.category_id=target_category and r.operational_asset_id is not distinct from target_asset and r.requested_profile_id=target_profile and r.quantity is not distinct from asset_quantity and r.reason=why and r.evidence_reference=evidence then return r.id;end if;
 raise exception using errcode='23514',message='Policy request command already used with different data';end if;
 if request_kind='asset_exception' then
 if target_asset is null or asset_quantity is null or asset_quantity::text in ('NaN','Infinity','-Infinity') or asset_quantity<=0 or asset_quantity<>round(asset_quantity,4) then raise exception using errcode='22023',message='Exception requires exact asset and quantity';end if;
 select * into a from public.assets where id=target_asset for update;if not found or a.operational_status in ('retired','lost','stolen') then raise exception using errcode='23514',message='Eligible operational asset required';end if;
 select coalesce(sum(quantity),0) into used from private.fixed_assets where operational_asset_id=a.id and status<>'archived';
 if used+asset_quantity>a.total_quantity or (a.tracking_mode='serialized' and asset_quantity<>1) then raise exception using errcode='23514',message='Exception exceeds unprepared asset quantity';end if;
 elsif target_asset is not null or asset_quantity is not null then raise exception using errcode='22023',message='Category change must not target a specific asset';end if;
 select * into c from private.fixed_asset_categories where id=target_category for share;if not found then raise exception 'Category not found';end if;
 select * into b from private.depreciation_profiles where id=c.default_profile_id for share;
 select * into p from private.depreciation_profiles where id=target_profile for share;if not found then raise exception 'Profile not found';end if;
 perform private.fixed_asset_validate_category(c,b);perform private.fixed_asset_validate_category(c,p);
 if p.method=b.method then raise exception using errcode='23514',message='Same depreciation method needs no method exception';end if;
 insert into private.depreciation_policy_requests(command_id,request_kind,category_id,operational_asset_id,quantity,baseline_category_updated_at,baseline_profile_id,requested_profile_id,baseline_snapshot,requested_snapshot,reason,evidence_reference,requested_by)
 values(command_id,request_kind,c.id,target_asset,asset_quantity,c.updated_at,b.id,p.id,to_jsonb(b),to_jsonb(p),why,evidence,auth.uid()) returning * into r;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('depreciation_policy_requests',r.id::text,'depreciation_policy_requested',auth.uid(),to_jsonb(r));
 return r.id;
end $$;
-- A change of default method requires a separately approved, unused category policy request.
create function private.guard_category_depreciation_method() returns trigger language plpgsql security definer set search_path='' as $$
declare old_method text;new_method text;r private.depreciation_policy_requests%rowtype;
begin
 if new.default_profile_id is not distinct from old.default_profile_id then return new;end if;
 select method into strict old_method from private.depreciation_profiles where id=old.default_profile_id;
 select method into strict new_method from private.depreciation_profiles where id=new.default_profile_id;
 if old_method=new_method then return new;end if;
 select * into r from private.depreciation_policy_requests q where q.request_kind='category_change' and q.category_id=old.id and q.baseline_profile_id=old.default_profile_id and q.baseline_category_updated_at=old.updated_at and q.requested_profile_id=new.default_profile_id and q.status='approved' and q.applied_at is null and q.decided_by=auth.uid() for update;
 if not found then raise exception using errcode='23514',message='Category depreciation method change requires independent approval';end if;
 -- No simultaneous reclassification of accounting identity.
 if new.cost_account_id is distinct from old.cost_account_id or new.accumulated_depreciation_account_id is distinct from old.accumulated_depreciation_account_id or new.depreciation_expense_account_id is distinct from old.depreciation_expense_account_id or new.depreciable is distinct from old.depreciable or new.code is distinct from old.code then raise exception using errcode='23514',message='Policy change cannot alter category accounting identity';end if;
 update private.depreciation_policy_requests set applied_at=now() where id=r.id;
 return new;
end $$;
create trigger depreciation_category_method_guard before update of default_profile_id on private.fixed_asset_categories for each row execute function private.guard_category_depreciation_method();
create function public.review_depreciation_policy_request(target_request uuid,approve boolean,review_reason text) returns uuid language plpgsql security definer set search_path='' as $$
declare r private.depreciation_policy_requests%rowtype;q private.depreciation_policy_requests%rowtype;c private.fixed_asset_categories%rowtype;b private.depreciation_profiles%rowtype;p private.depreciation_profiles%rowtype;why text:=btrim(review_reason);cat_id uuid;
begin
 if not private.depreciation_policy_review_allowed() then raise exception using errcode='42501',message='Depreciation policy review permission required';end if;
 if approve is null or why is null or length(why) not between 1 and 2000 then raise exception using errcode='22023',message='Decision reason required';end if;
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
end $$;
create function public.cancel_depreciation_policy_request(target_request uuid,reason text) returns void language plpgsql security definer set search_path='' as $$
declare r private.depreciation_policy_requests%rowtype;q private.depreciation_policy_requests%rowtype;why text:=btrim(reason);
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 if why is null or length(why) not between 1 and 2000 then raise exception using errcode='22023',message='Cancellation reason required';end if;
 select * into r from private.depreciation_policy_requests where id=target_request for update;if not found then raise exception 'Policy request not found';end if;
 if r.requested_by<>auth.uid() and not private.depreciation_policy_review_allowed() then raise exception using errcode='42501',message='Policy cancellation permission required';end if;
 if r.status='cancelled' then return;end if;
 if r.applied_at is not null or r.status not in ('pending','approved') then raise exception using errcode='23514',message='Applied or rejected policy request cannot be cancelled';end if;
 update private.depreciation_policy_requests set status='cancelled',cancelled_by=auth.uid(),cancelled_at=now(),cancellation_reason=why where id=r.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('depreciation_policy_requests',r.id::text,'depreciation_policy_cancelled',auth.uid(),to_jsonb(r),to_jsonb(q));
end $$;
-- Enforced for every new financial draft, including legacy RPC callers. An approval is consumed once.
create function private.enforce_fixed_asset_depreciation_method() returns trigger language plpgsql security definer set search_path='' as $$
declare c private.fixed_asset_categories%rowtype;b private.depreciation_profiles%rowtype;p private.depreciation_profiles%rowtype;r private.depreciation_policy_requests%rowtype;
begin
 select * into strict c from private.fixed_asset_categories where id=new.category_id for share;
 select * into strict b from private.depreciation_profiles where id=c.default_profile_id for share;
 select * into strict p from private.depreciation_profiles where id=new.depreciation_profile_id for share;
 perform private.fixed_asset_validate_category(c,b);perform private.fixed_asset_validate_category(c,p);
 if new.category_snapshot is distinct from to_jsonb(c) or new.profile_snapshot is distinct from to_jsonb(p) then raise exception using errcode='23514',message='Fixed asset depreciation snapshot mismatch';end if;
 if p.method=b.method then return new;end if;
 select * into r from private.depreciation_policy_requests q where q.request_kind='asset_exception' and q.category_id=c.id and q.operational_asset_id=new.operational_asset_id and q.quantity=new.quantity and q.baseline_profile_id=b.id and q.baseline_category_updated_at=c.updated_at and q.requested_profile_id=p.id and q.status='approved' and q.applied_at is null order by q.decided_at,q.id limit 1 for update;
 if not found then raise exception using errcode='23514',message='Depreciation method differs from category; approved asset exception required';end if;
 update private.depreciation_policy_requests set consumed_fixed_asset_id=new.id,applied_at=now() where id=r.id;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata) values('depreciation_policy_requests',r.id::text,'depreciation_exception_consumed',auth.uid(),(select to_jsonb(x) from private.depreciation_policy_requests x where x.id=r.id),jsonb_build_object('fixed_asset_id',new.id));
 return new;
end $$;
create trigger fixed_asset_depreciation_method_guard after insert on private.fixed_assets for each row execute function private.enforce_fixed_asset_depreciation_method();
-- Existing financial snapshots must never be changed by a category policy update.
create function private.guard_fixed_asset_depreciation_snapshot() returns trigger language plpgsql set search_path='' as $$
begin
 if new.operational_asset_id is distinct from old.operational_asset_id or new.category_id is distinct from old.category_id or new.depreciation_profile_id is distinct from old.depreciation_profile_id or new.quantity is distinct from old.quantity or new.category_snapshot is distinct from old.category_snapshot or new.profile_snapshot is distinct from old.profile_snapshot then raise exception using errcode='23514',message='Historical fixed asset depreciation snapshot is immutable';end if;return new;
end $$;
create trigger fixed_asset_depreciation_snapshot_guard before update on private.fixed_assets for each row execute function private.guard_fixed_asset_depreciation_snapshot();
revoke all on function private.depreciation_policy_review_allowed(),private.guard_category_depreciation_method(),private.enforce_fixed_asset_depreciation_method(),private.guard_fixed_asset_depreciation_snapshot() from public,anon,authenticated;
revoke all on function public.get_depreciation_policy_workspace(),public.request_depreciation_policy(text,uuid,uuid,uuid,numeric,text,text,uuid),public.review_depreciation_policy_request(uuid,boolean,text),public.cancel_depreciation_policy_request(uuid,text) from public,anon,authenticated;
grant execute on function public.get_depreciation_policy_workspace(),public.request_depreciation_policy(text,uuid,uuid,uuid,numeric,text,text,uuid),public.review_depreciation_policy_request(uuid,boolean,text),public.cancel_depreciation_policy_request(uuid,text) to authenticated;
notify pgrst,'reload schema';
