alter table public.asset_maintenance_orders add column financial_deferred boolean not null default false;
-- UAT-only fixed asset lifecycle. Cost model, month-end value events after depreciation.
alter table private.fixed_assets drop constraint fixed_assets_check,drop constraint fixed_assets_status_check;
alter table private.fixed_assets add constraint fixed_assets_status_check check(status in ('draft','archived','cip','active','disposed')),add constraint fixed_assets_check check((status in ('draft','cip','active','disposed') and archived_at is null and archived_by is null) or (status='archived' and archived_at is not null and archived_by is not null));
create table private.fixed_asset_lifecycle_events(
 id uuid primary key default gen_random_uuid(), command_id uuid not null unique,
 fixed_asset_id uuid not null references private.fixed_assets(id),
 event_kind text not null check(event_kind in ('maintenance','improvement','impairment','sale','scrap')),
 entry_date date not null, reference text not null check(length(btrim(reference)) between 1 and 200),
 amount numeric(18,2) not null check(amount>=0 and amount<'Infinity'::numeric),
 vat numeric(18,2) not null check(vat>=0 and vat<'Infinity'::numeric),
 cash_account_id uuid references public.accounting_accounts(id),
 maintenance_order_id uuid references public.asset_maintenance_orders(id),
 reason text not null check(length(btrim(reason)) between 10 and 2000),
 evidence_reference text not null check(length(btrim(evidence_reference)) between 1 and 500),
 status text not null default 'pending' check(status in ('pending','approved','rejected','cancelled','posted')),
 request_payload jsonb not null, snapshot jsonb not null,
 cost_delta numeric(18,2) not null, accumulated_delta numeric(18,2) not null, impairment_delta numeric(18,2) not null,
 requested_by uuid not null references public.profiles(id),requested_at timestamptz not null default now(),
 decided_by uuid references public.profiles(id),decided_at timestamptz,decision_reason text,
 posted_by uuid references public.profiles(id),posted_at timestamptz,journal_id uuid unique references public.accounting_journal_entries(id),
 cancelled_by uuid references public.profiles(id),cancelled_at timestamptz,cancellation_reason text,
 check(decided_by is null or decided_by<>requested_by),
 check((status='posted')=(journal_id is not null and posted_by is not null and posted_at is not null)),
 check(status not in ('approved','posted','rejected') or (decided_by is not null and decided_at is not null))
);
create unique index fa_lifecycle_reference_live on private.fixed_asset_lifecycle_events(lower(btrim(reference))) where status in ('pending','approved','posted');
create unique index fa_lifecycle_maintenance_live on private.fixed_asset_lifecycle_events(maintenance_order_id) where maintenance_order_id is not null and status in ('pending','approved','posted');
create unique index fa_lifecycle_one_pending on private.fixed_asset_lifecycle_events(fixed_asset_id) where status in ('pending','approved');
create index fa_lifecycle_effective on private.fixed_asset_lifecycle_events(fixed_asset_id,entry_date) where status='posted';
alter table private.fixed_asset_lifecycle_events enable row level security;
revoke all on private.fixed_asset_lifecycle_events from public,anon,authenticated;

create function private.fa_lifecycle_balances(target_asset uuid,before_month date default null) returns jsonb language sql stable set search_path='' as $$
 select jsonb_build_object('gross',c.gross_cost+coalesce(s.cost,0),'accumulated',c.opening_accumulated+private.fa_posted_depreciation(c.fixed_asset_id,before_month)+coalesce(s.accum,0),'impairment',coalesce(s.imp,0),'nbv',c.gross_cost+coalesce(s.cost,0)-c.opening_accumulated-private.fa_posted_depreciation(c.fixed_asset_id,before_month)-coalesce(s.accum,0)-coalesce(s.imp,0))
 from private.asset_capitalizations c left join lateral(select sum(e.cost_delta) cost,sum(e.accumulated_delta) accum,sum(e.impairment_delta) imp from private.fixed_asset_lifecycle_events e where e.fixed_asset_id=c.fixed_asset_id and e.status='posted' and (before_month is null or e.entry_date<before_month)) s on true where c.fixed_asset_id=target_asset
$$;

create function private.fa_lifecycle_plan(target_asset uuid,kind text,event_date date,amount numeric,vat numeric,cash_account uuid,maintenance_order uuid,ref text) returns jsonb language plpgsql stable set search_path='' as $$
declare f private.fixed_assets%rowtype;c private.asset_capitalizations%rowtype;a public.assets%rowtype;m public.asset_maintenance_orders%rowtype;
 b jsonb;g numeric;acc numeric;imp numeric;nbv numeric;cost_delta numeric:=0;acc_delta numeric:=0;imp_delta numeric:=0;gain numeric:=0;loss numeric:=0;ln jsonb:='[]'::jsonb;expense uuid;cost_account uuid;acc_account uuid;imp_account uuid;policy jsonb;req_count integer;actual_count integer;first_month date;
begin
 if kind is null or kind not in ('maintenance','improvement','impairment','sale','scrap') or event_date is null or event_date>current_date or amount is null or vat is null or amount::text in ('NaN','Infinity','-Infinity') or vat::text in ('NaN','Infinity','-Infinity') or amount<0 or vat<0 or amount<>round(amount,2) or vat<>round(vat,2) or amount+vat>=10000000000000000 then raise exception using errcode='22023',message='Valid event date and currency amounts required';end if;
 select * into strict f from private.fixed_assets where id=target_asset;
 select * into strict c from private.asset_capitalizations where fixed_asset_id=f.id;
 select * into strict a from public.assets where id=f.operational_asset_id;
 if f.status<>'active' or event_date<greatest(c.recognition_date,c.in_service_date) or a.operational_status in ('lost','stolen','retired') then raise exception using errcode='23514',message='Active recognized asset and valid event date required';end if;
 if not exists(select 1 from public.accounting_periods p where p.status='open' and event_date between p.period_start and p.period_end) then raise exception using errcode='23514',message='Open accounting date required';end if;
 if exists(select 1 from public.accounting_journal_entries j where lower(btrim(j.reference))=lower(btrim(ref))) then raise exception using errcode='23514',message='Reference already recorded in accounting; use a new unposted source';end if;
 if kind in ('maintenance','improvement','sale') then
 if amount<=0 or cash_account is null then raise exception using errcode='22023',message='Positive amount and cash or bank account required';end if;
 perform private.accounting_assert_cash_bank_posting_account(cash_account);
 else if vat<>0 or cash_account is not null then raise exception using errcode='22023',message='Noncash event cannot have VAT or cash account';end if;end if;
 if kind='maintenance' or maintenance_order is not null then
 if kind not in ('maintenance','improvement') or maintenance_order is null then raise exception using errcode='22023',message='Completed maintenance order required';end if;
 select * into strict m from public.asset_maintenance_orders where id=maintenance_order;
 if m.asset_id<>a.id or m.status<>'completed' or not m.financial_deferred or m.actual_cost is distinct from amount or m.completed_at::date>event_date or (kind='maintenance' and m.completed_at::date<>event_date) or exists(select 1 from public.accounting_source_links l where l.source_module='assets' and l.source_event='asset_maintenance_cost_posted' and l.source_record_id=m.id::text) then raise exception using errcode='23514',message='Maintenance order must be completed, deferred, match the unposted amount and accounting date';end if;
 end if;
 if kind='maintenance' then
 expense:=private.fixed_asset_posting_account('6.7','expense',false);
 ln:=jsonb_build_array(jsonb_build_object('account_id',expense,'debit',amount,'credit',0),jsonb_build_object('account_id',cash_account,'debit',0,'credit',amount+vat));
 if vat>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',private.fixed_asset_posting_account('1.1.07','asset',false),'debit',vat,'credit',0));end if;
 -- Maintenance does not depend on a depreciation balance; immutable source identity is still checked.
 return jsonb_build_object('lines',ln,'cost_delta',0,'accumulated_delta',0,'impairment_delta',0,'gain',0,'loss',0,'maintenance_code',m.maintenance_code);
 end if;
 -- Cost-changing events are explicitly limited to month end after all depreciation through that day.
 if event_date<>(private.fa_month_start(event_date)+interval '1 month - 1 day')::date or not exists(select 1 from public.accounting_periods p where p.status='open' and p.period_start=private.fa_month_start(event_date) and p.period_end=event_date) then raise exception using errcode='23514',message='Value events require an open calendar month end';end if;
 if exists(select 1 from private.fixed_asset_lifecycle_events e where e.fixed_asset_id=f.id and e.status='posted' and e.event_kind<>'maintenance' and e.entry_date>event_date) or exists(select 1 from private.fixed_asset_depreciation_runs r where r.status='posted' and r.period_end>event_date) then raise exception using errcode='23514',message='Cannot backdate a value event before later posted activity';end if;
 if f.profile_snapshot->>'method'<>'none' then
 first_month:=private.fa_month_start(greatest(c.recognition_date,c.in_service_date));
 req_count:=((extract(year from event_date)-extract(year from first_month))*12+extract(month from event_date)-extract(month from first_month)+1)::integer;
 select count(*) into actual_count from private.fixed_asset_depreciation_lines l join private.fixed_asset_depreciation_runs r on r.id=l.run_id where l.fixed_asset_id=f.id and r.status='posted' and r.period_month>=first_month and r.period_end<=event_date;
 if actual_count<>req_count then raise exception using errcode='23514',message='Post depreciation through event month before value event';end if;
 end if;
 b:=private.fa_lifecycle_balances(f.id);g:=(b->>'gross')::numeric;acc:=(b->>'accumulated')::numeric;imp:=(b->>'impairment')::numeric;nbv:=(b->>'nbv')::numeric;
 if g<=0 or acc<0 or imp<0 or nbv<0 then raise exception using errcode='23514',message='Invalid fixed asset carrying balances';end if;
 cost_account:=private.fixed_asset_snapshot_account(f,false);
 imp_account:=private.fixed_asset_posting_account('1.2.91','asset',true);
 if acc>0 then acc_account:=private.fixed_asset_snapshot_account(f,true);end if;
 if kind='improvement' then
 if f.profile_snapshot->>'method'='none' then raise exception using errcode='23514',message='Nondepreciable asset improvement requires separate classification';end if;
 if a.operational_status<>'working' then raise exception using errcode='23514',message='Improvement must be completed and ready for use';end if;
 policy:=private.fa_estimate_as_of(f,c,event_date+1);
 if (policy->>'life_end_exclusive')::date<=event_date+1 and nbv+amount>(policy->>'residual_amount')::numeric then raise exception using errcode='23514',message='Review remaining useful life before improvement';end if;
 cost_delta:=amount;
 ln:=jsonb_build_array(jsonb_build_object('account_id',cost_account,'debit',amount,'credit',0),jsonb_build_object('account_id',cash_account,'debit',0,'credit',amount+vat));
 if vat>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',private.fixed_asset_posting_account('1.1.07','asset',false),'debit',vat,'credit',0));end if;
 elsif kind='impairment' then
 if amount>=nbv then raise exception using errcode='23514',message='Recoverable amount must be below carrying amount for impairment loss';end if;
 imp_delta:=nbv-amount;loss:=imp_delta;
 ln:=jsonb_build_array(jsonb_build_object('account_id',private.fixed_asset_posting_account('6.13','expense',false),'debit',loss,'credit',0),jsonb_build_object('account_id',imp_account,'debit',0,'credit',loss));
 else
 if kind='scrap' and amount<>0 then raise exception using errcode='22023',message='Scrap has no proceeds';end if;
 if a.tracking_mode<>'serialized' or f.quantity<>1 or a.total_quantity<>1 or a.available_quantity<>1 or a.assigned_quantity<>0 or a.operational_status='under_maintenance' or exists(select 1 from public.asset_maintenance_orders q where q.asset_id=a.id and (q.status='open' or (q.financial_deferred and not exists(select 1 from private.fixed_asset_lifecycle_events e where e.maintenance_order_id=q.id and e.status='posted')))) or exists(select 1 from public.asset_assignment_items i where i.asset_id=a.id and i.is_active and i.quantity>i.returned_quantity+i.settled_quantity) then raise exception using errcode='23514',message='Whole serialized asset must be available, returned and free of open maintenance';end if;
 if exists(select 1 from private.fixed_asset_estimate_revisions r where r.fixed_asset_id=f.id and (r.status='pending' or (r.status='approved' and r.effective_month>event_date))) then raise exception using errcode='23514',message='Cancel pending or future estimate before disposal';end if;
 cost_delta:=-g;acc_delta:=-acc;imp_delta:=-imp;gain:=greatest(0,amount-nbv);loss:=greatest(0,nbv-amount);
 ln:=jsonb_build_array(jsonb_build_object('account_id',cost_account,'debit',0,'credit',g));
 if acc>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',acc_account,'debit',acc,'credit',0));end if;
 if imp>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',imp_account,'debit',imp,'credit',0));end if;
 if amount>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',cash_account,'debit',amount+vat,'credit',0));end if;
 if vat>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',private.fixed_asset_posting_account('2.1.07','liability',false),'debit',0,'credit',vat));end if;
 if gain>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',private.fixed_asset_posting_account('4.5','revenue',false),'debit',0,'credit',gain));end if;
 if loss>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',private.fixed_asset_posting_account('6.12','expense',false),'debit',loss,'credit',0));end if;
 end if;
 return jsonb_build_object('before',b,'after_nbv',nbv+cost_delta-acc_delta-imp_delta,'cost_delta',cost_delta,'accumulated_delta',acc_delta,'impairment_delta',imp_delta,'gain',gain,'loss',loss,'lines',ln,'maintenance_code',m.maintenance_code);
end $$;

create function public.request_fixed_asset_lifecycle(target_asset uuid,event_kind text,entry_date date,amount numeric,vat numeric,cash_account uuid,maintenance_order uuid,reference text,reason text,evidence_reference text,verified_unposted boolean,command_id uuid) returns uuid language plpgsql security definer set search_path='' as $$
declare r private.fixed_asset_lifecycle_events%rowtype; payload jsonb;plan jsonb;ref text:=btrim(reference);why text:=btrim(reason);ev text:=btrim(evidence_reference);
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 if verified_unposted is distinct from true or command_id is null or ref is null or length(ref) not between 1 and 200 or why is null or length(why) not between 10 and 2000 or ev is null or length(ev) not between 1 and 500 then raise exception using errcode='22023',message='Unique reference, evidence, reason and unposted confirmation required';end if;
 payload:=jsonb_build_object('asset',target_asset,'kind',event_kind,'date',entry_date,'amount',amount,'vat',vat,'cash',cash_account,'maintenance',maintenance_order,'reference',ref,'reason',why,'evidence',ev);
 perform private.fa_depreciation_lock();
 select * into r from private.fixed_asset_lifecycle_events q where q.command_id=request_fixed_asset_lifecycle.command_id;
 if found then if r.requested_by=auth.uid() and r.request_payload=payload then return r.id;end if;raise exception using errcode='23514',message='Lifecycle command already used';end if;
 plan:=private.fa_lifecycle_plan(target_asset,event_kind,entry_date,amount,vat,cash_account,maintenance_order,ref);
 insert into private.fixed_asset_lifecycle_events(command_id,fixed_asset_id,event_kind,entry_date,amount,vat,cash_account_id,maintenance_order_id,reference,reason,evidence_reference,request_payload,snapshot,cost_delta,accumulated_delta,impairment_delta,requested_by)
 values(command_id,target_asset,event_kind,entry_date,amount,vat,cash_account,maintenance_order,ref,why,ev,payload,plan,(plan->>'cost_delta')::numeric,(plan->>'accumulated_delta')::numeric,(plan->>'impairment_delta')::numeric,auth.uid()) returning * into r;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('fixed_asset_lifecycle_events',r.id::text,'fixed_asset_lifecycle_requested',auth.uid(),to_jsonb(r));return r.id;
end $$;
create function public.review_fixed_asset_lifecycle(target_event uuid,approve boolean,reason text) returns uuid language plpgsql security definer set search_path='' as $$
declare r private.fixed_asset_lifecycle_events%rowtype;q private.fixed_asset_lifecycle_events%rowtype;why text:=btrim(reason);
begin
 if not private.fixed_asset_post_allowed() then raise exception using errcode='42501',message='Fixed asset posting permission required';end if;
 if approve is null or why is null or length(why) not between 1 and 2000 then raise exception using errcode='22023',message='Decision reason required';end if;
 perform private.fa_depreciation_lock();select * into strict r from private.fixed_asset_lifecycle_events where id=target_event for update;
 if r.requested_by=auth.uid() then raise exception using errcode='42501',message='Requester cannot review own lifecycle event';end if;
 if r.status=(case when approve then 'approved' else 'rejected' end) and r.decided_by=auth.uid() and r.decision_reason=why then return r.id;end if;
 if r.status<>'pending' then raise exception using errcode='23514',message='Pending lifecycle event required';end if;
 if approve and r.snapshot<>private.fa_lifecycle_plan(r.fixed_asset_id,r.event_kind,r.entry_date,r.amount,r.vat,r.cash_account_id,r.maintenance_order_id,r.reference) then raise exception using errcode='23514',message='Lifecycle request is stale; cancel and reprepare';end if;
 update private.fixed_asset_lifecycle_events set status=case when approve then 'approved' else 'rejected' end,decided_by=auth.uid(),decided_at=now(),decision_reason=why where id=r.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_asset_lifecycle_events',r.id::text,'fixed_asset_lifecycle_reviewed',auth.uid(),to_jsonb(r),to_jsonb(q));return r.id;
end $$;
create function public.cancel_fixed_asset_lifecycle(target_event uuid,reason text) returns uuid language plpgsql security definer set search_path='' as $$
declare r private.fixed_asset_lifecycle_events%rowtype;q private.fixed_asset_lifecycle_events%rowtype;why text:=btrim(reason);
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 if why is null or length(why) not between 1 and 2000 then raise exception using errcode='22023',message='Cancellation reason required';end if;
 perform private.fa_depreciation_lock();select * into strict r from private.fixed_asset_lifecycle_events where id=target_event for update;
 if r.status='cancelled' and r.cancelled_by=auth.uid() and r.cancellation_reason=why then return r.id;end if;
 if r.status not in ('pending','approved') or (not private.fixed_asset_post_allowed() and (r.status<>'pending' or r.requested_by<>auth.uid())) then raise exception using errcode='23514',message='Only unposted lifecycle requests may be cancelled by authorized users';end if;
 update private.fixed_asset_lifecycle_events set status='cancelled',cancelled_by=auth.uid(),cancelled_at=now(),cancellation_reason=why where id=r.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_asset_lifecycle_events',r.id::text,'fixed_asset_lifecycle_cancelled',auth.uid(),to_jsonb(r),to_jsonb(q));return r.id;
end $$;
create function public.post_fixed_asset_lifecycle(target_event uuid) returns uuid language plpgsql security definer set search_path='' as $$
declare r private.fixed_asset_lifecycle_events%rowtype;q private.fixed_asset_lifecycle_events%rowtype;f private.fixed_assets%rowtype;a public.assets%rowtype;j uuid;plan jsonb;
begin
 if not private.fixed_asset_post_allowed() then raise exception using errcode='42501',message='Fixed asset posting permission required';end if;
 perform private.fa_depreciation_lock();select * into strict r from private.fixed_asset_lifecycle_events where id=target_event for update;
 if r.status='posted' then return r.id;end if;
 if r.status<>'approved' then raise exception using errcode='23514',message='Approved lifecycle event required';end if;
 select * into strict f from private.fixed_assets where id=r.fixed_asset_id for update;
 select * into strict a from public.assets where id=f.operational_asset_id for update;
 if r.maintenance_order_id is not null then perform 1 from public.asset_maintenance_orders where id=r.maintenance_order_id for update;end if;
 perform private.accounting_assert_date_open(r.entry_date);
 plan:=private.fa_lifecycle_plan(r.fixed_asset_id,r.event_kind,r.entry_date,r.amount,r.vat,r.cash_account_id,r.maintenance_order_id,r.reference);
 if plan<>r.snapshot then raise exception using errcode='23514',message='Lifecycle request is stale; cancel and reprepare';end if;
 j:=private.accounting_post_source_journal('fixed_assets','lifecycle_'||r.event_kind||'_posted',r.id::text,r.entry_date,'أصول ثابتة — '||r.event_kind||' — '||a.asset_code,r.reference,null,plan->'lines',auth.uid());
 update private.fixed_asset_lifecycle_events set status='posted',posted_by=auth.uid(),posted_at=now(),journal_id=j where id=r.id returning * into q;
 if r.event_kind in ('sale','scrap') then
 update private.fixed_assets set status='disposed' where id=f.id;
 insert into public.asset_movements(asset_id,movement_type,quantity,total_delta,available_delta,reason,metadata,actor_id) values(a.id,'retired',1,-1,-1,r.reason,jsonb_build_object('fixed_asset_lifecycle_event_id',r.id,'journal_id',j),auth.uid());
 update public.assets set operational_status='retired',updated_at=now(),updated_by=auth.uid() where id=a.id;
 end if;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_asset_lifecycle_events',r.id::text,'fixed_asset_lifecycle_posted',auth.uid(),to_jsonb(r),to_jsonb(q));return r.id;
end $$;
create function private.fa_lifecycle_history_guard() returns trigger language plpgsql set search_path='' as $$
begin
 if tg_op='DELETE' or old.status in ('posted','rejected','cancelled') then raise exception using errcode='23514',message='Lifecycle history is immutable';end if;
 if (to_jsonb(new)-array['status','decided_by','decided_at','decision_reason','posted_by','posted_at','journal_id','cancelled_by','cancelled_at','cancellation_reason'])<>(to_jsonb(old)-array['status','decided_by','decided_at','decision_reason','posted_by','posted_at','journal_id','cancelled_by','cancelled_at','cancellation_reason']) then raise exception using errcode='23514',message='Lifecycle request snapshot is immutable';end if;
 return new;
end $$;
create trigger fa_lifecycle_history before update or delete on private.fixed_asset_lifecycle_events for each row execute function private.fa_lifecycle_history_guard();
create function private.fa_lifecycle_journal_guard() returns trigger language plpgsql security definer set search_path='' as $$
declare j1 uuid;j2 uuid;
begin
 if tg_table_name='accounting_journal_entries' then j1:=old.id;else if tg_op<>'INSERT' then j1:=old.journal_entry_id;end if;if tg_op<>'DELETE' then j2:=new.journal_entry_id;end if;end if;
 if exists(select 1 from private.fixed_asset_lifecycle_events r where r.status='posted' and r.journal_id in (j1,j2)) then raise exception using errcode='23514',message='Posted lifecycle journal is protected; dedicated correction required';end if;
 if tg_op='DELETE' then return old;else return new;end if;
end $$;
create trigger fa_lifecycle_journal_guard before update or delete on public.accounting_journal_entries for each row execute function private.fa_lifecycle_journal_guard();
create trigger fa_lifecycle_line_guard before insert or update or delete on public.accounting_journal_lines for each row execute function private.fa_lifecycle_journal_guard();
create trigger fa_lifecycle_source_guard before insert or update or delete on public.accounting_source_links for each row execute function private.fa_lifecycle_journal_guard();
create function private.fa_guard_lifecycle_maintenance() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if exists(select 1 from private.fixed_asset_lifecycle_events e where e.maintenance_order_id=old.id and e.status in ('pending','approved','posted')) then raise exception using errcode='23514',message='Maintenance source linked to financial lifecycle; cancel unposted request first';end if;
 if tg_op='DELETE' then return old;else return new;end if;
end $$;
create trigger fa_lifecycle_maintenance_guard before update or delete on public.asset_maintenance_orders for each row execute function private.fa_guard_lifecycle_maintenance();
create function private.fa_guard_disposed_asset() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new.operational_status='retired' and old.operational_status<>'retired' and exists(select 1 from private.fixed_assets f where f.operational_asset_id=old.id and f.status in ('active','cip')) then raise exception using errcode='23514',message='Recognized asset requires financial disposal workflow';end if;
 if exists(select 1 from private.fixed_assets f where f.operational_asset_id=old.id and f.status='disposed') and (new.total_quantity>old.total_quantity or new.available_quantity>old.available_quantity or new.assigned_quantity>old.assigned_quantity or (old.operational_status='retired' and new.operational_status<>'retired')) then raise exception using errcode='23514',message='Disposed asset cannot be reactivated or issued';end if;
 return new;
end $$;
create trigger fa_disposed_asset_guard before update on public.assets for each row execute function private.fa_guard_disposed_asset();

-- Lifecycle register includes original cost plus immutable subsequent transactions, even disposed assets.
create function public.get_fixed_asset_lifecycle_workspace() returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if not private.fixed_asset_access(false) then raise exception using errcode='42501',message='Fixed asset financial permission required';end if;
 return jsonb_build_object('actor_id',auth.uid(),'can_request',private.fixed_asset_access(true),'can_post',private.fixed_asset_post_allowed(),'business_date',current_date,
 'assets',coalesce((select jsonb_agg(jsonb_build_object('id',f.id,'code',a.asset_code,'name',a.name,'status',f.status,'operational_status',a.operational_status,'recognition_date',c.recognition_date,'ready_date',c.in_service_date,'original_cost',c.gross_cost,'balances',private.fa_lifecycle_balances(f.id)) order by a.asset_code) from private.fixed_assets f join private.asset_capitalizations c on c.fixed_asset_id=f.id join public.assets a on a.id=f.operational_asset_id where f.status in ('active','disposed')),'[]'::jsonb),
 'events',coalesce((select jsonb_agg(to_jsonb(e)||jsonb_build_object('asset_code',a.asset_code,'journal_number',j.entry_number) order by e.requested_at desc) from private.fixed_asset_lifecycle_events e join private.fixed_assets f on f.id=e.fixed_asset_id join public.assets a on a.id=f.operational_asset_id left join public.accounting_journal_entries j on j.id=e.journal_id),'[]'::jsonb),
 'maintenance',coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'asset_id',f.id,'code',m.maintenance_code,'completed_date',m.completed_at::date,'description',m.description,'actual_cost',m.actual_cost) order by m.completed_at desc) from public.asset_maintenance_orders m join private.fixed_assets f on f.operational_asset_id=m.asset_id where f.status='active' and m.status='completed' and m.financial_deferred and m.actual_cost>0 and not exists(select 1 from private.fixed_asset_lifecycle_events e where e.maintenance_order_id=m.id and e.status in ('pending','approved','posted')) and not exists(select 1 from public.accounting_source_links l where l.source_module='assets' and l.source_event='asset_maintenance_cost_posted' and l.source_record_id=m.id::text)),'[]'::jsonb),
 'account_labels',coalesce((select jsonb_object_agg(a.id::text,a.account_code||' · '||a.name_ar) from public.accounting_accounts a where a.is_posting),'{}'::jsonb),'cash_accounts',public.get_fixed_asset_capitalization_workspace()->'cash_accounts');
end $$;
revoke all on function private.fa_lifecycle_balances(uuid,date),private.fa_lifecycle_plan(uuid,text,date,numeric,numeric,uuid,uuid,text),private.fa_lifecycle_history_guard(),private.fa_lifecycle_journal_guard(),private.fa_guard_lifecycle_maintenance(),private.fa_guard_disposed_asset() from public,anon,authenticated;
revoke all on function public.request_fixed_asset_lifecycle(uuid,text,date,numeric,numeric,uuid,uuid,text,text,text,boolean,uuid),public.review_fixed_asset_lifecycle(uuid,boolean,text),public.cancel_fixed_asset_lifecycle(uuid,text),public.post_fixed_asset_lifecycle(uuid),public.get_fixed_asset_lifecycle_workspace() from public,anon,authenticated;
grant execute on function public.request_fixed_asset_lifecycle(uuid,text,date,numeric,numeric,uuid,uuid,text,text,text,boolean,uuid),public.review_fixed_asset_lifecycle(uuid,boolean,text),public.cancel_fixed_asset_lifecycle(uuid,text),public.post_fixed_asset_lifecycle(uuid),public.get_fixed_asset_lifecycle_workspace() to authenticated;

create or replace function private.fa_estimate_as_of(f private.fixed_assets,c private.asset_capitalizations,target_month date) returns jsonb language plpgsql stable set search_path='' as $$
declare r private.fixed_asset_estimate_revisions%rowtype; epoch date; finish date; base numeric; method text; residual numeric; rate numeric; life integer;rev uuid;last_change date;
begin
 select * into r from private.fixed_asset_estimate_revisions q where q.fixed_asset_id=f.id and q.status='approved' and q.effective_month<=target_month order by q.effective_month desc limit 1;
 if found then
 epoch:=r.effective_month;finish:=(epoch+make_interval(months=>r.remaining_life_months))::date;base:=c.gross_cost-c.opening_accumulated-private.fa_posted_depreciation(f.id,epoch);
 method:=r.method;residual:=r.residual_amount;rate:=r.annual_rate;life:=r.remaining_life_months;rev:=r.id;
 else
 epoch:=greatest(c.in_service_date,c.recognition_date);life:=(f.profile_snapshot->>'useful_life_months')::integer;
 finish:=(c.in_service_date+make_interval(months=>life))::date;base:=c.gross_cost-c.opening_accumulated;method:=f.profile_snapshot->>'method';residual:=c.residual_amount;rate:=(f.profile_snapshot->>'annual_rate')::numeric;
 end if;
 select max(e.entry_date)+1 into last_change from private.fixed_asset_lifecycle_events e where e.fixed_asset_id=f.id and e.status='posted' and e.event_kind in ('improvement','impairment') and e.entry_date<target_month;
 if last_change is not null and last_change>=epoch then epoch:=last_change;end if;
 if rev is not null or last_change is not null then base:=(private.fa_lifecycle_balances(f.id,epoch)->>'nbv')::numeric;end if;
 return jsonb_build_object('epoch_start',epoch,'life_end_exclusive',finish,'epoch_nbv',base,'method',method,'residual_amount',residual,'annual_rate',rate,'life_months',life,'estimate_revision_id',rev);
end $$;

create or replace function private.fa_calculate_depreciation_month(target_month date) returns jsonb language plpgsql stable set search_path='' as $$
declare e date:=(target_month+interval '1 month')::date; x record; f private.fixed_assets%rowtype;c private.asset_capitalizations%rowtype; policy jsonb; start_date date; epoch date;finish date;days integer;month_days integer:=e-target_month;weight numeric;opening_nbv numeric;accum numeric;residual numeric;amount numeric;expense uuid;ac uuid;route private.fixed_asset_depreciation_charge_routes%rowtype;charge_code text;prior_count integer;required_count integer;rows jsonb:='[]'::jsonb;total numeric:=0;balance jsonb;gross numeric;imp numeric;
begin
 if target_month is null or target_month<>private.fa_month_start(target_month) or target_month>private.fa_month_start(current_date) then raise exception using errcode='22023',message='Select current or past calendar month';end if;
 for x in select f0.id,a.asset_code,a.name from private.fixed_assets f0 join private.asset_capitalizations c0 on c0.fixed_asset_id=f0.id join public.assets a on a.id=f0.operational_asset_id where f0.status='active' and f0.profile_snapshot->>'method'<>'none' and greatest(c0.in_service_date,c0.recognition_date)<e order by f0.id loop
 select * into strict f from private.fixed_assets where id=x.id;select * into strict c from private.asset_capitalizations where fixed_asset_id=f.id;
 start_date:=greatest(c.in_service_date,c.recognition_date);
 required_count:=((extract(year from target_month)-extract(year from private.fa_month_start(start_date)))*12+extract(month from target_month)-extract(month from private.fa_month_start(start_date)))::integer;
 select count(*) into prior_count from private.fixed_asset_depreciation_lines l join private.fixed_asset_depreciation_runs r on r.id=l.run_id where l.fixed_asset_id=f.id and r.status='posted' and r.period_month>=private.fa_month_start(start_date) and r.period_month<target_month;
 if prior_count<>required_count then raise exception using errcode='23514',message='Missing earlier depreciation months for '||x.asset_code||'; post chronologically';end if;
 if exists(select 1 from private.fixed_asset_depreciation_lines l join private.fixed_asset_depreciation_runs r on r.id=l.run_id where l.fixed_asset_id=f.id and r.status='posted' and r.period_month>=target_month) then raise exception using errcode='23514',message='Asset depreciation already posted for this or a later month';end if;
 policy:=private.fa_estimate_as_of(f,c,target_month);epoch:=(policy->>'epoch_start')::date;finish:=(policy->>'life_end_exclusive')::date;residual:=(policy->>'residual_amount')::numeric;
 balance:=private.fa_lifecycle_balances(f.id,target_month);gross:=(balance->>'gross')::numeric;accum:=(balance->>'accumulated')::numeric;imp:=(balance->>'impairment')::numeric;opening_nbv:=(balance->>'nbv')::numeric;
 if opening_nbv<0 then raise exception 'Negative carrying amount in fixed asset ledger';end if;
 if finish<=epoch and opening_nbv>residual then raise exception using errcode='23514',message='Expired useful life with remaining depreciable value for '||x.asset_code||'; review opening estimate';end if;
 if finish<=target_month and opening_nbv>residual then raise exception using errcode='23514',message='Expired useful life with remaining depreciable value for '||x.asset_code;end if;
 days:=greatest(0,least(e,finish)-greatest(target_month,start_date,epoch));weight:=days::numeric/month_days;
 amount:=private.fa_monthly_depreciation_amount(policy->>'method',(policy->>'epoch_nbv')::numeric,opening_nbv,residual,(policy->>'annual_rate')::numeric,private.fa_weighted_months(epoch,finish),weight,finish<=e);
 ac:=private.fixed_asset_snapshot_account(f,true);expense:=private.fixed_asset_posting_account('6.11','expense',false);
 if expense is distinct from (f.category_snapshot->>'depreciation_expense_account_id')::uuid then raise exception using errcode='23514',message='Saved depreciation expense account is no longer valid';end if;
 route:=private.fa_charge_route_as_of(f.id,target_month);
 if route.id is not null then
 if route.charge_kind='production_overhead' then expense:=private.fa_production_overhead_account();end if;
 if expense<>route.account_id then raise exception using errcode='23514',message='Depreciation charge mapping changed; configure an unposted charge route';end if;
 end if;
 select account_code into strict charge_code from public.accounting_accounts where id=expense;
 rows:=rows||jsonb_build_array(policy||jsonb_build_object('fixed_asset_id',f.id,'asset_code',x.asset_code,'asset_name',x.name,'gross_cost',gross,'recognition_date',c.recognition_date,'in_service_date',c.in_service_date,'days',days,'month_days',month_days,'opening_accumulated',accum,'opening_nbv',opening_nbv,'amount',amount,'closing_nbv',opening_nbv-amount,'expense_account_id',expense,'accumulated_account_id',ac,'charge_kind',coalesce(route.charge_kind,'unconfigured'),'charge_route_id',route.id,'charge_account_code',charge_code,'charge_configured',route.id is not null,'terminal_adjustment',finish<=e and amount>0,'partial_month_policy','actual_days')||(case when imp<>0 then jsonb_build_object('opening_impairment',imp) else '{}'::jsonb end));
 total:=total+amount;
 end loop;
 return jsonb_build_object('rows',rows,'total_amount',total,'asset_count',jsonb_array_length(rows),'period_month',target_month,'period_end',e-1,'fingerprint',md5(rows::text));
end $$;

create or replace function public.get_fixed_asset_capitalization_reconciliation() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare result jsonb;
begin
 if not private.fixed_asset_access(false) then raise exception using errcode='42501',message='Fixed asset financial permission required';end if;
 with expected as (
 select case when f.status='cip' then (select id from public.accounting_accounts where account_code='1.2.07') else (f.category_snapshot->>'cost_account_id')::uuid end account_id,c.gross_cost net from private.asset_capitalizations c join private.fixed_assets f on f.id=c.fixed_asset_id where f.status in ('cip','active','disposed')
 union all select (f.category_snapshot->>'accumulated_depreciation_account_id')::uuid,-c.opening_accumulated from private.asset_capitalizations c join private.fixed_assets f on f.id=c.fixed_asset_id where c.opening_accumulated>0
 union all select l.accumulated_account_id,-l.amount from private.fixed_asset_depreciation_lines l join private.fixed_asset_depreciation_runs r on r.id=l.run_id where r.status='posted' and r.period_end<=current_date
 union all select (f.category_snapshot->>'cost_account_id')::uuid,e.cost_delta from private.fixed_asset_lifecycle_events e join private.fixed_assets f on f.id=e.fixed_asset_id where e.status='posted' and e.cost_delta<>0
 union all select (f.category_snapshot->>'accumulated_depreciation_account_id')::uuid,-e.accumulated_delta from private.fixed_asset_lifecycle_events e join private.fixed_assets f on f.id=e.fixed_asset_id where e.status='posted' and e.accumulated_delta<>0
 union all select (select id from public.accounting_accounts where account_code='1.2.91'),-e.impairment_delta from private.fixed_asset_lifecycle_events e where e.status='posted' and e.impairment_delta<>0
 ),subledger as(select account_id,sum(net) net from expected group by account_id),
 gl as(select l.account_id,sum(l.debit-l.credit) net from public.accounting_journal_lines l join public.accounting_journal_entries j on j.id=l.journal_entry_id where j.status in ('posted','reversed') and j.entry_date<=current_date group by l.account_id),
 x as(select a.account_code code,a.name_ar name,coalesce(s.net,0) subledger,coalesce(g.net,0) gl,coalesce(g.net,0)-coalesce(s.net,0) difference from public.accounting_accounts a left join subledger s on s.account_id=a.id left join gl g on g.account_id=a.id where a.is_posting and a.account_code like '1.2.%')
 select coalesce(jsonb_agg(to_jsonb(x) order by code),'[]'::jsonb) into result from x;return result;
end $$;

create or replace function public.get_fixed_asset_depreciation_workspace() returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if not private.fixed_asset_access(false) then raise exception using errcode='42501',message='Fixed asset financial permission required';end if;
 return jsonb_build_object('actor_id',auth.uid(),'can_prepare',private.fixed_asset_access(true),'can_post',private.fixed_asset_post_allowed(),'business_date',current_date,'current_month',private.fa_month_start(current_date),'next_month',(private.fa_month_start(current_date)+interval '1 month')::date,
 'periods',coalesce((select jsonb_agg(jsonb_build_object('month',period_start,'end',period_end,'status',status) order by period_start desc) from public.accounting_periods where period_start=private.fa_month_start(period_start) and period_end=(period_start+interval '1 month - 1 day')::date and period_start<=current_date),'[]'::jsonb),
 'runs',coalesce((select jsonb_agg(to_jsonb(r)||jsonb_build_object('journal_number',j.entry_number) order by r.period_month desc,r.created_at desc) from private.fixed_asset_depreciation_runs r left join public.accounting_journal_entries j on j.id=r.journal_id),'[]'::jsonb),
 'assets',coalesce((select jsonb_agg(jsonb_build_object('id',f.id,'asset_code',a.asset_code,'asset_name',a.name,'status',f.status,'gross_cost',(private.fa_lifecycle_balances(f.id)->>'gross')::numeric,'opening_accumulated',c.opening_accumulated,'posted_depreciation',private.fa_posted_depreciation(f.id),'nbv',(private.fa_lifecycle_balances(f.id)->>'nbv')::numeric,'impairment',(private.fa_lifecycle_balances(f.id)->>'impairment')::numeric,'in_service_date',c.in_service_date,'recognition_date',c.recognition_date,'original_method',f.profile_snapshot->>'method','charge_route',to_jsonb(private.fa_charge_route_as_of(f.id,private.fa_month_start(current_date))),'estimate',case when f.status='active' and f.profile_snapshot->>'method'<>'none' then private.fa_estimate_as_of(f,c,private.fa_month_start(current_date)) else jsonb_build_object('method',f.profile_snapshot->>'method','residual_amount',c.residual_amount) end) order by a.asset_code) from private.fixed_assets f join private.asset_capitalizations c on c.fixed_asset_id=f.id join public.assets a on a.id=f.operational_asset_id where f.status in ('active','cip')),'[]'::jsonb),
 'charge_routes',coalesce((select jsonb_agg(to_jsonb(r)||jsonb_build_object('asset_code',a.asset_code,'account_code',ac.account_code) order by r.created_at desc) from private.fixed_asset_depreciation_charge_routes r join private.fixed_assets f on f.id=r.fixed_asset_id join public.assets a on a.id=f.operational_asset_id join public.accounting_accounts ac on ac.id=r.account_id),'[]'::jsonb),
 'revisions',coalesce((select jsonb_agg(to_jsonb(r)||jsonb_build_object('asset_code',a.asset_code,'asset_name',a.name) order by r.requested_at desc) from private.fixed_asset_estimate_revisions r join private.fixed_assets f on f.id=r.fixed_asset_id join public.assets a on a.id=f.operational_asset_id),'[]'::jsonb));
end $$;

create or replace function public.request_fixed_asset_estimate(target_fixed_asset uuid,effective_month date,new_method text,remaining_life_months integer,annual_rate numeric,residual_amount numeric,reason text,evidence_reference text,command_id uuid) returns uuid language plpgsql security definer set search_path='' as $$
declare f private.fixed_assets%rowtype;c private.asset_capitalizations%rowtype;cat private.fixed_asset_categories%rowtype;p private.depreciation_profiles%rowtype;r private.fixed_asset_estimate_revisions%rowtype;why text:=btrim(reason);evidence text:=btrim(evidence_reference);
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 if command_id is null or effective_month is null or effective_month<>private.fa_month_start(effective_month) or new_method is null or new_method not in ('straight_line','declining_balance') or remaining_life_months is null or remaining_life_months not between 1 and 1200 or residual_amount is null or residual_amount::text in ('NaN','Infinity','-Infinity') or residual_amount<0 or residual_amount<>round(residual_amount,2) or why is null or length(why) not between 10 and 2000 or evidence is null or length(evidence) not between 1 and 500 or (new_method='straight_line' and annual_rate is not null) or (new_method='declining_balance' and (annual_rate is null or annual_rate::text in ('NaN','Infinity','-Infinity') or annual_rate<=0 or annual_rate>100 or annual_rate<>round(annual_rate,4))) then raise exception using errcode='22023',message='Valid future estimate, method, life, residual, evidence and reason required';end if;
 perform private.fa_depreciation_lock();
 select * into r from private.fixed_asset_estimate_revisions q where q.command_id=request_fixed_asset_estimate.command_id;
 if found then if r.requested_by=auth.uid() and r.fixed_asset_id=target_fixed_asset and r.effective_month=request_fixed_asset_estimate.effective_month and r.method=new_method and r.remaining_life_months=request_fixed_asset_estimate.remaining_life_months and r.annual_rate is not distinct from request_fixed_asset_estimate.annual_rate and r.residual_amount=request_fixed_asset_estimate.residual_amount and r.reason=why and r.evidence_reference=evidence then return r.id;end if;raise exception using errcode='23514',message='Estimate command already used';end if;
 if effective_month<=current_date then raise exception using errcode='23514',message='Estimate effective month must start in the future';end if;
 select * into strict f from private.fixed_assets where id=target_fixed_asset;select * into strict c from private.asset_capitalizations where fixed_asset_id=f.id;
 if f.status<>'active' or f.profile_snapshot->>'method'='none' or residual_amount>(private.fa_lifecycle_balances(f.id)->>'gross')::numeric then raise exception using errcode='23514',message='Active depreciable asset and residual not exceeding cost required';end if;
 if exists(select 1 from private.fixed_asset_estimate_revisions q where q.fixed_asset_id=f.id and (q.status='pending' or (q.status='approved' and q.effective_month>current_date))) then raise exception using errcode='23514',message='Existing pending or future estimate revision';end if;
 select * into strict cat from private.fixed_asset_categories where id=f.category_id for share;select * into strict p from private.depreciation_profiles where id=cat.default_profile_id for share;
 insert into private.fixed_asset_estimate_revisions(command_id,fixed_asset_id,effective_month,method,remaining_life_months,annual_rate,residual_amount,category_policy_snapshot,previous_estimate_snapshot,reason,evidence_reference,requested_by)
 values(command_id,f.id,effective_month,new_method,remaining_life_months,annual_rate,residual_amount,to_jsonb(cat)||jsonb_build_object('method',p.method),private.fa_estimate_as_of(f,c,private.fa_month_start(current_date)),why,evidence,auth.uid()) returning * into r;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('fixed_asset_estimate_revisions',r.id::text,'fixed_asset_estimate_requested',auth.uid(),to_jsonb(r));return r.id;
end $$;

-- Positive-cost operational completion for a fully recognized active asset records the actual cost,
-- but the legacy accrual trigger must not post it. Unrecognized operational assets retain legacy behavior.
create function private.fa_defer_recognized_maintenance() returns trigger language plpgsql security definer set search_path='' as $$
declare n integer;q numeric;total numeric;
begin
 if tg_op='INSERT' then
 if new.financial_deferred then raise exception using errcode='23514',message='Deferred financial handling assigned by completion only';end if;return new;end if;
 if old.financial_deferred and (new.status is distinct from old.status or new.actual_cost is distinct from old.actual_cost or new.asset_id is distinct from old.asset_id or new.completed_at is distinct from old.completed_at or new.financial_deferred is distinct from old.financial_deferred) then raise exception using errcode='23514',message='Deferred maintenance financial source is immutable';end if;
 if old.status='open' and new.status='completed' then
 select count(*),sum(f.quantity) into n,q from private.fixed_assets f where f.operational_asset_id=new.asset_id and f.status='active';
 if n>0 and coalesce(new.actual_cost,0)>0 then
 select total_quantity into total from public.assets where id=new.asset_id;
 if n<>1 or q<>total then raise exception using errcode='23514',message='Maintenance allocation across multiple or partially recognized assets is not supported';end if;
 perform private.accounting_assert_date_open(new.completed_at::date);
 new.financial_deferred:=true;
 else new.financial_deferred:=false;end if;
 elsif new.financial_deferred is distinct from old.financial_deferred then raise exception using errcode='23514',message='Deferred financial handling assigned by completion only';end if;
 return new;
end $$;
create trigger aa_fa_defer_maintenance before insert or update on public.asset_maintenance_orders for each row execute function private.fa_defer_recognized_maintenance();
revoke all on function private.fa_defer_recognized_maintenance() from public,anon,authenticated;

create or replace function private.accounting_asset_maintenance_gl_trigger()
returns trigger
language plpgsql
security definer
set search_path=''
as $$
declare
  actor uuid:=coalesce(auth.uid(),new.completed_by,new.created_by);
  event_date date:=coalesce(new.completed_at::date,current_date);
  asset_row public.assets%rowtype;
  maintenance_expense_account uuid;
  maintenance_credit_account uuid;
  amount_base numeric(18,2);
  reference_value text;
begin
  if old.status='open'
     and new.status='completed'
     and old.status is distinct from new.status then

    if new.financial_deferred then return new;end if;
    amount_base:=round(coalesce(new.actual_cost,0),2);

    if amount_base<0 then
      raise exception using errcode='23514',
        message='Negative asset maintenance cost is not allowed';
    end if;

    -- Zero-cost maintenance completion has no financial value.
    if amount_base=0 then
      return new;
    end if;

    if not private.accounting_source_event_in_scope(event_date) then
      return new;
    end if;

    select * into asset_row
    from public.assets
    where id=new.asset_id;

    if not found then
      raise exception using errcode='23503',
        message='Asset was not found for accounting maintenance';
    end if;

    maintenance_expense_account:=private.accounting_resolve_mapping(
      'asset_maintenance_expense','global',''
    );
    maintenance_credit_account:=private.accounting_resolve_mapping(
      'asset_maintenance_credit','global',''
    );
    reference_value:=coalesce(
      nullif(btrim(new.maintenance_code),''),
      'asset_maintenance:'||new.id::text
    );

    perform private.accounting_post_source_journal(
      'assets',
      'asset_maintenance_cost_posted',
      new.id::text,
      event_date,
      'صيانة أصل — '||asset_row.asset_code,
      reference_value,
      null,
      jsonb_build_array(
        jsonb_build_object(
          'account_id',maintenance_expense_account,
          'debit',amount_base,
          'credit',0,
          'description','تكلفة صيانة فعلية — '||asset_row.asset_code,
          'source_line_id','asset_maintenance_expense',
          'reference',reference_value
        ),
        jsonb_build_object(
          'account_id',maintenance_credit_account,
          'debit',0,
          'credit',amount_base,
          'description','مقابل تكلفة صيانة — '||asset_row.asset_code,
          'source_line_id','asset_maintenance_credit',
          'reference',reference_value
        )
      ),
      actor
    );

    return new;
  end if;

  return new;
end
$$;

create function private.fa_guard_lifecycle_period_lock() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new.status='locked' and old.status is distinct from new.status then
 if not pg_try_advisory_xact_lock(hashtextextended('fixed_assets_depreciation_v1',0)) then raise exception using errcode='55P03',message='Fixed asset lifecycle is being updated; retry period lock';end if;
 if exists(select 1 from private.fixed_asset_lifecycle_events e where e.status in ('pending','approved') and e.entry_date between new.period_start and new.period_end) or exists(select 1 from public.asset_maintenance_orders m where m.financial_deferred and m.completed_at::date between new.period_start and new.period_end and not exists(select 1 from private.fixed_asset_lifecycle_events e where e.maintenance_order_id=m.id and e.status='posted' and e.entry_date<=new.period_end)) then raise exception using errcode='23514',message='Resolve pending lifecycle and deferred maintenance before locking period';end if;
 end if;return new;
end $$;
create trigger fa_lifecycle_period_lock_guard before update of status on public.accounting_periods for each row execute function private.fa_guard_lifecycle_period_lock();
revoke all on function private.fa_guard_lifecycle_period_lock() from public,anon,authenticated;

-- Gains on disposal are other gains, not revenue or gross profit.
-- Dedicated Profit & Loss report derived from the posted general ledger.
-- Additive reporting RPC only; no operational data is mutated.

create or replace function public.get_accounting_profit_loss(
  date_from date default null,
  date_to date default null,
  target_project uuid default null
)
returns jsonb
language plpgsql
stable
security definer
set search_path=''
as $$
declare
  settings_row public.accounting_settings%rowtype;
  from_date date;
  to_date date;
  result jsonb;
begin
  perform private.accounting_report_assert_access();

  select *
  into settings_row
  from public.accounting_settings
  where id=true;

  to_date:=coalesce(date_to,current_date);
  from_date:=coalesce(
    date_from,
    settings_row.activation_date,
    (select min(j.entry_date)
       from public.accounting_journal_entries j
      where j.status in ('posted','reversed')),
    to_date
  );

  if from_date>to_date then
    raise exception using
      errcode='22007',
      message='Invalid profit and loss date range';
  end if;

  with recursive
  depth_tree as (
    select a.id,a.parent_id,1 as depth
    from public.accounting_accounts a
    where a.parent_id is null

    union all

    select c.id,c.parent_id,p.depth+1
    from public.accounting_accounts c
    join depth_tree p on p.id=c.parent_id
  ),
  descendants as (
    select a.id as ancestor_id,a.id as descendant_id
    from public.accounting_accounts a

    union all

    select d.ancestor_id,c.id
    from descendants d
    join public.accounting_accounts c on c.parent_id=d.descendant_id
  ),
  pnl_accounts as (
    select a.id
    from public.accounting_accounts a
    where a.account_type in ('revenue','cost_of_sales','expense')
  ),
  direct as (
    select
      l.account_id,
      coalesce(sum(l.debit),0)::numeric(18,2) as debit,
      coalesce(sum(l.credit),0)::numeric(18,2) as credit,
      coalesce(sum(
        case
          when a.account_type='revenue' then l.credit-l.debit
          when a.account_type in ('cost_of_sales','expense') then l.debit-l.credit
          else 0
        end
      ),0)::numeric(18,2) as amount
    from public.accounting_journal_lines l
    join public.accounting_journal_entries j on j.id=l.journal_entry_id
    join public.accounting_accounts a on a.id=l.account_id
    where j.status in ('posted','reversed')
      and j.entry_date between from_date and to_date
      and a.account_type in ('revenue','cost_of_sales','expense')
      and (target_project is null or coalesce(l.project_id,j.project_id)=target_project)
    group by l.account_id
  ),
  rows as (
    select
      a.id,
      a.account_code,
      a.name_ar,
      a.name_en,
      a.parent_id,
      case when a.account_code='4.5' then 'disposal_gain' else a.account_type end as account_type,
      a.is_posting,
      a.is_active,
      coalesce(dt.depth,1) as depth,
      coalesce(sum(d.amount),0)::numeric(18,2) as amount
    from public.accounting_accounts a
    join pnl_accounts p on p.id=a.id
    left join depth_tree dt on dt.id=a.id
    left join descendants x
      on x.ancestor_id=a.id
     and x.descendant_id in (select id from pnl_accounts)
    left join direct d on d.account_id=x.descendant_id and (a.account_code='4.5' or x.descendant_id not in (select id from public.accounting_accounts where account_code='4.5'))
    group by
      a.id,a.account_code,a.name_ar,a.name_en,a.parent_id,
      a.account_type,a.is_posting,a.is_active,dt.depth
  ),
  totals as (
    select
      coalesce(sum(
        case when a.account_type='revenue' and a.account_code<>'4.5' then l.credit-l.debit else 0 end
      ),0)::numeric(18,2) as revenue,
      coalesce(sum(case when a.account_code='4.5' then l.credit-l.debit else 0 end),0)::numeric(18,2) as disposal_gain,
      coalesce(sum(
        case when a.account_type='cost_of_sales' then l.debit-l.credit else 0 end
      ),0)::numeric(18,2) as cost_of_sales,
      coalesce(sum(
        case when a.account_type='expense' then l.debit-l.credit else 0 end
      ),0)::numeric(18,2) as expenses
    from public.accounting_journal_lines l
    join public.accounting_journal_entries j on j.id=l.journal_entry_id
    join public.accounting_accounts a on a.id=l.account_id
    where j.status in ('posted','reversed')
      and j.entry_date between from_date and to_date
      and a.account_type in ('revenue','cost_of_sales','expense')
      and (target_project is null or coalesce(l.project_id,j.project_id)=target_project)
  )
  select jsonb_build_object(
    'period',jsonb_build_object('from',from_date,'to',to_date),
    'project_id',target_project,
    'rows',coalesce(
      (
        select jsonb_agg(
          to_jsonb(r)
          order by string_to_array(r.account_code,'.')::text[]
        )
        from rows r
        where abs(r.amount)>=0.005
      ),
      '[]'::jsonb
    ),
    'summary',(
      select jsonb_build_object(
        'revenue',t.revenue,
        'cost_of_sales',t.cost_of_sales,
        'gross_profit',t.revenue-t.cost_of_sales,
        'expenses',t.expenses,
        'disposal_gain',t.disposal_gain,
        'profit_loss',t.revenue-t.cost_of_sales-t.expenses+t.disposal_gain
      )
      from totals t
    )
  )
  into result;

  return result;
end
$$;

revoke all on function public.get_accounting_profit_loss(date,date,uuid)
  from public,anon;
grant execute on function public.get_accounting_profit_loss(date,date,uuid)
  to authenticated;
