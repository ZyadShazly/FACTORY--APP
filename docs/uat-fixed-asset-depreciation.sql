-- UAT phase 3: monthly depreciation and prospective estimate revisions.
-- No existing asset, capitalization, journal or category is rewritten.
create table private.fixed_asset_estimate_revisions(
 id uuid primary key default gen_random_uuid(), command_id uuid not null unique,
 fixed_asset_id uuid not null references private.fixed_assets(id) on delete restrict,
 effective_month date not null check(effective_month=date_trunc('month',effective_month)::date),
 method text not null check(method in ('straight_line','declining_balance')),
 remaining_life_months integer not null check(remaining_life_months between 1 and 1200),
 annual_rate numeric(9,4), residual_amount numeric(18,2) not null check(residual_amount>=0 and residual_amount<'Infinity'::numeric),
 category_policy_snapshot jsonb not null, previous_estimate_snapshot jsonb not null,
 reason text not null check(length(btrim(reason)) between 10 and 2000), evidence_reference text not null check(length(btrim(evidence_reference)) between 1 and 500),
 status text not null default 'pending' check(status in ('pending','approved','rejected','cancelled')),
 requested_by uuid not null references public.profiles(id), requested_at timestamptz not null default now(),
 decided_by uuid references public.profiles(id), decided_at timestamptz, decision_reason text,
 cancelled_by uuid references public.profiles(id), cancelled_at timestamptz,cancellation_reason text,
 check((method='straight_line' and annual_rate is null) or (method='declining_balance' and annual_rate>0 and annual_rate<=100 and annual_rate is not null)),
 check((decided_by is null and decided_at is null and decision_reason is null and status in ('pending','cancelled')) or (decided_by is not null and decided_by<>requested_by and decided_at is not null and decision_reason is not null and status in ('approved','rejected','cancelled'))),
 check((status='cancelled' and cancelled_by is not null and cancelled_at is not null and cancellation_reason is not null) or (status<>'cancelled' and cancelled_by is null and cancelled_at is null and cancellation_reason is null))
);
create unique index fa_estimate_pending_uq on private.fixed_asset_estimate_revisions(fixed_asset_id) where status='pending';
create unique index fa_estimate_effective_uq on private.fixed_asset_estimate_revisions(fixed_asset_id,effective_month) where status='approved';
create index fa_estimate_asset_idx on private.fixed_asset_estimate_revisions(fixed_asset_id);
alter table private.fixed_asset_estimate_revisions enable row level security;
revoke all on private.fixed_asset_estimate_revisions from public,anon,authenticated;

create table private.fixed_asset_depreciation_runs(
 id uuid primary key default gen_random_uuid(), command_id uuid not null unique,
 period_month date not null check(period_month=date_trunc('month',period_month)::date),
 period_end date not null check(period_end=(period_month+interval '1 month - 1 day')::date),
 status text not null default 'draft' check(status in ('draft','approved','posted','cancelled')),
 fingerprint text not null, asset_count integer not null check(asset_count>0), total_amount numeric(18,2) not null check(total_amount>=0 and total_amount<'Infinity'::numeric),
 created_by uuid not null references public.profiles(id), created_at timestamptz not null default now(),
 approved_by uuid references public.profiles(id), approved_at timestamptz, approval_reason text,
 posted_by uuid references public.profiles(id), posted_at timestamptz, journal_id uuid unique references public.accounting_journal_entries(id) on delete restrict,
 cancelled_by uuid references public.profiles(id), cancelled_at timestamptz,cancellation_reason text,
 check((approved_by is null and approved_at is null and approval_reason is null and status in ('draft','cancelled')) or (approved_by is not null and approved_by<>created_by and approved_at is not null and approval_reason is not null and status in ('approved','posted','cancelled'))),
 check((status='posted' and posted_by is not null and posted_at is not null and ((total_amount>0 and journal_id is not null) or (total_amount=0 and journal_id is null))) or (status<>'posted' and posted_by is null and posted_at is null and journal_id is null)),
 check((status='cancelled' and cancelled_by is not null and cancelled_at is not null and cancellation_reason is not null) or (status<>'cancelled' and cancelled_by is null and cancelled_at is null and cancellation_reason is null))
);
create unique index fa_depreciation_one_run_per_month on private.fixed_asset_depreciation_runs(period_month) where status<>'cancelled';
create table private.fixed_asset_depreciation_lines(
 id uuid primary key default gen_random_uuid(),
 run_id uuid not null references private.fixed_asset_depreciation_runs(id) on delete restrict,
 fixed_asset_id uuid not null references private.fixed_assets(id) on delete restrict,
 estimate_revision_id uuid references private.fixed_asset_estimate_revisions(id) on delete restrict,
 expense_account_id uuid not null references public.accounting_accounts(id),
 accumulated_account_id uuid not null references public.accounting_accounts(id),
 amount numeric(18,2) not null check(amount>=0 and amount<'Infinity'::numeric),
 opening_nbv numeric(18,2) not null check(opening_nbv>=0 and opening_nbv<'Infinity'::numeric),
 closing_nbv numeric(18,2) not null check(closing_nbv>=0 and closing_nbv=opening_nbv-amount),
 residual_amount numeric(18,2) not null check(residual_amount>=0 and residual_amount<'Infinity'::numeric),
 detail jsonb not null, unique(run_id,fixed_asset_id),
 check(amount<=greatest(0,opening_nbv-residual_amount))
);
create index fa_depreciation_line_asset_idx on private.fixed_asset_depreciation_lines(fixed_asset_id);
create index fa_depreciation_line_estimate_idx on private.fixed_asset_depreciation_lines(estimate_revision_id);
alter table private.fixed_asset_depreciation_runs enable row level security;
alter table private.fixed_asset_depreciation_lines enable row level security;
revoke all on private.fixed_asset_depreciation_runs,private.fixed_asset_depreciation_lines from public,anon,authenticated;
-- Serialized changes to recognized population, estimate revisions and depreciation runs.
create function private.fa_depreciation_lock() returns void language sql set search_path='' as $$
 select pg_advisory_xact_lock(hashtextextended('fixed_assets_depreciation_v1',0))
$$;
create function private.fa_month_start(d date) returns date language sql immutable strict set search_path='' as $$select date_trunc('month',d::timestamp)::date$$;
-- Months measured as actual days / actual days in each calendar month, exclusive end.
create function private.fa_weighted_months(start_date date,end_date date) returns numeric language sql immutable strict set search_path='' as $$
select greatest(0,((extract(year from end_date)-extract(year from start_date))*12+extract(month from end_date)-extract(month from start_date))::numeric
 +(end_date-private.fa_month_start(end_date))::numeric/((private.fa_month_start(end_date)+interval '1 month')::date-private.fa_month_start(end_date))
 -(start_date-private.fa_month_start(start_date))::numeric/((private.fa_month_start(start_date)+interval '1 month')::date-private.fa_month_start(start_date)))
$$;
-- Pure calculation: effective annual declining rate, calendar-day proration, final-life true-up.
create function private.fa_monthly_depreciation_amount(method text,epoch_nbv numeric,opening_nbv numeric,residual numeric,annual_rate numeric,remaining_weighted_months numeric,month_weight numeric,final_month boolean) returns numeric
language plpgsql immutable set search_path='' as $$
declare cap numeric:=greatest(0,opening_nbv-residual); raw numeric;
begin
 if cap=0 or month_weight<=0 then return 0;end if;
 if remaining_weighted_months<=0 then raise exception using errcode='23514',message='Expired asset life with undepreciated balance; review opening or estimate';end if;
 if final_month then return round(cap,2);end if;
 if method='straight_line' then raw:=greatest(0,epoch_nbv-residual)/remaining_weighted_months*month_weight;
 elsif method='declining_balance' then raw:=opening_nbv*(1-power(1-annual_rate/100,1::numeric/12))*month_weight;
 else raise exception using errcode='23514',message='Unsupported depreciation method';end if;
 return least(round(cap,2),greatest(0,round(raw,2)));
end $$;
create function private.fa_posted_depreciation(target_asset uuid,before_month date default null) returns numeric language sql stable set search_path='' as $$
 select coalesce(sum(l.amount),0) from private.fixed_asset_depreciation_lines l join private.fixed_asset_depreciation_runs r on r.id=l.run_id where l.fixed_asset_id=target_asset and r.status='posted' and (before_month is null or r.period_month<before_month)
$$;
-- Prevent backdated population changes after a month has already been posted.
create function private.fa_guard_recognition_after_depreciation() returns trigger language plpgsql security definer set search_path='' as $$
declare f private.fixed_assets%rowtype;
begin
 perform private.fa_depreciation_lock();
 if new.in_service_date is null then return new;end if;
 if tg_op='UPDATE' and new.in_service_date is not distinct from old.in_service_date and new.recognition_date is not distinct from old.recognition_date then return new;end if;
 select * into strict f from private.fixed_assets where id=new.fixed_asset_id;
 if f.profile_snapshot->>'method'<>'none' and exists(select 1 from private.fixed_asset_depreciation_runs r where r.status='posted' and r.period_end>=greatest(new.in_service_date,new.recognition_date)) then raise exception using errcode='23514',message='Recognition or readiness falls in an already posted depreciation month; correction workflow required';end if;
 return new;
end $$;
create trigger fa_recognition_depreciation_guard before insert or update of in_service_date,recognition_date on private.asset_capitalizations for each row execute function private.fa_guard_recognition_after_depreciation();

create function private.fa_estimate_as_of(f private.fixed_assets,c private.asset_capitalizations,target_month date) returns jsonb language plpgsql stable set search_path='' as $$
declare r private.fixed_asset_estimate_revisions%rowtype; epoch date; finish date; base numeric; method text; residual numeric; rate numeric; life integer;rev uuid;
begin
 select * into r from private.fixed_asset_estimate_revisions q where q.fixed_asset_id=f.id and q.status='approved' and q.effective_month<=target_month order by q.effective_month desc limit 1;
 if found then
 epoch:=r.effective_month;finish:=(epoch+make_interval(months=>r.remaining_life_months))::date;base:=c.gross_cost-c.opening_accumulated-private.fa_posted_depreciation(f.id,epoch);
 method:=r.method;residual:=r.residual_amount;rate:=r.annual_rate;life:=r.remaining_life_months;rev:=r.id;
 else
 epoch:=greatest(c.in_service_date,c.recognition_date);life:=(f.profile_snapshot->>'useful_life_months')::integer;
 finish:=(c.in_service_date+make_interval(months=>life))::date;base:=c.gross_cost-c.opening_accumulated;method:=f.profile_snapshot->>'method';residual:=c.residual_amount;rate:=(f.profile_snapshot->>'annual_rate')::numeric;
 end if;
 return jsonb_build_object('epoch_start',epoch,'life_end_exclusive',finish,'epoch_nbv',base,'method',method,'residual_amount',residual,'annual_rate',rate,'life_months',life,'estimate_revision_id',rev);
end $$;
-- Explicit debit destination; one debit only, never a second automatic production cost.
create table private.fixed_asset_depreciation_charge_routes(
 id uuid primary key default gen_random_uuid(),command_id uuid not null unique,
 fixed_asset_id uuid not null references private.fixed_assets(id) on delete restrict,
 effective_month date not null check(effective_month=date_trunc('month',effective_month)::date),
 revision_no integer not null check(revision_no>0),
 charge_kind text not null check(charge_kind in ('period_expense','production_overhead')),
 account_id uuid not null references public.accounting_accounts(id),
 reason text not null check(length(btrim(reason)) between 1 and 2000),
 created_by uuid not null references public.profiles(id),created_at timestamptz not null default now(),
 unique(fixed_asset_id,revision_no)
);
create index fa_charge_route_effective_idx on private.fixed_asset_depreciation_charge_routes(fixed_asset_id,effective_month desc,revision_no desc);
alter table private.fixed_asset_depreciation_charge_routes enable row level security;
revoke all on private.fixed_asset_depreciation_charge_routes from public,anon,authenticated;
create function private.fa_charge_route_as_of(target_asset uuid,target_month date) returns private.fixed_asset_depreciation_charge_routes language sql stable set search_path='' as $$
 select r from private.fixed_asset_depreciation_charge_routes r where r.fixed_asset_id=target_asset and r.effective_month<=target_month order by r.effective_month desc,r.revision_no desc limit 1
$$;
create function private.fa_production_overhead_account() returns uuid language plpgsql stable set search_path='' as $$
declare x uuid;
begin
 select a.id into strict x from public.accounting_account_mappings m join public.accounting_accounts a on a.id=m.account_id where m.mapping_key='production_overhead_clearing' and m.scope_type='global' and m.scope_value='' and m.is_active and a.is_active and a.is_posting and a.account_type='expense' and a.is_contra and a.normal_balance='credit';
 if x=private.fixed_asset_posting_account('6.11','expense',false) then raise exception using errcode='23514',message='Production overhead clearing must differ from period depreciation expense';end if;
 return x;
exception when no_data_found or too_many_rows then raise exception using errcode='23514',message='Valid global production overhead clearing mapping required';
end $$;
create function public.set_fixed_asset_depreciation_charge(target_asset uuid,effective_month date,charge_kind text,reason text,command_id uuid) returns uuid language plpgsql security definer set search_path='' as $$
declare f private.fixed_assets%rowtype;c private.asset_capitalizations%rowtype;r private.fixed_asset_depreciation_charge_routes%rowtype;account uuid;n integer;why text:=btrim(reason);
begin
 if not private.fixed_asset_post_allowed() then raise exception using errcode='42501',message='Depreciation charge setup permission required';end if;
 if command_id is null or effective_month is null or effective_month<>private.fa_month_start(effective_month) or charge_kind is null or charge_kind not in ('period_expense','production_overhead') or why is null or length(why) not between 1 and 2000 then raise exception using errcode='22023',message='Charge destination, month and reason required';end if;
 perform private.fa_depreciation_lock();
 select * into r from private.fixed_asset_depreciation_charge_routes q where q.command_id=set_fixed_asset_depreciation_charge.command_id;
 if found then if r.created_by=auth.uid() and r.fixed_asset_id=target_asset and r.effective_month=set_fixed_asset_depreciation_charge.effective_month and r.charge_kind=set_fixed_asset_depreciation_charge.charge_kind and r.reason=why then return r.id;end if;raise exception using errcode='23514',message='Charge setup command already used';end if;
 select * into strict f from private.fixed_assets where id=target_asset;
 select * into strict c from private.asset_capitalizations where fixed_asset_id=f.id;
 if f.status<>'active' or f.profile_snapshot->>'method'='none' or effective_month<private.fa_month_start(greatest(c.in_service_date,c.recognition_date)) then raise exception using errcode='23514',message='Charge setup requires active depreciable asset and valid month';end if;
 if exists(select 1 from private.fixed_asset_depreciation_lines l join private.fixed_asset_depreciation_runs d on d.id=l.run_id where l.fixed_asset_id=f.id and d.status='posted' and d.period_month>=set_fixed_asset_depreciation_charge.effective_month) then raise exception using errcode='23514',message='Charge destination cannot change posted depreciation';end if;
 account:=case when charge_kind='production_overhead' then private.fa_production_overhead_account() else private.fixed_asset_posting_account('6.11','expense',false) end;
 select coalesce(max(revision_no),0)+1 into n from private.fixed_asset_depreciation_charge_routes where fixed_asset_id=f.id;
 insert into private.fixed_asset_depreciation_charge_routes(command_id,fixed_asset_id,effective_month,revision_no,charge_kind,account_id,reason,created_by)
 values(command_id,f.id,effective_month,n,charge_kind,account,why,auth.uid()) returning * into r;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('fixed_asset_depreciation_charge_routes',r.id::text,'fixed_asset_depreciation_charge_set',auth.uid(),to_jsonb(r));return r.id;
end $$;

create function private.fa_calculate_depreciation_month(target_month date) returns jsonb language plpgsql stable set search_path='' as $$
declare e date:=(target_month+interval '1 month')::date; x record; f private.fixed_assets%rowtype;c private.asset_capitalizations%rowtype; policy jsonb; start_date date; epoch date;finish date;days integer;month_days integer:=e-target_month;weight numeric;opening_nbv numeric;accum numeric;residual numeric;amount numeric;expense uuid;ac uuid;route private.fixed_asset_depreciation_charge_routes%rowtype;charge_code text;prior_count integer;required_count integer;rows jsonb:='[]'::jsonb;total numeric:=0;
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
 accum:=c.opening_accumulated+private.fa_posted_depreciation(f.id,target_month);opening_nbv:=c.gross_cost-accum;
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
 rows:=rows||jsonb_build_array(policy||jsonb_build_object('fixed_asset_id',f.id,'asset_code',x.asset_code,'asset_name',x.name,'gross_cost',c.gross_cost,'recognition_date',c.recognition_date,'in_service_date',c.in_service_date,'days',days,'month_days',month_days,'opening_accumulated',accum,'opening_nbv',opening_nbv,'amount',amount,'closing_nbv',opening_nbv-amount,'expense_account_id',expense,'accumulated_account_id',ac,'charge_kind',coalesce(route.charge_kind,'unconfigured'),'charge_route_id',route.id,'charge_account_code',charge_code,'charge_configured',route.id is not null,'terminal_adjustment',finish<=e and amount>0,'partial_month_policy','actual_days'));
 total:=total+amount;
 end loop;
 return jsonb_build_object('rows',rows,'total_amount',total,'asset_count',jsonb_array_length(rows),'period_month',target_month,'period_end',e-1,'fingerprint',md5(rows::text));
end $$;
create function private.fa_assert_month_open(target_month date) returns void language plpgsql set search_path='' as $$
declare ending date:=(target_month+interval '1 month - 1 day')::date;
begin
 perform 1 from public.accounting_periods where period_start=target_month and period_end=ending and status='open' for share;
 if not found then raise exception using errcode='23514',message='An open calendar accounting month is required';end if;
 perform private.accounting_assert_date_open(ending);
end $$;
create function public.preview_fixed_asset_depreciation(target_month date) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare r private.fixed_asset_depreciation_runs%rowtype; result jsonb;
begin
 if not private.fixed_asset_access(false) then raise exception using errcode='42501',message='Fixed asset financial permission required';end if;
 select * into r from private.fixed_asset_depreciation_runs where period_month=target_month and status='posted';
 if found then return jsonb_build_object('period_month',r.period_month,'period_end',r.period_end,'rows',(select coalesce(jsonb_agg(l.detail order by l.fixed_asset_id),'[]'::jsonb) from private.fixed_asset_depreciation_lines l where l.run_id=r.id),'total_amount',r.total_amount,'asset_count',r.asset_count,'fingerprint',r.fingerprint,'posted',true,'run_id',r.id,'can_post_date',false);end if;
 result:=private.fa_calculate_depreciation_month(target_month);
 return result||jsonb_build_object('posted',false,'can_post_date',(result->>'period_end')::date<=current_date,'period_open',exists(select 1 from public.accounting_periods p where p.period_start=target_month and p.period_end=(result->>'period_end')::date and p.status='open'));
end $$;
create function public.prepare_fixed_asset_depreciation(target_month date,expected_fingerprint text,command_id uuid) returns uuid language plpgsql security definer set search_path='' as $$
declare r private.fixed_asset_depreciation_runs%rowtype; calc jsonb;
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 if command_id is null or expected_fingerprint is null then raise exception using errcode='22023',message='Preview identity required';end if;
 perform private.fa_depreciation_lock();
 select * into r from private.fixed_asset_depreciation_runs q where q.command_id=prepare_fixed_asset_depreciation.command_id;
 if found then if r.created_by=auth.uid() and r.period_month=target_month and r.fingerprint=expected_fingerprint then return r.id;end if;raise exception using errcode='23514',message='Depreciation command already used';end if;
 if exists(select 1 from private.fixed_asset_depreciation_runs where period_month=target_month and status<>'cancelled') then raise exception using errcode='23514',message='Existing depreciation run for month; review or cancel it';end if;
 calc:=private.fa_calculate_depreciation_month(target_month);perform private.fa_assert_month_open(target_month);
 if calc->>'fingerprint'<>expected_fingerprint then raise exception using errcode='23514',message='Depreciation preview changed; refresh before saving';end if;
 if (calc->>'asset_count')::integer=0 then raise exception using errcode='23514',message='No eligible depreciable assets';end if;
 if exists(select 1 from jsonb_array_elements(calc->'rows') v where not (v->>'charge_configured')::boolean) then raise exception using errcode='23514',message='Configure depreciation charge destination for every eligible asset before saving';end if;
 insert into private.fixed_asset_depreciation_runs(command_id,period_month,period_end,fingerprint,asset_count,total_amount,created_by) values(command_id,target_month,(calc->>'period_end')::date,expected_fingerprint,(calc->>'asset_count')::integer,(calc->>'total_amount')::numeric,auth.uid()) returning * into r;
 insert into private.fixed_asset_depreciation_lines(run_id,fixed_asset_id,estimate_revision_id,expense_account_id,accumulated_account_id,amount,opening_nbv,closing_nbv,residual_amount,detail)
 select r.id,(v->>'fixed_asset_id')::uuid,(v->>'estimate_revision_id')::uuid,(v->>'expense_account_id')::uuid,(v->>'accumulated_account_id')::uuid,(v->>'amount')::numeric,(v->>'opening_nbv')::numeric,(v->>'closing_nbv')::numeric,(v->>'residual_amount')::numeric,v from jsonb_array_elements(calc->'rows') v;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('fixed_asset_depreciation_runs',r.id::text,'fixed_asset_depreciation_prepared',auth.uid(),to_jsonb(r));return r.id;
end $$;
create function private.fa_assert_run_current(r private.fixed_asset_depreciation_runs) returns void language plpgsql set search_path='' as $$
declare calc jsonb;stored jsonb;
begin
 if r.period_end>current_date then raise exception using errcode='23514',message='Depreciation may only be approved or posted on or after month end';end if;
 perform private.fa_assert_month_open(r.period_month);
 calc:=private.fa_calculate_depreciation_month(r.period_month);
 select coalesce(jsonb_agg(l.detail order by l.fixed_asset_id),'[]'::jsonb) into stored from private.fixed_asset_depreciation_lines l where l.run_id=r.id;
 if calc->>'fingerprint'<>r.fingerprint or calc->'rows'<>stored or (calc->>'total_amount')::numeric<>r.total_amount then raise exception using errcode='23514',message='Depreciation run is stale; cancel and prepare again';end if;
end $$;
create function public.approve_fixed_asset_depreciation(target_run uuid,reason text) returns uuid language plpgsql security definer set search_path='' as $$
declare r private.fixed_asset_depreciation_runs%rowtype;q private.fixed_asset_depreciation_runs%rowtype;why text:=btrim(reason);
begin
 if not private.fixed_asset_post_allowed() then raise exception using errcode='42501',message='Fixed asset posting permission required';end if;
 if why is null or length(why) not between 1 and 2000 then raise exception using errcode='22023',message='Approval reason required';end if;
 perform private.fa_depreciation_lock();select * into strict r from private.fixed_asset_depreciation_runs where id=target_run for update;
 if r.created_by=auth.uid() then raise exception using errcode='42501',message='Preparer cannot approve own depreciation run';end if;
 if r.status in ('approved','posted') and r.approved_by=auth.uid() and r.approval_reason=why then return r.id;end if;
 if r.status<>'draft' then raise exception using errcode='23514',message='Draft depreciation run required';end if;
 perform private.fa_assert_run_current(r);
 update private.fixed_asset_depreciation_runs set status='approved',approved_by=auth.uid(),approved_at=now(),approval_reason=why where id=r.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_asset_depreciation_runs',r.id::text,'fixed_asset_depreciation_approved',auth.uid(),to_jsonb(r),to_jsonb(q));return r.id;
end $$;
create function public.post_fixed_asset_depreciation(target_run uuid) returns uuid language plpgsql security definer set search_path='' as $$
declare r private.fixed_asset_depreciation_runs%rowtype;q private.fixed_asset_depreciation_runs%rowtype;j uuid;lines jsonb;
begin
 if not private.fixed_asset_post_allowed() then raise exception using errcode='42501',message='Fixed asset posting permission required';end if;
 perform private.fa_depreciation_lock();select * into strict r from private.fixed_asset_depreciation_runs where id=target_run for update;
 if r.status='posted' then return r.id;end if;
 if r.status<>'approved' then raise exception using errcode='23514',message='Approved depreciation run required';end if;
 perform private.fa_assert_run_current(r);
 if r.total_amount>0 then
 select jsonb_agg(jsonb_build_object('account_id',account_id,'debit',debit,'credit',credit,'description','إهلاك شهري '||to_char(r.period_month,'YYYY-MM')) order by account_id,debit desc) into lines from (
 select expense_account_id account_id,sum(amount) debit,0::numeric credit from private.fixed_asset_depreciation_lines where run_id=r.id and amount>0 group by expense_account_id
 union all select accumulated_account_id,0::numeric,sum(amount) from private.fixed_asset_depreciation_lines where run_id=r.id and amount>0 group by accumulated_account_id
 ) x;
 j:=private.accounting_post_source_journal('fixed_assets','monthly_depreciation_posted',r.id::text,r.period_end,'إهلاك الأصول الثابتة الشهري',to_char(r.period_month,'YYYY-MM'),null,lines,auth.uid());
 end if;
 update private.fixed_asset_depreciation_runs set status='posted',posted_by=auth.uid(),posted_at=now(),journal_id=j where id=r.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_asset_depreciation_runs',r.id::text,'fixed_asset_depreciation_posted',auth.uid(),to_jsonb(r),to_jsonb(q));return r.id;
end $$;
create function public.cancel_fixed_asset_depreciation(target_run uuid,reason text) returns void language plpgsql security definer set search_path='' as $$
declare r private.fixed_asset_depreciation_runs%rowtype;q private.fixed_asset_depreciation_runs%rowtype;why text:=btrim(reason);
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 if why is null or length(why) not between 1 and 2000 then raise exception using errcode='22023',message='Cancellation reason required';end if;
 perform private.fa_depreciation_lock();select * into strict r from private.fixed_asset_depreciation_runs where id=target_run for update;
 if r.status='cancelled' then return;end if;
 if r.status='posted' then raise exception using errcode='23514',message='Posted depreciation is protected; dedicated correction required';end if;
 if not private.fixed_asset_post_allowed() and (r.created_by<>auth.uid() or r.status<>'draft') then raise exception using errcode='42501',message='Depreciation cancellation permission required';end if;
 update private.fixed_asset_depreciation_runs set status='cancelled',cancelled_by=auth.uid(),cancelled_at=now(),cancellation_reason=why where id=r.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_asset_depreciation_runs',r.id::text,'fixed_asset_depreciation_cancelled',auth.uid(),to_jsonb(r),to_jsonb(q));
end $$;
create function public.get_fixed_asset_depreciation_run(target_run uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare result jsonb;
begin
 if not private.fixed_asset_access(false) then raise exception using errcode='42501',message='Fixed asset financial permission required';end if;
 select to_jsonb(r)||jsonb_build_object('journal_number',j.entry_number,'rows',(select coalesce(jsonb_agg(l.detail order by l.fixed_asset_id),'[]'::jsonb) from private.fixed_asset_depreciation_lines l where l.run_id=r.id)) into result from private.fixed_asset_depreciation_runs r left join public.accounting_journal_entries j on j.id=r.journal_id where r.id=target_run;
 if result is null then raise exception 'Depreciation run not found';end if;return result;
end $$;
-- Prospective changes, independent approval, no mutation of original profile or posted lines.
create function public.request_fixed_asset_estimate(target_fixed_asset uuid,effective_month date,new_method text,remaining_life_months integer,annual_rate numeric,residual_amount numeric,reason text,evidence_reference text,command_id uuid) returns uuid language plpgsql security definer set search_path='' as $$
declare f private.fixed_assets%rowtype;c private.asset_capitalizations%rowtype;cat private.fixed_asset_categories%rowtype;p private.depreciation_profiles%rowtype;r private.fixed_asset_estimate_revisions%rowtype;why text:=btrim(reason);evidence text:=btrim(evidence_reference);
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 if command_id is null or effective_month is null or effective_month<>private.fa_month_start(effective_month) or new_method is null or new_method not in ('straight_line','declining_balance') or remaining_life_months is null or remaining_life_months not between 1 and 1200 or residual_amount is null or residual_amount::text in ('NaN','Infinity','-Infinity') or residual_amount<0 or residual_amount<>round(residual_amount,2) or why is null or length(why) not between 10 and 2000 or evidence is null or length(evidence) not between 1 and 500 or (new_method='straight_line' and annual_rate is not null) or (new_method='declining_balance' and (annual_rate is null or annual_rate::text in ('NaN','Infinity','-Infinity') or annual_rate<=0 or annual_rate>100 or annual_rate<>round(annual_rate,4))) then raise exception using errcode='22023',message='Valid future estimate, method, life, residual, evidence and reason required';end if;
 perform private.fa_depreciation_lock();
 select * into r from private.fixed_asset_estimate_revisions q where q.command_id=request_fixed_asset_estimate.command_id;
 if found then if r.requested_by=auth.uid() and r.fixed_asset_id=target_fixed_asset and r.effective_month=request_fixed_asset_estimate.effective_month and r.method=new_method and r.remaining_life_months=request_fixed_asset_estimate.remaining_life_months and r.annual_rate is not distinct from request_fixed_asset_estimate.annual_rate and r.residual_amount=request_fixed_asset_estimate.residual_amount and r.reason=why and r.evidence_reference=evidence then return r.id;end if;raise exception using errcode='23514',message='Estimate command already used';end if;
 if effective_month<=current_date then raise exception using errcode='23514',message='Estimate effective month must start in the future';end if;
 select * into strict f from private.fixed_assets where id=target_fixed_asset;select * into strict c from private.asset_capitalizations where fixed_asset_id=f.id;
 if f.status<>'active' or f.profile_snapshot->>'method'='none' or residual_amount>c.gross_cost then raise exception using errcode='23514',message='Active depreciable asset and residual not exceeding cost required';end if;
 if exists(select 1 from private.fixed_asset_estimate_revisions q where q.fixed_asset_id=f.id and (q.status='pending' or (q.status='approved' and q.effective_month>current_date))) then raise exception using errcode='23514',message='Existing pending or future estimate revision';end if;
 select * into strict cat from private.fixed_asset_categories where id=f.category_id for share;select * into strict p from private.depreciation_profiles where id=cat.default_profile_id for share;
 insert into private.fixed_asset_estimate_revisions(command_id,fixed_asset_id,effective_month,method,remaining_life_months,annual_rate,residual_amount,category_policy_snapshot,previous_estimate_snapshot,reason,evidence_reference,requested_by)
 values(command_id,f.id,effective_month,new_method,remaining_life_months,annual_rate,residual_amount,to_jsonb(cat)||jsonb_build_object('method',p.method),private.fa_estimate_as_of(f,c,private.fa_month_start(current_date)),why,evidence,auth.uid()) returning * into r;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('fixed_asset_estimate_revisions',r.id::text,'fixed_asset_estimate_requested',auth.uid(),to_jsonb(r));return r.id;
end $$;
create function public.review_fixed_asset_estimate(target_revision uuid,approve boolean,reason text) returns uuid language plpgsql security definer set search_path='' as $$
declare r private.fixed_asset_estimate_revisions%rowtype;q private.fixed_asset_estimate_revisions%rowtype;f private.fixed_assets%rowtype;cat private.fixed_asset_categories%rowtype;why text:=btrim(reason);
begin
 if not private.fixed_asset_post_allowed() then raise exception using errcode='42501',message='Fixed asset posting permission required';end if;
 if approve is null or why is null or length(why) not between 1 and 2000 then raise exception using errcode='22023',message='Decision reason required';end if;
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
end $$;
create function public.cancel_fixed_asset_estimate(target_revision uuid,reason text) returns void language plpgsql security definer set search_path='' as $$
declare r private.fixed_asset_estimate_revisions%rowtype;q private.fixed_asset_estimate_revisions%rowtype;why text:=btrim(reason);
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 if why is null or length(why) not between 1 and 2000 then raise exception using errcode='22023',message='Cancellation reason required';end if;
 perform private.fa_depreciation_lock();select * into strict r from private.fixed_asset_estimate_revisions where id=target_revision for update;
 if r.status='cancelled' then return;end if;
 if r.status not in ('pending','approved') or (r.status='approved' and r.effective_month<=current_date) then raise exception using errcode='23514',message='Effective or rejected estimate cannot be cancelled';end if;
 if not private.fixed_asset_post_allowed() and (r.requested_by<>auth.uid() or r.status<>'pending') then raise exception using errcode='42501',message='Estimate cancellation permission required';end if;
 update private.fixed_asset_estimate_revisions set status='cancelled',cancelled_by=auth.uid(),cancelled_at=now(),cancellation_reason=why where id=r.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_asset_estimate_revisions',r.id::text,'fixed_asset_estimate_cancelled',auth.uid(),to_jsonb(r),to_jsonb(q));
end $$;
create function public.get_fixed_asset_depreciation_workspace() returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if not private.fixed_asset_access(false) then raise exception using errcode='42501',message='Fixed asset financial permission required';end if;
 return jsonb_build_object('actor_id',auth.uid(),'can_prepare',private.fixed_asset_access(true),'can_post',private.fixed_asset_post_allowed(),'business_date',current_date,'current_month',private.fa_month_start(current_date),'next_month',(private.fa_month_start(current_date)+interval '1 month')::date,
 'periods',coalesce((select jsonb_agg(jsonb_build_object('month',period_start,'end',period_end,'status',status) order by period_start desc) from public.accounting_periods where period_start=private.fa_month_start(period_start) and period_end=(period_start+interval '1 month - 1 day')::date and period_start<=current_date),'[]'::jsonb),
 'runs',coalesce((select jsonb_agg(to_jsonb(r)||jsonb_build_object('journal_number',j.entry_number) order by r.period_month desc,r.created_at desc) from private.fixed_asset_depreciation_runs r left join public.accounting_journal_entries j on j.id=r.journal_id),'[]'::jsonb),
 'assets',coalesce((select jsonb_agg(jsonb_build_object('id',f.id,'asset_code',a.asset_code,'asset_name',a.name,'status',f.status,'gross_cost',c.gross_cost,'opening_accumulated',c.opening_accumulated,'posted_depreciation',private.fa_posted_depreciation(f.id),'nbv',c.gross_cost-c.opening_accumulated-private.fa_posted_depreciation(f.id),'in_service_date',c.in_service_date,'recognition_date',c.recognition_date,'original_method',f.profile_snapshot->>'method','charge_route',to_jsonb(private.fa_charge_route_as_of(f.id,private.fa_month_start(current_date))),'estimate',case when f.status='active' and f.profile_snapshot->>'method'<>'none' then private.fa_estimate_as_of(f,c,private.fa_month_start(current_date)) else jsonb_build_object('method',f.profile_snapshot->>'method','residual_amount',c.residual_amount) end) order by a.asset_code) from private.fixed_assets f join private.asset_capitalizations c on c.fixed_asset_id=f.id join public.assets a on a.id=f.operational_asset_id where f.status in ('active','cip')),'[]'::jsonb),
 'charge_routes',coalesce((select jsonb_agg(to_jsonb(r)||jsonb_build_object('asset_code',a.asset_code,'account_code',ac.account_code) order by r.created_at desc) from private.fixed_asset_depreciation_charge_routes r join private.fixed_assets f on f.id=r.fixed_asset_id join public.assets a on a.id=f.operational_asset_id join public.accounting_accounts ac on ac.id=r.account_id),'[]'::jsonb),
 'revisions',coalesce((select jsonb_agg(to_jsonb(r)||jsonb_build_object('asset_code',a.asset_code,'asset_name',a.name) order by r.requested_at desc) from private.fixed_asset_estimate_revisions r join private.fixed_assets f on f.id=r.fixed_asset_id join public.assets a on a.id=f.operational_asset_id),'[]'::jsonb));
end $$;
-- Extend existing reconciliation, including opening accumulated depreciation and all posted runs.
create or replace function public.get_fixed_asset_capitalization_reconciliation() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare result jsonb;
begin
 if not private.fixed_asset_access(false) then raise exception using errcode='42501',message='Fixed asset financial permission required';end if;
 with expected as (
 select case when f.status='cip' then (select id from public.accounting_accounts where account_code='1.2.07') else (f.category_snapshot->>'cost_account_id')::uuid end account_id,c.gross_cost net from private.asset_capitalizations c join private.fixed_assets f on f.id=c.fixed_asset_id where f.status in ('cip','active')
 union all select (f.category_snapshot->>'accumulated_depreciation_account_id')::uuid,-c.opening_accumulated from private.asset_capitalizations c join private.fixed_assets f on f.id=c.fixed_asset_id where c.opening_accumulated>0
 union all select l.accumulated_account_id,-l.amount from private.fixed_asset_depreciation_lines l join private.fixed_asset_depreciation_runs r on r.id=l.run_id where r.status='posted' and r.period_end<=current_date
 ),subledger as(select account_id,sum(net) net from expected group by account_id),
 gl as(select l.account_id,sum(l.debit-l.credit) net from public.accounting_journal_lines l join public.accounting_journal_entries j on j.id=l.journal_entry_id where j.status in ('posted','reversed') and j.entry_date<=current_date group by l.account_id),
 x as(select a.account_code code,a.name_ar name,coalesce(s.net,0) subledger,coalesce(g.net,0) gl,coalesce(g.net,0)-coalesce(s.net,0) difference from public.accounting_accounts a left join subledger s on s.account_id=a.id left join gl g on g.account_id=a.id where a.is_posting and a.account_code like '1.2.%')
 select coalesce(jsonb_agg(to_jsonb(x) order by code),'[]'::jsonb) into result from x;return result;
end $$;
-- Protect posted depreciation journal and source links from generic correction/reversal.
create function private.fa_guard_depreciation_journal() returns trigger language plpgsql security definer set search_path='' as $$
declare j1 uuid;j2 uuid;
begin
 if tg_table_name='accounting_journal_entries' then j1:=old.id;
 else if tg_op<>'INSERT' then j1:=old.journal_entry_id;end if;if tg_op<>'DELETE' then j2:=new.journal_entry_id;end if;end if;
 if exists(select 1 from private.fixed_asset_depreciation_runs r where r.status='posted' and r.journal_id in (j1,j2)) then raise exception using errcode='23514',message='Posted depreciation journal is protected; dedicated correction required';end if;
 if tg_op='DELETE' then return old;else return new;end if;
end $$;
create trigger fa_depreciation_journal_guard before update or delete on public.accounting_journal_entries for each row execute function private.fa_guard_depreciation_journal();
create trigger fa_depreciation_line_guard before insert or update or delete on public.accounting_journal_lines for each row execute function private.fa_guard_depreciation_journal();
create trigger fa_depreciation_source_guard before insert or update or delete on public.accounting_source_links for each row execute function private.fa_guard_depreciation_journal();
-- No retroactive edits or deletions through regular APIs.
create function private.fa_guard_depreciation_history() returns trigger language plpgsql set search_path='' as $$
begin
 if tg_op='DELETE' then raise exception using errcode='23514',message='Depreciation history cannot be deleted';end if;
 if tg_table_name='fixed_asset_depreciation_lines' then raise exception using errcode='23514',message='Depreciation calculation lines are immutable';end if;
 if tg_table_name='fixed_asset_depreciation_runs' and old.status='posted' then raise exception using errcode='23514',message='Posted depreciation run is immutable';end if;
 if tg_table_name='fixed_asset_estimate_revisions' then if old.status='approved' and old.effective_month<=current_date then raise exception using errcode='23514',message='Effective estimate revision is immutable';end if;end if;
 return new;
end $$;
create trigger fa_depreciation_run_history before update or delete on private.fixed_asset_depreciation_runs for each row execute function private.fa_guard_depreciation_history();
create trigger fa_depreciation_line_history before update or delete on private.fixed_asset_depreciation_lines for each row execute function private.fa_guard_depreciation_history();
create trigger fa_estimate_history before update or delete on private.fixed_asset_estimate_revisions for each row execute function private.fa_guard_depreciation_history();
revoke all on function private.fa_depreciation_lock(),private.fa_month_start(date),private.fa_weighted_months(date,date),private.fa_monthly_depreciation_amount(text,numeric,numeric,numeric,numeric,numeric,numeric,boolean),private.fa_posted_depreciation(uuid,date),private.fa_guard_recognition_after_depreciation(),private.fa_estimate_as_of(private.fixed_assets,private.asset_capitalizations,date),private.fa_calculate_depreciation_month(date),private.fa_assert_month_open(date),private.fa_assert_run_current(private.fixed_asset_depreciation_runs),private.fa_guard_depreciation_journal(),private.fa_guard_depreciation_history() from public,anon,authenticated;
revoke all on function public.preview_fixed_asset_depreciation(date),public.prepare_fixed_asset_depreciation(date,text,uuid),public.approve_fixed_asset_depreciation(uuid,text),public.post_fixed_asset_depreciation(uuid),public.cancel_fixed_asset_depreciation(uuid,text),public.get_fixed_asset_depreciation_run(uuid),public.request_fixed_asset_estimate(uuid,date,text,integer,numeric,numeric,text,text,uuid),public.review_fixed_asset_estimate(uuid,boolean,text),public.cancel_fixed_asset_estimate(uuid,text),public.get_fixed_asset_depreciation_workspace() from public,anon,authenticated;
grant execute on function public.preview_fixed_asset_depreciation(date),public.prepare_fixed_asset_depreciation(date,text,uuid),public.approve_fixed_asset_depreciation(uuid,text),public.post_fixed_asset_depreciation(uuid),public.cancel_fixed_asset_depreciation(uuid,text),public.get_fixed_asset_depreciation_run(uuid),public.request_fixed_asset_estimate(uuid,date,text,integer,numeric,numeric,text,text,uuid),public.review_fixed_asset_estimate(uuid,boolean,text),public.cancel_fixed_asset_estimate(uuid,text),public.get_fixed_asset_depreciation_workspace() to authenticated;
-- Avoid locking a calendar period with unposted eligible fixed asset depreciation.
create function private.fa_guard_period_depreciation_lock() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new.status='locked' and old.status is distinct from new.status and new.period_start=private.fa_month_start(new.period_start) and new.period_end=(new.period_start+interval '1 month - 1 day')::date then
 if not pg_try_advisory_xact_lock(hashtextextended('fixed_assets_depreciation_v1',0)) then raise exception using errcode='55P03',message='Fixed asset depreciation is being updated; retry period lock';end if;
 if exists(select 1 from private.fixed_assets f join private.asset_capitalizations c on c.fixed_asset_id=f.id where f.status='active' and f.profile_snapshot->>'method'<>'none' and greatest(c.in_service_date,c.recognition_date)<=new.period_end and not exists(select 1 from private.fixed_asset_depreciation_lines l join private.fixed_asset_depreciation_runs r on r.id=l.run_id where l.fixed_asset_id=f.id and r.period_month=new.period_start and r.status='posted')) then raise exception using errcode='23514',message='Post eligible fixed asset depreciation before locking the accounting month';end if;
 end if;return new;
end $$;
create trigger fa_period_depreciation_lock_guard before update of status on public.accounting_periods for each row execute function private.fa_guard_period_depreciation_lock();
create function private.fa_immutable_charge_route() returns trigger language plpgsql set search_path='' as $$
begin raise exception using errcode='23514',message='Depreciation charge history is immutable';end $$;
create trigger fa_charge_route_history before update or delete on private.fixed_asset_depreciation_charge_routes for each row execute function private.fa_immutable_charge_route();
revoke all on function private.fa_charge_route_as_of(uuid,date),private.fa_production_overhead_account(),private.fa_guard_period_depreciation_lock(),private.fa_immutable_charge_route() from public,anon,authenticated;
revoke all on function public.set_fixed_asset_depreciation_charge(uuid,date,text,text,uuid) from public,anon,authenticated;
grant execute on function public.set_fixed_asset_depreciation_charge(uuid,date,text,text,uuid) to authenticated;

notify pgrst,'reload schema';
