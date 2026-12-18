CREATE OR REPLACE FUNCTION private.fa_estimate_as_of(f private.fixed_assets, c private.asset_capitalizations, target_month date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
declare r private.fixed_asset_estimate_revisions%rowtype; epoch date; finish date; base numeric; method text; residual numeric; rate numeric; life integer;rev uuid;last_change date;change_snapshot jsonb;
begin
 select * into r from private.fixed_asset_estimate_revisions q where q.fixed_asset_id=f.id and q.status='approved' and q.effective_month<=target_month order by q.effective_month desc limit 1;
 if found then
 epoch:=r.effective_month;finish:=(epoch+make_interval(months=>r.remaining_life_months))::date;base:=c.gross_cost-c.opening_accumulated-private.fa_posted_depreciation(f.id,epoch);
 method:=r.method;residual:=r.residual_amount;rate:=r.annual_rate;life:=r.remaining_life_months;rev:=r.id;
 else
 epoch:=greatest(c.in_service_date,c.recognition_date);life:=(f.profile_snapshot->>'useful_life_months')::integer;
 finish:=(c.in_service_date+make_interval(months=>life))::date;base:=c.gross_cost-c.opening_accumulated;method:=f.profile_snapshot->>'method';residual:=c.residual_amount;rate:=(f.profile_snapshot->>'annual_rate')::numeric;
 end if;
 select coalesce((e.snapshot->>'next_depreciation_date')::date,e.entry_date+1),e.snapshot into last_change,change_snapshot
 from private.fixed_asset_lifecycle_events e where e.fixed_asset_id=f.id and e.status='posted' and e.event_kind in ('improvement','impairment') and e.entry_date<target_month order by e.entry_date desc,e.posted_at desc,e.id desc limit 1;
 if last_change is not null and last_change>=epoch then
 epoch:=last_change;
 if change_snapshot ? 'next_depreciation_date' and (rev is null or last_change>=r.effective_month) then base:=(change_snapshot->>'after_nbv')::numeric;
 else base:=(private.fa_lifecycle_balances(f.id,epoch)->>'nbv')::numeric;end if;
 elsif rev is not null then base:=(private.fa_lifecycle_balances(f.id,epoch)->>'nbv')::numeric;end if;
 return jsonb_build_object('epoch_start',epoch,'life_end_exclusive',finish,'epoch_nbv',base,'method',method,'residual_amount',residual,'annual_rate',rate,'life_months',life,'estimate_revision_id',rev);
end $function$;

-- UAT only. Interim depreciation is part of the approved lifecycle snapshot and journal.
-- Improvement ready day belongs to new basis; midmonth disposal day excluded.
create function private.fa_interim_depreciation(f private.fixed_assets,c private.asset_capitalizations,event_date date)
returns jsonb language plpgsql stable set search_path='' as $$
declare m date:=private.fa_month_start(event_date);ending date:=(m+interval '1 month')::date;last_event private.fixed_asset_lifecycle_events%rowtype;policy jsonb;b jsonb;start_at date;epoch date;finish date;days integer;amount numeric;expense uuid;ac uuid;route private.fixed_asset_depreciation_charge_routes%rowtype;
begin
 if f.profile_snapshot->>'method'='none' then return jsonb_build_object('amount',0,'days',0,'segment_start',event_date,'segment_end_exclusive',event_date);end if;
 select * into last_event from private.fixed_asset_lifecycle_events e where e.fixed_asset_id=f.id and e.status='posted' and e.event_kind='improvement' and e.snapshot ? 'next_depreciation_date' and e.entry_date>=m and e.entry_date<=event_date order by e.entry_date desc,e.posted_at desc,e.id desc limit 1;
 policy:=private.fa_estimate_as_of(f,c,case when last_event.id is null then m else last_event.entry_date+1 end);
 b:=private.fa_lifecycle_balances(f.id);
 epoch:=(policy->>'epoch_start')::date;finish:=(policy->>'life_end_exclusive')::date;
 start_at:=greatest(m,greatest(c.in_service_date,c.recognition_date),epoch);
 if last_event.id is not null then start_at:=greatest(start_at,(last_event.snapshot->>'next_depreciation_date')::date);end if;
 days:=greatest(0,least(event_date,finish)-start_at);
 if finish<=start_at and (b->>'nbv')::numeric>(policy->>'residual_amount')::numeric then raise exception using errcode='23514',message='Expired useful life with remaining depreciable value; review estimate';end if;
 amount:=private.fa_monthly_depreciation_amount(policy->>'method',(policy->>'epoch_nbv')::numeric,(b->>'nbv')::numeric,(policy->>'residual_amount')::numeric,(policy->>'annual_rate')::numeric,private.fa_weighted_months(epoch,finish),days::numeric/(ending-m),finish<=event_date);
 ac:=private.fixed_asset_snapshot_account(f,true);expense:=private.fixed_asset_posting_account('6.11','expense',false);
 if expense is distinct from (f.category_snapshot->>'depreciation_expense_account_id')::uuid then raise exception using errcode='23514',message='Saved depreciation expense account is no longer valid';end if;
 route:=private.fa_charge_route_as_of(f.id,m);
 if route.id is null then raise exception using errcode='23514',message='Configure depreciation charge destination before interim value event';end if;
 if route.charge_kind='production_overhead' then expense:=private.fa_production_overhead_account();end if;
 if expense<>route.account_id then raise exception using errcode='23514',message='Depreciation charge mapping changed; configure an unposted charge route';end if;
 return jsonb_build_object('amount',amount,'days',days,'segment_start',start_at,'segment_end_exclusive',event_date,'expense_account_id',expense,'accumulated_account_id',ac,'charge_route_id',route.id,'policy',policy);
end $$;
revoke all on function private.fa_interim_depreciation(private.fixed_assets,private.asset_capitalizations,date) from public,anon,authenticated;

CREATE OR REPLACE FUNCTION private.fa_lifecycle_plan(target_asset uuid, kind text, event_date date, amount numeric, vat numeric, cash_account uuid, maintenance_order uuid, ref text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
declare f private.fixed_assets%rowtype;c private.asset_capitalizations%rowtype;a public.assets%rowtype;m public.asset_maintenance_orders%rowtype;
 b jsonb;g numeric;acc numeric;imp numeric;nbv numeric;cost_delta numeric:=0;acc_delta numeric:=0;imp_delta numeric:=0;gain numeric:=0;loss numeric:=0;ln jsonb:='[]'::jsonb;expense uuid;cost_account uuid;acc_account uuid;imp_account uuid;policy jsonb;req_count integer;actual_count integer;first_month date;midmonth boolean;interim jsonb;interim_amount numeric:=0;pre_event jsonb;interim_lines jsonb:='[]'::jsonb;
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
 -- Month-end retains the original already-posted monthly workflow.
 midmonth:=event_date<>(private.fa_month_start(event_date)+interval '1 month - 1 day')::date;
 if not exists(select 1 from public.accounting_periods p where p.status='open' and p.period_start=private.fa_month_start(event_date) and p.period_end=(p.period_start+interval '1 month - 1 day')::date) then raise exception using errcode='23514',message='An open calendar accounting month is required';end if;
 if midmonth and kind not in ('improvement','sale') then raise exception using errcode='23514',message='Value events require an open calendar month end';end if;
 if midmonth and exists(select 1 from private.fixed_asset_depreciation_runs r where r.status='posted' and r.period_month>=private.fa_month_start(event_date)) then raise exception using errcode='23514',message='Interim event conflicts with posted depreciation month';end if;
 if midmonth and kind='improvement' and exists(select 1 from private.fixed_asset_lifecycle_events e where e.fixed_asset_id=f.id and e.status='posted' and e.event_kind='improvement' and e.entry_date=event_date) then raise exception using errcode='23514',message='Only one posted improvement per asset per day; combine additions';end if;
 if kind in ('sale','scrap') and exists(select 1 from private.fixed_asset_lifecycle_events e where e.fixed_asset_id=f.id and e.status='posted' and e.entry_date>event_date) then raise exception using errcode='23514',message='Cannot dispose before later posted asset activity';end if;
 if exists(select 1 from private.fixed_asset_lifecycle_events e where e.fixed_asset_id=f.id and e.status='posted' and e.event_kind<>'maintenance' and e.entry_date>event_date) or exists(select 1 from private.fixed_asset_depreciation_runs r where r.status='posted' and r.period_end>event_date) then raise exception using errcode='23514',message='Cannot backdate a value event before later posted activity';end if;
 if f.profile_snapshot->>'method'<>'none' then
 first_month:=private.fa_month_start(greatest(c.recognition_date,c.in_service_date));
 req_count:=((extract(year from event_date)-extract(year from first_month))*12+extract(month from event_date)-extract(month from first_month)+case when midmonth then 0 else 1 end)::integer;
 select count(*) into actual_count from private.fixed_asset_depreciation_lines l join private.fixed_asset_depreciation_runs r on r.id=l.run_id where l.fixed_asset_id=f.id and r.status='posted' and r.period_month>=first_month and r.period_end<=event_date;
 if actual_count<>req_count then raise exception using errcode='23514',message='Post depreciation through event month before value event';end if;
 end if;
 b:=private.fa_lifecycle_balances(f.id);g:=(b->>'gross')::numeric;acc:=(b->>'accumulated')::numeric;imp:=(b->>'impairment')::numeric;nbv:=(b->>'nbv')::numeric;
 pre_event:=b;
 if midmonth then
 interim:=private.fa_interim_depreciation(f,c,event_date);interim_amount:=(interim->>'amount')::numeric;
 if interim_amount>0 then
 interim_lines:=jsonb_build_array(jsonb_build_object('account_id',(interim->>'expense_account_id')::uuid,'debit',interim_amount,'credit',0,'description','إهلاك حتى اليوم السابق للعملية'),jsonb_build_object('account_id',(interim->>'accumulated_account_id')::uuid,'debit',0,'credit',interim_amount,'description','مجمع الإهلاك حتى العملية'));
 end if;
 acc:=acc+interim_amount;nbv:=nbv-interim_amount;b:=b||jsonb_build_object('accumulated',acc,'nbv',nbv);
 end if;
 if g<=0 or acc<0 or imp<0 or nbv<0 then raise exception using errcode='23514',message='Invalid fixed asset carrying balances';end if;
 cost_account:=private.fixed_asset_snapshot_account(f,false);
 imp_account:=private.fixed_asset_posting_account('1.2.91','asset',true);
 if acc>0 then acc_account:=private.fixed_asset_snapshot_account(f,true);end if;
 if kind='improvement' then
 if f.profile_snapshot->>'method'='none' then raise exception using errcode='23514',message='Nondepreciable asset improvement requires separate classification';end if;
 if a.operational_status<>'working' then raise exception using errcode='23514',message='Improvement must be completed and ready for use';end if;
 policy:=private.fa_estimate_as_of(f,c,event_date+1);
 if (policy->>'life_end_exclusive')::date<=event_date+1 and nbv+amount>(policy->>'residual_amount')::numeric then raise exception using errcode='23514',message='Review remaining useful life before improvement';end if;
 cost_delta:=amount;acc_delta:=interim_amount;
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
 cost_delta:=-g;acc_delta:=-acc+interim_amount;imp_delta:=-imp;gain:=greatest(0,amount-nbv);loss:=greatest(0,nbv-amount);
 ln:=jsonb_build_array(jsonb_build_object('account_id',cost_account,'debit',0,'credit',g));
 if acc>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',acc_account,'debit',acc,'credit',0));end if;
 if imp>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',imp_account,'debit',imp,'credit',0));end if;
 if amount>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',cash_account,'debit',amount+vat,'credit',0));end if;
 if vat>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',private.fixed_asset_posting_account('2.1.07','liability',false),'debit',0,'credit',vat));end if;
 if gain>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',private.fixed_asset_posting_account('4.5','revenue',false),'debit',0,'credit',gain));end if;
 if loss>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',private.fixed_asset_posting_account('6.12','expense',false),'debit',loss,'credit',0));end if;
 end if;
 return jsonb_build_object('before',b,'after_nbv',(pre_event->>'nbv')::numeric+cost_delta-acc_delta-imp_delta,'cost_delta',cost_delta,'accumulated_delta',acc_delta,'impairment_delta',imp_delta,'gain',gain,'loss',loss,'lines',interim_lines||ln,'maintenance_code',m.maintenance_code)||(case when midmonth then jsonb_build_object('before_interim',pre_event,'interim_depreciation',interim)||(case when kind='improvement' then jsonb_build_object('next_depreciation_date',event_date) else '{}'::jsonb end) else '{}'::jsonb end);
end $function$;

CREATE OR REPLACE FUNCTION private.fa_lifecycle_credit_plan(target_asset uuid, kind text, event_date date, amount numeric, vat numeric, maintenance_order uuid, ref text, party uuid, due date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
declare f private.fixed_assets%rowtype;c private.asset_capitalizations%rowtype;a public.assets%rowtype;m public.asset_maintenance_orders%rowtype;
 b jsonb;g numeric;acc numeric;imp numeric;nbv numeric;cost_delta numeric:=0;acc_delta numeric:=0;imp_delta numeric:=0;gain numeric:=0;loss numeric:=0;ln jsonb:='[]'::jsonb;expense uuid;cost_account uuid;acc_account uuid;imp_account uuid;policy jsonb;req_count integer;actual_count integer;first_month date;midmonth boolean;interim jsonb;interim_amount numeric:=0;pre_event jsonb;interim_lines jsonb:='[]'::jsonb;settlement_account uuid;party_kind text;
begin
 if kind is null or kind not in ('maintenance','improvement','impairment','sale','scrap') or event_date is null or event_date>current_date or amount is null or vat is null or amount::text in ('NaN','Infinity','-Infinity') or vat::text in ('NaN','Infinity','-Infinity') or amount<0 or vat<0 or amount<>round(amount,2) or vat<>round(vat,2) or amount+vat>=10000000000000000 then raise exception using errcode='22023',message='Valid event date and currency amounts required';end if;
 select * into strict f from private.fixed_assets where id=target_asset;
 select * into strict c from private.asset_capitalizations where fixed_asset_id=f.id;
 select * into strict a from public.assets where id=f.operational_asset_id;
 if f.status<>'active' or event_date<greatest(c.recognition_date,c.in_service_date) or a.operational_status in ('lost','stolen','retired') then raise exception using errcode='23514',message='Active recognized asset and valid event date required';end if;
 if not exists(select 1 from public.accounting_periods p where p.status='open' and event_date between p.period_start and p.period_end) then raise exception using errcode='23514',message='Open accounting date required';end if;
 if exists(select 1 from public.accounting_journal_entries j where lower(btrim(j.reference))=lower(btrim(ref))) then raise exception using errcode='23514',message='Reference already recorded in accounting; use a new unposted source';end if;
 if kind not in ('maintenance','improvement','sale') or amount<=0 or party is null or due is null or due<event_date then raise exception using errcode='22023',message='Credit party, positive amount and valid due date required';end if;
 settlement_account:=private.fa_assert_credit_party(kind,party,ref);
 party_kind:=case when kind='sale' then 'customer' else 'supplier' end;
 if kind='maintenance' or maintenance_order is not null then
 if kind not in ('maintenance','improvement') or maintenance_order is null then raise exception using errcode='22023',message='Completed maintenance order required';end if;
 select * into strict m from public.asset_maintenance_orders where id=maintenance_order;
 if m.asset_id<>a.id or m.status<>'completed' or not m.financial_deferred or m.actual_cost is distinct from amount or m.completed_at::date>event_date or (kind='maintenance' and m.completed_at::date<>event_date) or exists(select 1 from public.accounting_source_links l where l.source_module='assets' and l.source_event='asset_maintenance_cost_posted' and l.source_record_id=m.id::text) then raise exception using errcode='23514',message='Maintenance order must be completed, deferred, match the unposted amount and accounting date';end if;
 end if;
 if kind='maintenance' then
 expense:=private.fixed_asset_posting_account('6.7','expense',false);
 ln:=jsonb_build_array(jsonb_build_object('account_id',expense,'debit',amount,'credit',0),jsonb_build_object('account_id',settlement_account,'partner_type',party_kind,'partner_id',party,'debit',0,'credit',amount+vat));
 if vat>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',private.fixed_asset_posting_account('1.1.07','asset',false),'debit',vat,'credit',0));end if;
 -- Maintenance does not depend on a depreciation balance; immutable source identity is still checked.
 return jsonb_build_object('lines',ln,'cost_delta',0,'accumulated_delta',0,'impairment_delta',0,'gain',0,'loss',0,'maintenance_code',m.maintenance_code);
 end if;
 -- Month-end retains the original already-posted monthly workflow.
 midmonth:=event_date<>(private.fa_month_start(event_date)+interval '1 month - 1 day')::date;
 if not exists(select 1 from public.accounting_periods p where p.status='open' and p.period_start=private.fa_month_start(event_date) and p.period_end=(p.period_start+interval '1 month - 1 day')::date) then raise exception using errcode='23514',message='An open calendar accounting month is required';end if;
 if midmonth and kind not in ('improvement','sale') then raise exception using errcode='23514',message='Value events require an open calendar month end';end if;
 if midmonth and exists(select 1 from private.fixed_asset_depreciation_runs r where r.status='posted' and r.period_month>=private.fa_month_start(event_date)) then raise exception using errcode='23514',message='Interim event conflicts with posted depreciation month';end if;
 if midmonth and kind='improvement' and exists(select 1 from private.fixed_asset_lifecycle_events e where e.fixed_asset_id=f.id and e.status='posted' and e.event_kind='improvement' and e.entry_date=event_date) then raise exception using errcode='23514',message='Only one posted improvement per asset per day; combine additions';end if;
 if kind in ('sale','scrap') and exists(select 1 from private.fixed_asset_lifecycle_events e where e.fixed_asset_id=f.id and e.status='posted' and e.entry_date>event_date) then raise exception using errcode='23514',message='Cannot dispose before later posted asset activity';end if;
 if exists(select 1 from private.fixed_asset_lifecycle_events e where e.fixed_asset_id=f.id and e.status='posted' and e.event_kind<>'maintenance' and e.entry_date>event_date) or exists(select 1 from private.fixed_asset_depreciation_runs r where r.status='posted' and r.period_end>event_date) then raise exception using errcode='23514',message='Cannot backdate a value event before later posted activity';end if;
 if f.profile_snapshot->>'method'<>'none' then
 first_month:=private.fa_month_start(greatest(c.recognition_date,c.in_service_date));
 req_count:=((extract(year from event_date)-extract(year from first_month))*12+extract(month from event_date)-extract(month from first_month)+case when midmonth then 0 else 1 end)::integer;
 select count(*) into actual_count from private.fixed_asset_depreciation_lines l join private.fixed_asset_depreciation_runs r on r.id=l.run_id where l.fixed_asset_id=f.id and r.status='posted' and r.period_month>=first_month and r.period_end<=event_date;
 if actual_count<>req_count then raise exception using errcode='23514',message='Post depreciation through event month before value event';end if;
 end if;
 b:=private.fa_lifecycle_balances(f.id);g:=(b->>'gross')::numeric;acc:=(b->>'accumulated')::numeric;imp:=(b->>'impairment')::numeric;nbv:=(b->>'nbv')::numeric;
 pre_event:=b;
 if midmonth then
 interim:=private.fa_interim_depreciation(f,c,event_date);interim_amount:=(interim->>'amount')::numeric;
 if interim_amount>0 then
 interim_lines:=jsonb_build_array(jsonb_build_object('account_id',(interim->>'expense_account_id')::uuid,'debit',interim_amount,'credit',0,'description','إهلاك حتى اليوم السابق للعملية'),jsonb_build_object('account_id',(interim->>'accumulated_account_id')::uuid,'debit',0,'credit',interim_amount,'description','مجمع الإهلاك حتى العملية'));
 end if;
 acc:=acc+interim_amount;nbv:=nbv-interim_amount;b:=b||jsonb_build_object('accumulated',acc,'nbv',nbv);
 end if;
 if g<=0 or acc<0 or imp<0 or nbv<0 then raise exception using errcode='23514',message='Invalid fixed asset carrying balances';end if;
 cost_account:=private.fixed_asset_snapshot_account(f,false);
 imp_account:=private.fixed_asset_posting_account('1.2.91','asset',true);
 if acc>0 then acc_account:=private.fixed_asset_snapshot_account(f,true);end if;
 if kind='improvement' then
 if f.profile_snapshot->>'method'='none' then raise exception using errcode='23514',message='Nondepreciable asset improvement requires separate classification';end if;
 if a.operational_status<>'working' then raise exception using errcode='23514',message='Improvement must be completed and ready for use';end if;
 policy:=private.fa_estimate_as_of(f,c,event_date+1);
 if (policy->>'life_end_exclusive')::date<=event_date+1 and nbv+amount>(policy->>'residual_amount')::numeric then raise exception using errcode='23514',message='Review remaining useful life before improvement';end if;
 cost_delta:=amount;acc_delta:=interim_amount;
 ln:=jsonb_build_array(jsonb_build_object('account_id',cost_account,'debit',amount,'credit',0),jsonb_build_object('account_id',settlement_account,'partner_type',party_kind,'partner_id',party,'debit',0,'credit',amount+vat));
 if vat>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',private.fixed_asset_posting_account('1.1.07','asset',false),'debit',vat,'credit',0));end if;
 elsif kind='impairment' then
 if amount>=nbv then raise exception using errcode='23514',message='Recoverable amount must be below carrying amount for impairment loss';end if;
 imp_delta:=nbv-amount;loss:=imp_delta;
 ln:=jsonb_build_array(jsonb_build_object('account_id',private.fixed_asset_posting_account('6.13','expense',false),'debit',loss,'credit',0),jsonb_build_object('account_id',imp_account,'debit',0,'credit',loss));
 else
 if kind='scrap' and amount<>0 then raise exception using errcode='22023',message='Scrap has no proceeds';end if;
 if a.tracking_mode<>'serialized' or f.quantity<>1 or a.total_quantity<>1 or a.available_quantity<>1 or a.assigned_quantity<>0 or a.operational_status='under_maintenance' or exists(select 1 from public.asset_maintenance_orders q where q.asset_id=a.id and (q.status='open' or (q.financial_deferred and not exists(select 1 from private.fixed_asset_lifecycle_events e where e.maintenance_order_id=q.id and e.status='posted')))) or exists(select 1 from public.asset_assignment_items i where i.asset_id=a.id and i.is_active and i.quantity>i.returned_quantity+i.settled_quantity) then raise exception using errcode='23514',message='Whole serialized asset must be available, returned and free of open maintenance';end if;
 if exists(select 1 from private.fixed_asset_estimate_revisions r where r.fixed_asset_id=f.id and (r.status='pending' or (r.status='approved' and r.effective_month>event_date))) then raise exception using errcode='23514',message='Cancel pending or future estimate before disposal';end if;
 cost_delta:=-g;acc_delta:=-acc+interim_amount;imp_delta:=-imp;gain:=greatest(0,amount-nbv);loss:=greatest(0,nbv-amount);
 ln:=jsonb_build_array(jsonb_build_object('account_id',cost_account,'debit',0,'credit',g));
 if acc>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',acc_account,'debit',acc,'credit',0));end if;
 if imp>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',imp_account,'debit',imp,'credit',0));end if;
 if amount>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',settlement_account,'partner_type',party_kind,'partner_id',party,'debit',amount+vat,'credit',0));end if;
 if vat>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',private.fixed_asset_posting_account('2.1.07','liability',false),'debit',0,'credit',vat));end if;
 if gain>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',private.fixed_asset_posting_account('4.5','revenue',false),'debit',0,'credit',gain));end if;
 if loss>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',private.fixed_asset_posting_account('6.12','expense',false),'debit',loss,'credit',0));end if;
 end if;
 return jsonb_build_object('before',b,'after_nbv',(pre_event->>'nbv')::numeric+cost_delta-acc_delta-imp_delta,'cost_delta',cost_delta,'accumulated_delta',acc_delta,'impairment_delta',imp_delta,'gain',gain,'loss',loss,'lines',interim_lines||ln,'maintenance_code',m.maintenance_code)||(case when midmonth then jsonb_build_object('before_interim',pre_event,'interim_depreciation',interim)||(case when kind='improvement' then jsonb_build_object('next_depreciation_date',event_date) else '{}'::jsonb end) else '{}'::jsonb end);
end $function$;

CREATE OR REPLACE FUNCTION private.fa_calculate_depreciation_month(target_month date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
declare e date:=(target_month+interval '1 month')::date; x record; f private.fixed_assets%rowtype;c private.asset_capitalizations%rowtype; policy jsonb; start_date date; epoch date;finish date;days integer;month_days integer:=e-target_month;weight numeric;opening_nbv numeric;accum numeric;residual numeric;amount numeric;expense uuid;ac uuid;route private.fixed_asset_depreciation_charge_routes%rowtype;charge_code text;prior_count integer;required_count integer;rows jsonb:='[]'::jsonb;total numeric:=0;balance jsonb;gross numeric;imp numeric;last_event private.fixed_asset_lifecycle_events%rowtype;interim_posted numeric;extra jsonb;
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
 select * into last_event from private.fixed_asset_lifecycle_events v where v.fixed_asset_id=f.id and v.status='posted' and v.event_kind='improvement' and v.snapshot ? 'next_depreciation_date' and v.entry_date>=target_month and v.entry_date<e order by v.entry_date desc,v.posted_at desc,v.id desc limit 1;
 extra:='{}'::jsonb;
 if last_event.id is not null then
 policy:=private.fa_estimate_as_of(f,c,last_event.entry_date+1);epoch:=(policy->>'epoch_start')::date;finish:=(policy->>'life_end_exclusive')::date;residual:=(policy->>'residual_amount')::numeric;
 balance:=private.fa_lifecycle_balances(f.id,e);
 select coalesce(sum((v.snapshot->'interim_depreciation'->>'amount')::numeric),0) into interim_posted from private.fixed_asset_lifecycle_events v where v.fixed_asset_id=f.id and v.status='posted' and v.entry_date>=target_month and v.entry_date<e;
 extra:=jsonb_build_object('interim_posted',interim_posted,'segment_start',last_event.entry_date,'segment_end_exclusive',e);
 else balance:=private.fa_lifecycle_balances(f.id,target_month);end if;
 gross:=(balance->>'gross')::numeric;accum:=(balance->>'accumulated')::numeric;imp:=(balance->>'impairment')::numeric;opening_nbv:=(balance->>'nbv')::numeric;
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
 rows:=rows||jsonb_build_array(policy||jsonb_build_object('fixed_asset_id',f.id,'asset_code',x.asset_code,'asset_name',x.name,'gross_cost',gross,'recognition_date',c.recognition_date,'in_service_date',c.in_service_date,'days',days,'month_days',month_days,'opening_accumulated',accum,'opening_nbv',opening_nbv,'amount',amount,'closing_nbv',opening_nbv-amount,'expense_account_id',expense,'accumulated_account_id',ac,'charge_kind',coalesce(route.charge_kind,'unconfigured'),'charge_route_id',route.id,'charge_account_code',charge_code,'charge_configured',route.id is not null,'terminal_adjustment',finish<=e and amount>0,'partial_month_policy','actual_days')||(case when imp<>0 then jsonb_build_object('opening_impairment',imp) else '{}'::jsonb end)||extra);
 total:=total+amount;
 end loop;
 return jsonb_build_object('rows',rows,'total_amount',total,'asset_count',jsonb_array_length(rows),'period_month',target_month,'period_end',e-1,'fingerprint',md5(rows::text));
end $function$;

CREATE OR REPLACE FUNCTION public.set_fixed_asset_depreciation_charge(target_asset uuid, effective_month date, charge_kind text, reason text, command_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
 if exists(select 1 from private.fixed_asset_lifecycle_events e where e.fixed_asset_id=f.id and e.status='posted' and e.snapshot ? 'interim_depreciation' and private.fa_month_start(e.entry_date)>=effective_month) then raise exception using errcode='23514',message='Charge destination cannot change posted interim depreciation';end if;
 account:=case when charge_kind='production_overhead' then private.fa_production_overhead_account() else private.fixed_asset_posting_account('6.11','expense',false) end;
 select coalesce(max(revision_no),0)+1 into n from private.fixed_asset_depreciation_charge_routes where fixed_asset_id=f.id;
 insert into private.fixed_asset_depreciation_charge_routes(command_id,fixed_asset_id,effective_month,revision_no,charge_kind,account_id,reason,created_by)
 values(command_id,f.id,effective_month,n,charge_kind,account,why,auth.uid()) returning * into r;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('fixed_asset_depreciation_charge_routes',r.id::text,'fixed_asset_depreciation_charge_set',auth.uid(),to_jsonb(r));return r.id;
end $function$;

CREATE OR REPLACE FUNCTION private.fa_assert_run_current(r private.fixed_asset_depreciation_runs)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare calc jsonb;stored jsonb;
begin
 if r.period_end>current_date then raise exception using errcode='23514',message='Depreciation may only be approved or posted on or after month end';end if;
 perform private.fa_assert_month_open(r.period_month);
 if exists(select 1 from private.fixed_asset_lifecycle_events e where e.status in ('pending','approved') and e.event_kind in ('improvement','sale') and e.entry_date<=r.period_end and e.entry_date<>(private.fa_month_start(e.entry_date)+interval '1 month - 1 day')::date) then raise exception using errcode='23514',message='Resolve pending interim asset events before monthly depreciation posting';end if;
 calc:=private.fa_calculate_depreciation_month(r.period_month);
 select coalesce(jsonb_agg(l.detail order by l.fixed_asset_id),'[]'::jsonb) into stored from private.fixed_asset_depreciation_lines l where l.run_id=r.id;
 if calc->>'fingerprint'<>r.fingerprint or calc->'rows'<>stored or (calc->>'total_amount')::numeric<>r.total_amount then raise exception using errcode='23514',message='Depreciation run is stale; cancel and prepare again';end if;
end $function$;

CREATE OR REPLACE FUNCTION public.preview_fixed_asset_depreciation(target_month date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r private.fixed_asset_depreciation_runs%rowtype; result jsonb;interim_total numeric;
begin
 if not private.fixed_asset_access(false) then raise exception using errcode='42501',message='Fixed asset financial permission required';end if;
 select coalesce(sum((e.snapshot->'interim_depreciation'->>'amount')::numeric),0) into interim_total from private.fixed_asset_lifecycle_events e where e.status='posted' and private.fa_month_start(e.entry_date)=target_month;
 select * into r from private.fixed_asset_depreciation_runs where period_month=target_month and status='posted';
 if found then return jsonb_build_object('period_month',r.period_month,'period_end',r.period_end,'rows',(select coalesce(jsonb_agg(l.detail order by l.fixed_asset_id),'[]'::jsonb) from private.fixed_asset_depreciation_lines l where l.run_id=r.id),'total_amount',r.total_amount,'asset_count',r.asset_count,'fingerprint',r.fingerprint,'posted',true,'run_id',r.id,'can_post_date',false,'interim_posted_total',interim_total,'total_including_interim',r.total_amount+interim_total);end if;
 result:=private.fa_calculate_depreciation_month(target_month);
 return result||jsonb_build_object('interim_posted_total',interim_total,'total_including_interim',(result->>'total_amount')::numeric+interim_total,'posted',false,'can_post_date',(result->>'period_end')::date<=current_date,'period_open',exists(select 1 from public.accounting_periods p where p.period_start=target_month and p.period_end=(result->>'period_end')::date and p.status='open'));
end $function$;

CREATE OR REPLACE FUNCTION public.get_fixed_asset_depreciation_workspace()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if not private.fixed_asset_access(false) then raise exception using errcode='42501',message='Fixed asset financial permission required';end if;
 return jsonb_build_object('actor_id',auth.uid(),'can_prepare',private.fixed_asset_access(true),'can_post',private.fixed_asset_post_allowed(),'business_date',current_date,'current_month',private.fa_month_start(current_date),'next_month',(private.fa_month_start(current_date)+interval '1 month')::date,
 'periods',coalesce((select jsonb_agg(jsonb_build_object('month',period_start,'end',period_end,'status',status) order by period_start desc) from public.accounting_periods where period_start=private.fa_month_start(period_start) and period_end=(period_start+interval '1 month - 1 day')::date and period_start<=current_date),'[]'::jsonb),
 'runs',coalesce((select jsonb_agg(to_jsonb(r)||jsonb_build_object('journal_number',j.entry_number) order by r.period_month desc,r.created_at desc) from private.fixed_asset_depreciation_runs r left join public.accounting_journal_entries j on j.id=r.journal_id),'[]'::jsonb),
 'assets',coalesce((select jsonb_agg(jsonb_build_object('id',f.id,'asset_code',a.asset_code,'asset_name',a.name,'status',f.status,'gross_cost',(private.fa_lifecycle_balances(f.id)->>'gross')::numeric,'opening_accumulated',c.opening_accumulated,'posted_depreciation',private.fa_posted_depreciation(f.id)+coalesce((select sum((e.snapshot->'interim_depreciation'->>'amount')::numeric) from private.fixed_asset_lifecycle_events e where e.fixed_asset_id=f.id and e.status='posted'),0),'nbv',(private.fa_lifecycle_balances(f.id)->>'nbv')::numeric,'impairment',(private.fa_lifecycle_balances(f.id)->>'impairment')::numeric,'in_service_date',c.in_service_date,'recognition_date',c.recognition_date,'original_method',f.profile_snapshot->>'method','charge_route',to_jsonb(private.fa_charge_route_as_of(f.id,private.fa_month_start(current_date))),'estimate',case when f.status='active' and f.profile_snapshot->>'method'<>'none' then private.fa_estimate_as_of(f,c,coalesce((select max(e.entry_date)+1 from private.fixed_asset_lifecycle_events e where e.fixed_asset_id=f.id and e.status='posted' and e.event_kind='improvement' and e.snapshot ? 'next_depreciation_date' and private.fa_month_start(e.entry_date)=private.fa_month_start(current_date)),private.fa_month_start(current_date))) else jsonb_build_object('method',f.profile_snapshot->>'method','residual_amount',c.residual_amount) end) order by a.asset_code) from private.fixed_assets f join private.asset_capitalizations c on c.fixed_asset_id=f.id join public.assets a on a.id=f.operational_asset_id where f.status in ('active','cip')),'[]'::jsonb),
 'charge_routes',coalesce((select jsonb_agg(to_jsonb(r)||jsonb_build_object('asset_code',a.asset_code,'account_code',ac.account_code) order by r.created_at desc) from private.fixed_asset_depreciation_charge_routes r join private.fixed_assets f on f.id=r.fixed_asset_id join public.assets a on a.id=f.operational_asset_id join public.accounting_accounts ac on ac.id=r.account_id),'[]'::jsonb),
 'revisions',coalesce((select jsonb_agg(to_jsonb(r)||jsonb_build_object('asset_code',a.asset_code,'asset_name',a.name) order by r.requested_at desc) from private.fixed_asset_estimate_revisions r join private.fixed_assets f on f.id=r.fixed_asset_id join public.assets a on a.id=f.operational_asset_id),'[]'::jsonb));
end $function$;
