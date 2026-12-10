begin;
-- Permit whole-asset no-proceeds retirement on the same actual-day basis as sale.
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
 if midmonth and kind not in ('improvement','sale','scrap') then raise exception using errcode='23514',message='Value events require an open calendar month end';end if;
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
commit;