-- NEXTEP production candidate 339aecc / 99424f4. VERIFIED DRY-RUN ONLY.
-- This file is deliberately outside automatic migrations; final statement ROLLBACK.
-- Keep UAT and production clients separated. Never execute production-specific history repair.
-- The production chart reserves 1.1.11; salary advances receive separate 1.1.12 via mapping.
-- Existing administrative hierarchy and purchase request columns are already present; omitted their replay.
-- Old chart reversal patch is superseded by all-account balance function.
-- 31 ordered reviewed sources follow. The original UAT source files remain unchanged.
-- Verified in a transaction: existing ledger, source links, inventory, sales, PO, supplier invoice,
-- purchase request, payroll, daily labor, expense, profile, maintenance and old COA rows unchanged.
-- New candidate public RPC access and private table isolation guards passed.
-- Later payroll-period allocation is not included. No historical correction routines.
-- Before final apply: confirm backup/restore point, exact target, owner approval and release readiness.
-- Actual apply requires an explicit reviewed release action; do not change ROLLBACK casually.

BEGIN;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '15s';
DO $nextep_guard$ BEGIN IF NOT EXISTS(SELECT 1 FROM public.accounting_accounts WHERE account_code='1.1.11' AND lower(name_en)='prepaid expense') OR EXISTS(SELECT 1 FROM public.accounting_accounts WHERE account_code='1.1.12') THEN RAISE EXCEPTION 'Production chart precondition changed'; END IF; END $nextep_guard$;
CREATE TEMP TABLE nextep_release_preflight_snapshot(name text PRIMARY KEY,row_count bigint,digest text) ON COMMIT DROP;
CREATE TEMP TABLE nextep_release_preflight_coa ON COMMIT DROP AS SELECT id,md5(to_jsonb(a)::text) digest FROM public.accounting_accounts a;
INSERT INTO nextep_release_preflight_snapshot SELECT 'accounting_journal_entries',s.* FROM (SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) FROM (SELECT md5((to_jsonb(t))::text) row_hash FROM public.accounting_journal_entries t) q) s;
INSERT INTO nextep_release_preflight_snapshot SELECT 'accounting_journal_lines',s.* FROM (SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) FROM (SELECT md5((to_jsonb(t))::text) row_hash FROM public.accounting_journal_lines t) q) s;
INSERT INTO nextep_release_preflight_snapshot SELECT 'accounting_source_links',s.* FROM (SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) FROM (SELECT md5((to_jsonb(t))::text) row_hash FROM public.accounting_source_links t) q) s;
INSERT INTO nextep_release_preflight_snapshot SELECT 'inventory_movements',s.* FROM (SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) FROM (SELECT md5((to_jsonb(t))::text) row_hash FROM public.inventory_movements t) q) s;
INSERT INTO nextep_release_preflight_snapshot SELECT 'inventory_balances',s.* FROM (SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) FROM (SELECT md5((to_jsonb(t))::text) row_hash FROM public.inventory_balances t) q) s;
INSERT INTO nextep_release_preflight_snapshot SELECT 'sales',s.* FROM (SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) FROM (SELECT md5((to_jsonb(t))::text) row_hash FROM public.sales t) q) s;
INSERT INTO nextep_release_preflight_snapshot SELECT 'purchase_orders',s.* FROM (SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) FROM (SELECT md5((to_jsonb(t))::text) row_hash FROM public.purchase_orders t) q) s;
INSERT INTO nextep_release_preflight_snapshot SELECT 'supplier_invoices',s.* FROM (SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) FROM (SELECT md5((to_jsonb(t))::text) row_hash FROM public.supplier_invoices t) q) s;
INSERT INTO nextep_release_preflight_snapshot SELECT 'purchase_requests',s.* FROM (SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) FROM (SELECT md5((to_jsonb(t))::text) row_hash FROM public.purchase_requests t) q) s;
INSERT INTO nextep_release_preflight_snapshot SELECT 'payroll',s.* FROM (SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) FROM (SELECT md5((to_jsonb(t)-ARRAY['payment_cash_bank_account_id']::text[])::text) row_hash FROM public.payroll t) q) s;
INSERT INTO nextep_release_preflight_snapshot SELECT 'daily_labor',s.* FROM (SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) FROM (SELECT md5((to_jsonb(t)-ARRAY['wage_tiers','payment_cash_bank_account_id']::text[])::text) row_hash FROM public.daily_labor t) q) s;
INSERT INTO nextep_release_preflight_snapshot SELECT 'expenses',s.* FROM (SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) FROM (SELECT md5((to_jsonb(t)-ARRAY['expense_account_id']::text[])::text) row_hash FROM public.expenses t) q) s;
INSERT INTO nextep_release_preflight_snapshot SELECT 'profiles',s.* FROM (SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) FROM (SELECT md5((to_jsonb(t))::text) row_hash FROM public.profiles t) q) s;
INSERT INTO nextep_release_preflight_snapshot SELECT 'asset_maintenance_orders',s.* FROM (SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) FROM (SELECT md5((to_jsonb(t)-ARRAY['financial_deferred']::text[])::text) row_hash FROM public.asset_maintenance_orders t) q) s;

-- RELEASE SOURCE: docs/uat-applied-schema-changes.sql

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

-- RELEASE SOURCE: docs/uat-dynamic-expense-accounts.sql
-- UAT only: explicit expense account, legacy rows and RPC retained.
alter table public.expenses add column expense_account_id uuid references public.accounting_accounts(id) on delete restrict;

create or replace function private.manual_expense_posting_accounts()
returns table(id uuid,account_code text,name_ar text,name_en text)
language sql stable security definer set search_path='' as $$
with recursive tree as (
  select a.id,a.account_code,a.name_ar,a.name_en,a.account_type,a.is_posting,a.is_contra,array[a.id] path
  from public.accounting_accounts a where a.account_code='6' and a.is_active
  union all
  select a.id,a.account_code,a.name_ar,a.name_en,a.account_type,a.is_posting,a.is_contra,t.path||a.id
  from public.accounting_accounts a join tree t on a.parent_id=t.id
  where a.is_active and not a.id=any(t.path)
)
select t.id,t.account_code,t.name_ar,t.name_en from tree t
where t.account_type='expense' and t.is_posting and not t.is_contra
and not exists(select 1 from public.accounting_accounts c where c.parent_id=t.id)
and not exists(select 1 from public.accounting_account_mappings m where m.account_id=t.id and m.is_active and m.mapping_key in ('payroll_expense','daily_labor_expense','production_labor_clearing','production_overhead_clearing','production_cost_variance'))
order by t.account_code
$$;

revoke all on function private.manual_expense_posting_accounts() from public,anon,authenticated,service_role;

create or replace function public.get_expense_posting_accounts()
returns table(id uuid,account_code text,name_ar text,name_en text)
language sql stable security definer set search_path='' as $$
select a.id,a.account_code,a.name_ar,a.name_en from private.manual_expense_posting_accounts() a
where private.commercial_page_allowed('expenses') or private.commercial_payment_allowed()
order by a.account_code
$$;

revoke all on function public.get_expense_posting_accounts() from public,anon;

grant execute on function public.get_expense_posting_accounts() to authenticated,service_role;

create or replace function private.accounting_assert_expense_posting_account(target_account uuid)
returns uuid language plpgsql stable security definer set search_path='' as $$
begin
 if not exists(select 1 from private.manual_expense_posting_accounts() a where a.id=target_account) then
   raise exception using errcode='23514',message='Selected expense account must be an active manual posting account under Expenses';
 end if;
 return target_account;
end
$$;

-- Preserve the existing GL trigger including VAT, cash, scope and reversal logic.
do $patch$
declare d text; old_expr text:='expense_account:=private.accounting_resolve_mapping(''expense_default'',''global'','''');';
begin
 select pg_get_functiondef('private.accounting_expense_gl_trigger()'::regprocedure) into d;
 if (length(d)-length(replace(d,old_expr,'')))/length(old_expr)<>1 then raise exception 'Unexpected expense trigger definition'; end if;
 execute replace(d,old_expr,'expense_account:=case when new.expense_account_id is null then private.accounting_resolve_mapping(''expense_default'',''global'','''') else private.accounting_assert_expense_posting_account(new.expense_account_id) end;');
end
$patch$;

-- Keep the old RPC for existing clients; the new one requires explicit selection.
create or replace function public.post_expense_to_account(expense_account uuid,expense_net_amount numeric,expense_tax_rate numeric default 0,spent_on date default current_date,expense_notes text default null,target_project uuid default null,command_id uuid default gen_random_uuid(),cash_bank_account uuid default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
 saved public.expenses%rowtype;
 account_label text;
 tax_rate_value numeric:=coalesce(expense_tax_rate,0);
 net_value numeric(18,2);tax_value numeric(18,2);gross_value numeric(18,2);
begin
 if not private.commercial_page_allowed('expenses') then raise exception using errcode='42501',message='Expense access required'; end if;
 if command_id is null then raise exception using errcode='22023',message='Command id is required'; end if;
 perform pg_advisory_xact_lock(hashtextextended(command_id::text,0));
 select * into saved from public.expenses e where e.command_id=post_expense_to_account.command_id;
 if found then
   if saved.expense_account_id is distinct from expense_account or saved.net_amount is distinct from round(expense_net_amount,2) or saved.tax_rate is distinct from tax_rate_value or saved.expense_date is distinct from coalesce(spent_on,current_date) or saved.project_id is distinct from target_project or saved.cash_bank_account_id is distinct from cash_bank_account or saved.notes is distinct from nullif(btrim(expense_notes),'') then raise exception using errcode='23514',message='Command id already used with different expense details'; end if;
   return to_jsonb(saved);
 end if;
 if expense_net_amount is null or expense_net_amount<=0 or expense_net_amount::text in ('NaN','Infinity','-Infinity') then raise exception using errcode='22023',message='Expense net amount must be positive and finite'; end if;
 if tax_rate_value::text in ('NaN','Infinity','-Infinity') or tax_rate_value<0 or tax_rate_value>100 then raise exception using errcode='22023',message='Expense tax rate must be between 0 and 100'; end if;
 perform private.accounting_assert_expense_posting_account(expense_account);
 select coalesce(nullif(name_ar,''),name_en,account_code) into account_label from public.accounting_accounts where id=expense_account;
 if cash_bank_account is null then raise exception using errcode='22023',message='Cash or bank account is required'; end if;
 perform private.accounting_assert_cash_bank_posting_account(cash_bank_account);
 if target_project is not null then
   perform 1 from public.projects where id=target_project and lifecycle not in ('closed','cancelled') for update;
   if not found then raise exception using errcode='23503',message='An active project is required for a project expense'; end if;
 end if;
 net_value:=round(expense_net_amount,2);tax_value:=round(net_value*tax_rate_value/100,2);gross_value:=round(net_value+tax_value,2);
 insert into public.expenses(category,amount,tax_rate,tax_amount,expense_date,notes,project_id,created_by,command_id,cash_bank_account_id,expense_account_id)
 values(account_label,gross_value,tax_rate_value,tax_value,coalesce(spent_on,current_date),nullif(btrim(expense_notes),''),target_project,auth.uid(),command_id,cash_bank_account,expense_account) returning * into saved;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata)
 values('expenses',saved.id::text,'expense_posted',auth.uid(),to_jsonb(saved),jsonb_build_object('project_id',target_project,'net_amount',net_value,'tax_rate',tax_rate_value,'tax_amount',tax_value,'gross_amount',gross_value,'cash_bank_account_id',cash_bank_account,'expense_account_id',expense_account));
 return to_jsonb(saved);
end
$$;

revoke all on function public.post_expense_to_account(uuid,numeric,numeric,date,text,uuid,uuid,uuid) from public,anon;

grant execute on function public.post_expense_to_account(uuid,numeric,numeric,date,text,uuid,uuid,uuid) to authenticated,service_role;

-- Financial account selection and posted GL amounts must never be rewritten.
create or replace function private.guard_expense_account_history()
returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new.expense_account_id is distinct from old.expense_account_id or
 ((old.expense_account_id is not null or exists(select 1 from public.accounting_source_links s where s.source_module='expenses' and s.source_event='expense_posted' and s.source_record_id=old.id::text)) and
 (new.amount is distinct from old.amount or new.tax_rate is distinct from old.tax_rate or new.tax_amount is distinct from old.tax_amount or new.expense_date is distinct from old.expense_date or new.category is distinct from old.category or new.cash_bank_account_id is distinct from old.cash_bank_account_id or new.project_id is distinct from old.project_id)) then
 raise exception using errcode='23514',message='Posted expense financial fields are immutable; reverse it first';
 end if;
 return new;
end
$$;

revoke all on function private.guard_expense_account_history() from public,anon,authenticated,service_role;

create trigger guard_expense_account_history before update on public.expenses for each row execute function private.guard_expense_account_history();

notify pgrst,'reload schema';

-- RELEASE SOURCE: docs/uat-coa-all-account-balances.sql
-- UAT: match chart closing balances to unfiltered trial balance at current_date.
-- All real account nodes use direct GL postings plus descendants, not synthetic partner rows.
-- Keep existing permissions, owners, and historic journals intact.
CREATE OR REPLACE FUNCTION public.get_accounting_accounts()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  result jsonb;
begin
  if not private.accounting_permission_allowed('accounting_view') then
    raise exception using errcode='42501',message='Accounting view permission required';
  end if;

  with recursive tree as (
    select a.*,1 as account_level,array[a.account_code]::text[] as sort_path
    from public.accounting_accounts a
    where a.parent_id is null
    union all
    select child.*,parent.account_level+1,parent.sort_path||child.account_code
    from public.accounting_accounts child
    join tree parent on parent.id=child.parent_id
  ),
  descendants as (
    select a.id as ancestor_id,a.id as descendant_id
    from public.accounting_accounts a
    union all
    select d.ancestor_id,c.id
    from descendants d
    join public.accounting_accounts c on c.parent_id=d.descendant_id
  ),
  direct as (
    select l.account_id,sum(l.debit) as debit,sum(l.credit) as credit
    from public.accounting_journal_lines l
    join public.accounting_journal_entries e on e.id=l.journal_entry_id
    where e.status in ('posted','reversed') and e.entry_date<=current_date
    group by l.account_id
  ),
  balances as (
    select d.ancestor_id as id,
           coalesce(sum(x.debit),0)::numeric(18,2) as debit,
           coalesce(sum(x.credit),0)::numeric(18,2) as credit
    from descendants d
    left join direct x on x.account_id=d.descendant_id
    group by d.ancestor_id
  )
  select coalesce(jsonb_agg(
    to_jsonb(t)
    || jsonb_build_object(
      'child_count',extra.real_child_count + jsonb_array_length(extra.partner_subaccounts),
      'has_activity',extra.has_activity,
      'partner_subaccounts',extra.partner_subaccounts,
      'balance_debit',b.debit,
      'balance_credit',b.credit,
      'balance_as_of',current_date
    )
    order by t.sort_path
  ),'[]'::jsonb)
  into result
  from tree t
  join balances b on b.id=t.id
  cross join lateral (
    select
      (select count(*)::integer
       from public.accounting_accounts c
       where c.parent_id=t.id) as real_child_count,
      exists(
        select 1 from public.accounting_journal_lines l
        where l.account_id=t.id
      ) as has_activity,
      case when exists(
        select 1
        from public.accounting_account_mappings m
        where m.account_id=t.id
          and m.mapping_key in ('accounts_receivable','customer_advances')
          and m.scope_type='global'
          and m.scope_value=''
          and m.is_active
      ) then coalesce((
        select jsonb_agg(p.partner_row order by p.sort_name)
        from (
          select
            c.name as sort_name,
            jsonb_build_object(
              'partner_id',c.id,
              'name_ar',c.name,
              'debit',coalesce(totals.debit,0),
              'credit',coalesce(totals.credit,0),
              'is_archived',c.archived_at is not null,
              'is_unassigned',false
            ) as partner_row
          from public.customers c
          left join lateral (
            select
              coalesce(sum(l.debit),0) as debit,
              coalesce(sum(l.credit),0) as credit
            from public.accounting_journal_lines l
            join public.accounting_journal_entries e on e.id=l.journal_entry_id
            where l.account_id=t.id
              and l.partner_type='customer'
              and l.partner_id=c.id
              and e.status in ('posted','reversed') and e.entry_date<=current_date
          ) totals on true

          union all

          select
            'zzzz-unassigned' as sort_name,
            jsonb_build_object(
              'partner_id',null,
              'name_ar','حركات غير مرتبطة بعميل',
              'debit',totals.debit,
              'credit',totals.credit,
              'is_archived',false,
              'is_unassigned',true
            ) as partner_row
          from (
            select
              coalesce(sum(l.debit),0) as debit,
              coalesce(sum(l.credit),0) as credit
            from public.accounting_journal_lines l
            join public.accounting_journal_entries e on e.id=l.journal_entry_id
            where l.account_id=t.id
              and e.status in ('posted','reversed') and e.entry_date<=current_date
              and not exists (
                select 1 from public.customers c
                where l.partner_type='customer'
                  and c.id=l.partner_id
              )
          ) totals
          where totals.debit<>0 or totals.credit<>0
        ) p
      ),'[]'::jsonb) else '[]'::jsonb end as partner_subaccounts
  ) extra;

  return result;
end
$function$;

revoke all on function public.get_accounting_accounts() from public,anon;

grant execute on function public.get_accounting_accounts() to authenticated,service_role;

notify pgrst,'reload schema';

-- RELEASE SOURCE: docs/uat-salary-advances.sql
-- UAT salary advance lifecycle. Separate account and private subledger; historical records unchanged.
insert into public.accounting_accounts(account_code,name_ar,name_en,parent_id,account_type,normal_balance,is_posting,is_active,description)
select '1.1.12','سلف الرواتب','Salary Advances',id,'asset','debit',true,true,'سلف راتب مستقلة عن عهد المصروفات' from public.accounting_accounts where account_code='1.1';

insert into public.accounting_account_mappings(mapping_key,scope_type,scope_value,account_id,is_active)
select 'salary_advances_receivable','global','',id,true from public.accounting_accounts where account_code='1.1.12';

create table private.salary_advances(
 id uuid primary key default gen_random_uuid(), employee_id uuid not null references public.employees(id) on delete restrict,
 amount numeric(18,2) not null check(amount>0), issued_on date not null, cash_account uuid not null references public.accounting_accounts(id),
 advance_account uuid not null references public.accounting_accounts(id), notes text not null, command_id uuid not null unique,
 created_by uuid not null references public.profiles(id), created_at timestamptz not null default now(),
 cancelled_at timestamptz, cancellation_reason text, cancelled_by uuid references public.profiles(id), reversal_journal_id uuid references public.accounting_journal_entries(id)
);

create table private.salary_advance_recoveries(
 id uuid primary key default gen_random_uuid(), advance_id uuid not null references private.salary_advances(id) on delete restrict,
 amount numeric(18,2) not null check(amount>0), recovered_on date not null, payroll_id uuid references public.payroll(id) on delete restrict,
 cash_account uuid references public.accounting_accounts(id), notes text, command_id uuid unique, created_by uuid not null references public.profiles(id),
 created_at timestamptz not null default now(), cancelled_at timestamptz, cancellation_reason text, cancelled_by uuid references public.profiles(id), reversal_journal_id uuid references public.accounting_journal_entries(id),
 check((payroll_id is not null and cash_account is null and command_id is null) or (payroll_id is null and cash_account is not null and command_id is not null)),
 unique(advance_id,payroll_id)
);

create index salary_advances_employee_idx on private.salary_advances(employee_id,issued_on,id);

create index salary_advance_recoveries_advance_idx on private.salary_advance_recoveries(advance_id);

alter table private.salary_advances enable row level security;

alter table private.salary_advance_recoveries enable row level security;

revoke all on private.salary_advances,private.salary_advance_recoveries from public,anon,authenticated;

create function private.salary_advance_remaining(a uuid) returns numeric language sql stable set search_path='' as $$
 select case when s.cancelled_at is not null then 0 else s.amount-coalesce((select sum(r.amount) from private.salary_advance_recoveries r where r.advance_id=s.id and r.cancelled_at is null),0) end from private.salary_advances s where s.id=a
$$;

create function private.salary_advance_lock(e uuid) returns void language sql set search_path='' as $$
 select pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('salary-advance:'||e::text,0))
$$;

create function private.salary_advance_finance_assert() returns void language plpgsql stable set search_path='' as $$
begin if auth.uid() is null or not public.is_current_profile_active() or not private.commercial_payment_allowed() then raise exception using errcode='42501',message='Salary advance finance permission required'; end if; end $$;

create function private.salary_advance_date_assert(d date) returns void language plpgsql stable set search_path='' as $$
begin if d is null or d>current_date or not private.accounting_source_event_in_scope(d) then raise exception using errcode='23514',message='Salary advance requires an active accounting date no later than today'; end if; perform private.accounting_assert_date_open(d); end $$;

create function public.record_salary_advance(target_employee uuid,advance_amount numeric,issued_on date,cash_bank_account uuid,advance_notes text,command_id uuid) returns jsonb language plpgsql security definer set search_path='' as $$
declare s private.salary_advances%rowtype; a uuid; v numeric(18,2);
begin
 perform private.salary_advance_finance_assert();
 if target_employee is null or command_id is null or cash_bank_account is null or advance_amount is null or advance_amount::text in ('NaN','Infinity','-Infinity') or advance_amount<=0 or round(advance_amount,2)<>advance_amount or nullif(btrim(advance_notes),'') is null then raise exception using errcode='22023',message='Employee, positive two-decimal amount, cash account, reason and command are required'; end if;
 v:=advance_amount;
 perform private.salary_advance_lock(target_employee);
 select * into s from private.salary_advances x where x.command_id=record_salary_advance.command_id;
 if found then
 if row(s.employee_id,s.amount,s.issued_on,s.cash_account,s.notes) is distinct from row(target_employee,v,issued_on,cash_bank_account,btrim(advance_notes)) then raise exception using errcode='23514',message='Salary advance command payload mismatch'; end if;
 return to_jsonb(s); end if;
 perform private.salary_advance_date_assert(issued_on);
 if not exists(select 1 from public.employees e where e.id=target_employee and e.status='active') then raise exception using errcode='23503',message='Active employee required'; end if;
 perform private.accounting_assert_cash_bank_posting_account(cash_bank_account);
 a:=private.accounting_resolve_mapping('salary_advances_receivable','global','');
 if a=private.accounting_resolve_mapping('employee_advances_receivable','global','') or not exists(select 1 from public.accounting_accounts x where x.id=a and x.account_type='asset' and not x.is_contra) then raise exception using errcode='23514',message='Salary advance account must be a separate asset'; end if;
 insert into private.salary_advances(employee_id,amount,issued_on,cash_account,advance_account,notes,command_id,created_by) values(target_employee,v,issued_on,cash_bank_account,a,btrim(advance_notes),command_id,auth.uid()) returning * into s;
 perform private.accounting_post_source_journal('salary_advances','salary_advance_issued',s.id::text,issued_on,'صرف سلفة راتب',s.id::text,null,jsonb_build_array(jsonb_build_object('account_id',a,'debit',v,'credit',0,'partner_type','employee','partner_id',target_employee,'source_line_id','salary_advance'),jsonb_build_object('account_id',cash_bank_account,'debit',0,'credit',v,'partner_type','employee','partner_id',target_employee,'source_line_id','cash')),auth.uid());
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('salary_advances',s.id::text,'salary_advance_issued',auth.uid(),to_jsonb(s));
 return to_jsonb(s);
end $$;

create function private.allocate_salary_advance_payroll(p uuid,e uuid,v numeric,d date,actor uuid) returns uuid language plpgsql security definer set search_path='' as $$
declare s record; a uuid; left_amount numeric:=v; portion numeric;
begin
 perform private.salary_advance_lock(e);
 perform private.salary_advance_date_assert(d);
 a:=private.accounting_resolve_mapping('salary_advances_receivable','global','');
 if a=private.accounting_resolve_mapping('employee_advances_receivable','global','') then raise exception using errcode='23514',message='Salary advance account must be separate'; end if;
 if exists(select 1 from private.salary_advance_recoveries r where r.payroll_id=p) then raise exception using errcode='23514',message='Payroll salary advance already allocated'; end if;
 for s in select x.id,x.advance_account,private.salary_advance_remaining(x.id) remaining from private.salary_advances x where x.employee_id=e and x.cancelled_at is null and x.issued_on<=d order by x.issued_on,x.created_at,x.id loop
 exit when left_amount<=0;
 if s.remaining<=0 then continue; end if;
 if s.advance_account<>a then raise exception using errcode='23514',message='Salary advance account mapping changed; reconcile before recovery'; end if;
 portion:=least(s.remaining,left_amount);
 insert into private.salary_advance_recoveries(advance_id,amount,recovered_on,payroll_id,created_by) values(s.id,portion,d,p,actor);
 left_amount:=left_amount-portion;
 end loop;
 if left_amount>0 then raise exception using errcode='23514',message='Salary advance recovery exceeds employee outstanding balance'; end if;
 return a;
end $$;

create function public.repay_salary_advance(target_advance uuid,repayment_amount numeric,repaid_on date,cash_bank_account uuid,repayment_notes text,command_id uuid) returns jsonb language plpgsql security definer set search_path='' as $$
declare s private.salary_advances%rowtype; r private.salary_advance_recoveries%rowtype; v numeric(18,2);
begin
 perform private.salary_advance_finance_assert();
 if repayment_amount is null or repayment_amount::text in ('NaN','Infinity','-Infinity') or repayment_amount<=0 or round(repayment_amount,2)<>repayment_amount or cash_bank_account is null or command_id is null or nullif(btrim(repayment_notes),'') is null then raise exception using errcode='22023',message='Positive two-decimal amount, account, reason and command required'; end if;
 v:=repayment_amount;
 select * into s from private.salary_advances where id=target_advance;
 if not found then raise exception using errcode='P0002',message='Salary advance not found'; end if;
 perform private.salary_advance_lock(s.employee_id);
 select * into s from private.salary_advances where id=target_advance for update;
 select * into r from private.salary_advance_recoveries x where x.command_id=repay_salary_advance.command_id;
 if found then
 if row(r.advance_id,r.amount,r.recovered_on,r.cash_account,r.notes) is distinct from row(target_advance,v,repaid_on,cash_bank_account,btrim(repayment_notes)) then raise exception using errcode='23514',message='Salary advance command payload mismatch'; end if;
 return to_jsonb(r); end if;
 perform private.salary_advance_date_assert(repaid_on);
 if s.cancelled_at is not null or repaid_on<s.issued_on or v>private.salary_advance_remaining(s.id) then raise exception using errcode='23514',message='Repayment exceeds outstanding salary advance or invalid date'; end if;
 perform private.accounting_assert_cash_bank_posting_account(cash_bank_account);
 insert into private.salary_advance_recoveries(advance_id,amount,recovered_on,cash_account,notes,command_id,created_by) values(s.id,v,repaid_on,cash_bank_account,btrim(repayment_notes),command_id,auth.uid()) returning * into r;
 perform private.accounting_post_source_journal('salary_advances','salary_advance_cash_repaid',r.id::text,repaid_on,'سداد سلفة راتب نقدًا',s.id::text,null,jsonb_build_array(jsonb_build_object('account_id',cash_bank_account,'debit',v,'credit',0,'partner_type','employee','partner_id',s.employee_id,'source_line_id','cash'),jsonb_build_object('account_id',s.advance_account,'debit',0,'credit',v,'partner_type','employee','partner_id',s.employee_id,'source_line_id','salary_advance')),auth.uid());
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('salary_advance_recoveries',r.id::text,'salary_advance_cash_repaid',auth.uid(),to_jsonb(r));
 return to_jsonb(r);
end $$;

create function public.reverse_salary_advance(target_id uuid,target_kind text,reason text) returns jsonb language plpgsql security definer set search_path='' as $$
declare s private.salary_advances%rowtype; r private.salary_advance_recoveries%rowtype; rev uuid;
begin
 perform private.salary_advance_finance_assert();
 if nullif(btrim(reason),'') is null or target_kind not in ('issue','repayment') then raise exception using errcode='22023',message='Salary advance reversal reason required'; end if;
 if target_kind='repayment' then select * into r from private.salary_advance_recoveries where id=target_id; if not found or r.payroll_id is not null then raise exception using errcode='23514',message='Only cash repayments can be reversed here'; end if; select * into s from private.salary_advances where id=r.advance_id;
 else select * into s from private.salary_advances where id=target_id; end if;
 if s.id is null then raise exception using errcode='P0002',message='Salary advance not found'; end if;
 perform private.salary_advance_lock(s.employee_id);
 select * into s from private.salary_advances where id=s.id for update;
 if target_kind='issue' and s.cancelled_at is not null then return to_jsonb(s); end if;
 if target_kind='repayment' then select * into r from private.salary_advance_recoveries where id=target_id for update; if r.cancelled_at is not null then return to_jsonb(r); end if; end if;
 perform private.salary_advance_date_assert(current_date);
 if target_kind='issue' then
 if exists(select 1 from private.salary_advance_recoveries x where x.advance_id=s.id and x.cancelled_at is null) then raise exception using errcode='23514',message='Reverse active recoveries before cancelling salary advance'; end if;
 rev:=private.accounting_reverse_source_journal('salary_advances','salary_advance_issued',s.id::text,current_date,reason,auth.uid());
 if rev is null then raise exception using errcode='23514',message='Salary advance journal missing'; end if;
 update private.salary_advances set cancelled_at=now(),cancelled_by=auth.uid(),cancellation_reason=btrim(reason),reversal_journal_id=rev where id=s.id returning * into s;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('salary_advances',s.id::text,'salary_advance_cancelled',auth.uid(),to_jsonb(s));
 return to_jsonb(s);
 else
 if s.cancelled_at is not null then raise exception using errcode='23514',message='Salary advance already cancelled'; end if;
 rev:=private.accounting_reverse_source_journal('salary_advances','salary_advance_cash_repaid',r.id::text,current_date,reason,auth.uid());
 if rev is null then raise exception using errcode='23514',message='Salary advance repayment journal missing'; end if;
 update private.salary_advance_recoveries set cancelled_at=now(),cancelled_by=auth.uid(),cancellation_reason=btrim(reason),reversal_journal_id=rev where id=r.id returning * into r;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('salary_advance_recoveries',r.id::text,'salary_advance_repayment_reversed',auth.uid(),to_jsonb(r));
 return to_jsonb(r);
 end if;
end $$;

create function public.get_salary_advance_workspace() returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 perform private.salary_advance_finance_assert();
 return jsonb_build_object('advances',coalesce((select jsonb_agg(to_jsonb(s)||jsonb_build_object('employee_name',e.full_name,'remaining',private.salary_advance_remaining(s.id)) order by s.created_at desc) from private.salary_advances s join public.employees e on e.id=s.employee_id),'[]'::jsonb),'recoveries',coalesce((select jsonb_agg(to_jsonb(r) order by r.created_at desc) from private.salary_advance_recoveries r),'[]'::jsonb),'employees',coalesce((select jsonb_agg(jsonb_build_object('id',e.id,'full_name',e.full_name) order by e.full_name) from public.employees e where status='active'),'[]'::jsonb),'accounts',coalesce((select jsonb_agg(to_jsonb(a) order by a.account_code) from public.get_cash_bank_posting_accounts() a),'[]'::jsonb));
end $$;

CREATE OR REPLACE FUNCTION private.accounting_payroll_gl_trigger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid:=coalesce(auth.uid(),new.approved_by);
  accrual_date date:=greatest(
    new.payroll_month,
    least(
      (new.payroll_month+interval '1 month - 1 day')::date,
      coalesce(new.approved_at::date,current_date)
    )
  );
  payment_date date:=coalesce(new.paid_at::date,current_date);
  payroll_expense_account uuid;
  payroll_payable_account uuid;
  employee_advance_account uuid;
  deduction_account uuid;
  bank_account uuid;
  net_base numeric(18,2);
  deduction_base numeric(18,2);
  advance_base numeric(18,2);
  gross_base numeric(18,2);
  reference_value text;
  accrual_lines jsonb:='[]'::jsonb;
begin
  if old.status in ('draft','rejected')
     and new.status='approved'
     and old.status is distinct from new.status then

    if not private.accounting_source_event_in_scope(accrual_date) then
      if coalesce(new.advances,0)>0 then raise exception using errcode='23514',message='Salary advance recovery requires active accounting'; end if;
      return new;
    end if;

    net_base:=round(coalesce(new.net_salary,0),2);
    deduction_base:=round(coalesce(new.deductions,0),2);
    advance_base:=round(coalesce(new.advances,0),2);
    gross_base:=round(net_base+deduction_base+advance_base,2);

    if least(net_base,deduction_base,advance_base,gross_base)<0 then
      raise exception using errcode='23514',
        message='Negative payroll accounting values are not allowed';
    end if;
    if gross_base<=0 then
      raise exception using errcode='23514',
        message='Positive approved payroll amount is required for accounting posting';
    end if;

    payroll_expense_account:=private.accounting_resolve_mapping(
      'payroll_expense','global',''
    );
    reference_value:='payroll:'||new.id::text;

    accrual_lines:=jsonb_build_array(
      jsonb_build_object(
        'account_id',payroll_expense_account,
        'debit',gross_base,
        'credit',0,
        'description','تكلفة راتب معتمد',
        'partner_type','employee',
        'partner_id',new.employee_id,
        'project_id',new.project_id,
        'source_line_id','payroll_expense',
        'reference',reference_value
      )
    );

    if net_base>0 then
      payroll_payable_account:=private.accounting_resolve_mapping(
        'payroll_payable','global',''
      );
      accrual_lines:=accrual_lines||jsonb_build_array(jsonb_build_object(
        'account_id',payroll_payable_account,
        'debit',0,
        'credit',net_base,
        'description','صافي راتب مستحق',
        'partner_type','employee',
        'partner_id',new.employee_id,
        'project_id',new.project_id,
        'source_line_id','payroll_payable',
        'reference',reference_value
      ));
    end if;

    if advance_base>0 then
      employee_advance_account:=private.allocate_salary_advance_payroll(new.id,new.employee_id,advance_base,accrual_date,actor);
      accrual_lines:=accrual_lines||jsonb_build_array(jsonb_build_object(
        'account_id',employee_advance_account,
        'debit',0,
        'credit',advance_base,
        'description',coalesce(nullif(btrim(new.advance_reason),''),'استرداد سلفة موظف'),
        'partner_type','employee',
        'partner_id',new.employee_id,
        'project_id',new.project_id,
        'source_line_id','employee_advance_recovery',
        'reference',reference_value
      ));
    end if;

    if deduction_base>0 then
      deduction_account:=private.accounting_resolve_mapping(
        'payroll_deductions_clearing','global',''
      );
      accrual_lines:=accrual_lines||jsonb_build_array(jsonb_build_object(
        'account_id',deduction_account,
        'debit',0,
        'credit',deduction_base,
        'description',coalesce(nullif(btrim(new.deduction_reason),''),'خصومات راتب'),
        'partner_type','employee',
        'partner_id',new.employee_id,
        'project_id',new.project_id,
        'source_line_id','payroll_deduction',
        'reference',reference_value
      ));
    end if;

    perform private.accounting_post_source_journal(
      'payroll',
      'payroll_accrual_posted',
      new.id::text,
      accrual_date,
      'استحقاق راتب — '||to_char(new.payroll_month,'YYYY-MM'),
      reference_value,
      new.project_id,
      accrual_lines,
      actor
    );

    return new;
  end if;

  if old.status='approved'
     and new.status='paid'
     and old.status is distinct from new.status then

    -- Do not create an orphan payment for payroll that was approved before
    -- accounting activation/enablement and therefore has no GL accrual.
    if not exists(
      select 1
      from public.accounting_source_links l
      where lower(btrim(l.source_module))='payroll'
        and lower(btrim(l.source_event))='payroll_accrual_posted'
        and l.source_record_id=new.id::text
        and l.source_line_id is null
        and l.source_revision=1
        and l.link_status='active'
    ) then
      return new;
    end if;

    net_base:=round(coalesce(new.net_salary,0),2);

    if net_base<0 then
      raise exception using errcode='23514',
        message='Negative payroll payment amount is not allowed';
    end if;

    if net_base=0 then
      return new;
    end if;

    if not private.accounting_source_event_in_scope(payment_date) then
      return new;
    end if;

    payroll_payable_account:=private.accounting_resolve_mapping(
      'payroll_payable','global',''
    );
    bank_account:=private.accounting_resolve_mapping(
      'default_cash_bank','global',''
    );
    reference_value:='payroll_payment:'||new.id::text;

    perform private.accounting_post_source_journal(
      'payroll',
      'payroll_payment_posted',
      new.id::text,
      payment_date,
      'صرف راتب — '||to_char(new.payroll_month,'YYYY-MM'),
      reference_value,
      new.project_id,
      jsonb_build_array(
        jsonb_build_object(
          'account_id',payroll_payable_account,
          'debit',net_base,
          'credit',0,
          'description','تسوية راتب مستحق',
          'partner_type','employee',
          'partner_id',new.employee_id,
          'project_id',new.project_id,
          'source_line_id','payroll_payable',
          'reference',reference_value
        ),
        jsonb_build_object(
          'account_id',bank_account,
          'debit',0,
          'credit',net_base,
          'description','صرف راتب',
          'partner_type','employee',
          'partner_id',new.employee_id,
          'project_id',new.project_id,
          'source_line_id','cash_bank',
          'reference',reference_value
        )
      ),
      coalesce(auth.uid(),new.approved_by)
    );

    return new;
  end if;

  return new;
end
$function$;

revoke all on function public.record_salary_advance(uuid,numeric,date,uuid,text,uuid),public.repay_salary_advance(uuid,numeric,date,uuid,text,uuid),public.reverse_salary_advance(uuid,text,text),public.get_salary_advance_workspace() from public,anon;

grant execute on function public.record_salary_advance(uuid,numeric,date,uuid,text,uuid),public.repay_salary_advance(uuid,numeric,date,uuid,text,uuid),public.reverse_salary_advance(uuid,text,text),public.get_salary_advance_workspace() to authenticated;

revoke all on function private.salary_advance_remaining(uuid),private.salary_advance_lock(uuid),private.salary_advance_finance_assert(),private.salary_advance_date_assert(date),private.allocate_salary_advance_payroll(uuid,uuid,numeric,date,uuid) from public,anon,authenticated;

notify pgrst,'reload schema';

-- RELEASE SOURCE: docs/uat-salary-advance-custody-visibility.sql
-- UAT: read-only custody visibility in salary advance workspace. No posting or recovery change.
CREATE OR REPLACE FUNCTION public.get_salary_advance_workspace()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 perform private.salary_advance_finance_assert();
 return jsonb_build_object('advances',coalesce((select jsonb_agg(to_jsonb(s)||jsonb_build_object('employee_name',e.full_name,'remaining',private.salary_advance_remaining(s.id)) order by s.created_at desc) from private.salary_advances s join public.employees e on e.id=s.employee_id),'[]'::jsonb),'recoveries',coalesce((select jsonb_agg(to_jsonb(r) order by r.created_at desc) from private.salary_advance_recoveries r),'[]'::jsonb),'employees',coalesce((select jsonb_agg(jsonb_build_object('id',e.id,'full_name',e.full_name) order by e.full_name) from public.employees e where status='active'),'[]'::jsonb),'open_custodies',coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'employee_id',c.employee_id,'employee_name',e.full_name,'custody_number',c.custody_number,'issued_on',c.issued_on,'remaining',private.employee_cash_custody_remaining(c.id)) order by e.full_name,c.issued_on,c.id) from public.employee_cash_custodies c join public.employees e on e.id=c.employee_id where c.status<>'settled' and private.employee_cash_custody_remaining(c.id)>0),'[]'::jsonb),'accounts',coalesce((select jsonb_agg(to_jsonb(a) order by a.account_code) from public.get_cash_bank_posting_accounts() a),'[]'::jsonb));
end $function$;

notify pgrst,'reload schema';

-- RELEASE SOURCE: docs/uat-payroll-payment-account.sql
-- UAT explicit payroll payment account. Legacy paid rows remain untouched.
alter table public.payroll add column payment_cash_bank_account_id uuid references public.accounting_accounts(id) on delete restrict;

create function private.guard_payroll_payment_account() returns trigger language plpgsql set search_path='' as $$
begin
 if tg_op='INSERT' then
  if new.payment_cash_bank_account_id is not null then raise exception using errcode='42501',message='Use protected payroll payment selection'; end if;
  return new;
 end if;
 if old.status='approved' and new.status='paid' then
  if coalesce(old.net_salary,0)>0 then
   if coalesce(current_setting('app.payroll_selected_payment',true),'')<>'on' or new.payment_cash_bank_account_id is null then raise exception using errcode='23514',message='Select payroll cash or bank account before payment'; end if;
   perform private.accounting_assert_cash_bank_posting_account(new.payment_cash_bank_account_id);
  elsif new.payment_cash_bank_account_id is not null then raise exception using errcode='23514',message='Zero net payroll does not require a payment account'; end if;
 elsif new.payment_cash_bank_account_id is distinct from old.payment_cash_bank_account_id then
  raise exception using errcode='42501',message='Payroll payment account is immutable outside payment';
 end if;
 return new;
end $$;

create trigger guard_payroll_payment_account before insert or update on public.payroll for each row execute function private.guard_payroll_payment_account();

create function public.get_payroll_payment_accounts() returns table(id uuid,account_code text,name_ar text,name_en text) language sql stable security definer set search_path='' as $$
 with recursive tree as (
 select a.id,a.parent_id,a.account_code,a.name_ar,a.name_en,a.account_type,a.is_posting,a.is_active from public.accounting_accounts a where a.account_code in ('1.1.01','1.1.02')
 union all select a.id,a.parent_id,a.account_code,a.name_ar,a.name_en,a.account_type,a.is_posting,a.is_active from public.accounting_accounts a join tree t on a.parent_id=t.id
 )
 select t.id,t.account_code,t.name_ar,t.name_en from tree t where t.is_active and t.is_posting and t.account_type='asset' and auth.uid() is not null and public.is_current_profile_active() and public.has_permission('payroll_mark_paid') order by t.account_code
$$;

create function public.mark_payroll_paid_from_account(target_payroll_id uuid,cash_bank_account uuid) returns jsonb language plpgsql security definer set search_path='' as $$
declare p public.payroll%rowtype; actor uuid:=auth.uid();
begin
 if actor is null or not public.is_current_profile_active() or not public.has_permission('payroll_mark_paid') then raise exception using errcode='42501',message='Payroll payment permission required'; end if;
 select * into p from public.payroll where id=target_payroll_id for update;
 if not found then raise exception using errcode='P0002',message='Payroll not found'; end if;
 if p.status='paid' and p.payment_cash_bank_account_id is not distinct from cash_bank_account then return jsonb_build_object('ok',true,'payroll',to_jsonb(p)); end if;
 if p.status<>'approved' then raise exception using errcode='23514',message='Only approved payroll can be paid'; end if;
 if p.net_salary>0 then
  perform private.accounting_assert_cash_bank_posting_account(cash_bank_account);
  if not private.accounting_source_event_in_scope(current_date) or not exists(select 1 from public.accounting_source_links l where l.source_module='payroll' and l.source_event='payroll_accrual_posted' and l.source_record_id=p.id::text and l.link_status='active') then raise exception using errcode='23514',message='Payroll payment requires a posted accrual and active accounting'; end if;
 elsif cash_bank_account is not null then raise exception using errcode='23514',message='Zero net payroll does not require a payment account'; end if;
 perform set_config('app.payroll_workflow_rpc','on',true);
 perform set_config('app.payroll_selected_payment','on',true);
 update public.payroll set status='paid',paid_at=now(),payment_cash_bank_account_id=cash_bank_account where id=p.id returning * into p;
 perform set_config('app.payroll_selected_payment','off',true);
 return jsonb_build_object('ok',true,'payroll',to_jsonb(p));
end $$;

CREATE OR REPLACE FUNCTION private.accounting_payroll_gl_trigger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid:=coalesce(auth.uid(),new.approved_by);
  accrual_date date:=greatest(
    new.payroll_month,
    least(
      (new.payroll_month+interval '1 month - 1 day')::date,
      coalesce(new.approved_at::date,current_date)
    )
  );
  payment_date date:=coalesce(new.paid_at::date,current_date);
  payroll_expense_account uuid;
  payroll_payable_account uuid;
  employee_advance_account uuid;
  deduction_account uuid;
  bank_account uuid;
  net_base numeric(18,2);
  deduction_base numeric(18,2);
  advance_base numeric(18,2);
  gross_base numeric(18,2);
  reference_value text;
  accrual_lines jsonb:='[]'::jsonb;
begin
  if old.status in ('draft','rejected')
     and new.status='approved'
     and old.status is distinct from new.status then

    if not private.accounting_source_event_in_scope(accrual_date) then
      if coalesce(new.advances,0)>0 then raise exception using errcode='23514',message='Salary advance recovery requires active accounting'; end if;
      return new;
    end if;

    net_base:=round(coalesce(new.net_salary,0),2);
    deduction_base:=round(coalesce(new.deductions,0),2);
    advance_base:=round(coalesce(new.advances,0),2);
    gross_base:=round(net_base+deduction_base+advance_base,2);

    if least(net_base,deduction_base,advance_base,gross_base)<0 then
      raise exception using errcode='23514',
        message='Negative payroll accounting values are not allowed';
    end if;
    if gross_base<=0 then
      raise exception using errcode='23514',
        message='Positive approved payroll amount is required for accounting posting';
    end if;

    payroll_expense_account:=private.accounting_resolve_mapping(
      'payroll_expense','global',''
    );
    reference_value:='payroll:'||new.id::text;

    accrual_lines:=jsonb_build_array(
      jsonb_build_object(
        'account_id',payroll_expense_account,
        'debit',gross_base,
        'credit',0,
        'description','تكلفة راتب معتمد',
        'partner_type','employee',
        'partner_id',new.employee_id,
        'project_id',new.project_id,
        'source_line_id','payroll_expense',
        'reference',reference_value
      )
    );

    if net_base>0 then
      payroll_payable_account:=private.accounting_resolve_mapping(
        'payroll_payable','global',''
      );
      accrual_lines:=accrual_lines||jsonb_build_array(jsonb_build_object(
        'account_id',payroll_payable_account,
        'debit',0,
        'credit',net_base,
        'description','صافي راتب مستحق',
        'partner_type','employee',
        'partner_id',new.employee_id,
        'project_id',new.project_id,
        'source_line_id','payroll_payable',
        'reference',reference_value
      ));
    end if;

    if advance_base>0 then
      employee_advance_account:=private.allocate_salary_advance_payroll(new.id,new.employee_id,advance_base,accrual_date,actor);
      accrual_lines:=accrual_lines||jsonb_build_array(jsonb_build_object(
        'account_id',employee_advance_account,
        'debit',0,
        'credit',advance_base,
        'description',coalesce(nullif(btrim(new.advance_reason),''),'استرداد سلفة موظف'),
        'partner_type','employee',
        'partner_id',new.employee_id,
        'project_id',new.project_id,
        'source_line_id','employee_advance_recovery',
        'reference',reference_value
      ));
    end if;

    if deduction_base>0 then
      deduction_account:=private.accounting_resolve_mapping(
        'payroll_deductions_clearing','global',''
      );
      accrual_lines:=accrual_lines||jsonb_build_array(jsonb_build_object(
        'account_id',deduction_account,
        'debit',0,
        'credit',deduction_base,
        'description',coalesce(nullif(btrim(new.deduction_reason),''),'خصومات راتب'),
        'partner_type','employee',
        'partner_id',new.employee_id,
        'project_id',new.project_id,
        'source_line_id','payroll_deduction',
        'reference',reference_value
      ));
    end if;

    perform private.accounting_post_source_journal(
      'payroll',
      'payroll_accrual_posted',
      new.id::text,
      accrual_date,
      'استحقاق راتب — '||to_char(new.payroll_month,'YYYY-MM'),
      reference_value,
      new.project_id,
      accrual_lines,
      actor
    );

    return new;
  end if;

  if old.status='approved'
     and new.status='paid'
     and old.status is distinct from new.status then

    -- Do not create an orphan payment for payroll that was approved before
    -- accounting activation/enablement and therefore has no GL accrual.
    if not exists(
      select 1
      from public.accounting_source_links l
      where lower(btrim(l.source_module))='payroll'
        and lower(btrim(l.source_event))='payroll_accrual_posted'
        and l.source_record_id=new.id::text
        and l.source_line_id is null
        and l.source_revision=1
        and l.link_status='active'
    ) then
      return new;
    end if;

    net_base:=round(coalesce(new.net_salary,0),2);

    if net_base<0 then
      raise exception using errcode='23514',
        message='Negative payroll payment amount is not allowed';
    end if;

    if net_base=0 then
      return new;
    end if;

    if not private.accounting_source_event_in_scope(payment_date) then
      return new;
    end if;

    payroll_payable_account:=private.accounting_resolve_mapping(
      'payroll_payable','global',''
    );
    bank_account:=private.accounting_assert_cash_bank_posting_account(new.payment_cash_bank_account_id);
    reference_value:='payroll_payment:'||new.id::text;

    perform private.accounting_post_source_journal(
      'payroll',
      'payroll_payment_posted',
      new.id::text,
      payment_date,
      'صرف راتب — '||to_char(new.payroll_month,'YYYY-MM'),
      reference_value,
      new.project_id,
      jsonb_build_array(
        jsonb_build_object(
          'account_id',payroll_payable_account,
          'debit',net_base,
          'credit',0,
          'description','تسوية راتب مستحق',
          'partner_type','employee',
          'partner_id',new.employee_id,
          'project_id',new.project_id,
          'source_line_id','payroll_payable',
          'reference',reference_value
        ),
        jsonb_build_object(
          'account_id',bank_account,
          'debit',0,
          'credit',net_base,
          'description','صرف راتب',
          'partner_type','employee',
          'partner_id',new.employee_id,
          'project_id',new.project_id,
          'source_line_id','cash_bank',
          'reference',reference_value
        )
      ),
      coalesce(auth.uid(),new.approved_by)
    );

    return new;
  end if;

  return new;
end
$function$;

revoke all on function public.mark_payroll_paid_from_account(uuid,uuid),public.get_payroll_payment_accounts() from public,anon;

grant execute on function public.mark_payroll_paid_from_account(uuid,uuid),public.get_payroll_payment_accounts() to authenticated;

revoke all on function private.guard_payroll_payment_account() from public,anon,authenticated;

notify pgrst,'reload schema';

-- RELEASE SOURCE: docs/uat-daily-labor-wage-tiers.sql
-- UAT only: wage tiers are snapshots, not references to mutable rates.
alter table public.daily_labor add column wage_tiers jsonb, add column payment_cash_bank_account_id uuid references public.accounting_accounts(id) on delete restrict;

create function private.daily_labor_tier_totals(tiers jsonb) returns jsonb language plpgsql immutable set search_path='' as $$
declare x jsonb; idx integer:=0; f integer; t integer; prev_end integer:=-1; first_start integer; rest integer; rate numeric; first_rate numeric; mins integer:=0; extra_mins integer:=0; total_rest integer:=0; amount numeric:=0; start_text text; end_text text; first_text text; 
begin
 if tiers is null or jsonb_typeof(tiers)<>'array' then raise exception using errcode='22023',message='Wage tiers must be an array';end if;
 if jsonb_array_length(tiers) not between 1 and 24 then raise exception using errcode='22023',message='Wage tiers require 1 to 24 periods';end if;
 for x in select value from jsonb_array_elements(tiers) loop
  idx:=idx+1;
  if jsonb_typeof(x)<>'object' or not (x ?& array['from','to','from_day','to_day','break_minutes','rate']) or coalesce(x->>'from','') !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' or coalesce(x->>'to','') !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' or coalesce(x->>'from_day','') !~ '^[01]$' or coalesce(x->>'to_day','') !~ '^[01]$' or coalesce(x->>'break_minutes','') !~ '^[0-9]{1,4}$' or coalesce(x->>'rate','') !~ '^[0-9]{1,9}(\.[0-9]{1,2})?$' then raise exception using errcode='22023',message='Invalid wage tier time, day, break or rate';end if;
  start_text:=x->>'from';end_text:=x->>'to';
  f:=extract(epoch from start_text::time)::integer/60+1440*(x->>'from_day')::integer;
  t:=extract(epoch from end_text::time)::integer/60+1440*(x->>'to_day')::integer;
  rest:=(x->>'break_minutes')::integer;rate:=(x->>'rate')::numeric;
  if idx=1 then first_start:=f;first_text:=start_text;first_rate:=rate;if f>=1440 then raise exception using errcode='22023',message='First wage tier must begin on work date';end if;end if;
  if f<prev_end or t<=f or t-first_start>1440 or rest>=t-f then raise exception using errcode='23514',message='Wage tier overlap, invalid duration or break';end if;
  prev_end:=t;mins:=mins+t-f-rest;total_rest:=total_rest+rest;
  if idx>1 then extra_mins:=extra_mins+t-f-rest;end if;
  amount:=amount+round((t-f-rest)*rate/60,2);
 end loop;
 return jsonb_build_object('start_time',first_text,'end_time',end_text,'break_minutes',total_rest,'total_hours',round(mins::numeric/60,2),'total_amount',amount,'first_rate',first_rate,'overtime_hours',round(extra_mins::numeric/60,2));
end $$;

create function private.daily_labor_tier_finance_allowed() returns boolean language sql stable security definer set search_path='' as $$
 select auth.uid() is not null and public.is_current_profile_active() and public.current_identity_role()<>'production' and (public.current_identity_role() in ('owner','manager','accountant') or public.has_permission('project_financials_view'))
$$;

create function private.guard_daily_labor_wage_tiers() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if tg_op='INSERT' then
  if new.payment_cash_bank_account_id is not null then raise exception using errcode='42501',message='Use protected daily labor payment';end if;
  if new.wage_tiers is not null and not private.daily_labor_tier_finance_allowed() then raise exception using errcode='42501',message='Daily labor financial permission required';end if;
  return new;
 end if;
 if new.wage_tiers is distinct from old.wage_tiers then
  if old.review_status<>'draft' and not(old.review_status='rejected' and coalesce(current_setting('app.daily_labor_correction',true),'')='on') then raise exception using errcode='23514',message='Reviewed wage tiers are immutable';end if;
  if not private.daily_labor_tier_finance_allowed() then raise exception using errcode='42501',message='Daily labor financial permission required';end if;
 end if;
 if old.payment_status<>'paid' and new.payment_status='paid' then
  if coalesce(current_setting('app.daily_labor_selected_payment',true),'')<>'on' or new.payment_cash_bank_account_id is null then raise exception using errcode='23514',message='Select daily labor cash or bank account before payment';end if;
  perform private.accounting_assert_cash_bank_posting_account(new.payment_cash_bank_account_id);
 elsif new.payment_cash_bank_account_id is distinct from old.payment_cash_bank_account_id then raise exception using errcode='42501',message='Daily labor payment account is immutable';end if;
 return new;
end $$;

create trigger guard_daily_labor_wage_tiers before insert or update on public.daily_labor for each row execute function private.guard_daily_labor_wage_tiers();

create table private.daily_labor_wage_templates(id uuid primary key default gen_random_uuid(),name text not null,tiers jsonb not null,created_by uuid not null,created_at timestamptz not null default now(),archived_at timestamptz);

alter table private.daily_labor_wage_templates enable row level security;

revoke all on private.daily_labor_wage_templates from public,anon,authenticated;

create function public.get_daily_labor_wage_templates() returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if not private.daily_labor_tier_finance_allowed() or not (public.has_permission('daily_labor_create') or public.has_permission('daily_labor_edit') or public.current_identity_role() in ('owner','manager')) then raise exception using errcode='42501',message='Daily labor template permission required';end if;
 return coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name,'tiers',tiers) order by name,created_at desc) from private.daily_labor_wage_templates where archived_at is null),'[]'::jsonb);
end $$;

create function public.save_daily_labor_wage_template(template_name text,tiers jsonb) returns uuid language plpgsql security definer set search_path='' as $$
declare x uuid;
begin
 if not private.daily_labor_tier_finance_allowed() or not (public.has_permission('daily_labor_create') or public.has_permission('daily_labor_edit') or public.current_identity_role() in ('owner','manager')) then raise exception using errcode='42501',message='Daily labor template permission required';end if;
 if nullif(btrim(template_name),'') is null or length(btrim(template_name))>100 then raise exception using errcode='22023',message='Template name required (max 100)';end if;
 perform private.daily_labor_tier_totals(tiers);
 insert into private.daily_labor_wage_templates(name,tiers,created_by) values(btrim(template_name),tiers,auth.uid()) returning id into x;return x;
end $$;

create function public.archive_daily_labor_wage_template(template_id uuid) returns void language plpgsql security definer set search_path='' as $$
begin
 if not private.daily_labor_tier_finance_allowed() or not (public.has_permission('daily_labor_edit') or public.current_identity_role() in ('owner','manager')) then raise exception using errcode='42501',message='Daily labor template permission required';end if;
 update private.daily_labor_wage_templates set archived_at=now() where id=template_id and archived_at is null;
end $$;

create function public.get_daily_labor_payment_accounts() returns table(id uuid,account_code text,name_ar text,name_en text) language sql stable security definer set search_path='' as $$
 with recursive tree as (select a.id,a.parent_id,a.account_code,a.name_ar,a.name_en,a.account_type,a.is_posting,a.is_active from public.accounting_accounts a where a.account_code in ('1.1.01','1.1.02') union all select a.id,a.parent_id,a.account_code,a.name_ar,a.name_en,a.account_type,a.is_posting,a.is_active from public.accounting_accounts a join tree t on a.parent_id=t.id)
 select t.id,t.account_code,t.name_ar,t.name_en from tree t where t.is_active and t.is_posting and t.account_type='asset' and auth.uid() is not null and public.is_current_profile_active() and public.has_permission('daily_labor_pay') order by t.account_code
$$;

CREATE OR REPLACE FUNCTION public.calculate_daily_labor()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  minutes_worked numeric;
  normal_hours numeric;
  settlement_cap numeric;
  t jsonb;
begin
  if tg_op='UPDATE' and old.review_status='approved' then
    new.total_hours:=old.total_hours;new.total_amount:=old.total_amount;
    return new;
  end if;
  if new.wage_tiers is not null then
    t:=private.daily_labor_tier_totals(new.wage_tiers);
    new.start_time:=(t->>'start_time')::time;new.end_time:=(t->>'end_time')::time;
    new.break_minutes:=(t->>'break_minutes')::integer;
    new.total_hours:=(t->>'total_hours')::numeric;
    new.total_amount:=(t->>'total_amount')::numeric;
    new.hourly_rate:=(t->>'first_rate')::numeric;
    new.overtime_hours:=(t->>'overtime_hours')::numeric;
    new.overtime_rate:=0;
    settlement_cap:=greatest(new.total_amount+coalesce(new.addition_amount,0)-coalesce(new.deduction_amount,0),0);
    new.paid_amount:=least(greatest(new.paid_amount,0),settlement_cap);
    return new;
  end if;
  minutes_worked := extract(epoch from (
    (new.work_date + new.end_time + case when new.end_time <= new.start_time then interval '1 day' else interval '0 day' end)
    - (new.work_date + new.start_time)
  )) / 60 - new.break_minutes;
  new.total_hours := greatest(round(minutes_worked / 60,2),0);
  normal_hours := greatest(new.total_hours - new.overtime_hours,0);
  new.total_amount := round(normal_hours * new.hourly_rate + new.overtime_hours * new.overtime_rate,2);
  settlement_cap := greatest(new.total_amount + coalesce(new.addition_amount,0) - coalesce(new.deduction_amount,0),0);
  new.paid_amount := least(greatest(new.paid_amount,0),settlement_cap);
  return new;
end $function$;

CREATE OR REPLACE FUNCTION public.create_daily_labor_draft(payload jsonb, command_id uuid DEFAULT gen_random_uuid())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare saved public.daily_labor%rowtype; finance_allowed boolean;
  hourly numeric:=coalesce(nullif(payload->>'hourly_rate','')::numeric,0);
  overtime numeric:=coalesce(nullif(payload->>'overtime_hours','')::numeric,0);
  overtime_rate numeric:=coalesce(nullif(payload->>'overtime_rate','')::numeric,0);
  addition numeric:=coalesce(nullif(payload->>'addition_amount','')::numeric,0);
  deduction numeric:=coalesce(nullif(payload->>'deduction_amount','')::numeric,0);
  project uuid:=nullif(payload->>'project_id','')::uuid;
begin
  if auth.uid() is null or not public.is_current_profile_active()
     or not (public.current_identity_role() in ('owner','manager') or public.has_permission('daily_labor_create')) then
    raise exception using errcode='42501',message='Daily labor create permission required';
  end if;
  if command_id is null then raise exception using errcode='22023',message='Command id is required'; end if;
  select * into saved from public.daily_labor where daily_labor.command_id=create_daily_labor_draft.command_id;
  if found then return to_jsonb(saved); end if;
  if nullif(btrim(payload->>'worker_name'),'') is null then raise exception using errcode='22023',message='Worker name is required'; end if;
  if nullif(payload->>'work_date','') is null or nullif(payload->>'start_time','') is null or nullif(payload->>'end_time','') is null then raise exception using errcode='22023',message='Work date and shift times are required'; end if;
  if coalesce(nullif(payload->>'break_minutes','')::integer,0)<0 or least(hourly,overtime,overtime_rate,addition,deduction)<0 then raise exception using errcode='22023',message='Daily labor values cannot be negative'; end if;
  finance_allowed:=public.current_identity_role() in ('owner','manager','accountant') or public.has_permission('project_financials_view');
  if not finance_allowed and greatest(hourly,overtime_rate,addition,deduction)>0 then raise exception using errcode='42501',message='Daily labor financial permission required'; end if;
  if addition>0 and nullif(btrim(payload->>'addition_reason'),'') is null then raise exception using errcode='22023',message='Addition reason is required'; end if;
  if deduction>0 and nullif(btrim(payload->>'deduction_reason'),'') is null then raise exception using errcode='22023',message='Deduction reason is required'; end if;
  if project is not null and not exists(select 1 from public.projects where id=project and lifecycle not in ('closed','cancelled')) then raise exception using errcode='23503',message='Active project required'; end if;
  insert into public.daily_labor(worker_name,phone,trade,project_id,work_date,start_time,end_time,break_minutes,
    hourly_rate,overtime_hours,overtime_rate,addition_amount,addition_reason,deduction_amount,deduction_reason,
    notes,review_status,payment_status,created_by,command_id,wage_tiers)
  values(btrim(payload->>'worker_name'),nullif(btrim(payload->>'phone'),''),nullif(btrim(payload->>'trade'),''),project,
    (payload->>'work_date')::date,(payload->>'start_time')::time,(payload->>'end_time')::time,
    coalesce(nullif(payload->>'break_minutes','')::integer,0),hourly,overtime,overtime_rate,addition,
    nullif(btrim(payload->>'addition_reason'),''),deduction,nullif(btrim(payload->>'deduction_reason'),''),
    nullif(btrim(payload->>'notes'),''),'draft','unpaid',auth.uid(),command_id,nullif(payload->'wage_tiers','null'::jsonb))
  returning * into saved;
  insert into public.audit_log(table_name,record_id,action,actor_id,new_data)
  values('daily_labor',saved.id::text,'daily_labor_draft_created',auth.uid(),to_jsonb(saved));
  return to_jsonb(saved);
end $function$;

CREATE OR REPLACE FUNCTION public.correct_daily_labor(target_shift_id uuid, correction_reason text, payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor_id uuid := auth.uid();
  actor_role text := public.current_identity_role();
  clean_reason text := nullif(btrim(correction_reason),'');
  current_row public.daily_labor%rowtype;
  result_row public.daily_labor%rowtype;
  changed text[];
  next_number integer;
begin
  if actor_id is null or not public.is_current_profile_active()
     or actor_role='production'
     or not (actor_role in ('owner','manager') or public.has_permission('daily_labor_edit')) then
    raise exception using errcode='42501',message='Daily labor correction permission required';
  end if;
  if clean_reason is null then
    raise exception using errcode='23514',message='Correction reason is required';
  end if;
  if payload is null or jsonb_typeof(payload) <> 'object' or not (payload ?& array[
    'worker_name','phone','trade','project_id','work_date','start_time','end_time',
    'break_minutes','hourly_rate','overtime_hours','overtime_rate','addition_amount',
    'addition_reason','deduction_amount','deduction_reason','notes'
  ]) then
    raise exception using errcode='22023',message='Complete corrected shift details are required';
  end if;

  select * into current_row from public.daily_labor
  where id=target_shift_id for update;
  if not found then raise exception using errcode='P0002',message='Daily labor shift was not found'; end if;
  if current_row.review_status <> 'rejected' then
    raise exception using errcode='23514',message='Only rejected daily labor shifts can be corrected';
  end if;
  if current_row.payment_status <> 'unpaid' or current_row.paid_amount <> 0 then
    raise exception using errcode='23514',message='Paid daily labor shift cannot be corrected';
  end if;
  if current_row.actual_cost_entry_id is not null or current_row.cost_posting_status <> 'not_posted' then
    raise exception using errcode='23514',message='Posted daily labor shift cannot be corrected';
  end if;
  if nullif(btrim(payload->>'worker_name'),'') is null then
    raise exception using errcode='23514',message='Worker name is required';
  end if;

  next_number := current_row.correction_count + 1;
  perform set_config('app.daily_labor_correction','on',true);
  update public.daily_labor
  set worker_name=btrim(payload->>'worker_name'),
      phone=nullif(btrim(payload->>'phone'),''),
      trade=nullif(btrim(payload->>'trade'),''),
      project_id=nullif(payload->>'project_id','')::uuid,
      work_date=(payload->>'work_date')::date,
      start_time=(payload->>'start_time')::time,
      end_time=(payload->>'end_time')::time,
      break_minutes=(payload->>'break_minutes')::integer,
      hourly_rate=(payload->>'hourly_rate')::numeric,
      overtime_hours=(payload->>'overtime_hours')::numeric,
      overtime_rate=(payload->>'overtime_rate')::numeric,
      addition_amount=(payload->>'addition_amount')::numeric,
      addition_reason=nullif(btrim(payload->>'addition_reason'),''),
      deduction_amount=(payload->>'deduction_amount')::numeric,
      deduction_reason=nullif(btrim(payload->>'deduction_reason'),''),
      notes=nullif(btrim(payload->>'notes'),''),
      wage_tiers=case when payload ? 'wage_tiers' then nullif(payload->'wage_tiers','null'::jsonb) else current_row.wage_tiers end,
      review_status='draft',reviewed_by=null,reviewed_at=null,rejection_reason=null,
      correction_count=next_number,last_correction_reason=clean_reason,
      last_corrected_by=actor_id,last_corrected_at=now()
  where id=target_shift_id returning * into result_row;

  changed := array_remove(array[
    case when current_row.worker_name is distinct from result_row.worker_name then 'worker_name' end,
    case when current_row.phone is distinct from result_row.phone then 'phone' end,
    case when current_row.trade is distinct from result_row.trade then 'trade' end,
    case when current_row.project_id is distinct from result_row.project_id then 'project_id' end,
    case when current_row.work_date is distinct from result_row.work_date then 'work_date' end,
    case when current_row.start_time is distinct from result_row.start_time then 'start_time' end,
    case when current_row.end_time is distinct from result_row.end_time then 'end_time' end,
    case when current_row.break_minutes is distinct from result_row.break_minutes then 'break_minutes' end,
    case when current_row.hourly_rate is distinct from result_row.hourly_rate then 'hourly_rate' end,
    case when current_row.overtime_hours is distinct from result_row.overtime_hours then 'overtime_hours' end,
    case when current_row.overtime_rate is distinct from result_row.overtime_rate then 'overtime_rate' end,
    case when current_row.addition_amount is distinct from result_row.addition_amount then 'addition_amount' end,
    case when current_row.addition_reason is distinct from result_row.addition_reason then 'addition_reason' end,
    case when current_row.deduction_amount is distinct from result_row.deduction_amount then 'deduction_amount' end,
    case when current_row.deduction_reason is distinct from result_row.deduction_reason then 'deduction_reason' end,
    case when current_row.notes is distinct from result_row.notes then 'notes' end,
    case when current_row.wage_tiers is distinct from result_row.wage_tiers then 'wage_tiers' end
  ],null);

  insert into public.daily_labor_corrections(
    daily_labor_id,correction_number,correction_reason,changed_fields,
    before_snapshot,after_snapshot,corrected_by
  ) values (
    target_shift_id,next_number,clean_reason,changed,
    to_jsonb(current_row),to_jsonb(result_row),actor_id
  );

  return jsonb_build_object(
    'ok',true,'shift',to_jsonb(result_row),
    'correction',jsonb_build_object('number',next_number,'reason',clean_reason,'changed_fields',changed)
  );
end $function$;

CREATE OR REPLACE FUNCTION private.accounting_daily_labor_gl_trigger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid:=coalesce(auth.uid(),new.reviewed_by,new.paid_by,new.created_by);
  accrual_date date:=coalesce(new.work_date,current_date);
  payment_date date:=coalesce(new.paid_at::date,current_date);
  labor_expense_account uuid;
  labor_payable_account uuid;
  deduction_account uuid;
  bank_account uuid;
  net_base numeric(18,2);
  deduction_base numeric(18,2);
  gross_base numeric(18,2);
  reference_value text;
  accrual_lines jsonb:='[]'::jsonb;
begin
  if old.review_status='draft'
     and new.review_status='approved'
     and old.review_status is distinct from new.review_status then

    if not private.accounting_source_event_in_scope(accrual_date) then
      return new;
    end if;

    net_base:=round(coalesce(new.net_amount,0),2);
    deduction_base:=round(coalesce(new.deduction_amount,0),2);
    gross_base:=round(net_base+deduction_base,2);

    if least(net_base,deduction_base,gross_base)<0 then
      raise exception using errcode='23514',
        message='Negative daily labor accounting values are not allowed';
    end if;
    if gross_base<=0 then
      raise exception using errcode='23514',
        message='Positive approved daily labor amount is required for accounting posting';
    end if;

    labor_expense_account:=private.accounting_resolve_mapping(
      'daily_labor_expense','global',''
    );
    reference_value:='daily_labor:'||new.id::text;

    accrual_lines:=jsonb_build_array(
      jsonb_build_object(
        'account_id',labor_expense_account,
        'debit',gross_base,
        'credit',0,
        'description','تكلفة عمالة يومية — '||new.worker_name,
        'project_id',new.project_id,
        'source_line_id','daily_labor_expense',
        'reference',reference_value
      )
    );

    if net_base>0 then
      labor_payable_account:=private.accounting_resolve_mapping(
        'daily_labor_payable','global',''
      );
      accrual_lines:=accrual_lines||jsonb_build_array(jsonb_build_object(
        'account_id',labor_payable_account,
        'debit',0,
        'credit',net_base,
        'description','عمالة يومية مستحقة — '||new.worker_name,
        'project_id',new.project_id,
        'source_line_id','daily_labor_payable',
        'reference',reference_value
      ));
    end if;

    if deduction_base>0 then
      deduction_account:=private.accounting_resolve_mapping(
        'daily_labor_deductions_clearing','global',''
      );
      accrual_lines:=accrual_lines||jsonb_build_array(jsonb_build_object(
        'account_id',deduction_account,
        'debit',0,
        'credit',deduction_base,
        'description',coalesce(nullif(btrim(new.deduction_reason),''),'خصومات عمالة يومية'),
        'project_id',new.project_id,
        'source_line_id','daily_labor_deduction',
        'reference',reference_value
      ));
    end if;

    perform private.accounting_post_source_journal(
      'daily_labor',
      'daily_labor_accrual_posted',
      new.id::text,
      accrual_date,
      'استحقاق عمالة يومية — '||new.worker_name,
      reference_value,
      new.project_id,
      accrual_lines,
      actor
    );

    return new;
  end if;

  if old.payment_status<>'paid'
     and new.payment_status='paid'
     and old.payment_status is distinct from new.payment_status then

    -- No orphan payment GL for shifts approved before accounting activation.
    if not exists(
      select 1
      from public.accounting_source_links l
      where lower(btrim(l.source_module))='daily_labor'
        and lower(btrim(l.source_event))='daily_labor_accrual_posted'
        and l.source_record_id=new.id::text
        and l.source_line_id is null
        and l.source_revision=1
        and l.link_status='active'
    ) then
      return new;
    end if;

    net_base:=round(coalesce(new.net_amount,0),2);

    if net_base<0 then
      raise exception using errcode='23514',
        message='Negative daily labor payment amount is not allowed';
    end if;
    if net_base=0 then
      return new;
    end if;

    if not private.accounting_source_event_in_scope(payment_date) then
      return new;
    end if;

    labor_payable_account:=private.accounting_resolve_mapping(
      'daily_labor_payable','global',''
    );
    bank_account:=private.accounting_assert_cash_bank_posting_account(new.payment_cash_bank_account_id);
    reference_value:=coalesce(
      nullif(btrim(new.payment_reference),''),
      'daily_labor_payment:'||new.id::text
    );

    perform private.accounting_post_source_journal(
      'daily_labor',
      'daily_labor_payment_posted',
      new.id::text,
      payment_date,
      'صرف عمالة يومية — '||new.worker_name,
      reference_value,
      new.project_id,
      jsonb_build_array(
        jsonb_build_object(
          'account_id',labor_payable_account,
          'debit',net_base,
          'credit',0,
          'description','تسوية عمالة يومية مستحقة — '||new.worker_name,
          'project_id',new.project_id,
          'source_line_id','daily_labor_payable',
          'reference',reference_value
        ),
        jsonb_build_object(
          'account_id',bank_account,
          'debit',0,
          'credit',net_base,
          'description','صرف عمالة يومية — '||new.worker_name,
          'project_id',new.project_id,
          'source_line_id','cash_bank',
          'reference',reference_value
        )
      ),
      coalesce(auth.uid(),new.paid_by)
    );

    return new;
  end if;

  return new;
end
$function$;

CREATE OR REPLACE FUNCTION public.pay_daily_labor_from_account(target_shift_id uuid, cash_bank_account uuid, reference text DEFAULT NULL::text, notes text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor_id uuid := auth.uid();
  current_row public.daily_labor%rowtype;
  result_row public.daily_labor%rowtype;
begin
  if actor_id is null or not public.is_current_profile_active()
     or not public.has_permission('daily_labor_pay') then
    raise exception using errcode='42501',message='Daily labor payment permission required';
  end if;

  select * into current_row from public.daily_labor
  where id=target_shift_id for update;
  if not found then raise exception using errcode='P0002',message='Daily labor shift was not found'; end if;
  if current_row.review_status <> 'approved' then
    raise exception using errcode='23514',message='Daily labor shift must be approved before payment';
  end if;
  if current_row.payment_status='paid' and current_row.payment_cash_bank_account_id=cash_bank_account then return jsonb_build_object('ok',true,'shift',to_jsonb(current_row)); end if;
  if current_row.payment_status='paid' then
    raise exception using errcode='23514',message='Daily labor shift is already paid';
  end if;
  if current_row.net_amount <= 0 then
    raise exception using errcode='23514',message='Net settlement must be greater than zero';
  end if;

  perform private.accounting_assert_cash_bank_posting_account(cash_bank_account);
  if current_row.paid_amount<>0 then raise exception using errcode='23514',message='Legacy partial payment requires reconciliation'; end if;
  if not private.accounting_source_event_in_scope(current_date) or not exists(select 1 from public.accounting_source_links l where l.source_module='daily_labor' and l.source_event='daily_labor_accrual_posted' and l.source_record_id=current_row.id::text and l.link_status='active') then raise exception using errcode='23514',message='Daily labor payment requires posted accrual and active accounting';end if;
  perform set_config('app.daily_labor_payment','on',true);
  perform set_config('app.daily_labor_selected_payment','on',true);
  update public.daily_labor
  set payment_status='paid',paid_amount=net_amount,
      payment_reference=nullif(btrim($3),''),
      payment_notes=nullif(btrim($4),''),
      payment_cash_bank_account_id=cash_bank_account,
      paid_by=actor_id,paid_at=now()
  where id=target_shift_id returning * into result_row;

  perform set_config('app.daily_labor_selected_payment','off',true);
  return jsonb_build_object('ok',true,'shift',to_jsonb(result_row));
end $function$;

revoke all on function public.get_daily_labor_wage_templates(),public.save_daily_labor_wage_template(text,jsonb),public.archive_daily_labor_wage_template(uuid),public.get_daily_labor_payment_accounts(),public.pay_daily_labor_from_account(uuid,uuid,text,text) from public,anon;

grant execute on function public.get_daily_labor_wage_templates(),public.save_daily_labor_wage_template(text,jsonb),public.archive_daily_labor_wage_template(uuid),public.get_daily_labor_payment_accounts(),public.pay_daily_labor_from_account(uuid,uuid,text,text) to authenticated;

revoke all on function private.daily_labor_tier_totals(jsonb),private.daily_labor_tier_finance_allowed(),private.guard_daily_labor_wage_tiers() from public,anon,authenticated;

-- Calculator is called as an ordinary trigger on direct RLS writes as well; retain restricted helper via definer.
alter function public.calculate_daily_labor() security definer;

revoke execute on function public.calculate_daily_labor() from public,anon,authenticated;

notify pgrst,'reload schema';

-- RELEASE SOURCE: docs/uat-fixed-assets-foundation.sql
-- UAT fixed assets foundation only. No GL or operational backfill.
-- Existing accounts, journals, asset movements and registry remain unchanged.
insert into public.accounting_accounts(account_code,name_ar,name_en,parent_id,account_type,normal_balance,is_posting,is_active,is_contra)
select v.code,v.ar,v.en,p.id,v.typ,v.side,v.posting,true,v.contra
from (values
('1.2.02','الآلات وخطوط الإنتاج','Machinery and Production Lines','1.2','asset','debit',true,false),
('1.2.03','الأثاث والتجهيزات','Furniture and Fixtures','1.2','asset','debit',true,false),
('1.2.04','أجهزة الكمبيوتر','Computer Equipment','1.2','asset','debit',true,false),
('1.2.05','السيارات والمركبات','Vehicles','1.2','asset','debit',true,false),
('1.2.06','المباني والتحسينات','Buildings and Improvements','1.2','asset','debit',true,false),
('1.2.07','أصول تحت التجهيز','Assets Under Construction','1.2','asset','debit',true,false),
('1.2.08','الأراضي','Land','1.2','asset','debit',true,false),
('1.2.90','مجمع الإهلاك','Accumulated Depreciation','1.2','asset','credit',false,true),
('1.2.91','مجمع انخفاض قيمة الأصول','Accumulated Impairment','1.2','asset','credit',true,true),
('6.11','مصروف الإهلاك','Depreciation Expense','6','expense','debit',true,false),
('6.12','خسائر استبعاد الأصول','Asset Disposal Loss','6','expense','debit',true,false),
('6.13','خسائر انخفاض القيمة','Impairment Loss','6','expense','debit',true,false),
('4.5','أرباح استبعاد الأصول','Asset Disposal Gain','4','revenue','credit',true,false)
) v(code,ar,en,parent,typ,side,posting,contra) join public.accounting_accounts p on p.account_code=v.parent;

insert into public.accounting_accounts(account_code,name_ar,name_en,parent_id,account_type,normal_balance,is_posting,is_active,is_contra)
select '1.2.90.0'||v.n,'مجمع إهلاك '||v.ar,'Accumulated Depreciation - '||v.en,p.id,'asset','credit',true,true,true
from (values (1,'الأدوات والمعدات','Tools'),(2,'الآلات وخطوط الإنتاج','Machinery'),(3,'الأثاث والتجهيزات','Furniture'),(4,'أجهزة الكمبيوتر','Computers'),(5,'السيارات والمركبات','Vehicles'),(6,'المباني والتحسينات','Buildings')) v(n,ar,en)
cross join public.accounting_accounts p where p.account_code='1.2.90';

create table private.depreciation_profiles(
 id uuid primary key default gen_random_uuid(), name text not null check(length(btrim(name)) between 1 and 100),
 method text not null check(method in ('straight_line','declining_balance','none')),
 useful_life_months integer, annual_rate numeric(7,4), residual_percent numeric(7,4) not null default 0 check(residual_percent between 0 and 100),
 partial_month_policy text not null default 'actual_days' check(partial_month_policy='actual_days'),
 created_by uuid references public.profiles(id) on delete restrict, created_at timestamptz not null default now(), archived_at timestamptz,
 check((method='none' and useful_life_months is null and annual_rate is null and residual_percent=0) or (method='straight_line' and useful_life_months is not null and useful_life_months between 1 and 1200 and annual_rate is null) or (method='declining_balance' and useful_life_months is not null and useful_life_months between 1 and 1200 and annual_rate is not null and annual_rate>0 and annual_rate<=100))
);

create unique index depreciation_profiles_active_name_uq on private.depreciation_profiles(lower(btrim(name))) where archived_at is null;

create table private.fixed_asset_categories(
 id uuid primary key default gen_random_uuid(), code text not null unique check(length(btrim(code)) between 1 and 40),
 name text not null check(length(btrim(name)) between 1 and 100),
 cost_account_id uuid not null references public.accounting_accounts(id) on delete restrict,
 accumulated_depreciation_account_id uuid references public.accounting_accounts(id) on delete restrict,
 depreciation_expense_account_id uuid references public.accounting_accounts(id) on delete restrict,
 default_profile_id uuid not null references private.depreciation_profiles(id) on delete restrict,
 depreciable boolean not null, is_active boolean not null default true,
 created_by uuid references public.profiles(id) on delete restrict, created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
 check((depreciable and accumulated_depreciation_account_id is not null and depreciation_expense_account_id is not null) or (not depreciable and accumulated_depreciation_account_id is null and depreciation_expense_account_id is null)),
 check(cost_account_id is distinct from accumulated_depreciation_account_id)
);

create table private.fixed_assets(
 id uuid primary key default gen_random_uuid(),
 operational_asset_id uuid not null references public.assets(id) on delete restrict,
 category_id uuid not null references private.fixed_asset_categories(id) on delete restrict,
 depreciation_profile_id uuid not null references private.depreciation_profiles(id) on delete restrict,
 quantity numeric(18,4) not null check(quantity>0 and quantity<'Infinity'::numeric),
 category_snapshot jsonb not null, profile_snapshot jsonb not null,
 status text not null default 'draft' check(status in ('draft','archived')),
 notes text, command_id uuid not null unique, created_by uuid not null references public.profiles(id) on delete restrict,
 created_at timestamptz not null default now(), archived_at timestamptz, archived_by uuid references public.profiles(id) on delete restrict,
 check((status='draft' and archived_at is null and archived_by is null) or (status='archived' and archived_at is not null and archived_by is not null))
);

create index fixed_assets_operational_idx on private.fixed_assets(operational_asset_id);

create index fixed_assets_category_idx on private.fixed_assets(category_id);

create index fixed_assets_profile_idx on private.fixed_assets(depreciation_profile_id);

create index fixed_asset_categories_profile_idx on private.fixed_asset_categories(default_profile_id);

create index fixed_asset_categories_cost_idx on private.fixed_asset_categories(cost_account_id);

create index fixed_asset_categories_accum_idx on private.fixed_asset_categories(accumulated_depreciation_account_id);

create index fixed_asset_categories_expense_idx on private.fixed_asset_categories(depreciation_expense_account_id);

alter table private.depreciation_profiles enable row level security;

alter table private.fixed_asset_categories enable row level security;

alter table private.fixed_assets enable row level security;

revoke all on private.depreciation_profiles,private.fixed_asset_categories,private.fixed_assets from public,anon,authenticated;

insert into private.depreciation_profiles(name,method,useful_life_months) values
('الأدوات والمعدات – 5 سنوات','straight_line',60),
('الآلات – 10 سنوات','straight_line',120),
('الأثاث – 5 سنوات','straight_line',60),
('الكمبيوتر – 3 سنوات','straight_line',36),
('السيارات – 5 سنوات','straight_line',60),
('المباني – 20 سنة','straight_line',240),
('الأراضي – دون إهلاك','none',null);

insert into private.fixed_asset_categories(code,name,cost_account_id,accumulated_depreciation_account_id,depreciation_expense_account_id,default_profile_id,depreciable)
select v.code,v.name,c.id,a.id,case when v.dep then e.id end,p.id,v.dep
from (values
('TOOLS','الأدوات والمعدات','1.2.01','1.2.90.01','الأدوات والمعدات – 5 سنوات',true),
('MACHINERY','الآلات وخطوط الإنتاج','1.2.02','1.2.90.02','الآلات – 10 سنوات',true),
('FURNITURE','الأثاث والتجهيزات','1.2.03','1.2.90.03','الأثاث – 5 سنوات',true),
('COMPUTERS','أجهزة الكمبيوتر','1.2.04','1.2.90.04','الكمبيوتر – 3 سنوات',true),
('VEHICLES','السيارات والمركبات','1.2.05','1.2.90.05','السيارات – 5 سنوات',true),
('BUILDINGS','المباني والتحسينات','1.2.06','1.2.90.06','المباني – 20 سنة',true),
('LAND','الأراضي','1.2.08',null,'الأراضي – دون إهلاك',false)
) v(code,name,cost,accum,profile,dep)
join public.accounting_accounts c on c.account_code=v.cost
left join public.accounting_accounts a on a.account_code=v.accum
join public.accounting_accounts e on e.account_code='6.11'
join private.depreciation_profiles p on p.name=v.profile;

create function private.fixed_asset_access(write_access boolean default false) returns boolean language sql stable security definer set search_path='' as $$
 select auth.uid() is not null and public.is_current_profile_active()
 and public.current_identity_role() in ('owner','manager','accountant')
 and public.has_permission('assets_view') and private.accounting_permission_allowed('accounting_view')
 and (not write_access or (public.has_permission('assets_manage') and private.accounting_permission_allowed('accounting_accounts_manage')))
$$;

create function private.fixed_asset_validate_category(c private.fixed_asset_categories,p private.depreciation_profiles) returns void language plpgsql stable set search_path='' as $$
begin
 if not c.is_active or p.archived_at is not null or (c.depreciable and p.method='none') or (not c.depreciable and p.method<>'none') then raise exception using errcode='23514',message='Incompatible or inactive depreciation profile/category';end if;
 if not exists(select 1 from public.accounting_accounts a join public.accounting_accounts parent on parent.id=a.parent_id where a.id=c.cost_account_id and a.account_type='asset' and not a.is_contra and a.is_active and a.is_posting and parent.account_code='1.2' and parent.is_active and a.account_code not in ('1.2.07','1.2.91') and (c.depreciable=(a.account_code<>'1.2.08'))) then raise exception using errcode='23514',message='Invalid fixed asset cost account';end if;
 if c.depreciable and (not exists(select 1 from public.accounting_accounts a join public.accounting_accounts parent on parent.id=a.parent_id where a.id=c.accumulated_depreciation_account_id and a.account_type='asset' and a.is_contra and a.normal_balance='credit' and a.is_active and a.is_posting and parent.account_code='1.2.90' and parent.is_active) or not exists(select 1 from public.accounting_accounts a where a.id=c.depreciation_expense_account_id and a.account_code='6.11' and a.is_active and a.is_posting and a.account_type='expense' and not a.is_contra)) then raise exception using errcode='23514',message='Invalid depreciation account mapping';end if;
end $$;

create function public.get_fixed_asset_foundation() returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if not private.fixed_asset_access(false) then raise exception using errcode='42501',message='Fixed asset financial permission required';end if;
 return jsonb_build_object('can_manage',private.fixed_asset_access(true),
 'profiles',coalesce((select jsonb_agg(to_jsonb(p) order by p.name) from private.depreciation_profiles p),'[]'::jsonb),
 'categories',coalesce((select jsonb_agg(to_jsonb(c)||jsonb_build_object('cost_code',a.account_code,'accum_code',b.account_code,'expense_code',e.account_code) order by c.code) from private.fixed_asset_categories c join public.accounting_accounts a on a.id=c.cost_account_id left join public.accounting_accounts b on b.id=c.accumulated_depreciation_account_id left join public.accounting_accounts e on e.id=c.depreciation_expense_account_id),'[]'::jsonb),
 'drafts',coalesce((select jsonb_agg(to_jsonb(f)||jsonb_build_object('asset_code',a.asset_code,'asset_name',a.name) order by f.created_at desc) from private.fixed_assets f join public.assets a on a.id=f.operational_asset_id),'[]'::jsonb),
 'operational_assets',coalesce((select jsonb_agg(jsonb_build_object('id',a.id,'code',a.asset_code,'name',a.name,'quantity',a.total_quantity,'tracking_mode',a.tracking_mode,'remaining',greatest(a.total_quantity-coalesce((select sum(f.quantity) from private.fixed_assets f where f.operational_asset_id=a.id and f.status='draft'),0),0)) order by a.asset_code) from public.assets a where a.total_quantity>0 and a.operational_status not in ('retired','lost','stolen')),'[]'::jsonb),
 'accounts',coalesce((select jsonb_agg(jsonb_build_object('id',a.id,'code',a.account_code,'name',a.name_ar,'contra',a.is_contra) order by a.account_code) from public.accounting_accounts a where a.is_active and a.is_posting and (a.account_code like '1.2.%' or a.account_code='6.11')),'[]'::jsonb));
end $$;

create function public.create_depreciation_profile(profile_name text, depreciation_method text, life_months integer, declining_rate numeric, residual_pct numeric default 0) returns uuid language plpgsql security definer set search_path='' as $$
declare p private.depreciation_profiles%rowtype;
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 if coalesce(declining_rate,0)::text in ('NaN','Infinity','-Infinity') or coalesce(residual_pct,0)::text in ('NaN','Infinity','-Infinity') then raise exception using errcode='22023',message='Invalid depreciation estimate';end if;
 insert into private.depreciation_profiles(name,method,useful_life_months,annual_rate,residual_percent,created_by) values(btrim(profile_name),depreciation_method,life_months,declining_rate,residual_pct,auth.uid()) returning * into p;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('depreciation_profiles',p.id::text,'fixed_asset_profile_created',auth.uid(),to_jsonb(p));return p.id;
end $$;

create function public.archive_depreciation_profile(profile_id uuid) returns void language plpgsql security definer set search_path='' as $$
declare p private.depreciation_profiles%rowtype; q private.depreciation_profiles%rowtype;
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 select * into p from private.depreciation_profiles where id=profile_id for update;if not found then raise exception 'Profile not found';end if;
 if p.archived_at is not null then return;end if;
 if exists(select 1 from private.fixed_asset_categories c where c.default_profile_id=p.id and c.is_active) then raise exception using errcode='23514',message='Profile is used by an active category';end if;
 update private.depreciation_profiles set archived_at=now() where id=p.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('depreciation_profiles',p.id::text,'fixed_asset_profile_archived',auth.uid(),to_jsonb(p),to_jsonb(q));
end $$;

create function public.save_fixed_asset_category(target_id uuid, category_code text, category_name text, cost_account uuid, accumulated_account uuid, expense_account uuid, default_profile uuid, depreciable_value boolean) returns uuid language plpgsql security definer set search_path='' as $$
declare c private.fixed_asset_categories%rowtype; oldc private.fixed_asset_categories%rowtype; p private.depreciation_profiles%rowtype;
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 select * into p from private.depreciation_profiles where id=default_profile for share;if not found then raise exception 'Profile not found';end if;
 if target_id is null then
 insert into private.fixed_asset_categories(code,name,cost_account_id,accumulated_depreciation_account_id,depreciation_expense_account_id,default_profile_id,depreciable,created_by) values(upper(btrim(category_code)),btrim(category_name),cost_account,accumulated_account,expense_account,default_profile,depreciable_value,auth.uid()) returning * into c;
 else
 select * into oldc from private.fixed_asset_categories where id=target_id for update;if not found then raise exception 'Category not found';end if;
 -- Keep accounting identity and mapping immutable once used; default profile can change prospectively.
 if exists(select 1 from private.fixed_assets f where f.category_id=target_id) and (oldc.cost_account_id is distinct from cost_account or oldc.accumulated_depreciation_account_id is distinct from accumulated_account or oldc.depreciation_expense_account_id is distinct from expense_account or oldc.depreciable is distinct from depreciable_value or oldc.code is distinct from upper(btrim(category_code))) then raise exception using errcode='23514',message='Used category accounting mapping is immutable';end if;
 update private.fixed_asset_categories set code=upper(btrim(category_code)),name=btrim(category_name),cost_account_id=cost_account,accumulated_depreciation_account_id=accumulated_account,depreciation_expense_account_id=expense_account,default_profile_id=default_profile,depreciable=depreciable_value,updated_at=now() where id=target_id returning * into c;
 end if;
 perform private.fixed_asset_validate_category(c,p);
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_asset_categories',c.id::text,'fixed_asset_category_saved',auth.uid(),case when target_id is not null then to_jsonb(oldc) end,to_jsonb(c));return c.id;
end $$;

create function public.prepare_fixed_asset_draft(target_asset uuid,target_category uuid,target_profile uuid,asset_quantity numeric,draft_notes text,command_id uuid) returns uuid language plpgsql security definer set search_path='' as $$
declare a public.assets%rowtype; c private.fixed_asset_categories%rowtype; p private.depreciation_profiles%rowtype; f private.fixed_assets%rowtype; used numeric;
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 if command_id is null or asset_quantity is null or asset_quantity::text in ('NaN','Infinity','-Infinity') or asset_quantity<=0 or asset_quantity<>round(asset_quantity,4) then raise exception using errcode='22023',message='Invalid fixed asset quantity or command';end if;
 perform pg_advisory_xact_lock(hashtextextended(command_id::text,0));
 select * into f from private.fixed_assets z where z.command_id=prepare_fixed_asset_draft.command_id;
 if found then if f.operational_asset_id is distinct from target_asset or f.category_id is distinct from target_category or f.depreciation_profile_id is distinct from target_profile or f.quantity is distinct from asset_quantity or f.notes is distinct from nullif(btrim(draft_notes),'') then raise exception using errcode='23514',message='Command already used with different draft';end if;return f.id;end if;
 select * into a from public.assets where id=target_asset for update;if not found or a.operational_status in ('retired','lost','stolen') then raise exception using errcode='23514',message='Eligible operational asset required';end if;
 select * into c from private.fixed_asset_categories where id=target_category for share;if not found then raise exception 'Category not found';end if;
 select * into p from private.depreciation_profiles where id=target_profile for share;if not found then raise exception 'Profile not found';end if;perform private.fixed_asset_validate_category(c,p);
 select coalesce(sum(z.quantity),0) into used from private.fixed_assets z where z.operational_asset_id=a.id and z.status='draft';
 if used+asset_quantity>a.total_quantity or (a.tracking_mode='serialized' and asset_quantity<>1) then raise exception using errcode='23514',message='Fixed asset quantity exceeds operational balance';end if;
 insert into private.fixed_assets(operational_asset_id,category_id,depreciation_profile_id,quantity,category_snapshot,profile_snapshot,notes,command_id,created_by)
 values(a.id,c.id,p.id,asset_quantity,to_jsonb(c),to_jsonb(p),nullif(btrim(draft_notes),''),command_id,auth.uid()) returning * into f;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('fixed_assets',f.id::text,'fixed_asset_draft_prepared',auth.uid(),to_jsonb(f));return f.id;
end $$;

create function public.archive_fixed_asset_draft(draft_id uuid,reason text) returns void language plpgsql security definer set search_path='' as $$
declare f private.fixed_assets%rowtype; q private.fixed_assets%rowtype;
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 if nullif(btrim(reason),'') is null then raise exception using errcode='22023',message='Archive reason required';end if;
 select * into f from private.fixed_assets where id=draft_id for update;if not found then raise exception 'Draft not found';end if;if f.status='archived' then return;end if;
 update private.fixed_assets set status='archived',archived_at=now(),archived_by=auth.uid() where id=f.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_assets',f.id::text,'fixed_asset_draft_archived',auth.uid(),to_jsonb(f),to_jsonb(q)||jsonb_build_object('archive_reason',btrim(reason)));
end $$;

revoke all on function private.fixed_asset_access(boolean),private.fixed_asset_validate_category(private.fixed_asset_categories,private.depreciation_profiles) from public,anon,authenticated;

revoke all on function public.get_fixed_asset_foundation(),public.create_depreciation_profile(text,text,integer,numeric,numeric),public.archive_depreciation_profile(uuid),public.save_fixed_asset_category(uuid,text,text,uuid,uuid,uuid,uuid,boolean),public.prepare_fixed_asset_draft(uuid,uuid,uuid,numeric,text,uuid),public.archive_fixed_asset_draft(uuid,text) from public,anon,authenticated;

grant execute on function public.get_fixed_asset_foundation(),public.create_depreciation_profile(text,text,integer,numeric,numeric),public.archive_depreciation_profile(uuid),public.save_fixed_asset_category(uuid,text,text,uuid,uuid,uuid,uuid,boolean),public.prepare_fixed_asset_draft(uuid,uuid,uuid,numeric,text,uuid),public.archive_fixed_asset_draft(uuid,text) to authenticated;

-- System-generated asset expenses must not become ordinary cash expense choices.
create or replace function private.manual_expense_posting_accounts() returns table(id uuid,account_code text,name_ar text,name_en text) language sql stable security definer set search_path='' as $$
with recursive tree as (
 select a.id,a.account_code,a.name_ar,a.name_en,a.account_type,a.is_posting,a.is_contra,array[a.id] path from public.accounting_accounts a where a.account_code='6' and a.is_active
 union all select a.id,a.account_code,a.name_ar,a.name_en,a.account_type,a.is_posting,a.is_contra,t.path||a.id from public.accounting_accounts a join tree t on a.parent_id=t.id where a.is_active and not a.id=any(t.path)
)
select t.id,t.account_code,t.name_ar,t.name_en from tree t
where t.account_type='expense' and t.is_posting and not t.is_contra
and t.account_code not in ('6.11','6.12','6.13')
and not exists(select 1 from public.accounting_accounts c where c.parent_id=t.id)
and not exists(select 1 from public.accounting_account_mappings m where m.account_id=t.id and m.is_active and m.mapping_key in ('payroll_expense','daily_labor_expense','production_labor_clearing','production_overhead_clearing','production_cost_variance'))
order by t.account_code
$$;

notify pgrst,'reload schema';

-- RELEASE SOURCE: docs/uat-fixed-assets-capitalization.sql
-- UAT only: one fully matched base-currency asset acquisition per prepared financial unit.
-- Native procurement documents, no inventory posting. Existing rows unchanged.
alter table private.fixed_assets drop constraint fixed_assets_status_check, drop constraint fixed_assets_check;

alter table private.fixed_assets add constraint fixed_assets_status_check check(status in ('draft','archived','cip','active')),
 add constraint fixed_assets_check check((status in ('draft','cip','active') and archived_at is null and archived_by is null) or (status='archived' and archived_at is not null and archived_by is not null));

create table private.asset_capitalizations(
 id uuid primary key default gen_random_uuid(), fixed_asset_id uuid not null unique references private.fixed_assets(id) on delete restrict,
 source_kind text not null check(source_kind in ('purchase','opening')),
 request_payload jsonb not null, source_reference text not null check(length(btrim(source_reference)) between 1 and 200),
 gross_cost numeric(18,2) not null check(gross_cost>0 and gross_cost<'Infinity'::numeric),
 recoverable_vat numeric(18,2) not null default 0 check(recoverable_vat>=0 and recoverable_vat<'Infinity'::numeric),
 opening_accumulated numeric(18,2) not null default 0 check(opening_accumulated>=0 and opening_accumulated<=gross_cost),
 residual_amount numeric(18,2) not null check(residual_amount>=0 and residual_amount<=gross_cost),
 recognition_date date not null, in_service_date date, purchase_order_id uuid unique references public.purchase_orders(id) on delete restrict,
 purchase_order_item_id uuid unique references public.purchase_order_items(id) on delete restrict,
 goods_receipt_id uuid unique references public.goods_receipts(id) on delete restrict,
 goods_receipt_item_id uuid unique references public.goods_receipt_items(id) on delete restrict,
 supplier_invoice_id uuid unique references public.supplier_invoices(id) on delete restrict,
 supplier_payment_id uuid unique references public.supplier_payments(id) on delete restrict,
 supplier_id uuid references public.suppliers(id) on delete restrict,
 payment_account_id uuid references public.accounting_accounts(id) on delete restrict,
 recognition_journal_id uuid unique references public.accounting_journal_entries(id) on delete restrict,
 invoice_journal_id uuid unique references public.accounting_journal_entries(id) on delete restrict,
 readiness_journal_id uuid unique references public.accounting_journal_entries(id) on delete restrict,
 created_by uuid not null references public.profiles(id) on delete restrict, created_at timestamptz not null default now(),
 ready_by uuid references public.profiles(id) on delete restrict, ready_at timestamptz,
 check((source_kind='opening' and purchase_order_id is null and supplier_id is null and recoverable_vat=0 and in_service_date is not null) or (source_kind='purchase' and opening_accumulated=0 and supplier_id is not null)),
 check(opening_accumulated<=gross_cost-residual_amount)
);

create unique index asset_opening_reference_uq on private.asset_capitalizations(lower(btrim(source_reference))) where source_kind='opening';

create index asset_capitalizations_supplier_idx on private.asset_capitalizations(supplier_id);

alter table private.asset_capitalizations enable row level security;

revoke all on private.asset_capitalizations from public,anon,authenticated;

CREATE OR REPLACE FUNCTION public.archive_fixed_asset_draft(draft_id uuid, reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare f private.fixed_assets%rowtype; q private.fixed_assets%rowtype;
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 if nullif(btrim(reason),'') is null then raise exception using errcode='22023',message='Archive reason required';end if;
 select * into f from private.fixed_assets where id=draft_id for update;if not found then raise exception 'Draft not found';end if;if f.status='archived' then return;end if;if f.status<>'draft' then raise exception using errcode='23514',message='Recognized fixed asset cannot be archived';end if;
 update private.fixed_assets set status='archived',archived_at=now(),archived_by=auth.uid() where id=f.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_assets',f.id::text,'fixed_asset_draft_archived',auth.uid(),to_jsonb(f),to_jsonb(q)||jsonb_build_object('archive_reason',btrim(reason)));
end $function$
;


CREATE OR REPLACE FUNCTION public.get_fixed_asset_foundation()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if not private.fixed_asset_access(false) then raise exception using errcode='42501',message='Fixed asset financial permission required';end if;
 return jsonb_build_object('can_manage',private.fixed_asset_access(true),
 'profiles',coalesce((select jsonb_agg(to_jsonb(p) order by p.name) from private.depreciation_profiles p),'[]'::jsonb),
 'categories',coalesce((select jsonb_agg(to_jsonb(c)||jsonb_build_object('cost_code',a.account_code,'accum_code',b.account_code,'expense_code',e.account_code) order by c.code) from private.fixed_asset_categories c join public.accounting_accounts a on a.id=c.cost_account_id left join public.accounting_accounts b on b.id=c.accumulated_depreciation_account_id left join public.accounting_accounts e on e.id=c.depreciation_expense_account_id),'[]'::jsonb),
 'drafts',coalesce((select jsonb_agg(to_jsonb(f)||jsonb_build_object('asset_code',a.asset_code,'asset_name',a.name) order by f.created_at desc) from private.fixed_assets f join public.assets a on a.id=f.operational_asset_id),'[]'::jsonb),
 'operational_assets',coalesce((select jsonb_agg(jsonb_build_object('id',a.id,'code',a.asset_code,'name',a.name,'quantity',a.total_quantity,'tracking_mode',a.tracking_mode,'remaining',greatest(a.total_quantity-coalesce((select sum(f.quantity) from private.fixed_assets f where f.operational_asset_id=a.id and f.status<>'archived'),0),0)) order by a.asset_code) from public.assets a where a.total_quantity>0 and a.operational_status not in ('retired','lost','stolen')),'[]'::jsonb),
 'accounts',coalesce((select jsonb_agg(jsonb_build_object('id',a.id,'code',a.account_code,'name',a.name_ar,'contra',a.is_contra) order by a.account_code) from public.accounting_accounts a where a.is_active and a.is_posting and (a.account_code like '1.2.%' or a.account_code='6.11')),'[]'::jsonb));
end $function$
;


CREATE OR REPLACE FUNCTION public.prepare_fixed_asset_draft(target_asset uuid, target_category uuid, target_profile uuid, asset_quantity numeric, draft_notes text, command_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare a public.assets%rowtype; c private.fixed_asset_categories%rowtype; p private.depreciation_profiles%rowtype; f private.fixed_assets%rowtype; used numeric;
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 if command_id is null or asset_quantity is null or asset_quantity::text in ('NaN','Infinity','-Infinity') or asset_quantity<=0 or asset_quantity<>round(asset_quantity,4) then raise exception using errcode='22023',message='Invalid fixed asset quantity or command';end if;
 perform pg_advisory_xact_lock(hashtextextended(command_id::text,0));
 select * into f from private.fixed_assets z where z.command_id=prepare_fixed_asset_draft.command_id;
 if found then if f.operational_asset_id is distinct from target_asset or f.category_id is distinct from target_category or f.depreciation_profile_id is distinct from target_profile or f.quantity is distinct from asset_quantity or f.notes is distinct from nullif(btrim(draft_notes),'') then raise exception using errcode='23514',message='Command already used with different draft';end if;return f.id;end if;
 select * into a from public.assets where id=target_asset for update;if not found or a.operational_status in ('retired','lost','stolen') then raise exception using errcode='23514',message='Eligible operational asset required';end if;
 select * into c from private.fixed_asset_categories where id=target_category for share;if not found then raise exception 'Category not found';end if;
 select * into p from private.depreciation_profiles where id=target_profile for share;if not found then raise exception 'Profile not found';end if;perform private.fixed_asset_validate_category(c,p);
 select coalesce(sum(z.quantity),0) into used from private.fixed_assets z where z.operational_asset_id=a.id and z.status<>'archived';
 if used+asset_quantity>a.total_quantity or (a.tracking_mode='serialized' and asset_quantity<>1) then raise exception using errcode='23514',message='Fixed asset quantity exceeds operational balance';end if;
 insert into private.fixed_assets(operational_asset_id,category_id,depreciation_profile_id,quantity,category_snapshot,profile_snapshot,notes,command_id,created_by)
 values(a.id,c.id,p.id,asset_quantity,to_jsonb(c),to_jsonb(p),nullif(btrim(draft_notes),''),command_id,auth.uid()) returning * into f;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('fixed_assets',f.id::text,'fixed_asset_draft_prepared',auth.uid(),to_jsonb(f));return f.id;
end $function$
;


create function private.fixed_asset_post_allowed() returns boolean language sql stable security definer set search_path='' as $$
select private.fixed_asset_access(true) and public.current_identity_role() in ('owner','manager') and private.accounting_permission_allowed('accounting_journal_post')
$$;

create function private.fixed_asset_posting_account(code_value text,expected_type text,contra_value boolean) returns uuid language plpgsql stable set search_path='' as $$
declare a public.accounting_accounts%rowtype;
begin select * into a from public.accounting_accounts where account_code=code_value;
if not found or a.account_type<>expected_type or a.is_contra<>contra_value or not a.is_active or not a.is_posting then raise exception using errcode='23514',message='Required fixed asset posting account missing or inactive: '||code_value;end if;return a.id;end $$;

create function private.fixed_asset_snapshot_account(f private.fixed_assets,accumulated boolean default false) returns uuid language plpgsql stable set search_path='' as $$
declare a public.accounting_accounts%rowtype; x uuid;
begin
 x:=(f.category_snapshot->>case when accumulated then 'accumulated_depreciation_account_id' else 'cost_account_id' end)::uuid;
 select * into a from public.accounting_accounts where id=x;
 if not found or not a.is_active or not a.is_posting or a.account_type<>'asset' or a.is_contra<>accumulated or (accumulated and a.account_code not like '1.2.90.%') or (not accumulated and (a.account_code not like '1.2.%' or a.account_code in ('1.2.07','1.2.91'))) then raise exception using errcode='23514',message='Saved fixed asset account is no longer valid';end if;
 return a.id;
end $$;

create function private.fixed_asset_recognition_lock(target uuid) returns private.fixed_assets language plpgsql set search_path='' as $$
declare f private.fixed_assets%rowtype; a public.assets%rowtype; used numeric;
begin
 select * into f from private.fixed_assets where id=target for update;
 if not found then raise exception using errcode='P0002',message='Prepared fixed asset not found';end if;
 select * into a from public.assets where id=f.operational_asset_id for update;
 if not found or a.operational_status in ('retired','lost','stolen') then raise exception using errcode='23514',message='Operational asset is not eligible';end if;
 select coalesce(sum(quantity),0) into used from private.fixed_assets where operational_asset_id=a.id and status<>'archived';
 if used>a.total_quantity then raise exception using errcode='23514',message='Prepared quantity exceeds current operational balance';end if;
 perform private.fixed_asset_snapshot_account(f,false);
 return f;
end $$;

create function public.get_fixed_asset_capitalization_workspace() returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if not private.fixed_asset_access(false) then raise exception using errcode='42501',message='Fixed asset financial permission required';end if;
 return jsonb_build_object('can_post',private.fixed_asset_post_allowed(),'can_open',private.fixed_asset_post_allowed() and public.current_identity_role()='owner',
 'activation_date',(select activation_date from public.accounting_settings where id=true),'business_date',current_date,'currency',(select base_currency from public.accounting_settings where id=true),
 'records',coalesce((select jsonb_agg(to_jsonb(f)||jsonb_build_object('asset_code',a.asset_code,'asset_name',a.name,'capitalization',to_jsonb(c),'order_number',o.order_number,'receipt_number',g.receipt_number,'invoice_number',i.invoice_number,'supplier_name',s.name,'purchase_journal',j.entry_number,'invoice_journal',ij.entry_number,'readiness_journal',r.entry_number) order by f.created_at desc) from private.fixed_assets f join public.assets a on a.id=f.operational_asset_id left join private.asset_capitalizations c on c.fixed_asset_id=f.id left join public.purchase_orders o on o.id=c.purchase_order_id left join public.goods_receipts g on g.id=c.goods_receipt_id left join public.supplier_invoices i on i.id=c.supplier_invoice_id left join public.suppliers s on s.id=c.supplier_id left join public.accounting_journal_entries j on j.id=c.recognition_journal_id left join public.accounting_journal_entries ij on ij.id=c.invoice_journal_id left join public.accounting_journal_entries r on r.id=c.readiness_journal_id where f.status<>'archived'),'[]'::jsonb),
 'suppliers',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name) order by name) from public.suppliers where archived_at is null),'[]'::jsonb),
 'cash_accounts',coalesce((with recursive tree as(select a.id,a.account_code,a.name_ar,a.is_active,a.is_posting,a.account_type,a.is_contra,array[a.id] path from public.accounting_accounts a where a.account_code in ('1.1.01','1.1.02') and a.is_active union all select a.id,a.account_code,a.name_ar,a.is_active,a.is_posting,a.account_type,a.is_contra,t.path||a.id from public.accounting_accounts a join tree t on a.parent_id=t.id where a.is_active and not a.id=any(t.path)) select jsonb_agg(jsonb_build_object('id',id,'code',account_code,'name',name_ar) order by account_code) from tree where is_posting and account_type='asset' and not is_contra),'[]'::jsonb));
end $$;

-- All purchase documents are created atomically by a single explicitly approved financial action.
create function public.purchase_fixed_asset(target_fixed_asset uuid,target_supplier uuid,invoice_reference text,unit_cost numeric,input_vat numeric,cash_bank_account uuid,document_notes text) returns uuid language plpgsql security definer set search_path='' as $$
declare f private.fixed_assets%rowtype; c private.asset_capitalizations%rowtype; a public.assets%rowtype; po public.purchase_orders%rowtype; item_id uuid; gr jsonb; gr_id uuid; gri_id uuid; inv jsonb; inv_id uuid; payment jsonb; j uuid; ij uuid; cost_value numeric; base text; req jsonb; cip uuid; grni uuid; ref text:=btrim(invoice_reference); desc_value text; payment_id uuid;
begin
 if not private.fixed_asset_post_allowed() then raise exception using errcode='42501',message='Fixed asset posting permission required';end if;
 if ref is null or length(ref) not between 1 and 200 or unit_cost is null or input_vat is null or unit_cost::text in ('NaN','Infinity','-Infinity') or input_vat::text in ('NaN','Infinity','-Infinity') or unit_cost<=0 or unit_cost<>round(unit_cost,4) or input_vat<0 or input_vat<>round(input_vat,2) then raise exception using errcode='22023',message='Valid invoice reference and cost required';end if;
 f:=private.fixed_asset_recognition_lock(target_fixed_asset);
 req:=jsonb_build_object('supplier',target_supplier,'reference',ref,'unit_cost',unit_cost,'vat',input_vat,'cash_account',cash_bank_account,'notes',nullif(btrim(document_notes),''));
 select * into c from private.asset_capitalizations where fixed_asset_id=f.id;
 if found then if c.source_kind='purchase' and c.request_payload=req then return c.id;end if;raise exception using errcode='23514',message='Fixed asset already recognized with different source';end if;
 if f.status<>'draft' then raise exception 'Prepared draft required';end if;
 cost_value:=f.quantity*unit_cost;
 if cost_value<>round(cost_value,2) or cost_value<=0 or cost_value+input_vat>=1000000000000000 then raise exception using errcode='22023',message='Extended purchase cost must be exact to cents';end if;
 perform private.accounting_assert_date_open(current_date);
 select base_currency into base from public.accounting_settings where id=true;
 cip:=private.fixed_asset_posting_account('1.2.07','asset',false);
 grni:=private.accounting_resolve_mapping('grni','global','');
 if cash_bank_account is not null then perform private.accounting_assert_cash_bank_posting_account(cash_bank_account);end if;
 perform 1 from public.suppliers where id=target_supplier and archived_at is null for update;if not found then raise exception 'Active supplier required';end if;
 if exists(select 1 from public.supplier_invoices i where i.supplier_id=target_supplier and lower(btrim(i.invoice_number))=lower(ref)) then raise exception using errcode='23505',message='Supplier invoice reference already exists; do not enter again';end if;
 select * into a from public.assets where id=f.operational_asset_id;
 desc_value:='أصل ثابت — '||a.asset_code||' — '||a.name;
 insert into public.purchase_orders(order_number,display_name,supplier_id,currency,base_currency,exchange_rate,rate_date,order_date,status,subtotal,tax_amount,total_amount,base_total_amount,notes,created_by,approved_by,approved_at)
 values('FA-PO-'||upper(replace(gen_random_uuid()::text,'-','')),desc_value,target_supplier,base,base,1,current_date,current_date,'approved',cost_value,input_vat,cost_value+input_vat,cost_value+input_vat,nullif(btrim(document_notes),''),auth.uid(),auth.uid(),now()) returning * into po;
 insert into public.purchase_order_items(purchase_order_id,description,quantity,unit,unit_price,discount_amount,tax_amount,sequence) values(po.id,desc_value,f.quantity,'وحدة',unit_cost,0,input_vat,0) returning id into item_id;
 insert into private.asset_capitalizations(fixed_asset_id,source_kind,request_payload,source_reference,gross_cost,recoverable_vat,residual_amount,recognition_date,purchase_order_id,purchase_order_item_id,supplier_id,payment_account_id,created_by)
 values(f.id,'purchase',req,ref,cost_value,input_vat,round(cost_value*(f.profile_snapshot->>'residual_percent')::numeric/100,2),current_date,po.id,item_id,target_supplier,cash_bank_account,auth.uid()) returning * into c;
 -- This is a verified physical receipt, not an inventory movement.
 perform set_config('app.fixed_asset_acquisition','on',true);
 gr:=public.confirm_goods_receipt(jsonb_build_object('purchase_order_id',po.id,'supplier_delivery_reference',ref,'notes',document_notes,'items',jsonb_build_array(jsonb_build_object('purchase_order_item_id',item_id,'quantity_received',f.quantity,'accepted_quantity',f.quantity,'condition','accepted'))));
 gr_id:=(gr->>'id')::uuid;select id into strict gri_id from public.goods_receipt_items where goods_receipt_id=gr_id and purchase_order_item_id=item_id;
 j:=private.accounting_post_source_journal('fixed_assets','asset_receipt_posted',c.id::text,current_date,desc_value||' — استلام',ref,null,jsonb_build_array(jsonb_build_object('account_id',cip,'debit',cost_value,'credit',0,'description',desc_value),jsonb_build_object('account_id',grni,'debit',0,'credit',cost_value,'partner_type','supplier','partner_id',target_supplier)),auth.uid());
 inv:=public.approve_supplier_invoice(jsonb_build_object('purchase_order_id',po.id,'invoice_number',ref,'invoice_date',current_date,'notes',document_notes,'items',jsonb_build_array(jsonb_build_object('purchase_order_item_id',item_id,'goods_receipt_item_id',gri_id,'description',desc_value,'quantity',f.quantity,'unit_price',unit_cost,'discount_amount',0,'tax_amount',input_vat))));
 inv_id:=(inv->>'id')::uuid;
 select l.journal_entry_id into strict ij from public.accounting_source_links l join public.accounting_journal_entries e on e.id=l.journal_entry_id where l.source_module='procurement' and l.source_event='supplier_invoice_approved' and l.source_record_id=inv_id::text and l.link_status='active' and e.status='posted';
 if cash_bank_account is not null then
 payment:=public.record_supplier_payment(target_supplier,cost_value+input_vat,current_date,'Fixed asset invoice '||ref,c.id,cash_bank_account);
 if (payment->>'settlement_amount')::numeric is distinct from cost_value+input_vat or (payment->>'advance_amount')::numeric<>0 then raise exception 'Supplier payment could not be fully classified as settlement';end if;payment_id:=(payment->>'id')::uuid;
 end if;
 update private.asset_capitalizations set goods_receipt_id=gr_id,goods_receipt_item_id=gri_id,supplier_invoice_id=inv_id,supplier_payment_id=payment_id,recognition_journal_id=j,invoice_journal_id=ij where id=c.id;
 update private.fixed_assets set status='cip' where id=f.id;
 perform set_config('app.fixed_asset_acquisition','off',true);
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('fixed_assets',f.id::text,'fixed_asset_purchase_recognized',auth.uid(),jsonb_build_object('capitalization',c.id,'order',po.id,'receipt',gr_id,'invoice',inv_id,'payment',payment_id,'cost',cost_value,'vat',input_vat));
 return c.id;
end $$;

create function public.activate_fixed_asset(target_fixed_asset uuid,ready_date date,reason text) returns uuid language plpgsql security definer set search_path='' as $$
declare f private.fixed_assets%rowtype;c private.asset_capitalizations%rowtype;j uuid;cost_account uuid;cip uuid;
begin
 if not private.fixed_asset_post_allowed() then raise exception using errcode='42501',message='Fixed asset posting permission required';end if;
 f:=private.fixed_asset_recognition_lock(target_fixed_asset);
 select * into c from private.asset_capitalizations where fixed_asset_id=f.id for update;if not found or c.source_kind<>'purchase' then raise exception 'Purchased asset required';end if;
 if f.status='active' and c.in_service_date=ready_date then return c.readiness_journal_id;end if;
 if f.status<>'cip' or ready_date is null or ready_date<c.recognition_date or ready_date>current_date or nullif(btrim(reason),'') is null then raise exception using errcode='23514',message='Valid readiness date and confirmation required';end if;
 perform private.accounting_assert_date_open(ready_date);
 cost_account:=private.fixed_asset_snapshot_account(f,false);cip:=private.fixed_asset_posting_account('1.2.07','asset',false);
 j:=private.accounting_post_source_journal('fixed_assets','asset_ready_posted',c.id::text,ready_date,'رسملة أصل جاهز للاستخدام',c.source_reference,null,jsonb_build_array(jsonb_build_object('account_id',cost_account,'debit',c.gross_cost,'credit',0,'description',btrim(reason)),jsonb_build_object('account_id',cip,'debit',0,'credit',c.gross_cost)),auth.uid());
 update private.asset_capitalizations set in_service_date=ready_date,readiness_journal_id=j,ready_by=auth.uid(),ready_at=now() where id=c.id;update private.fixed_assets set status='active' where id=f.id;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('fixed_assets',f.id::text,'fixed_asset_activated',auth.uid(),jsonb_build_object('journal',j,'ready_date',ready_date,'reason',btrim(reason)));
 return j;
end $$;

-- Only an independently verified, not already posted, opening balance at accounting activation.
create function public.recognize_fixed_asset_opening(target_fixed_asset uuid,opening_reference text,opening_cost numeric,opening_depreciation numeric,historical_ready_date date,verified_unposted boolean,reason text) returns uuid language plpgsql security definer set search_path='' as $$
declare f private.fixed_assets%rowtype;c private.asset_capitalizations%rowtype;activation date;residual numeric;req jsonb;lines jsonb;j uuid;ref text:=btrim(opening_reference);cost_account uuid;equity_account uuid;accum_account uuid;nbv numeric;
begin
 if not private.fixed_asset_post_allowed() or public.current_identity_role()<>'owner' then raise exception using errcode='42501',message='Owner opening balance permission required';end if;
 if verified_unposted is distinct from true or ref is null or length(ref) not between 1 and 200 or nullif(btrim(reason),'') is null or opening_cost is null or opening_depreciation is null or opening_cost::text in ('NaN','Infinity','-Infinity') or opening_depreciation::text in ('NaN','Infinity','-Infinity') or opening_cost<=0 or opening_cost<>round(opening_cost,2) or opening_depreciation<0 or opening_depreciation<>round(opening_depreciation,2) or opening_cost>=1000000000000000 then raise exception using errcode='22023',message='Verified opening evidence and valid amounts required';end if;
 f:=private.fixed_asset_recognition_lock(target_fixed_asset);
 req:=jsonb_build_object('reference',ref,'cost',opening_cost,'depreciation',opening_depreciation,'ready_date',historical_ready_date,'reason',btrim(reason));
 select * into c from private.asset_capitalizations where fixed_asset_id=f.id;
 if found then if c.source_kind='opening' and c.request_payload=req then return c.id;end if;raise exception using errcode='23514',message='Fixed asset already recognized';end if;
 select activation_date into activation from public.accounting_settings where id=true;
 if f.status<>'draft' or activation is null or historical_ready_date is null or historical_ready_date>=activation or activation>current_date then raise exception using errcode='23514',message='Opening asset must be ready before accounting activation';end if;
 perform private.accounting_assert_date_open(activation);
 residual:=round(opening_cost*(f.profile_snapshot->>'residual_percent')::numeric/100,2);
 if opening_depreciation>opening_cost-residual or (f.profile_snapshot->>'method'='none' and opening_depreciation<>0) then raise exception using errcode='23514',message='Opening depreciation exceeds depreciable basis';end if;
 cost_account:=private.fixed_asset_snapshot_account(f,false);equity_account:=private.fixed_asset_posting_account('3.4','equity',false);nbv:=opening_cost-opening_depreciation;
 insert into private.asset_capitalizations(fixed_asset_id,source_kind,request_payload,source_reference,gross_cost,opening_accumulated,residual_amount,recognition_date,in_service_date,created_by,ready_by,ready_at) values(f.id,'opening',req,ref,opening_cost,opening_depreciation,residual,activation,historical_ready_date,auth.uid(),auth.uid(),now()) returning * into c;
 lines:=jsonb_build_array(jsonb_build_object('account_id',cost_account,'debit',opening_cost,'credit',0,'description','رصيد افتتاحي موثق'));
 if opening_depreciation>0 then accum_account:=private.fixed_asset_snapshot_account(f,true);lines:=lines||jsonb_build_array(jsonb_build_object('account_id',accum_account,'debit',0,'credit',opening_depreciation));end if;
 if nbv>0 then lines:=lines||jsonb_build_array(jsonb_build_object('account_id',equity_account,'debit',0,'credit',nbv));end if;
 j:=private.accounting_post_source_journal('fixed_assets','asset_opening_posted',c.id::text,activation,'رصيد افتتاحي أصل ثابت',ref,null,lines,auth.uid());
 update private.asset_capitalizations set recognition_journal_id=j where id=c.id;update private.fixed_assets set status='active' where id=f.id;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('fixed_assets',f.id::text,'fixed_asset_opening_recognized',auth.uid(),jsonb_build_object('journal',j,'evidence',ref,'reason',btrim(reason),'verified_unposted',true));
 return c.id;
end $$;

-- Prevent stock posting from any fixed-asset purchase, including old Apps/manual receiving RPC.
create function private.guard_fixed_asset_inventory_receipt() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new.goods_receipt_item_id is not null and exists(select 1 from public.goods_receipt_items g join private.asset_capitalizations c on c.purchase_order_item_id=g.purchase_order_item_id where g.id=new.goods_receipt_item_id) then raise exception using errcode='23514',message='Fixed asset receipt cannot be posted to inventory';end if;return new;
end $$;

create trigger aa_fixed_asset_inventory_guard before insert on public.inventory_movements for each row execute function private.guard_fixed_asset_inventory_receipt();

-- Native documents protected until dedicated asset acquisition correction is implemented.
create function private.guard_fixed_asset_purchase_document() returns trigger language plpgsql security definer set search_path='' as $$
declare row_ids uuid[];linked boolean:=false;oldj jsonb;newj jsonb;
begin
 if current_setting('app.fixed_asset_acquisition',true)='on' then if tg_op='DELETE' then return old;else return new;end if;end if;
 if tg_op<>'INSERT' then oldj:=to_jsonb(old);end if;if tg_op<>'DELETE' then newj:=to_jsonb(new);end if;
 if tg_table_name='purchase_orders' then row_ids:=array[(oldj->>'id')::uuid,(newj->>'id')::uuid];select exists(select 1 from private.asset_capitalizations where purchase_order_id=any(row_ids)) into linked;
 elsif tg_table_name in ('purchase_order_items','goods_receipts','supplier_invoices') then row_ids:=array[(oldj->>'purchase_order_id')::uuid,(newj->>'purchase_order_id')::uuid];select exists(select 1 from private.asset_capitalizations where purchase_order_id=any(row_ids)) into linked;
 elsif tg_table_name='goods_receipt_items' then row_ids:=array[(oldj->>'goods_receipt_id')::uuid,(newj->>'goods_receipt_id')::uuid];select exists(select 1 from public.goods_receipts g join private.asset_capitalizations c on c.purchase_order_id=g.purchase_order_id where g.id=any(row_ids)) into linked;
 elsif tg_table_name='supplier_invoice_lines' then row_ids:=array[(oldj->>'supplier_invoice_id')::uuid,(newj->>'supplier_invoice_id')::uuid];select exists(select 1 from public.supplier_invoices i join private.asset_capitalizations c on c.purchase_order_id=i.purchase_order_id where i.id=any(row_ids)) into linked;
 end if;
 if linked then raise exception using errcode='23514',message='Fixed asset procurement document is protected; use dedicated asset workflow';end if;
 if tg_op='DELETE' then return old;else return new;end if;
end $$;

create trigger fixed_asset_document_guard before update or delete on public.purchase_orders for each row execute function private.guard_fixed_asset_purchase_document();

create trigger fixed_asset_document_guard before insert or update or delete on public.purchase_order_items for each row execute function private.guard_fixed_asset_purchase_document();

create trigger fixed_asset_document_guard before insert or update or delete on public.goods_receipts for each row execute function private.guard_fixed_asset_purchase_document();

create trigger fixed_asset_document_guard before insert or update or delete on public.goods_receipt_items for each row execute function private.guard_fixed_asset_purchase_document();

create trigger fixed_asset_document_guard before insert or update or delete on public.supplier_invoices for each row execute function private.guard_fixed_asset_purchase_document();

create trigger fixed_asset_document_guard before insert or update or delete on public.supplier_invoice_lines for each row execute function private.guard_fixed_asset_purchase_document();

create function private.guard_fixed_asset_journal() returns trigger language plpgsql security definer set search_path='' as $$
declare j uuid; 
begin
 if tg_table_name='accounting_journal_entries' then j:=old.id;elsif tg_op='INSERT' then j:=new.journal_entry_id;else j:=old.journal_entry_id;end if;
 if exists(select 1 from private.asset_capitalizations c where j in (c.recognition_journal_id,c.invoice_journal_id,c.readiness_journal_id) or (tg_table_name='accounting_journal_lines' and tg_op='UPDATE' and (to_jsonb(new)->>'journal_entry_id')::uuid in (c.recognition_journal_id,c.invoice_journal_id,c.readiness_journal_id))) then raise exception using errcode='23514',message='Fixed asset financial journal is protected; use dedicated correction workflow';end if;
 if tg_op='DELETE' then return old;else return new;end if;
end $$;

create trigger fixed_asset_journal_guard before update or delete on public.accounting_journal_entries for each row execute function private.guard_fixed_asset_journal();

create trigger fixed_asset_journal_guard before insert or update or delete on public.accounting_journal_lines for each row execute function private.guard_fixed_asset_journal();

create function private.guard_recognized_asset_quantity() returns trigger language plpgsql security definer set search_path='' as $$
begin if new.total_quantity<old.total_quantity and new.total_quantity<(select coalesce(sum(quantity),0) from private.fixed_assets where operational_asset_id=old.id and status in ('cip','active')) then raise exception using errcode='23514',message='Recognized asset quantity requires financial disposal workflow';end if;return new;end $$;

create trigger fixed_asset_quantity_guard before update of total_quantity on public.assets for each row execute function private.guard_recognized_asset_quantity();

create function private.guard_recognized_asset_loss() returns trigger language plpgsql security definer set search_path='' as $$
begin if new.status='approved' and old.status is distinct from new.status and exists(select 1 from public.asset_assignment_items i join private.fixed_assets f on f.operational_asset_id=i.asset_id where i.id=new.assignment_item_id and f.status in ('cip','active')) then raise exception using errcode='23514',message='Recognized fixed asset loss requires dedicated financial disposal workflow';end if;return new;end $$;

create trigger aa_fixed_asset_loss_guard before update of status on public.asset_settlements for each row execute function private.guard_recognized_asset_loss();

revoke all on function private.fixed_asset_post_allowed(),private.fixed_asset_posting_account(text,text,boolean),private.fixed_asset_snapshot_account(private.fixed_assets,boolean),private.fixed_asset_recognition_lock(uuid),private.guard_fixed_asset_inventory_receipt(),private.guard_fixed_asset_purchase_document(),private.guard_fixed_asset_journal(),private.guard_recognized_asset_quantity(),private.guard_recognized_asset_loss() from public,anon,authenticated;

revoke all on function public.get_fixed_asset_capitalization_workspace(),public.purchase_fixed_asset(uuid,uuid,text,numeric,numeric,uuid,text),public.activate_fixed_asset(uuid,date,text),public.recognize_fixed_asset_opening(uuid,text,numeric,numeric,date,boolean,text) from public,anon,authenticated;

grant execute on function public.get_fixed_asset_capitalization_workspace(),public.purchase_fixed_asset(uuid,uuid,text,numeric,numeric,uuid,text),public.activate_fixed_asset(uuid,date,text),public.recognize_fixed_asset_opening(uuid,text,numeric,numeric,date,boolean,text) to authenticated;

-- Account-level reconciliation identifies legacy/manual values outside this subledger.
create function public.get_fixed_asset_capitalization_reconciliation() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare result jsonb;
begin
 if not private.fixed_asset_access(false) then raise exception using errcode='42501',message='Fixed asset financial permission required';end if;
 with expected as (
 select case when f.status='cip' then (select id from public.accounting_accounts where account_code='1.2.07') else (f.category_snapshot->>'cost_account_id')::uuid end account_id,c.gross_cost net
 from private.asset_capitalizations c join private.fixed_assets f on f.id=c.fixed_asset_id where f.status in ('cip','active')
 union all select (f.category_snapshot->>'accumulated_depreciation_account_id')::uuid,-c.opening_accumulated from private.asset_capitalizations c join private.fixed_assets f on f.id=c.fixed_asset_id where c.opening_accumulated>0
 ),subledger as(select account_id,sum(net) net from expected group by account_id),
 gl as(select l.account_id,sum(l.debit-l.credit) net from public.accounting_journal_lines l join public.accounting_journal_entries j on j.id=l.journal_entry_id where j.status in ('posted','reversed') and j.entry_date<=current_date group by l.account_id),
 x as(select a.account_code code,a.name_ar name,coalesce(s.net,0) subledger,coalesce(g.net,0) gl,coalesce(g.net,0)-coalesce(s.net,0) difference from public.accounting_accounts a left join subledger s on s.account_id=a.id left join gl g on g.account_id=a.id where a.is_posting and a.account_code like '1.2.%')
 select coalesce(jsonb_agg(to_jsonb(x) order by code),'[]'::jsonb) into result from x;
 return result;
end $$;

revoke all on function public.get_fixed_asset_capitalization_reconciliation() from public,anon,authenticated;

grant execute on function public.get_fixed_asset_capitalization_reconciliation() to authenticated;


notify pgrst,'reload schema';

-- RELEASE SOURCE: docs/uat-depreciation-policy-controls.sql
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

-- RELEASE SOURCE: docs/uat-fixed-asset-depreciation.sql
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

-- RELEASE SOURCE: docs/uat-fixed-asset-lifecycle.sql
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

-- RELEASE SOURCE: docs/uat-fixed-asset-controls-hardening.sql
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

-- RELEASE SOURCE: docs/uat-fixed-asset-credit.sql
-- UAT-only: fixed asset credit financial invoices use the lifecycle source journal,
-- native acquisitions remain procurement invoices. No fictitious stock sale/receipt.
alter table private.fixed_asset_lifecycle_events add column supplier_id uuid references public.suppliers(id),add column customer_id uuid references public.customers(id),add column due_date date;

alter table private.fixed_asset_lifecycle_events add constraint fa_credit_party_contract check(
 (supplier_id is null and customer_id is null and due_date is null)
 or (cash_account_id is null and due_date is not null and due_date>=entry_date and
 ((event_kind in ('maintenance','improvement') and supplier_id is not null and customer_id is null) or
 (event_kind='sale' and customer_id is not null and supplier_id is null))));

create index fa_credit_supplier on private.fixed_asset_lifecycle_events(supplier_id) where supplier_id is not null and status='posted';

create index fa_credit_customer on private.fixed_asset_lifecycle_events(customer_id) where customer_id is not null and status='posted';


create function private.fa_assert_credit_party(kind text,party uuid,ref text) returns uuid language plpgsql security definer set search_path='' as $$
begin
 if kind in ('maintenance','improvement') then
 if not exists(select 1 from public.suppliers s where s.id=party and s.archived_at is null) then raise exception using errcode='23514',message='Active supplier required';end if;
 if exists(select 1 from public.supplier_invoices s where s.supplier_id=party and lower(btrim(s.invoice_number))=lower(btrim(ref))) then raise exception using errcode='23514',message='Supplier invoice reference already exists; do not enter again';end if;
 return private.accounting_resolve_mapping('accounts_payable','global','');
 elsif kind='sale' then
 if not exists(select 1 from public.customers c where c.id=party and c.archived_at is null) then raise exception using errcode='23514',message='Active customer required';end if;
 return private.accounting_resolve_mapping('accounts_receivable','global','');
 end if;
 raise exception using errcode='22023',message='Credit mode supported only for maintenance improvement and sale';
end $$;

create function private.fa_lock_credit_party(kind text,party uuid) returns void language plpgsql set search_path='' as $$
begin
 if kind='sale' then perform 1 from public.customers where id=party and archived_at is null for update;else perform 1 from public.suppliers where id=party and archived_at is null for update;end if;
 if not found then raise exception using errcode='23514',message='Active commercial party required';end if;
end $$;

create function private.fa_guard_credit_supplier_invoice() returns trigger language plpgsql security definer set search_path='' as $$
begin
 perform 1 from public.suppliers where id=new.supplier_id for update;
 if exists(select 1 from private.fixed_asset_lifecycle_events e where e.supplier_id=new.supplier_id and e.status in ('pending','approved','posted') and lower(btrim(e.reference))=lower(btrim(new.invoice_number))) then raise exception using errcode='23514',message='Supplier invoice reference already reserved by fixed asset credit document';end if;
 return new;
end $$;

create trigger fa_credit_invoice_reference_guard before insert or update of supplier_id,invoice_number on public.supplier_invoices for each row execute function private.fa_guard_credit_supplier_invoice();


CREATE FUNCTION private.fa_lifecycle_credit_plan(target_asset uuid, kind text, event_date date, amount numeric, vat numeric, maintenance_order uuid, ref text, party uuid, due date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
declare f private.fixed_assets%rowtype;c private.asset_capitalizations%rowtype;a public.assets%rowtype;m public.asset_maintenance_orders%rowtype;
 b jsonb;g numeric;acc numeric;imp numeric;nbv numeric;cost_delta numeric:=0;acc_delta numeric:=0;imp_delta numeric:=0;gain numeric:=0;loss numeric:=0;ln jsonb:='[]'::jsonb;expense uuid;cost_account uuid;acc_account uuid;imp_account uuid;policy jsonb;req_count integer;actual_count integer;first_month date;settlement_account uuid;party_kind text;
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
 cost_delta:=-g;acc_delta:=-acc;imp_delta:=-imp;gain:=greatest(0,amount-nbv);loss:=greatest(0,nbv-amount);
 ln:=jsonb_build_array(jsonb_build_object('account_id',cost_account,'debit',0,'credit',g));
 if acc>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',acc_account,'debit',acc,'credit',0));end if;
 if imp>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',imp_account,'debit',imp,'credit',0));end if;
 if amount>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',settlement_account,'partner_type',party_kind,'partner_id',party,'debit',amount+vat,'credit',0));end if;
 if vat>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',private.fixed_asset_posting_account('2.1.07','liability',false),'debit',0,'credit',vat));end if;
 if gain>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',private.fixed_asset_posting_account('4.5','revenue',false),'debit',0,'credit',gain));end if;
 if loss>0 then ln:=ln||jsonb_build_array(jsonb_build_object('account_id',private.fixed_asset_posting_account('6.12','expense',false),'debit',loss,'credit',0));end if;
 end if;
 return jsonb_build_object('before',b,'after_nbv',nbv+cost_delta-acc_delta-imp_delta,'cost_delta',cost_delta,'accumulated_delta',acc_delta,'impairment_delta',imp_delta,'gain',gain,'loss',loss,'lines',ln,'maintenance_code',m.maintenance_code);
end $function$;


CREATE FUNCTION public.request_fixed_asset_credit_lifecycle(target_asset uuid, event_kind text, entry_date date, amount numeric, vat numeric, target_party uuid, due_date date, maintenance_order uuid, reference text, reason text, evidence_reference text, verified_unposted boolean, command_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r private.fixed_asset_lifecycle_events%rowtype; payload jsonb;plan jsonb;ref text:=btrim(reference);why text:=btrim(reason);ev text:=btrim(evidence_reference);
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 if verified_unposted is distinct from true or command_id is null or ref is null or length(ref) not between 1 and 200 or why is null or length(why) not between 10 and 2000 or ev is null or length(ev) not between 1 and 500 then raise exception using errcode='22023',message='Unique reference, evidence, reason and unposted confirmation required';end if;
 payload:=jsonb_build_object('asset',target_asset,'kind',event_kind,'date',entry_date,'amount',amount,'vat',vat,'party',target_party,'due_date',due_date,'maintenance',maintenance_order,'reference',ref,'reason',why,'evidence',ev);
 perform private.fa_depreciation_lock();
 select * into r from private.fixed_asset_lifecycle_events q where q.command_id=request_fixed_asset_credit_lifecycle.command_id;
 if found then if r.requested_by=auth.uid() and r.request_payload=payload then return r.id;end if;raise exception using errcode='23514',message='Lifecycle command already used';end if;
 if not private.commercial_page_allowed(case when event_kind='sale' then 'customers' else 'suppliers' end) then raise exception using errcode='42501',message='Commercial party permission required';end if;
 perform private.fa_lock_credit_party(event_kind,target_party);
 plan:=private.fa_lifecycle_credit_plan(target_asset,event_kind,entry_date,amount,vat,maintenance_order,ref,target_party,due_date);
 insert into private.fixed_asset_lifecycle_events(command_id,fixed_asset_id,event_kind,entry_date,amount,vat,supplier_id,customer_id,due_date,maintenance_order_id,reference,reason,evidence_reference,request_payload,snapshot,cost_delta,accumulated_delta,impairment_delta,requested_by)
 values(command_id,target_asset,event_kind,entry_date,amount,vat,case when event_kind in ('maintenance','improvement') then target_party end,case when event_kind='sale' then target_party end,due_date,maintenance_order,ref,why,ev,payload,plan,(plan->>'cost_delta')::numeric,(plan->>'accumulated_delta')::numeric,(plan->>'impairment_delta')::numeric,auth.uid()) returning * into r;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('fixed_asset_lifecycle_events',r.id::text,'fixed_asset_lifecycle_requested',auth.uid(),to_jsonb(r));return r.id;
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
 if approve and r.snapshot<>(case when r.supplier_id is not null or r.customer_id is not null then private.fa_lifecycle_credit_plan(r.fixed_asset_id,r.event_kind,r.entry_date,r.amount,r.vat,r.maintenance_order_id,r.reference,coalesce(r.supplier_id,r.customer_id),r.due_date) else private.fa_lifecycle_plan(r.fixed_asset_id,r.event_kind,r.entry_date,r.amount,r.vat,r.cash_account_id,r.maintenance_order_id,r.reference) end) then raise exception using errcode='23514',message='Lifecycle request is stale; cancel and reprepare';end if;
 update private.fixed_asset_lifecycle_events set status=case when approve then 'approved' else 'rejected' end,decided_by=auth.uid(),decided_at=now(),decision_reason=why where id=r.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_asset_lifecycle_events',r.id::text,'fixed_asset_lifecycle_reviewed',auth.uid(),to_jsonb(r),to_jsonb(q));return r.id;
end $function$;


CREATE OR REPLACE FUNCTION public.post_fixed_asset_lifecycle(target_event uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
 if r.supplier_id is not null or r.customer_id is not null then
 perform private.fa_lock_credit_party(r.event_kind,coalesce(r.supplier_id,r.customer_id));
 plan:=private.fa_lifecycle_credit_plan(r.fixed_asset_id,r.event_kind,r.entry_date,r.amount,r.vat,r.maintenance_order_id,r.reference,coalesce(r.supplier_id,r.customer_id),r.due_date);
 else plan:=private.fa_lifecycle_plan(r.fixed_asset_id,r.event_kind,r.entry_date,r.amount,r.vat,r.cash_account_id,r.maintenance_order_id,r.reference);end if;
 if plan<>r.snapshot then raise exception using errcode='23514',message='Lifecycle request is stale; cancel and reprepare';end if;
 j:=private.accounting_post_source_journal('fixed_assets','lifecycle_'||r.event_kind||'_posted',r.id::text,r.entry_date,'أصول ثابتة — '||r.event_kind||' — '||a.asset_code,r.reference,null,plan->'lines',auth.uid());
 update private.fixed_asset_lifecycle_events set status='posted',posted_by=auth.uid(),posted_at=now(),journal_id=j where id=r.id returning * into q;
 if r.event_kind in ('sale','scrap') then
 update private.fixed_assets set status='disposed' where id=f.id;
 insert into public.asset_movements(asset_id,movement_type,quantity,total_delta,available_delta,reason,metadata,actor_id) values(a.id,'retired',1,-1,-1,r.reason,jsonb_build_object('fixed_asset_lifecycle_event_id',r.id,'journal_id',j),auth.uid());
 update public.assets set operational_status='retired',updated_at=now(),updated_by=auth.uid() where id=a.id;
 end if;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_asset_lifecycle_events',r.id::text,'fixed_asset_lifecycle_posted',auth.uid(),to_jsonb(r),to_jsonb(q));return r.id;
end $function$;


CREATE OR REPLACE FUNCTION public.get_fixed_asset_lifecycle_workspace()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if not private.fixed_asset_access(false) then raise exception using errcode='42501',message='Fixed asset financial permission required';end if;
 return jsonb_build_object('actor_id',auth.uid(),'can_request',private.fixed_asset_access(true),'can_post',private.fixed_asset_post_allowed(),'business_date',current_date,
 'assets',coalesce((select jsonb_agg(jsonb_build_object('id',f.id,'code',a.asset_code,'name',a.name,'status',f.status,'operational_status',a.operational_status,'recognition_date',c.recognition_date,'ready_date',c.in_service_date,'original_cost',c.gross_cost,'balances',private.fa_lifecycle_balances(f.id)) order by a.asset_code) from private.fixed_assets f join private.asset_capitalizations c on c.fixed_asset_id=f.id join public.assets a on a.id=f.operational_asset_id where f.status in ('active','disposed')),'[]'::jsonb),
 'events',coalesce((select jsonb_agg(to_jsonb(e)||jsonb_build_object('asset_code',a.asset_code,'journal_number',j.entry_number) order by e.requested_at desc) from private.fixed_asset_lifecycle_events e join private.fixed_assets f on f.id=e.fixed_asset_id join public.assets a on a.id=f.operational_asset_id left join public.accounting_journal_entries j on j.id=e.journal_id),'[]'::jsonb),
 'maintenance',coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'asset_id',f.id,'code',m.maintenance_code,'completed_date',m.completed_at::date,'description',m.description,'actual_cost',m.actual_cost) order by m.completed_at desc) from public.asset_maintenance_orders m join private.fixed_assets f on f.operational_asset_id=m.asset_id where f.status='active' and m.status='completed' and m.financial_deferred and m.actual_cost>0 and not exists(select 1 from private.fixed_asset_lifecycle_events e where e.maintenance_order_id=m.id and e.status in ('pending','approved','posted')) and not exists(select 1 from public.accounting_source_links l where l.source_module='assets' and l.source_event='asset_maintenance_cost_posted' and l.source_record_id=m.id::text)),'[]'::jsonb),
 'suppliers',case when private.commercial_page_allowed('suppliers') then coalesce((select jsonb_agg(jsonb_build_object('id',s.id,'name',s.name) order by s.name) from public.suppliers s where s.archived_at is null),'[]'::jsonb) else '[]'::jsonb end,
 'customers',case when private.commercial_page_allowed('customers') then coalesce((select jsonb_agg(jsonb_build_object('id',s.id,'name',s.name) order by s.name) from public.customers s where s.archived_at is null),'[]'::jsonb) else '[]'::jsonb end,
 'account_labels',coalesce((select jsonb_object_agg(a.id::text,a.account_code||' · '||a.name_ar) from public.accounting_accounts a where a.is_posting),'{}'::jsonb),'cash_accounts',public.get_fixed_asset_capitalization_workspace()->'cash_accounts');
end $function$;


CREATE OR REPLACE FUNCTION private.supplier_due(target_supplier uuid)
 RETURNS numeric
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select greatest(0,
    coalesce((select sum(mp.qty*mp.unit_cost) from public.material_purchases mp where mp.supplier_id=target_supplier),0)
    + coalesce((select sum(si.total_amount) from public.supplier_invoices si where si.supplier_id=target_supplier and si.status in ('approved','paid')),0)
    + coalesce((select sum(e.amount+e.vat) from private.fixed_asset_lifecycle_events e where e.supplier_id=target_supplier and e.status='posted'),0)
    - coalesce((select sum(case when sp.transaction_classification is null then sp.amount else sp.settlement_amount+sp.allocated_advance_amount end)
      from public.supplier_payments sp where sp.supplier_id=target_supplier and sp.status='posted'),0)
  )
$function$;


CREATE OR REPLACE FUNCTION private.customer_due(target_customer uuid)
 RETURNS numeric
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select greatest(0,
    coalesce((
      select sum(s.total)
      from public.sales s
      where s.customer_id=target_customer
        and coalesce(s.status,'posted')<>'cancelled'
    ),0)
    + coalesce((
      select sum(r.rental_fee)
      from public.rentals r
      where r.customer_id=target_customer
        and coalesce(r.status,'active')<>'cancelled'
    ),0)
    + coalesce((
      select sum(p.revenue)
      from public.projects p
      where p.customer_id=target_customer
        and p.lifecycle='closed'
        and coalesce(p.revenue,0)>0
    ),0)
    + coalesce((select sum(e.amount+e.vat) from private.fixed_asset_lifecycle_events e where e.customer_id=target_customer and e.status='posted'),0)
    - coalesce((
      select sum(
        case when cr.transaction_classification is null
          then cr.amount
          else cr.settlement_amount + cr.allocated_advance_amount
        end
      )
      from public.customer_receipts cr
      where cr.customer_id=target_customer
        and cr.status='posted'
    ),0)
    - coalesce((
      select sum(ca.amount)
      from public.customer_adjustments ca
      where ca.customer_id=target_customer
        and ca.status='posted'
    ),0)
  )
$function$;


-- Explicit allocations of EXISTING native settlement amounts: no new GL or cash journal.
-- A general unallocated party payment is not automatically a payment of this particular invoice.
create table private.fixed_asset_credit_allocations(
 id uuid primary key default gen_random_uuid(),command_id uuid not null unique,
 lifecycle_event_id uuid references private.fixed_asset_lifecycle_events(id),
 supplier_invoice_id uuid references public.supplier_invoices(id),
 supplier_payment_id uuid references public.supplier_payments(id),
 customer_receipt_id uuid references public.customer_receipts(id),
 amount numeric(18,2) not null check(amount>0 and amount<'Infinity'::numeric),
 created_by uuid not null references public.profiles(id),created_at timestamptz not null default now(),
 unlinked_by uuid references public.profiles(id),unlinked_at timestamptz,unlink_reason text,
 check((unlinked_at is null and unlinked_by is null and unlink_reason is null) or (unlinked_at is not null and unlinked_by is not null and unlink_reason is not null)),
 check(num_nonnulls(lifecycle_event_id,supplier_invoice_id)=1),
 check(num_nonnulls(supplier_payment_id,customer_receipt_id)=1),
 check(supplier_invoice_id is null or supplier_payment_id is not null)
);

alter table private.fixed_asset_credit_allocations enable row level security;

revoke all on private.fixed_asset_credit_allocations from public,anon,authenticated;

create index fa_credit_allocation_event on private.fixed_asset_credit_allocations(lifecycle_event_id);

create index fa_credit_allocation_invoice on private.fixed_asset_credit_allocations(supplier_invoice_id);

create index fa_credit_allocation_supplier_payment on private.fixed_asset_credit_allocations(supplier_payment_id);

create index fa_credit_allocation_customer_receipt on private.fixed_asset_credit_allocations(customer_receipt_id);

create function private.fa_credit_allocations_active() returns table(id uuid, lifecycle_event_id uuid, supplier_invoice_id uuid,supplier_payment_id uuid,customer_receipt_id uuid,amount numeric) language sql stable set search_path='' as $$
 select a.id,a.lifecycle_event_id,a.supplier_invoice_id,a.supplier_payment_id,a.customer_receipt_id,a.amount
 from private.fixed_asset_credit_allocations a left join public.supplier_payments p on p.id=a.supplier_payment_id left join public.customer_receipts r on r.id=a.customer_receipt_id where a.unlinked_at is null and (p.status='posted' or r.status='posted')
$$;

create function private.fa_credit_document_rows() returns table(document_type text,id uuid,party_type text,party_id uuid,asset_code text,event_kind text,reference text,entry_date date,due_date date,amount numeric,vat numeric,total numeric,allocated numeric,unallocated numeric,journal_id uuid) language sql stable set search_path='' as $$
 with docs as (
 select 'lifecycle'::text document_type,e.id,case when e.supplier_id is not null then 'supplier' else 'customer' end party_type,coalesce(e.supplier_id,e.customer_id) party_id,a.asset_code,e.event_kind,e.reference,e.entry_date,e.due_date,e.amount,e.vat,e.amount+e.vat total,e.journal_id
 from private.fixed_asset_lifecycle_events e join private.fixed_assets f on f.id=e.fixed_asset_id join public.assets a on a.id=f.operational_asset_id
 where e.status='posted' and (e.supplier_id is not null or e.customer_id is not null)
 union all
 select 'purchase',i.id,'supplier',i.supplier_id,a.asset_code,'purchase',i.invoice_number,i.invoice_date,i.due_date,i.subtotal-i.discount_amount,i.tax_amount,i.total_amount,c.invoice_journal_id
 from private.asset_capitalizations c join private.fixed_assets f on f.id=c.fixed_asset_id join public.assets a on a.id=f.operational_asset_id join public.supplier_invoices i on i.id=c.supplier_invoice_id
 where c.source_kind='purchase' and c.payment_account_id is null and i.status in ('approved','paid')
 ),alloc as (
 select d.*,coalesce((select sum(x.amount) from private.fa_credit_allocations_active() x where (d.document_type='lifecycle' and x.lifecycle_event_id=d.id) or (d.document_type='purchase' and x.supplier_invoice_id=d.id)),0)+case when d.document_type='purchase' then coalesce((select sum(x.amount) from public.supplier_advance_allocations x where x.target_type='supplier_invoice' and x.target_id=d.id and x.status='allocated'),0) else 0 end allocated
 from docs d)
 select document_type,id,party_type,party_id,asset_code,event_kind,reference,entry_date,due_date,amount,vat,total,allocated,greatest(0,total-allocated),journal_id from alloc
$$;

create function public.get_fixed_asset_credit_documents() returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce(jsonb_agg(to_jsonb(d) order by d.entry_date,d.reference),'[]'::jsonb)
 from private.fa_credit_document_rows() d
 where private.commercial_page_allowed(case when d.party_type='supplier' then 'suppliers' else 'customers' end)
$$;

create function public.get_fixed_asset_credit_settlement_workspace(party_type text,target_party uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare result jsonb;docs jsonb;sources jsonb;allocs jsonb;
begin
 if party_type not in ('supplier','customer') or not private.commercial_payment_allowed() or not private.commercial_page_allowed(case when party_type='supplier' then 'suppliers' else 'customers' end) then raise exception using errcode='42501',message='Commercial party permission required';end if;
 select coalesce(jsonb_agg(to_jsonb(d) order by d.entry_date,d.reference),'[]'::jsonb) into docs from private.fa_credit_document_rows() d where d.party_type=get_fixed_asset_credit_settlement_workspace.party_type and d.party_id=target_party;
 if party_type='supplier' then
 select coalesce(jsonb_agg(to_jsonb(x) order by x.date,x.id),'[]'::jsonb) into sources from (
 select p.id,p.payment_date date,p.amount,p.settlement_amount,p.note,p.settlement_amount-coalesce((select sum(a.amount) from private.fa_credit_allocations_active() a where a.supplier_payment_id=p.id),0) available
 from public.supplier_payments p where p.supplier_id=target_party and p.status='posted' and p.transaction_classification is not null and p.settlement_amount>0 and not exists(select 1 from private.asset_capitalizations c where c.supplier_payment_id=p.id)) x where x.available>0;
 else
 select coalesce(jsonb_agg(to_jsonb(x) order by x.date,x.id),'[]'::jsonb) into sources from (
 select p.id,p.receipt_date date,p.amount,p.settlement_amount,p.note,p.settlement_amount-coalesce((select sum(a.amount) from private.fa_credit_allocations_active() a where a.customer_receipt_id=p.id),0) available
 from public.customer_receipts p where p.customer_id=target_party and p.status='posted' and p.transaction_classification is not null and p.settlement_amount>0) x where x.available>0;
 end if;
 select coalesce(jsonb_agg(to_jsonb(a)||jsonb_build_object('active',coalesce(p.status='posted' or r.status='posted',false) and a.unlinked_at is null,'reference',d.reference,'source_date',coalesce(p.payment_date,r.receipt_date)) order by a.created_at desc),'[]'::jsonb) into allocs
 from private.fixed_asset_credit_allocations a join private.fa_credit_document_rows() d on (a.lifecycle_event_id=d.id and d.document_type='lifecycle') or (a.supplier_invoice_id=d.id and d.document_type='purchase')
 left join public.supplier_payments p on p.id=a.supplier_payment_id left join public.customer_receipts r on r.id=a.customer_receipt_id
 where d.party_type=get_fixed_asset_credit_settlement_workspace.party_type and d.party_id=target_party;
 return jsonb_build_object('documents',docs,'sources',sources,'allocations',allocs,'can_unlink',public.is_current_profile_active() and public.current_identity_role() in ('owner','manager'),'party_due',case when party_type='supplier' then private.supplier_due(target_party) else private.customer_due(target_party) end);
end $$;

create function public.link_fixed_asset_credit_settlement(document_type text,target_document uuid,source_transaction uuid,allocation_amount numeric,command_id uuid) returns uuid language plpgsql security definer set search_path='' as $$
declare d record;a private.fixed_asset_credit_allocations%rowtype;p public.supplier_payments%rowtype;r public.customer_receipts%rowtype;available numeric;source_date date;
begin
 if not private.commercial_payment_allowed() then raise exception using errcode='42501',message='Finance payment permission required';end if;
 if document_type not in ('purchase','lifecycle') or target_document is null or source_transaction is null or command_id is null or allocation_amount is null or allocation_amount::text in ('NaN','Infinity','-Infinity') or allocation_amount<=0 or allocation_amount<>round(allocation_amount,2) then raise exception using errcode='22023',message='Valid settlement allocation required';end if;
 perform private.fa_depreciation_lock();
 select * into d from private.fa_credit_document_rows() x where x.document_type=link_fixed_asset_credit_settlement.document_type and x.id=target_document;
 if not found then raise exception using errcode='23514',message='Posted fixed asset credit document required';end if;
 if not private.commercial_page_allowed(case when d.party_type='supplier' then 'suppliers' else 'customers' end) then raise exception using errcode='42501',message='Commercial party permission required';end if;
 -- Serialize against native allocations and settlement reversals.
 if d.party_type='supplier' then
 perform 1 from public.suppliers where id=d.party_id for update;
 select * into strict p from public.supplier_payments where id=source_transaction for update;
 if p.supplier_id<>d.party_id or p.status<>'posted' or p.transaction_classification is null or exists(select 1 from private.asset_capitalizations c where c.supplier_payment_id=p.id) then raise exception using errcode='23514',message='Posted settlement for the same supplier required';end if;
 available:=p.settlement_amount-coalesce((select sum(x.amount) from private.fa_credit_allocations_active() x where x.supplier_payment_id=p.id),0);source_date:=p.payment_date;
 else
 perform 1 from public.customers where id=d.party_id for update;
 select * into strict r from public.customer_receipts where id=source_transaction for update;
 if r.customer_id<>d.party_id or r.status<>'posted' or r.transaction_classification is null then raise exception using errcode='23514',message='Posted settlement for the same customer required';end if;
 available:=r.settlement_amount-coalesce((select sum(x.amount) from private.fa_credit_allocations_active() x where x.customer_receipt_id=r.id),0);source_date:=r.receipt_date;
 end if;
 select * into a from private.fixed_asset_credit_allocations q where q.command_id=link_fixed_asset_credit_settlement.command_id;
 if found then
 if a.created_by=auth.uid() and coalesce(a.lifecycle_event_id,a.supplier_invoice_id)=target_document and coalesce(a.supplier_payment_id,a.customer_receipt_id)=source_transaction and a.amount=allocation_amount then if a.unlinked_at is not null then raise exception using errcode='23514',message='Settlement allocation was unlinked; use a new command';end if;return a.id;end if;
 raise exception using errcode='23514',message='Settlement allocation command already used';end if;
 select * into strict d from private.fa_credit_document_rows() x where x.document_type=link_fixed_asset_credit_settlement.document_type and x.id=target_document;
 if source_date<d.entry_date or allocation_amount>least(available,d.unallocated) then raise exception using errcode='23514',message='Allocation exceeds document or available settlement, or payment predates invoice';end if;
 insert into private.fixed_asset_credit_allocations(command_id,lifecycle_event_id,supplier_invoice_id,supplier_payment_id,customer_receipt_id,amount,created_by)
 values(command_id,case when document_type='lifecycle' then target_document end,case when document_type='purchase' then target_document end,case when d.party_type='supplier' then source_transaction end,case when d.party_type='customer' then source_transaction end,allocation_amount,auth.uid()) returning * into a;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('fixed_asset_credit_allocations',a.id::text,'fixed_asset_credit_settlement_linked',auth.uid(),to_jsonb(a));
 return a.id;
end $$;

create function private.fa_credit_allocation_guard() returns trigger language plpgsql set search_path='' as $$
begin
 if tg_op='DELETE' then raise exception using errcode='23514',message='Fixed asset settlement history is immutable';end if;
 if old.unlinked_at is not null or new.unlinked_at is null or (to_jsonb(new)-array['unlinked_at','unlinked_by','unlink_reason'])<>(to_jsonb(old)-array['unlinked_at','unlinked_by','unlink_reason']) then raise exception using errcode='23514',message='Fixed asset settlement history is immutable';end if;
 return new;
end $$;

create trigger fa_credit_allocation_history before update or delete on private.fixed_asset_credit_allocations for each row execute function private.fa_credit_allocation_guard();


create function public.unlink_fixed_asset_credit_settlement(target_allocation uuid,reason text) returns uuid language plpgsql security definer set search_path='' as $$
declare a private.fixed_asset_credit_allocations%rowtype;q private.fixed_asset_credit_allocations%rowtype;d record;why text:=btrim(reason);
begin
 if not private.commercial_payment_allowed() or not public.is_current_profile_active() or public.current_identity_role() not in ('owner','manager') then raise exception using errcode='42501',message='Owner or manager payment permission required';end if;
 if why is null or length(regexp_replace(why,'[[:space:]]','','g'))<10 or length(why)>2000 then raise exception using errcode='22023',message='Decision reason requires 10 non-whitespace characters';end if;
 perform private.fa_depreciation_lock();
 select * into strict a from private.fixed_asset_credit_allocations where id=target_allocation for update;
 if a.unlinked_at is not null then return a.id;end if;
 select * into strict d from private.fa_credit_document_rows() x where x.id=coalesce(a.lifecycle_event_id,a.supplier_invoice_id) and x.document_type=case when a.lifecycle_event_id is not null then 'lifecycle' else 'purchase' end;
 if d.party_type='supplier' then perform 1 from public.suppliers where id=d.party_id for update;else perform 1 from public.customers where id=d.party_id for update;end if;
 update private.fixed_asset_credit_allocations set unlinked_by=auth.uid(),unlinked_at=now(),unlink_reason=why where id=a.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_asset_credit_allocations',a.id::text,'fixed_asset_credit_settlement_unlinked',auth.uid(),to_jsonb(a),to_jsonb(q));
 return a.id;
end $$;

revoke all on function public.unlink_fixed_asset_credit_settlement(uuid,text) from public,anon,authenticated;

grant execute on function public.unlink_fixed_asset_credit_settlement(uuid,text) to authenticated;


CREATE OR REPLACE FUNCTION private.supplier_advance_target_remaining(target_type text, target_id uuid, target_supplier uuid)
 RETURNS numeric
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select greatest(0, coalesce(case
    when target_type='material_purchase' then (
      select mp.qty*mp.unit_cost from public.material_purchases mp
      where mp.id=target_id and mp.supplier_id=target_supplier
    )
    when target_type='supplier_invoice' then (
      select si.total_amount from public.supplier_invoices si
      where si.id=target_id and si.supplier_id=target_supplier and si.status in ('approved','paid')
    )
  end,0) - coalesce((
    select sum(a.amount) from public.supplier_advance_allocations a
    where a.target_type=supplier_advance_target_remaining.target_type
      and a.target_id=supplier_advance_target_remaining.target_id
      and a.status='allocated'
  ),0) - case when target_type='supplier_invoice' then coalesce((select sum(a.amount) from private.fa_credit_allocations_active() a where a.supplier_invoice_id=target_id),0) else 0 end)
$function$;


revoke all on function private.fa_assert_credit_party(text,uuid,text),private.fa_lock_credit_party(text,uuid),private.fa_guard_credit_supplier_invoice(),private.fa_lifecycle_credit_plan(uuid,text,date,numeric,numeric,uuid,text,uuid,date),private.fa_credit_allocations_active(),private.fa_credit_document_rows(),private.fa_credit_allocation_guard() from public,anon,authenticated;

revoke all on function public.request_fixed_asset_credit_lifecycle(uuid,text,date,numeric,numeric,uuid,date,uuid,text,text,text,boolean,uuid),public.get_fixed_asset_credit_documents(),public.get_fixed_asset_credit_settlement_workspace(text,uuid),public.link_fixed_asset_credit_settlement(text,uuid,uuid,numeric,uuid) from public,anon,authenticated;

grant execute on function public.request_fixed_asset_credit_lifecycle(uuid,text,date,numeric,numeric,uuid,date,uuid,text,text,text,boolean,uuid),public.get_fixed_asset_credit_documents(),public.get_fixed_asset_credit_settlement_workspace(text,uuid),public.link_fixed_asset_credit_settlement(text,uuid,uuid,numeric,uuid) to authenticated;

-- RELEASE SOURCE: docs/uat-fixed-asset-interim.sql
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

-- RELEASE SOURCE: docs/uat-production-cost-sheet.sql

create or replace function private.production_cost_sheet_data(target_order uuid)
returns jsonb language plpgsql stable set search_path to '' as $$
declare
  o public.production_orders%rowtype;
  snapshot jsonb;
  baseline_source text;
  baseline_at timestamptz;
  materials numeric;
  material_value numeric;
  receipts_qty numeric;
  receipts_value numeric;
  issues jsonb;
  receipts jsonb;
  gl jsonb;
  planned_total numeric;
begin
  select * into o from public.production_orders where id=target_order;
  if not found then raise exception using errcode='P0002',message='Production order not found'; end if;
  select a.new_data,a.created_at into snapshot,baseline_at
  from public.audit_log a
  where a.table_name='production_orders' and a.record_id=o.id::text
    and a.action='production_order_released'
    and a.new_data ?& array['materials_cost','labor_cost','overhead_cost','total_cost','qty']
  order by a.created_at,a.id limit 1;
  if snapshot is not null then baseline_source:='release_audit';
  elsif o.status in ('draft','planned') then
    snapshot:=to_jsonb(o);baseline_source:='provisional';
  else baseline_source:='unavailable'; end if;
  planned_total:=(snapshot->>'total_cost')::numeric;
  select coalesce(sum(abs(m.quantity_delta)*m.unit_cost),0),
    coalesce(sum(abs(m.value_delta)),0),
    coalesce(jsonb_agg(jsonb_build_object('movement',m.movement_number,'item',it.name,'quantity',abs(m.quantity_delta),'unit_cost',m.unit_cost,'value',abs(m.value_delta)) order by m.posted_at,m.id),'[]'::jsonb)
  into materials,material_value,issues
  from public.production_material_requirements r
  join public.production_material_issues i on i.requirement_id=r.id
  join public.inventory_movements m on m.id=i.inventory_movement_id
  join public.inventory_items it on it.id=m.inventory_item_id
  where r.production_order_id=o.id
    and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id);
  select coalesce(sum(m.quantity_delta),0),coalesce(sum(m.value_delta),0),
    coalesce(jsonb_agg(jsonb_build_object('movement',m.movement_number,'quantity',m.quantity_delta,'unit_cost',m.unit_cost,'value',m.value_delta) order by m.posted_at,m.id),'[]'::jsonb)
  into receipts_qty,receipts_value,receipts
  from public.inventory_movements m where m.production_order_id=o.id and m.movement_type='production_receipt'
    and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id);
  with sources as (
    select i.id::text id,'production_material_issue_posted' event from public.production_material_issues i
    join public.production_material_requirements r on r.id=i.requirement_id
    where r.production_order_id=o.id and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=i.inventory_movement_id)
    union all
    select m.id::text,v.event from public.inventory_movements m
    cross join (values ('production_labor_overhead_absorbed'),('production_completion_posted')) v(event)
    where m.production_order_id=o.id and m.movement_type='production_receipt'
      and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id)
  ), journals as (
    select distinct j.id,j.entry_number,j.source_event from sources s
    join public.accounting_source_links sl on sl.source_module='production' and sl.source_event=s.event
      and sl.source_record_id=s.id and sl.link_status='active'
    join public.accounting_journal_entries j on j.id=sl.journal_entry_id and j.status='posted'
  ), amounts as (
    select count(distinct j.id) journal_count,
      sum(l.debit-l.credit) filter(where l.source_line_id='production_wip') material_wip,
      sum(l.debit-l.credit) filter(where l.source_line_id in ('production_wip','production_wip_absorption','production_wip_close')) net_wip,
      sum(l.credit-l.debit) filter(where l.source_line_id='labor_clearing') labor_absorbed,
      sum(l.credit-l.debit) filter(where l.source_line_id='overhead_clearing') overhead_absorbed,
      sum(l.debit-l.credit) filter(where l.source_line_id='finished_goods_inventory') fg,
      sum(l.debit-l.credit) filter(where l.source_line_id='production_cost_variance') posting_variance
    from journals j join public.accounting_journal_lines l on l.journal_entry_id=j.id
  )
  select to_jsonb(amounts)||jsonb_build_object('journals',coalesce((select jsonb_agg(jsonb_build_object('number',entry_number,'event',source_event) order by entry_number) from journals),'[]'::jsonb)) into gl from amounts;
  return jsonb_build_object('order_id',o.id,'status',o.status,'baseline_source',baseline_source,'baseline_at',baseline_at,
    'planned',case when snapshot is null then null else jsonb_build_object('materials',(snapshot->>'materials_cost')::numeric,'labor',(snapshot->>'labor_cost')::numeric,'overhead',(snapshot->>'overhead_cost')::numeric,'total',planned_total,'quantity',(snapshot->>'qty')::numeric) end,
    'material_actual',round(materials,2),'material_inventory_value',material_value,
    'labor_estimated_current',o.labor_cost,'overhead_estimated_current',o.overhead_cost,
    'output_quantity',receipts_qty,'output_value',receipts_value,
    'output_unit_cost',case when receipts_qty>0 then round(receipts_value/receipts_qty,4) end,
    'loaded_total',case when o.status='completed' and receipts_qty>0 then receipts_value end,
    'loaded_variance',case when o.status='completed' and receipts_qty>0 and baseline_source='release_audit' then round(receipts_value-planned_total,2) end,
    'material_issues',issues,'receipts',receipts,'gl',gl);
end $$;

revoke all on function private.production_cost_sheet_data(uuid) from public,anon,authenticated;

create or replace function public.get_production_cost_sheet(target_order uuid)
returns jsonb language plpgsql stable security definer set search_path to '' as $$
begin
  if auth.uid() is null or public.current_identity_role() not in ('owner','manager','accountant')
    or not private.production_action_allowed('production_view') then
    raise exception using errcode='42501',message='Production financial access required';
  end if;
  return private.production_cost_sheet_data(target_order);
end $$;

revoke all on function public.get_production_cost_sheet(uuid) from public,anon,authenticated;

grant execute on function public.get_production_cost_sheet(uuid) to authenticated;

-- RELEASE SOURCE: docs/uat-production-output-loss.sql

create table if not exists private.production_loss_policies(order_id uuid primary key references public.production_orders(id),normal_loss_pct numeric(7,4) not null check(normal_loss_pct>=0 and normal_loss_pct<100),approved_by uuid not null,approved_at timestamptz not null default now());

alter table private.production_loss_policies enable row level security;

revoke all on private.production_loss_policies from public,anon,authenticated;

insert into public.accounting_accounts(account_code,name_ar,name_en,parent_id,account_type,normal_balance,is_contra,is_posting,is_active)
select '6.14','خسائر الهالك غير الطبيعي للإنتاج','Abnormal production loss',id,'expense','debit',false,true,true from public.accounting_accounts where account_code='6' and not exists(select 1 from public.accounting_accounts where account_code='6.14');

do $$ begin if not exists(select 1 from public.accounting_accounts where account_code='6.14' and name_en='Abnormal production loss' and account_type='expense' and is_posting and is_active) then raise exception 'Abnormal production loss account conflict'; end if; end $$;

insert into public.accounting_account_mappings(mapping_key,scope_type,scope_value,account_id,is_active)
select 'production_abnormal_loss','global','',id,true from public.accounting_accounts where account_code='6.14' and not exists(select 1 from public.accounting_account_mappings where mapping_key='production_abnormal_loss' and scope_type='global' and scope_value='');

create or replace function public.set_production_normal_loss_policy(target_order uuid,normal_pct numeric) returns jsonb language plpgsql security definer set search_path to '' as $$
declare o public.production_orders%rowtype; actor uuid:=auth.uid();
begin
 if actor is null or public.current_identity_role() not in ('owner','manager') or not private.production_action_allowed('production_release') then raise exception using errcode='42501',message='Production loss policy approval required'; end if;
 if normal_pct is null or normal_pct<0 or normal_pct>=100 or normal_pct<>round(normal_pct,4) then raise exception 'Normal loss percentage must be between 0 and less than 100'; end if;
 select * into o from public.production_orders where id=target_order for update;
 if not found or o.status not in ('draft','planned') or o.project_id is not null then raise exception 'Stock production loss policy can only be approved before release'; end if;
 insert into private.production_loss_policies(order_id,normal_loss_pct,approved_by,approved_at) values(o.id,normal_pct,actor,now()) on conflict(order_id) do update set normal_loss_pct=excluded.normal_loss_pct,approved_by=excluded.approved_by,approved_at=excluded.approved_at;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('production_orders',o.id::text,'production_normal_loss_policy_approved',actor,jsonb_build_object('normal_loss_pct',normal_pct));
 return jsonb_build_object('normal_loss_pct',normal_pct);
end $$;

revoke all on function public.set_production_normal_loss_policy(uuid,numeric) from public,anon,authenticated;

grant execute on function public.set_production_normal_loss_policy(uuid,numeric) to authenticated;

create or replace function private.production_loss_split(planned numeric,accepted numeric,normal_pct numeric,total numeric) returns jsonb language plpgsql immutable set search_path to '' as $$
declare rejected numeric; normal_qty numeric; abnormal_qty numeric; loss_cost numeric;
begin
 if planned is null or accepted is null or normal_pct is null or total is null or planned<=0 or accepted<=0 or accepted>planned or normal_pct<0 or normal_pct>=100 or total<0 then raise exception 'Invalid production loss inputs'; end if;
 rejected:=planned-accepted;
 normal_qty:=least(rejected,case when planned=trunc(planned) and accepted=trunc(accepted) then floor(planned*normal_pct/100) else trunc(planned*normal_pct/100,4) end);
 abnormal_qty:=rejected-normal_qty;
 loss_cost:=round(total*abnormal_qty/(planned-normal_qty),2);
 return jsonb_build_object('normal_loss_quantity',normal_qty,'abnormal_loss_quantity',abnormal_qty,'abnormal_loss_cost',loss_cost,'normal_loss_pct',normal_pct,'capitalized_total_cost',round(total,2)-loss_cost,'total_production_cost',round(total,2));
end $$;

revoke all on function private.production_loss_split(numeric,numeric,numeric,numeric) from public,anon,authenticated;

create or replace function private.apply_production_output_loss() returns trigger language plpgsql security definer set search_path to '' as $$
declare o public.production_orders%rowtype; q public.production_order_operations%rowtype; pct numeric; split jsonb; total numeric; accepted numeric; wip_total numeric; wip_account uuid;
begin
 if new.movement_type<>'production_receipt' then return new; end if;
 select * into o from public.production_orders where id=new.production_order_id;
 if o.project_id is not null then return new; end if;
 accepted:=new.quantity_delta;
 select * into q from public.production_order_operations where production_order_id=o.id and status='completed' and quality_status='approved' order by sequence_no desc limit 1;
 if accepted<o.qty then
   if q.rejected_quantity is distinct from o.qty-accepted or coalesce(q.rework_quantity,0)<>0 then raise exception 'Reconcile final rejected and rework quantities before costing'; end if;
   select normal_loss_pct into pct from private.production_loss_policies where order_id=o.id;
   if not found then raise exception 'Approve normal output loss policy before releasing production order'; end if;
   if not private.accounting_source_event_in_scope(coalesce(new.posted_at::date,current_date)) then raise exception 'Production loss requires accounting posting scope'; end if;
 else
   select normal_loss_pct into pct from private.production_loss_policies where order_id=o.id;
   pct:=coalesce(pct,0);
 end if;
 total:=round((new.metadata->>'capitalized_total_cost')::numeric,2);
 if accepted<o.qty then
   wip_account:=private.accounting_resolve_mapping('production_wip','global','');
   select coalesce(sum(l.debit-l.credit),0) into wip_total from public.production_material_issues i join public.production_material_requirements r on r.id=i.requirement_id join public.accounting_source_links sl on sl.source_module='production' and sl.source_event='production_material_issue_posted' and sl.source_record_id=i.id::text and sl.link_status='active' join public.accounting_journal_entries j on j.id=sl.journal_entry_id and j.status='posted' join public.accounting_journal_lines l on l.journal_entry_id=j.id and l.account_id=wip_account where r.production_order_id=o.id;
   if abs(wip_total+round(coalesce(o.labor_cost,0),2)+round(coalesce(o.overhead_cost,0),2)-total)>0.02 then raise exception 'Production WIP does not reconcile to manufacturing cost'; end if;
 end if;
 split:=private.production_loss_split(o.qty,accepted,pct,total);
 new.unit_cost:=round((split->>'capitalized_total_cost')::numeric/accepted,4);
 new.metadata:=new.metadata||split||jsonb_build_object('cost_basis','quality_output_loss_split_v1');
 return new;
end $$;

revoke all on function private.apply_production_output_loss() from public,anon,authenticated;

drop trigger if exists production_receipt_waste_allocation on public.inventory_movements;

create trigger production_receipt_waste_allocation before insert on public.inventory_movements for each row when(new.movement_type='production_receipt') execute function private.apply_production_output_loss();

CREATE OR REPLACE FUNCTION private.accounting_production_receipt_gl_trigger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid:=coalesce(auth.uid(),new.posted_by);
  production_order public.production_orders%rowtype;
  event_date date:=coalesce(new.posted_at::date,current_date);
  wip_account uuid;
  inventory_account uuid;
  labor_clearing_account uuid;
  overhead_clearing_account uuid;
  variance_account uuid;
  waste_account uuid;
  abnormal_loss_base numeric(18,2);
  labor_base numeric(18,2);
  overhead_base numeric(18,2);
  absorption_base numeric(18,2);
  material_wip_base numeric(18,2);
  expected_wip_base numeric(18,2);
  receipt_base numeric(18,2);
  variance_base numeric(18,2);
  reference_value text;
  absorption_lines jsonb:='[]'::jsonb;
  completion_lines jsonb:='[]'::jsonb;
begin
  if new.movement_type<>'production_receipt'
     or new.production_order_id is null then
    return new;
  end if;

  if not private.accounting_source_event_in_scope(event_date) then
    return new;
  end if;

  select * into production_order
  from public.production_orders
  where id=new.production_order_id;

  if not found then
    raise exception using errcode='23503',message='Production order was not found for finished-goods receipt';
  end if;

  wip_account:=private.accounting_resolve_mapping('production_wip','global','');
  inventory_account:=private.accounting_resolve_mapping('inventory','global','');

  labor_base:=round(coalesce(production_order.labor_cost,0),2);
  overhead_base:=round(coalesce(production_order.overhead_cost,0),2);

  if labor_base<0 or overhead_base<0 then
    raise exception using errcode='23514',message='Negative production labor or overhead cost is not allowed';
  end if;

  absorption_base:=labor_base+overhead_base;

  select coalesce(sum(line.debit-line.credit),0)::numeric(18,2)
  into material_wip_base
  from public.production_material_issues issue
  join public.production_material_requirements requirement
    on requirement.id=issue.requirement_id
  join public.accounting_source_links source_link
    on lower(btrim(source_link.source_module))='production'
   and lower(btrim(source_link.source_event))='production_material_issue_posted'
   and source_link.source_record_id=issue.id::text
   and source_link.source_line_id is null
   and source_link.source_revision=1
   and source_link.link_status='active'
  join public.accounting_journal_entries journal
    on journal.id=source_link.journal_entry_id
   and journal.status='posted'
  join public.accounting_journal_lines line
    on line.journal_entry_id=journal.id
   and line.account_id=wip_account
  where requirement.production_order_id=new.production_order_id;

  expected_wip_base:=round(material_wip_base+absorption_base,2);
  receipt_base:=round(abs(coalesce(new.quantity_delta,0))*coalesce(new.unit_cost,0),2);

  if material_wip_base<0 or expected_wip_base<0 then
    raise exception using errcode='23514',message='Production WIP balance cannot be negative at completion';
  end if;
  if receipt_base<=0 then
    raise exception using errcode='23514',message='Positive finished-goods receipt value is required for accounting posting';
  end if;

  reference_value:=coalesce(
    new.movement_number,
    'production_receipt:'||new.id::text
  );

  if absorption_base>0 then
    absorption_lines:=jsonb_build_array(
      jsonb_build_object(
        'account_id',wip_account,
        'debit',absorption_base,
        'credit',0,
        'description','تحميل عمالة وتكاليف غير مباشرة على الإنتاج تحت التشغيل',
        'project_id',production_order.project_id,
        'source_line_id','production_wip_absorption',
        'reference',reference_value
      )
    );

    if labor_base>0 then
      labor_clearing_account:=private.accounting_resolve_mapping(
        'production_labor_clearing','global',''
      );
      absorption_lines:=absorption_lines||jsonb_build_array(jsonb_build_object(
        'account_id',labor_clearing_account,
        'debit',0,
        'credit',labor_base,
        'description','مقاصة عمالة الإنتاج',
        'project_id',production_order.project_id,
        'source_line_id','labor_clearing',
        'reference',reference_value
      ));
    end if;

    if overhead_base>0 then
      overhead_clearing_account:=private.accounting_resolve_mapping(
        'production_overhead_clearing','global',''
      );
      absorption_lines:=absorption_lines||jsonb_build_array(jsonb_build_object(
        'account_id',overhead_clearing_account,
        'debit',0,
        'credit',overhead_base,
        'description','مقاصة التكاليف غير المباشرة للإنتاج',
        'project_id',production_order.project_id,
        'source_line_id','overhead_clearing',
        'reference',reference_value
      ));
    end if;

    perform private.accounting_post_source_journal(
      'production',
      'production_labor_overhead_absorbed',
      new.id::text,
      event_date,
      'تحميل تكاليف الإنتاج — '||new.production_order_id::text,
      reference_value,
      production_order.project_id,
      absorption_lines,
      actor
    );
  end if;

  abnormal_loss_base:=coalesce((new.metadata->>'abnormal_loss_cost')::numeric,0);
  if abnormal_loss_base<0 or abnormal_loss_base>expected_wip_base then raise exception 'Invalid abnormal loss cost'; end if;
  variance_base:=round(receipt_base+abnormal_loss_base-expected_wip_base,2);

  completion_lines:=jsonb_build_array(jsonb_build_object(
    'account_id',inventory_account,
    'debit',receipt_base,
    'credit',0,
    'description','استلام منتج تام من الإنتاج',
    'project_id',production_order.project_id,
    'source_line_id','finished_goods_inventory',
    'reference',reference_value
  ));

  if expected_wip_base>0 then
    completion_lines:=completion_lines||jsonb_build_array(jsonb_build_object(
      'account_id',wip_account,
      'debit',0,
      'credit',expected_wip_base,
      'description','إقفال الإنتاج تحت التشغيل',
      'project_id',production_order.project_id,
      'source_line_id','production_wip_close',
      'reference',reference_value
    ));
  end if;

  if abnormal_loss_base>0 then
    waste_account:=private.accounting_resolve_mapping('production_abnormal_loss','global','');
    completion_lines:=completion_lines||jsonb_build_array(jsonb_build_object('account_id',waste_account,'debit',abnormal_loss_base,'credit',0,'description','خسائر الهالك غير الطبيعي للإنتاج','project_id',production_order.project_id,'source_line_id','production_abnormal_loss','reference',reference_value));
  end if;
  if variance_base<>0 then
    variance_account:=private.accounting_resolve_mapping(
      'production_cost_variance','global',''
    );
    completion_lines:=completion_lines||jsonb_build_array(jsonb_build_object(
      'account_id',variance_account,
      'debit',case when variance_base<0 then abs(variance_base) else 0 end,
      'credit',case when variance_base>0 then variance_base else 0 end,
      'description','فرق إقفال تكلفة الإنتاج',
      'project_id',production_order.project_id,
      'source_line_id','production_cost_variance',
      'reference',reference_value
    ));
  end if;

  perform private.accounting_post_source_journal(
    'production',
    'production_completion_posted',
    new.id::text,
    event_date,
    'إتمام إنتاج — '||new.production_order_id::text,
    reference_value,
    production_order.project_id,
    completion_lines,
    actor
  );

  return new;
end
$function$;

CREATE OR REPLACE FUNCTION public.complete_production_order(target_order uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid:=(select auth.uid());
  saved public.production_orders%rowtype;
  product_row public.products%rowtype;
  output_item uuid;
  output_warehouse uuid;
  warehouse_count integer;
  actual_material_cost numeric:=0;
  output_unit_cost numeric:=0;
  receipt public.inventory_movements%rowtype;
begin
  if not private.production_action_allowed('production_complete') then
    raise exception using errcode='42501',message='Production completion access required';
  end if;

  select * into saved
  from public.production_orders
  where id=target_order
  for update;

  if not found then raise exception 'Production order not found'; end if;
  if saved.status='completed' then return to_jsonb(saved); end if;
  if saved.status<>'in_progress' then
    raise exception 'In-progress production order required';
  end if;

  if exists(
    select 1 from public.production_material_requirements
    where production_order_id=target_order
      and issued_quantity<required_quantity
  ) then
    raise exception 'All required materials must be issued before completion';
  end if;

  if exists(
    select 1 from public.production_order_operations
    where production_order_id=target_order
      and status not in ('completed','skipped')
  ) then
    raise exception 'All operations must be completed or skipped';
  end if;

  if exists(
    select 1 from public.production_order_operations
    where production_order_id=target_order
      and status='completed'
      and quality_status<>'approved'
  ) then
    raise exception 'All completed operations require approved quality review';
  end if;

  select count(distinct warehouse_id)
  into warehouse_count
  from public.production_material_requirements
  where production_order_id=target_order;

  select warehouse_id
  into output_warehouse
  from public.production_material_requirements
  where production_order_id=target_order
  order by warehouse_id::text
  limit 1;

  if output_warehouse is null then
    raise exception 'Finished goods warehouse is required';
  end if;
  if warehouse_count<>1 then
    raise exception 'Production order materials must use one warehouse before completion';
  end if;

  select * into product_row from public.products where id=saved.product_id;
  if not found then raise exception 'Product not found'; end if;

  select id into output_item
  from public.inventory_items
  where product_id=saved.product_id and active
  limit 1
  for update;

  if output_item is null then
    select id into output_item
    from public.inventory_items
    where product_id is null
      and material_id is null
      and active
      and (
        lower(name)=lower(product_row.name)
        or (product_row.sku is not null and sku=product_row.sku)
      )
    order by case when product_row.sku is not null and sku=product_row.sku then 0 else 1 end,id
    limit 1
    for update;

    if output_item is not null then
      update public.inventory_items
      set product_id=saved.product_id
      where id=output_item;
    else
      insert into public.inventory_items(sku,name,unit,active,product_id)
      values(
        'FG-'||replace(saved.product_id::text,'-',''),
        product_row.name,
        'وحدة',
        true,
        saved.product_id
      )
      returning id into output_item;
    end if;
  end if;

  select coalesce(sum(abs(m.quantity_delta)*m.unit_cost),0)
  into actual_material_cost
  from public.production_material_issues i
  join public.production_material_requirements r on r.id=i.requirement_id
  join public.inventory_movements m on m.id=i.inventory_movement_id
  where r.production_order_id=target_order
    and not exists(
      select 1 from public.inventory_movements rev
      where rev.reversed_movement_id=m.id
    );

  output_unit_cost:=round(
    (actual_material_cost+coalesce(saved.labor_cost,0)+coalesce(saved.overhead_cost,0))
    /nullif(saved.qty,0),
    4
  );

  insert into public.inventory_movements(
    movement_type,inventory_item_id,warehouse_id,quantity_delta,unit_cost,
    project_id,production_order_id,reason,posted_by,metadata
  ) values(
    'production_receipt',output_item,output_warehouse,saved.qty,output_unit_cost,
    saved.project_id,saved.id,'استلام منتج تام من أمر الإنتاج',actor,
    jsonb_build_object(
      'source','production_order_completion',
      'production_order_id',saved.id,
      'product_id',saved.product_id,
      'actual_material_cost',actual_material_cost
    )
  )
  returning * into receipt;

  update public.production_orders
  set status='completed',completed_at=now(),completed_by=actor
  where id=target_order
  returning * into saved;

  insert into public.audit_log(
    table_name,record_id,action,actor_id,new_data,metadata
  ) values(
    'production_orders',saved.id::text,'production_order_completed',
    actor,to_jsonb(saved),jsonb_build_object(
      'finished_goods_inventory_item_id',output_item,
      'finished_goods_movement_id',receipt.id,
      'finished_goods_quantity',receipt.quantity_delta,
      'finished_goods_unit_cost',receipt.unit_cost
    )
  );

  return jsonb_build_object(
    'order',to_jsonb(saved),
    'finished_goods_receipt',to_jsonb(receipt)
  );
end $function$;

CREATE OR REPLACE FUNCTION private.production_cost_sheet_data(target_order uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
declare
  o public.production_orders%rowtype;
  snapshot jsonb;
  baseline_source text;
  baseline_at timestamptz;
  materials numeric;
  material_value numeric;
  receipts_qty numeric;
  receipts_value numeric;
  issues jsonb;
  receipts jsonb;
  gl jsonb;
  planned_total numeric;
begin
  select * into o from public.production_orders where id=target_order;
  if not found then raise exception using errcode='P0002',message='Production order not found'; end if;
  select a.new_data,a.created_at into snapshot,baseline_at
  from public.audit_log a
  where a.table_name='production_orders' and a.record_id=o.id::text
    and a.action='production_order_released'
    and a.new_data ?& array['materials_cost','labor_cost','overhead_cost','total_cost','qty']
  order by a.created_at,a.id limit 1;
  if snapshot is not null then baseline_source:='release_audit';
  elsif o.status in ('draft','planned') then
    snapshot:=to_jsonb(o);baseline_source:='provisional';
  else baseline_source:='unavailable'; end if;
  planned_total:=(snapshot->>'total_cost')::numeric;
  select coalesce(sum(abs(m.quantity_delta)*m.unit_cost),0),
    coalesce(sum(abs(m.value_delta)),0),
    coalesce(jsonb_agg(jsonb_build_object('movement',m.movement_number,'item',it.name,'quantity',abs(m.quantity_delta),'unit_cost',m.unit_cost,'value',abs(m.value_delta)) order by m.posted_at,m.id),'[]'::jsonb)
  into materials,material_value,issues
  from public.production_material_requirements r
  join public.production_material_issues i on i.requirement_id=r.id
  join public.inventory_movements m on m.id=i.inventory_movement_id
  join public.inventory_items it on it.id=m.inventory_item_id
  where r.production_order_id=o.id
    and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id);
  select coalesce(sum(m.quantity_delta),0),coalesce(sum(m.value_delta),0),
    coalesce(jsonb_agg(jsonb_build_object('movement',m.movement_number,'quantity',m.quantity_delta,'unit_cost',m.unit_cost,'value',m.value_delta) order by m.posted_at,m.id),'[]'::jsonb)
  into receipts_qty,receipts_value,receipts
  from public.inventory_movements m where m.production_order_id=o.id and m.movement_type='production_receipt'
    and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id);
  with sources as (
    select i.id::text id,'production_material_issue_posted' event from public.production_material_issues i
    join public.production_material_requirements r on r.id=i.requirement_id
    where r.production_order_id=o.id and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=i.inventory_movement_id)
    union all
    select m.id::text,v.event from public.inventory_movements m
    cross join (values ('production_labor_overhead_absorbed'),('production_completion_posted')) v(event)
    where m.production_order_id=o.id and m.movement_type='production_receipt'
      and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id)
  ), journals as (
    select distinct j.id,j.entry_number,j.source_event from sources s
    join public.accounting_source_links sl on sl.source_module='production' and sl.source_event=s.event
      and sl.source_record_id=s.id and sl.link_status='active'
    join public.accounting_journal_entries j on j.id=sl.journal_entry_id and j.status='posted'
  ), amounts as (
    select count(distinct j.id) journal_count,
      sum(l.debit-l.credit) filter(where l.source_line_id='production_wip') material_wip,
      sum(l.debit-l.credit) filter(where l.source_line_id in ('production_wip','production_wip_absorption','production_wip_close')) net_wip,
      sum(l.credit-l.debit) filter(where l.source_line_id='labor_clearing') labor_absorbed,
      sum(l.credit-l.debit) filter(where l.source_line_id='overhead_clearing') overhead_absorbed,
      sum(l.debit-l.credit) filter(where l.source_line_id='finished_goods_inventory') fg,
      sum(l.debit-l.credit) filter(where l.source_line_id='production_abnormal_loss') abnormal_loss,
      sum(l.debit-l.credit) filter(where l.source_line_id='production_cost_variance') posting_variance
    from journals j join public.accounting_journal_lines l on l.journal_entry_id=j.id
  )
  select to_jsonb(amounts)||jsonb_build_object('journals',coalesce((select jsonb_agg(jsonb_build_object('number',entry_number,'event',source_event) order by entry_number) from journals),'[]'::jsonb)) into gl from amounts;
  return jsonb_build_object('order_id',o.id,'status',o.status,'baseline_source',baseline_source,'baseline_at',baseline_at,
    'planned',case when snapshot is null then null else jsonb_build_object('materials',(snapshot->>'materials_cost')::numeric,'labor',(snapshot->>'labor_cost')::numeric,'overhead',(snapshot->>'overhead_cost')::numeric,'total',planned_total,'quantity',(snapshot->>'qty')::numeric) end,
    'material_actual',round(materials,2),'material_inventory_value',material_value,
    'labor_estimated_current',o.labor_cost,'overhead_estimated_current',o.overhead_cost,
    'output_quantity',receipts_qty,'output_value',receipts_value,
    'output_unit_cost',case when receipts_qty>0 then round(receipts_value/receipts_qty,4) end,
    'loaded_total',case when o.status='completed' and receipts_qty>0 then receipts_value end,
    'loaded_variance',case when o.status='completed' and receipts_qty>0 and baseline_source='release_audit' then round(receipts_value+coalesce((select sum((m.metadata->>'abnormal_loss_cost')::numeric) from public.inventory_movements m where m.production_order_id=o.id and m.movement_type='production_receipt' and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id)),0)-planned_total,2) end,
    'normal_loss_policy',(select normal_loss_pct from private.production_loss_policies where order_id=o.id),
    'project_mode',o.project_id is not null,
    'loss_details',(select jsonb_build_object('normal_quantity',m.metadata->'normal_loss_quantity','abnormal_quantity',m.metadata->'abnormal_loss_quantity','abnormal_cost',m.metadata->'abnormal_loss_cost','normal_pct',m.metadata->'normal_loss_pct','rejected_quantity',m.metadata->'quality_rejected_quantity') from public.inventory_movements m where m.production_order_id=o.id and m.movement_type='production_receipt' and m.metadata ? 'abnormal_loss_cost' and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id) order by m.posted_at desc limit 1),
    'material_issues',issues,'receipts',receipts,'gl',gl);
end $function$;

-- RELEASE SOURCE: docs/uat-production-loss-release-guard.sql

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

-- RELEASE SOURCE: docs/uat-production-daily-labor-actual.sql

create table private.production_daily_labor_allocations(
 id uuid primary key default gen_random_uuid(),order_id uuid not null references public.production_orders(id),
 shift_id uuid not null references public.daily_labor(id),journal_id uuid not null references public.accounting_journal_entries(id),
 expense_account_id uuid not null references public.accounting_accounts(id),amount numeric(18,2) not null check(amount>0),
 allocated_by uuid not null,allocated_at timestamptz not null default now(),released_at timestamptz,released_by uuid,release_reason text
);

create unique index production_daily_labor_single_active on private.production_daily_labor_allocations(shift_id) where released_at is null;

create index production_daily_labor_order on private.production_daily_labor_allocations(order_id);

alter table private.production_daily_labor_allocations enable row level security;

revoke all on private.production_daily_labor_allocations from public,anon,authenticated;

create function private.production_daily_labor_candidates(target_order uuid)
returns table(shift_id uuid,worker_name text,work_date date,amount numeric,journal_id uuid,journal_number text,expense_account_id uuid)
language sql stable set search_path to '' as $$
 select d.id,d.worker_name,d.work_date,l.debit,j.id,j.entry_number,l.account_id
 from public.production_orders o join public.daily_labor d on d.work_date between o.order_date and current_date
 join public.accounting_source_links sl on sl.source_module='daily_labor' and sl.source_event='daily_labor_accrual_posted' and sl.source_record_id=d.id::text and sl.link_status='active' and sl.source_line_id is null
 join public.accounting_journal_entries j on j.id=sl.journal_entry_id and j.status='posted' and j.reversed_by_entry_id is null and not j.master_overridden
 join public.accounting_journal_lines l on l.journal_entry_id=j.id and l.source_line_id='daily_labor_expense'
 join public.accounting_accounts ac on ac.id=l.account_id and ac.is_active and ac.is_posting and ac.account_type='expense'
 where o.id=target_order and o.project_id is null and o.status in ('released','in_progress') and d.project_id is null
 and d.review_status='approved' and d.actual_cost_entry_id is null and d.cost_posting_status='not_posted'
 and date_trunc('month',d.work_date)=date_trunc('month',current_date) and j.entry_date=d.work_date
 and l.credit=0 and l.debit>0 and l.debit=round(coalesce(d.net_amount,0)+coalesce(d.deduction_amount,0),2)
 and (select count(*) from public.accounting_journal_lines x where x.journal_entry_id=j.id and x.source_line_id='daily_labor_expense')=1
 and not exists(select 1 from private.production_daily_labor_allocations a where a.shift_id=d.id and a.released_at is null)
$$;

revoke all on function private.production_daily_labor_candidates(uuid) from public,anon,authenticated;

create function public.get_production_daily_labor_options(target_order uuid) returns jsonb language plpgsql stable security definer set search_path to '' as $$
begin
 if auth.uid() is null or public.current_identity_role() not in ('owner','manager') or not private.production_action_allowed('production_complete') then raise exception using errcode='42501',message='Production labor allocation access required'; end if;
 return coalesce((select jsonb_agg(to_jsonb(x) order by x.work_date,x.worker_name) from private.production_daily_labor_candidates(target_order) x),'[]'::jsonb);
end $$;

revoke all on function public.get_production_daily_labor_options(uuid) from public,anon,authenticated;

grant execute on function public.get_production_daily_labor_options(uuid) to authenticated;

create function public.link_production_daily_labor(target_order uuid,target_shift uuid) returns jsonb language plpgsql security definer set search_path to '' as $$
declare o public.production_orders%rowtype; src record; actor uuid:=auth.uid(); a private.production_daily_labor_allocations%rowtype;
begin
 if actor is null or public.current_identity_role() not in ('owner','manager') or not private.production_action_allowed('production_complete') then raise exception using errcode='42501',message='Production labor allocation access required'; end if;
 select * into o from public.production_orders where id=target_order for update;
 if not found or o.project_id is not null or o.status not in ('released','in_progress') then raise exception 'Released stock production order required for labor allocation'; end if;
 perform 1 from public.daily_labor where id=target_shift for update;
 select * into a from private.production_daily_labor_allocations where shift_id=target_shift and released_at is null;
 if found then if a.order_id=o.id then return jsonb_build_object('amount',a.amount); end if; raise exception 'Daily labor shift already allocated to production'; end if;
 select * into src from private.production_daily_labor_candidates(o.id) where shift_id=target_shift;
 if not found then raise exception 'Approved posted unallocated daily labor shift required'; end if;
 perform 1 from public.accounting_journal_entries where id=src.journal_id for update;
 select * into src from private.production_daily_labor_candidates(o.id) where shift_id=target_shift;
 if not found then raise exception 'Approved posted unallocated daily labor shift required'; end if;
 insert into private.production_daily_labor_allocations(order_id,shift_id,journal_id,expense_account_id,amount,allocated_by) values(o.id,target_shift,src.journal_id,src.expense_account_id,src.amount,actor);
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('production_orders',o.id::text,'production_daily_labor_linked',actor,jsonb_build_object('shift_id',target_shift,'journal_id',src.journal_id,'amount',src.amount));
 return jsonb_build_object('amount',src.amount);
end $$;

revoke all on function public.link_production_daily_labor(uuid,uuid) from public,anon,authenticated;

grant execute on function public.link_production_daily_labor(uuid,uuid) to authenticated;

create function public.unlink_production_daily_labor(target_order uuid,target_shift uuid,reason text) returns jsonb language plpgsql security definer set search_path to '' as $$
declare o public.production_orders%rowtype; actor uuid:=auth.uid();
begin
 if actor is null or public.current_identity_role() not in ('owner','manager') or not private.production_action_allowed('production_complete') then raise exception using errcode='42501',message='Production labor allocation access required'; end if;
 if nullif(btrim(reason),'') is null then raise exception 'Labor unlink reason required'; end if;
 select * into o from public.production_orders where id=target_order for update;
 if not found or o.status not in ('released','in_progress') then raise exception 'Released stock production order required for labor allocation'; end if;
 update private.production_daily_labor_allocations set released_at=now(),released_by=actor,release_reason=btrim(reason) where order_id=o.id and shift_id=target_shift and released_at is null;
 if found then insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('production_orders',o.id::text,'production_daily_labor_unlinked',actor,jsonb_build_object('shift_id',target_shift,'reason',reason)); end if;
 return jsonb_build_object('ok',true);
end $$;

revoke all on function public.unlink_production_daily_labor(uuid,uuid,text) from public,anon,authenticated;

grant execute on function public.unlink_production_daily_labor(uuid,uuid,text) to authenticated;

create function private.production_linked_labor_cost(target_order uuid,posting_date date) returns numeric language plpgsql stable set search_path to '' as $$
declare n integer; valid_n integer; total numeric;
begin
 select count(*),sum(a.amount) into n,total from private.production_daily_labor_allocations a where a.order_id=target_order and a.released_at is null;
 if n=0 then return null; end if;
 select count(*) into valid_n from private.production_daily_labor_allocations a
 join public.daily_labor d on d.id=a.shift_id and d.review_status='approved' and d.project_id is null and d.actual_cost_entry_id is null and d.cost_posting_status='not_posted'
 join public.accounting_journal_entries j on j.id=a.journal_id and j.status='posted' and j.reversed_by_entry_id is null and not j.master_overridden and j.entry_date=d.work_date
 join public.accounting_source_links sl on sl.journal_entry_id=j.id and sl.source_module='daily_labor' and sl.source_event='daily_labor_accrual_posted' and sl.source_record_id=d.id::text and sl.link_status='active'
 join public.accounting_journal_lines l on l.journal_entry_id=j.id and l.source_line_id='daily_labor_expense' and l.account_id=a.expense_account_id and l.debit=a.amount and l.credit=0
 where a.order_id=target_order and a.released_at is null and date_trunc('month',d.work_date)=date_trunc('month',posting_date) and d.work_date<=posting_date;
 if n<>valid_n then raise exception 'Linked labor accrual invalid or outside completion month'; end if;
 return total;
end $$;

revoke all on function private.production_linked_labor_cost(uuid,date) from public,anon,authenticated;

create function private.release_cancelled_production_labor() returns trigger language plpgsql security definer set search_path to '' as $$
begin
 if new.status='cancelled' and old.status is distinct from new.status then update private.production_daily_labor_allocations set released_at=now(),released_by=auth.uid(),release_reason='Production order cancelled' where order_id=new.id and released_at is null; end if;return new;
end $$;

revoke all on function private.release_cancelled_production_labor() from public,anon,authenticated;

create trigger release_cancelled_production_labor after update of status on public.production_orders for each row execute function private.release_cancelled_production_labor();

create function private.guard_allocated_daily_labor() returns trigger language plpgsql security definer set search_path to '' as $$
begin
 if exists(select 1 from private.production_daily_labor_allocations where shift_id=old.id and released_at is null) then
  if tg_op='DELETE' then raise exception 'Daily labor allocated to production is protected'; end if;
  if new.review_status is distinct from old.review_status or new.project_id is distinct from old.project_id or new.actual_cost_entry_id is distinct from old.actual_cost_entry_id or new.cost_posting_status is distinct from old.cost_posting_status or new.work_date is distinct from old.work_date or new.net_amount is distinct from old.net_amount or new.deduction_amount is distinct from old.deduction_amount then raise exception 'Daily labor allocated to production is protected'; end if;
 end if;
 if tg_op='DELETE' then return old;end if;return new;
end $$;

revoke all on function private.guard_allocated_daily_labor() from public,anon,authenticated;

create trigger zz_guard_allocated_daily_labor before update or delete on public.daily_labor for each row execute function private.guard_allocated_daily_labor();

create function private.guard_allocated_daily_labor_journal() returns trigger language plpgsql security definer set search_path to '' as $$
declare old_j uuid;new_j uuid;
begin
 if tg_table_name='accounting_journal_entries' then
  old_j:=old.id;
  if exists(select 1 from private.production_daily_labor_allocations where journal_id=old_j and released_at is null) then raise exception 'Daily labor accrual allocated to production is protected'; end if;
 else
  if tg_op<>'INSERT' then old_j:=old.journal_entry_id; end if;
  if tg_op<>'DELETE' then new_j:=new.journal_entry_id;end if;
  if exists(select 1 from private.production_daily_labor_allocations where journal_id in (old_j,new_j) and released_at is null) then raise exception 'Daily labor accrual allocated to production is protected';end if;
 end if;
 if tg_op='DELETE' then return old;end if;return new;
end $$;

revoke all on function private.guard_allocated_daily_labor_journal() from public,anon,authenticated;

create trigger guard_allocated_daily_labor_entry before update or delete on public.accounting_journal_entries for each row execute function private.guard_allocated_daily_labor_journal();

create trigger guard_allocated_daily_labor_lines before insert or update or delete on public.accounting_journal_lines for each row execute function private.guard_allocated_daily_labor_journal();

create trigger guard_allocated_daily_labor_source before update or delete on public.accounting_source_links for each row execute function private.guard_allocated_daily_labor_journal();

CREATE OR REPLACE FUNCTION private.align_production_receipt_with_quality()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  order_row public.production_orders%rowtype;
  accepted_output numeric;
  actual_material_cost numeric:=0;
  total_output_cost numeric:=0;
  actual_labor numeric;
  effective_labor numeric;
begin
  if new.movement_type<>'production_receipt' then return new; end if;
  if new.production_order_id is null then raise exception using errcode='23514',message='Production receipt requires an order'; end if;

  select * into order_row from public.production_orders where id=new.production_order_id for update;
  if not found then raise exception using errcode='23503',message='Production order not found'; end if;

  select operation.accepted_quantity into accepted_output
  from public.production_order_operations operation
  where operation.production_order_id=new.production_order_id
    and operation.status='completed' and operation.quality_status='approved'
  order by operation.sequence_no desc
  limit 1;

  if accepted_output is null or accepted_output<=0 or accepted_output>order_row.qty then
    raise exception using errcode='23514',message='A positive quality-approved final output is required';
  end if;

  select coalesce(sum(abs(movement.quantity_delta)*movement.unit_cost),0)
  into actual_material_cost
  from public.production_material_issues issue
  join public.production_material_requirements requirement on requirement.id=issue.requirement_id
  join public.inventory_movements movement on movement.id=issue.inventory_movement_id
  where requirement.production_order_id=new.production_order_id
    and not exists(select 1 from public.inventory_movements reversal where reversal.reversed_movement_id=movement.id);

  actual_labor:=private.production_linked_labor_cost(order_row.id,coalesce(new.posted_at::date,current_date));
  effective_labor:=coalesce(actual_labor,order_row.labor_cost,0);
  if actual_labor is not null and not private.accounting_source_event_in_scope(coalesce(new.posted_at::date,current_date)) then raise exception 'Linked labor requires active accounting scope'; end if;
  total_output_cost:=actual_material_cost+effective_labor+coalesce(order_row.overhead_cost,0);
  new.quantity_delta:=accepted_output;
  new.unit_cost:=round(total_output_cost/accepted_output,4);
  new.metadata:=coalesce(new.metadata,'{}'::jsonb)||jsonb_build_object(
    'planned_quantity',order_row.qty,
    'quality_accepted_quantity',accepted_output,
    'quality_rejected_quantity',order_row.qty-accepted_output,
    'capitalized_total_cost',total_output_cost,
    'actual_daily_labor_cost',actual_labor,
    'effective_labor_cost',effective_labor,
    'cost_basis','actual_material_plus_order_labor_overhead'
  );
  return new;
end
$function$;

CREATE OR REPLACE FUNCTION private.apply_production_output_loss()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare o public.production_orders%rowtype; q public.production_order_operations%rowtype; pct numeric; split jsonb; total numeric; accepted numeric; wip_total numeric; wip_account uuid;
begin
 if new.movement_type<>'production_receipt' then return new; end if;
 select * into o from public.production_orders where id=new.production_order_id;
 if o.project_id is not null then return new; end if;
 accepted:=new.quantity_delta;
 select * into q from public.production_order_operations where production_order_id=o.id and status='completed' and quality_status='approved' order by sequence_no desc limit 1;
 if accepted<o.qty then
   if q.rejected_quantity is distinct from o.qty-accepted or coalesce(q.rework_quantity,0)<>0 then raise exception 'Reconcile final rejected and rework quantities before costing'; end if;
   select normal_loss_pct into pct from private.production_loss_policies where order_id=o.id;
   if not found then raise exception 'Approve normal output loss policy before releasing production order'; end if;
   if not private.accounting_source_event_in_scope(coalesce(new.posted_at::date,current_date)) then raise exception 'Production loss requires accounting posting scope'; end if;
 else
   select normal_loss_pct into pct from private.production_loss_policies where order_id=o.id;
   pct:=coalesce(pct,0);
 end if;
 total:=round((new.metadata->>'capitalized_total_cost')::numeric,2);
 if accepted<o.qty then
   wip_account:=private.accounting_resolve_mapping('production_wip','global','');
   select coalesce(sum(l.debit-l.credit),0) into wip_total from public.production_material_issues i join public.production_material_requirements r on r.id=i.requirement_id join public.accounting_source_links sl on sl.source_module='production' and sl.source_event='production_material_issue_posted' and sl.source_record_id=i.id::text and sl.link_status='active' join public.accounting_journal_entries j on j.id=sl.journal_entry_id and j.status='posted' join public.accounting_journal_lines l on l.journal_entry_id=j.id and l.account_id=wip_account where r.production_order_id=o.id;
   if abs(wip_total+round(coalesce((new.metadata->>'effective_labor_cost')::numeric,o.labor_cost,0),2)+round(coalesce(o.overhead_cost,0),2)-total)>0.02 then raise exception 'Production WIP does not reconcile to manufacturing cost'; end if;
 end if;
 split:=private.production_loss_split(o.qty,accepted,pct,total);
 new.unit_cost:=round((split->>'capitalized_total_cost')::numeric/accepted,4);
 new.metadata:=new.metadata||split||jsonb_build_object('cost_basis','quality_output_loss_split_v1');
 return new;
end $function$;

CREATE OR REPLACE FUNCTION private.accounting_production_receipt_gl_trigger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid:=coalesce(auth.uid(),new.posted_by);
  production_order public.production_orders%rowtype;
  event_date date:=coalesce(new.posted_at::date,current_date);
  wip_account uuid;
  inventory_account uuid;
  labor_clearing_account uuid;
  overhead_clearing_account uuid;
  variance_account uuid;
  waste_account uuid;
  abnormal_loss_base numeric(18,2);
  labor_base numeric(18,2);
  overhead_base numeric(18,2);
  absorption_base numeric(18,2);
  material_wip_base numeric(18,2);
  expected_wip_base numeric(18,2);
  receipt_base numeric(18,2);
  variance_base numeric(18,2);
  reference_value text;
  absorption_lines jsonb:='[]'::jsonb;
  completion_lines jsonb:='[]'::jsonb;
begin
  if new.movement_type<>'production_receipt'
     or new.production_order_id is null then
    return new;
  end if;

  if not private.accounting_source_event_in_scope(event_date) then
    return new;
  end if;

  select * into production_order
  from public.production_orders
  where id=new.production_order_id;

  if not found then
    raise exception using errcode='23503',message='Production order was not found for finished-goods receipt';
  end if;

  wip_account:=private.accounting_resolve_mapping('production_wip','global','');
  inventory_account:=private.accounting_resolve_mapping('inventory','global','');

  labor_base:=round(coalesce((new.metadata->>'effective_labor_cost')::numeric,production_order.labor_cost,0),2);
  overhead_base:=round(coalesce(production_order.overhead_cost,0),2);

  if labor_base<0 or overhead_base<0 then
    raise exception using errcode='23514',message='Negative production labor or overhead cost is not allowed';
  end if;

  absorption_base:=labor_base+overhead_base;

  select coalesce(sum(line.debit-line.credit),0)::numeric(18,2)
  into material_wip_base
  from public.production_material_issues issue
  join public.production_material_requirements requirement
    on requirement.id=issue.requirement_id
  join public.accounting_source_links source_link
    on lower(btrim(source_link.source_module))='production'
   and lower(btrim(source_link.source_event))='production_material_issue_posted'
   and source_link.source_record_id=issue.id::text
   and source_link.source_line_id is null
   and source_link.source_revision=1
   and source_link.link_status='active'
  join public.accounting_journal_entries journal
    on journal.id=source_link.journal_entry_id
   and journal.status='posted'
  join public.accounting_journal_lines line
    on line.journal_entry_id=journal.id
   and line.account_id=wip_account
  where requirement.production_order_id=new.production_order_id;

  expected_wip_base:=round(material_wip_base+absorption_base,2);
  receipt_base:=round(abs(coalesce(new.quantity_delta,0))*coalesce(new.unit_cost,0),2);

  if material_wip_base<0 or expected_wip_base<0 then
    raise exception using errcode='23514',message='Production WIP balance cannot be negative at completion';
  end if;
  if receipt_base<=0 then
    raise exception using errcode='23514',message='Positive finished-goods receipt value is required for accounting posting';
  end if;

  reference_value:=coalesce(
    new.movement_number,
    'production_receipt:'||new.id::text
  );

  if absorption_base>0 then
    absorption_lines:=jsonb_build_array(
      jsonb_build_object(
        'account_id',wip_account,
        'debit',absorption_base,
        'credit',0,
        'description','تحميل عمالة وتكاليف غير مباشرة على الإنتاج تحت التشغيل',
        'project_id',production_order.project_id,
        'source_line_id','production_wip_absorption',
        'reference',reference_value
      )
    );

    if labor_base>0 and new.metadata->>'actual_daily_labor_cost' is not null then
      select absorption_lines||coalesce(jsonb_agg(jsonb_build_object('account_id',a.expense_account_id,'debit',0,'credit',a.amount,'description','تحميل استحقاق عمالة يومية فعلي على الإنتاج','source_line_id','labor_clearing','reference',reference_value||':'||a.shift_id::text) order by a.shift_id),'[]'::jsonb)
      into absorption_lines from private.production_daily_labor_allocations a where a.order_id=production_order.id and a.released_at is null;
    elsif labor_base>0 then
      labor_clearing_account:=private.accounting_resolve_mapping(
        'production_labor_clearing','global',''
      );
      absorption_lines:=absorption_lines||jsonb_build_array(jsonb_build_object(
        'account_id',labor_clearing_account,
        'debit',0,
        'credit',labor_base,
        'description','مقاصة عمالة الإنتاج',
        'project_id',production_order.project_id,
        'source_line_id','labor_clearing',
        'reference',reference_value
      ));
    end if;

    if overhead_base>0 then
      overhead_clearing_account:=private.accounting_resolve_mapping(
        'production_overhead_clearing','global',''
      );
      absorption_lines:=absorption_lines||jsonb_build_array(jsonb_build_object(
        'account_id',overhead_clearing_account,
        'debit',0,
        'credit',overhead_base,
        'description','مقاصة التكاليف غير المباشرة للإنتاج',
        'project_id',production_order.project_id,
        'source_line_id','overhead_clearing',
        'reference',reference_value
      ));
    end if;

    perform private.accounting_post_source_journal(
      'production',
      'production_labor_overhead_absorbed',
      new.id::text,
      event_date,
      'تحميل تكاليف الإنتاج — '||new.production_order_id::text,
      reference_value,
      production_order.project_id,
      absorption_lines,
      actor
    );
  end if;

  abnormal_loss_base:=coalesce((new.metadata->>'abnormal_loss_cost')::numeric,0);
  if abnormal_loss_base<0 or abnormal_loss_base>expected_wip_base then raise exception 'Invalid abnormal loss cost'; end if;
  variance_base:=round(receipt_base+abnormal_loss_base-expected_wip_base,2);

  completion_lines:=jsonb_build_array(jsonb_build_object(
    'account_id',inventory_account,
    'debit',receipt_base,
    'credit',0,
    'description','استلام منتج تام من الإنتاج',
    'project_id',production_order.project_id,
    'source_line_id','finished_goods_inventory',
    'reference',reference_value
  ));

  if expected_wip_base>0 then
    completion_lines:=completion_lines||jsonb_build_array(jsonb_build_object(
      'account_id',wip_account,
      'debit',0,
      'credit',expected_wip_base,
      'description','إقفال الإنتاج تحت التشغيل',
      'project_id',production_order.project_id,
      'source_line_id','production_wip_close',
      'reference',reference_value
    ));
  end if;

  if abnormal_loss_base>0 then
    waste_account:=private.accounting_resolve_mapping('production_abnormal_loss','global','');
    completion_lines:=completion_lines||jsonb_build_array(jsonb_build_object('account_id',waste_account,'debit',abnormal_loss_base,'credit',0,'description','خسائر الهالك غير الطبيعي للإنتاج','project_id',production_order.project_id,'source_line_id','production_abnormal_loss','reference',reference_value));
  end if;
  if variance_base<>0 then
    variance_account:=private.accounting_resolve_mapping(
      'production_cost_variance','global',''
    );
    completion_lines:=completion_lines||jsonb_build_array(jsonb_build_object(
      'account_id',variance_account,
      'debit',case when variance_base<0 then abs(variance_base) else 0 end,
      'credit',case when variance_base>0 then variance_base else 0 end,
      'description','فرق إقفال تكلفة الإنتاج',
      'project_id',production_order.project_id,
      'source_line_id','production_cost_variance',
      'reference',reference_value
    ));
  end if;

  perform private.accounting_post_source_journal(
    'production',
    'production_completion_posted',
    new.id::text,
    event_date,
    'إتمام إنتاج — '||new.production_order_id::text,
    reference_value,
    production_order.project_id,
    completion_lines,
    actor
  );

  return new;
end
$function$;

CREATE OR REPLACE FUNCTION private.production_cost_sheet_data(target_order uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
declare
  o public.production_orders%rowtype;
  snapshot jsonb;
  baseline_source text;
  baseline_at timestamptz;
  materials numeric;
  material_value numeric;
  receipts_qty numeric;
  receipts_value numeric;
  issues jsonb;
  receipts jsonb;
  gl jsonb;
  planned_total numeric;
begin
  select * into o from public.production_orders where id=target_order;
  if not found then raise exception using errcode='P0002',message='Production order not found'; end if;
  select a.new_data,a.created_at into snapshot,baseline_at
  from public.audit_log a
  where a.table_name='production_orders' and a.record_id=o.id::text
    and a.action='production_order_released'
    and a.new_data ?& array['materials_cost','labor_cost','overhead_cost','total_cost','qty']
  order by a.created_at,a.id limit 1;
  if snapshot is not null then baseline_source:='release_audit';
  elsif o.status in ('draft','planned') then
    snapshot:=to_jsonb(o);baseline_source:='provisional';
  else baseline_source:='unavailable'; end if;
  planned_total:=(snapshot->>'total_cost')::numeric;
  select coalesce(sum(abs(m.quantity_delta)*m.unit_cost),0),
    coalesce(sum(abs(m.value_delta)),0),
    coalesce(jsonb_agg(jsonb_build_object('movement',m.movement_number,'item',it.name,'quantity',abs(m.quantity_delta),'unit_cost',m.unit_cost,'value',abs(m.value_delta)) order by m.posted_at,m.id),'[]'::jsonb)
  into materials,material_value,issues
  from public.production_material_requirements r
  join public.production_material_issues i on i.requirement_id=r.id
  join public.inventory_movements m on m.id=i.inventory_movement_id
  join public.inventory_items it on it.id=m.inventory_item_id
  where r.production_order_id=o.id
    and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id);
  select coalesce(sum(m.quantity_delta),0),coalesce(sum(m.value_delta),0),
    coalesce(jsonb_agg(jsonb_build_object('movement',m.movement_number,'quantity',m.quantity_delta,'unit_cost',m.unit_cost,'value',m.value_delta) order by m.posted_at,m.id),'[]'::jsonb)
  into receipts_qty,receipts_value,receipts
  from public.inventory_movements m where m.production_order_id=o.id and m.movement_type='production_receipt'
    and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id);
  with sources as (
    select i.id::text id,'production_material_issue_posted' event from public.production_material_issues i
    join public.production_material_requirements r on r.id=i.requirement_id
    where r.production_order_id=o.id and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=i.inventory_movement_id)
    union all
    select m.id::text,v.event from public.inventory_movements m
    cross join (values ('production_labor_overhead_absorbed'),('production_completion_posted')) v(event)
    where m.production_order_id=o.id and m.movement_type='production_receipt'
      and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id)
  ), journals as (
    select distinct j.id,j.entry_number,j.source_event from sources s
    join public.accounting_source_links sl on sl.source_module='production' and sl.source_event=s.event
      and sl.source_record_id=s.id and sl.link_status='active'
    join public.accounting_journal_entries j on j.id=sl.journal_entry_id and j.status='posted'
  ), amounts as (
    select count(distinct j.id) journal_count,
      sum(l.debit-l.credit) filter(where l.source_line_id='production_wip') material_wip,
      sum(l.debit-l.credit) filter(where l.source_line_id in ('production_wip','production_wip_absorption','production_wip_close')) net_wip,
      sum(l.credit-l.debit) filter(where l.source_line_id='labor_clearing') labor_absorbed,
      sum(l.credit-l.debit) filter(where l.source_line_id='overhead_clearing') overhead_absorbed,
      sum(l.debit-l.credit) filter(where l.source_line_id='finished_goods_inventory') fg,
      sum(l.debit-l.credit) filter(where l.source_line_id='production_abnormal_loss') abnormal_loss,
      sum(l.debit-l.credit) filter(where l.source_line_id='production_cost_variance') posting_variance
    from journals j join public.accounting_journal_lines l on l.journal_entry_id=j.id
  )
  select to_jsonb(amounts)||jsonb_build_object('journals',coalesce((select jsonb_agg(jsonb_build_object('number',entry_number,'event',source_event) order by entry_number) from journals),'[]'::jsonb)) into gl from amounts;
  return jsonb_build_object('order_id',o.id,'status',o.status,'baseline_source',baseline_source,'baseline_at',baseline_at,
    'planned',case when snapshot is null then null else jsonb_build_object('materials',(snapshot->>'materials_cost')::numeric,'labor',(snapshot->>'labor_cost')::numeric,'overhead',(snapshot->>'overhead_cost')::numeric,'total',planned_total,'quantity',(snapshot->>'qty')::numeric) end,
    'material_actual',round(materials,2),'material_inventory_value',material_value,
    'actual_labor_linked',(select sum(a.amount) from private.production_daily_labor_allocations a where a.order_id=o.id and a.released_at is null),
    'labor_sources',coalesce((select jsonb_agg(jsonb_build_object('shift_id',a.shift_id,'worker_name',d.worker_name,'work_date',d.work_date,'amount',a.amount,'journal',j.entry_number) order by d.work_date,a.shift_id) from private.production_daily_labor_allocations a join public.daily_labor d on d.id=a.shift_id join public.accounting_journal_entries j on j.id=a.journal_id where a.order_id=o.id and a.released_at is null),'[]'::jsonb),
    'labor_estimated_current',o.labor_cost,'overhead_estimated_current',o.overhead_cost,
    'output_quantity',receipts_qty,'output_value',receipts_value,
    'output_unit_cost',case when receipts_qty>0 then round(receipts_value/receipts_qty,4) end,
    'loaded_total',case when o.status='completed' and receipts_qty>0 then receipts_value end,
    'loaded_variance',case when o.status='completed' and receipts_qty>0 and baseline_source='release_audit' then round(receipts_value+coalesce((select sum((m.metadata->>'abnormal_loss_cost')::numeric) from public.inventory_movements m where m.production_order_id=o.id and m.movement_type='production_receipt' and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id)),0)-planned_total,2) end,
    'normal_loss_policy',(select normal_loss_pct from private.production_loss_policies where order_id=o.id),
    'project_mode',o.project_id is not null,
    'loss_details',(select jsonb_build_object('normal_quantity',m.metadata->'normal_loss_quantity','abnormal_quantity',m.metadata->'abnormal_loss_quantity','abnormal_cost',m.metadata->'abnormal_loss_cost','normal_pct',m.metadata->'normal_loss_pct','rejected_quantity',m.metadata->'quality_rejected_quantity') from public.inventory_movements m where m.production_order_id=o.id and m.movement_type='production_receipt' and m.metadata ? 'abnormal_loss_cost' and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id) order by m.posted_at desc limit 1),
    'material_issues',issues,'receipts',receipts,'gl',gl);
end $function$;

-- RELEASE SOURCE: docs/uat-production-labor-payment-guard-fix.sql

create or replace function private.guard_allocated_daily_labor()
returns trigger language plpgsql security definer set search_path to '' as $$
begin
 if exists(select 1 from private.production_daily_labor_allocations where shift_id=old.id and released_at is null) then
  if tg_op='DELETE' then raise exception 'Daily labor allocated to production is protected'; end if;
  -- net_amount is a stored generated column, unavailable in BEFORE UPDATE.
  -- Compare the source columns instead, preserving financial and operational immutability.
  if new.review_status is distinct from old.review_status
     or new.project_id is distinct from old.project_id
     or new.actual_cost_entry_id is distinct from old.actual_cost_entry_id
     or new.cost_posting_status is distinct from old.cost_posting_status
     or new.work_date is distinct from old.work_date
     or new.total_amount is distinct from old.total_amount
     or new.addition_amount is distinct from old.addition_amount
     or new.deduction_amount is distinct from old.deduction_amount then
    raise exception 'Daily labor allocated to production is protected';
  end if;
 end if;
 if tg_op='DELETE' then return old;end if;return new;
end $$;

revoke all on function private.guard_allocated_daily_labor() from public,anon,authenticated;

-- RELEASE SOURCE: docs/uat-production-variable-overhead.sql

insert into public.accounting_accounts(account_code,name_ar,name_en,parent_id,account_type,normal_balance,is_posting,is_active,description)
select '6.15','تكاليف صناعية متغيرة فعلية','Actual variable manufacturing overhead',id,'expense','debit',true,true,'مصروف صناعي متغير مؤهل للتوزيع على أوامر إنتاج المخزون حسب ساعات استخدام فعلية موثقة' from public.accounting_accounts where account_code='6';

create table private.production_overhead_pools(
 expense_id uuid primary key references public.expenses(id), journal_id uuid not null unique references public.accounting_journal_entries(id), expense_account_id uuid not null references public.accounting_accounts(id),
 original_amount numeric(18,2) not null check(original_amount>0), total_hours numeric(14,4) not null check(total_hours>0),
 basis text not null check(basis in ('machine_hours','labor_hours')),basis_note text not null check(btrim(basis_note)<>''),approved_by uuid not null,approved_at timestamptz not null default now()
);

create table private.production_overhead_allocations(
 id uuid primary key default gen_random_uuid(),order_id uuid not null references public.production_orders(id),expense_id uuid not null references private.production_overhead_pools(expense_id),
 expense_account_id uuid not null references public.accounting_accounts(id), hours numeric(14,4) not null check(hours>0),amount numeric(18,2) not null check(amount>0),allocated_by uuid not null,allocated_at timestamptz not null default now(),
 released_at timestamptz,released_by uuid,release_reason text
);

create unique index production_overhead_one_active_per_order_source on private.production_overhead_allocations(order_id,expense_id) where released_at is null;

create index production_overhead_by_expense on private.production_overhead_allocations(expense_id) where released_at is null;

alter table private.production_overhead_pools enable row level security;

alter table private.production_overhead_allocations enable row level security;

revoke all on private.production_overhead_pools,private.production_overhead_allocations from public,anon,authenticated;

create function private.production_overhead_sources(target_order uuid)
returns table(expense_id uuid,journal_id uuid,journal_number text,expense_account_id uuid,original_amount numeric,expense_date date,notes text,total_hours numeric,basis text,basis_note text,remaining_hours numeric,remaining_amount numeric)
language sql stable set search_path to '' as $$
 select e.id,j.id,j.entry_number,l.account_id,l.debit,e.expense_date,e.notes,p.total_hours,p.basis,p.basis_note,
 p.total_hours-coalesce(used.hours,0),l.debit-coalesce(used.amount,0)
 from public.production_orders o join public.expenses e on date_trunc('month',e.expense_date)=date_trunc('month',current_date) and e.expense_date<=current_date
 join public.accounting_source_links sl on sl.source_module='expenses' and sl.source_event='expense_posted' and sl.source_record_id=e.id::text and sl.link_status='active' and sl.source_line_id is null
 join public.accounting_journal_entries j on j.id=sl.journal_entry_id and j.status='posted' and j.reversed_by_entry_id is null and not j.master_overridden and j.project_id is null and j.entry_date=e.expense_date
 join public.accounting_journal_lines l on l.journal_entry_id=j.id and l.source_line_id='expense' and l.project_id is null and l.credit=0 and l.debit>0 and l.debit=e.net_amount
 join public.accounting_accounts ac on ac.id=l.account_id and ac.account_code='6.15' and ac.is_active and ac.is_posting and ac.account_type='expense'
 left join private.production_overhead_pools p on p.expense_id=e.id
 left join lateral(select sum(a.hours) hours,sum(a.amount) amount from private.production_overhead_allocations a where a.expense_id=e.id and a.released_at is null) used on true
 where o.id=target_order and o.project_id is null and o.status in ('released','in_progress') and e.project_id is null and e.cancelled_at is null and e.actual_cost_entry_id is null and e.cost_posting_status='not_posted' and e.expense_account_id=l.account_id
 and (p.expense_id is null or (p.journal_id=j.id and p.original_amount=l.debit and p.expense_account_id=l.account_id))
 and not exists(select 1 from public.expense_project_allocations a where a.expense_id=e.id)
 and not exists(select 1 from public.project_actual_cost_entries c where c.source_id=e.id and c.source_type in ('approved_expense','approved_expense_allocation') and c.status not in ('rejected','reversed'))
 and not exists(select 1 from private.production_overhead_allocations a where a.expense_id=e.id and a.order_id=o.id and a.released_at is null)
 and (p.total_hours is null or p.total_hours>coalesce(used.hours,0)) and l.debit>coalesce(used.amount,0)
$$;

revoke all on function private.production_overhead_sources(uuid) from public,anon,authenticated;

create function public.get_production_overhead_options(target_order uuid) returns jsonb language plpgsql stable security definer set search_path to '' as $$
begin
 if auth.uid() is null or not coalesce(public.is_current_profile_active(),false) or coalesce(public.current_identity_role(),'') not in ('owner','manager') or not coalesce(private.production_action_allowed('production_complete'),false) then raise exception using errcode='42501',message='Production overhead allocation access required';end if;
 return coalesce((select jsonb_agg(to_jsonb(s) order by s.expense_date,s.journal_number) from private.production_overhead_sources(target_order) s),'[]'::jsonb);
end $$;

revoke all on function public.get_production_overhead_options(uuid) from public,anon,authenticated;

grant execute on function public.get_production_overhead_options(uuid) to authenticated;

create function public.link_production_overhead(target_order uuid,target_expense uuid,allocation_basis text,pool_hours numeric,order_hours numeric,approval_note text) returns jsonb language plpgsql security definer set search_path to '' as $$
declare o public.production_orders%rowtype;src record;p private.production_overhead_pools%rowtype;existing private.production_overhead_allocations%rowtype;actor uuid:=auth.uid();used_hours numeric;used_amount numeric;v_amount numeric;
begin
 if actor is null or not coalesce(public.is_current_profile_active(),false) or coalesce(public.current_identity_role(),'') not in ('owner','manager') or not coalesce(private.production_action_allowed('production_complete'),false) then raise exception using errcode='42501',message='Production overhead allocation access required';end if;
 if allocation_basis is null or allocation_basis not in ('machine_hours','labor_hours') or pool_hours is null or order_hours is null or pool_hours::text in ('NaN','Infinity','-Infinity') or order_hours::text in ('NaN','Infinity','-Infinity') or pool_hours<=0 or order_hours<=0 or pool_hours>=10000000000 or order_hours>pool_hours or pool_hours<>round(pool_hours,4) or order_hours<>round(order_hours,4) or nullif(btrim(approval_note),'') is null then raise exception 'Valid overhead usage basis and documented hours required';end if;
 select * into o from public.production_orders where id=target_order for update;
 if not found or o.project_id is not null or o.status not in ('released','in_progress') then raise exception 'Released stock production order required for overhead allocation';end if;
 perform 1 from public.expenses where id=target_expense for update;
 select * into existing from private.production_overhead_allocations where order_id=o.id and expense_id=target_expense and released_at is null;
 if found then
  if existing.hours=order_hours and exists(select 1 from private.production_overhead_pools x where x.expense_id=target_expense and x.basis=allocation_basis and x.total_hours=pool_hours) then return jsonb_build_object('amount',existing.amount,'idempotent',true);end if;
  raise exception 'Overhead source already allocated to this order; unlink first';
 end if;
 select * into src from private.production_overhead_sources(o.id) s where s.expense_id=target_expense;
 if not found then raise exception 'Eligible unallocated production overhead expense required';end if;
 perform 1 from public.accounting_journal_entries where id=src.journal_id for update;
 select * into src from private.production_overhead_sources(o.id) s where s.expense_id=target_expense;
 if not found then raise exception 'Eligible unallocated production overhead expense required';end if;
 insert into private.production_overhead_pools(expense_id,journal_id,expense_account_id,original_amount,total_hours,basis,basis_note,approved_by) values(target_expense,src.journal_id,src.expense_account_id,src.original_amount,pool_hours,allocation_basis,btrim(approval_note),actor) on conflict(expense_id) do nothing;
 select * into p from private.production_overhead_pools where expense_id=target_expense for update;
 if p.total_hours<>pool_hours or p.basis<>allocation_basis then raise exception 'Overhead pool approved basis and total hours cannot change';end if;
 select coalesce(sum(hours),0),coalesce(sum(amount),0) into used_hours,used_amount from private.production_overhead_allocations where expense_id=target_expense and released_at is null;
 if order_hours>p.total_hours-used_hours then raise exception 'Overhead allocation exceeds remaining usage hours';end if;
 v_amount:=case when order_hours=p.total_hours-used_hours then p.original_amount-used_amount else trunc(p.original_amount*order_hours/p.total_hours,2) end;
 if v_amount<=0 or v_amount>p.original_amount-used_amount then raise exception 'Overhead allocation exceeds available expense amount or rounds to zero';end if;
 insert into private.production_overhead_allocations(order_id,expense_id,expense_account_id,hours,amount,allocated_by) values(o.id,target_expense,p.expense_account_id,order_hours,v_amount,actor);
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('production_orders',o.id::text,'production_overhead_linked',actor,jsonb_build_object('expense_id',target_expense,'hours',order_hours,'total_hours',pool_hours,'basis',allocation_basis,'basis_note',approval_note,'amount',v_amount));
 return jsonb_build_object('amount',v_amount);
end $$;

revoke all on function public.link_production_overhead(uuid,uuid,text,numeric,numeric,text) from public,anon,authenticated;

grant execute on function public.link_production_overhead(uuid,uuid,text,numeric,numeric,text) to authenticated;

create function public.unlink_production_overhead(target_order uuid,target_expense uuid,reason text) returns jsonb language plpgsql security definer set search_path to '' as $$
declare o public.production_orders%rowtype;actor uuid:=auth.uid();
begin
 if actor is null or not coalesce(public.is_current_profile_active(),false) or coalesce(public.current_identity_role(),'') not in ('owner','manager') or not coalesce(private.production_action_allowed('production_complete'),false) then raise exception using errcode='42501',message='Production overhead allocation access required';end if;
 if nullif(btrim(reason),'') is null then raise exception 'Overhead unlink reason required';end if;
 select * into o from public.production_orders where id=target_order for update;
 if not found or o.status not in ('released','in_progress') then raise exception 'Released stock production order required for overhead allocation';end if;
 perform 1 from public.expenses where id=target_expense for update;
 update private.production_overhead_allocations set released_at=now(),released_by=actor,release_reason=btrim(reason) where order_id=o.id and expense_id=target_expense and released_at is null;
 if found then insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('production_orders',o.id::text,'production_overhead_unlinked',actor,jsonb_build_object('expense_id',target_expense,'reason',reason));end if;
 return jsonb_build_object('ok',true);
end $$;

revoke all on function public.unlink_production_overhead(uuid,uuid,text) from public,anon,authenticated;

grant execute on function public.unlink_production_overhead(uuid,uuid,text) to authenticated;

create function private.production_linked_overhead_cost(target_order uuid,posting_date date) returns numeric language plpgsql stable set search_path to '' as $$
declare n integer;valid_n integer;total numeric;
begin
 select count(*),sum(amount) into n,total from private.production_overhead_allocations where order_id=target_order and released_at is null;
 if n=0 then return null;end if;
 select count(*) into valid_n from private.production_overhead_allocations a join private.production_overhead_pools p on p.expense_id=a.expense_id
 join public.expenses e on e.id=p.expense_id and e.cancelled_at is null and e.project_id is null and e.actual_cost_entry_id is null and e.cost_posting_status='not_posted' and e.net_amount=p.original_amount
 join public.accounting_journal_entries j on j.id=p.journal_id and j.status='posted' and j.reversed_by_entry_id is null and not j.master_overridden and j.entry_date=e.expense_date
 join public.accounting_source_links sl on sl.journal_entry_id=j.id and sl.source_module='expenses' and sl.source_event='expense_posted' and sl.source_record_id=e.id::text and sl.link_status='active' and sl.source_line_id is null
 join public.accounting_journal_lines l on l.journal_entry_id=j.id and l.source_line_id='expense' and l.account_id=a.expense_account_id and l.debit=p.original_amount and l.credit=0
 where a.order_id=target_order and a.released_at is null and date_trunc('month',e.expense_date)=date_trunc('month',posting_date) and e.expense_date<=posting_date;
 if n<>valid_n then raise exception 'Linked overhead source invalid or outside completion month';end if;
 return total;
end $$;

revoke all on function private.production_linked_overhead_cost(uuid,date) from public,anon,authenticated;

create function private.release_cancelled_production_overhead() returns trigger language plpgsql security definer set search_path to '' as $$
begin
 if new.status='cancelled' and old.status is distinct from new.status then update private.production_overhead_allocations set released_at=now(),released_by=auth.uid(),release_reason='Production order cancelled' where order_id=new.id and released_at is null;end if;return new;
end $$;

revoke all on function private.release_cancelled_production_overhead() from public,anon,authenticated;

create trigger release_cancelled_production_overhead after update of status on public.production_orders for each row execute function private.release_cancelled_production_overhead();

create function private.guard_production_overhead_expense() returns trigger language plpgsql security definer set search_path to '' as $$
declare dedicated boolean;
begin
 if tg_op<>'DELETE' then
  select exists(select 1 from public.accounting_accounts where id=new.expense_account_id and account_code='6.15') into dedicated;
  if dedicated and (new.project_id is not null or new.actual_cost_entry_id is not null or new.cost_posting_status not in ('not_posted','reversed')) then raise exception 'Production overhead expenses cannot be allocated to projects';end if;
 end if;
 if tg_op<>'INSERT' and exists(select 1 from private.production_overhead_allocations where expense_id=old.id and released_at is null) then raise exception 'Production overhead allocated expense is protected';end if;
 if tg_op='DELETE' then return old;end if;return new;
end $$;

revoke all on function private.guard_production_overhead_expense() from public,anon,authenticated;

create trigger guard_production_overhead_expense before insert or update or delete on public.expenses for each row execute function private.guard_production_overhead_expense();

create function private.guard_production_overhead_project_allocation() returns trigger language plpgsql security definer set search_path to '' as $$
begin
 if exists(select 1 from public.expenses e join public.accounting_accounts a on a.id=e.expense_account_id and a.account_code='6.15' where e.id=new.expense_id) then raise exception 'Production overhead expenses cannot be allocated to projects';end if;return new;
end $$;

revoke all on function private.guard_production_overhead_project_allocation() from public,anon,authenticated;

create trigger guard_production_overhead_project_allocation before insert or update on public.expense_project_allocations for each row execute function private.guard_production_overhead_project_allocation();

create function private.guard_production_overhead_journal() returns trigger language plpgsql security definer set search_path to '' as $$
declare old_j uuid;new_j uuid;
begin
 if tg_table_name='accounting_journal_entries' then old_j:=old.id;
 else
  if tg_op<>'INSERT' then old_j:=old.journal_entry_id;end if;
  if tg_op<>'DELETE' then new_j:=new.journal_entry_id;end if;
 end if;
 if exists(select 1 from private.production_overhead_pools p join private.production_overhead_allocations a on a.expense_id=p.expense_id and a.released_at is null where p.journal_id in (old_j,new_j)) then raise exception 'Production overhead allocated journal is protected';end if;
 if tg_op='DELETE' then return old;end if;return new;
end $$;

revoke all on function private.guard_production_overhead_journal() from public,anon,authenticated;

create trigger guard_production_overhead_entry before update or delete on public.accounting_journal_entries for each row execute function private.guard_production_overhead_journal();

create trigger guard_production_overhead_lines before insert or update or delete on public.accounting_journal_lines for each row execute function private.guard_production_overhead_journal();

create trigger guard_production_overhead_source before insert or update or delete on public.accounting_source_links for each row execute function private.guard_production_overhead_journal();

CREATE OR REPLACE FUNCTION private.align_production_receipt_with_quality()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  order_row public.production_orders%rowtype;
  accepted_output numeric;
  actual_material_cost numeric:=0;
  total_output_cost numeric:=0;
  actual_labor numeric;
  effective_labor numeric;
  actual_overhead numeric;
  effective_overhead numeric;
begin
  if new.movement_type<>'production_receipt' then return new; end if;
  if new.production_order_id is null then raise exception using errcode='23514',message='Production receipt requires an order'; end if;

  select * into order_row from public.production_orders where id=new.production_order_id for update;
  if not found then raise exception using errcode='23503',message='Production order not found'; end if;

  select operation.accepted_quantity into accepted_output
  from public.production_order_operations operation
  where operation.production_order_id=new.production_order_id
    and operation.status='completed' and operation.quality_status='approved'
  order by operation.sequence_no desc
  limit 1;

  if accepted_output is null or accepted_output<=0 or accepted_output>order_row.qty then
    raise exception using errcode='23514',message='A positive quality-approved final output is required';
  end if;

  select coalesce(sum(abs(movement.quantity_delta)*movement.unit_cost),0)
  into actual_material_cost
  from public.production_material_issues issue
  join public.production_material_requirements requirement on requirement.id=issue.requirement_id
  join public.inventory_movements movement on movement.id=issue.inventory_movement_id
  where requirement.production_order_id=new.production_order_id
    and not exists(select 1 from public.inventory_movements reversal where reversal.reversed_movement_id=movement.id);

  actual_labor:=private.production_linked_labor_cost(order_row.id,coalesce(new.posted_at::date,current_date));
  effective_labor:=coalesce(actual_labor,order_row.labor_cost,0);
  if actual_labor is not null and not private.accounting_source_event_in_scope(coalesce(new.posted_at::date,current_date)) then raise exception 'Linked labor requires active accounting scope'; end if;
  actual_overhead:=private.production_linked_overhead_cost(order_row.id,coalesce(new.posted_at::date,current_date));
  effective_overhead:=coalesce(actual_overhead,order_row.overhead_cost,0);
  if actual_overhead is not null and not private.accounting_source_event_in_scope(coalesce(new.posted_at::date,current_date)) then raise exception 'Linked overhead requires active accounting scope'; end if;
  total_output_cost:=actual_material_cost+effective_labor+effective_overhead;
  new.quantity_delta:=accepted_output;
  new.unit_cost:=round(total_output_cost/accepted_output,4);
  new.metadata:=coalesce(new.metadata,'{}'::jsonb)||jsonb_build_object(
    'planned_quantity',order_row.qty,
    'quality_accepted_quantity',accepted_output,
    'quality_rejected_quantity',order_row.qty-accepted_output,
    'capitalized_total_cost',total_output_cost,
    'actual_daily_labor_cost',actual_labor,
    'effective_labor_cost',effective_labor,
    'actual_variable_overhead_cost',actual_overhead,
    'effective_overhead_cost',effective_overhead,
    'cost_basis','actual_material_plus_order_labor_overhead'
  );
  return new;
end
$function$;

CREATE OR REPLACE FUNCTION private.apply_production_output_loss()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare o public.production_orders%rowtype; q public.production_order_operations%rowtype; pct numeric; split jsonb; total numeric; accepted numeric; wip_total numeric; wip_account uuid;
begin
 if new.movement_type<>'production_receipt' then return new; end if;
 select * into o from public.production_orders where id=new.production_order_id;
 if o.project_id is not null then return new; end if;
 accepted:=new.quantity_delta;
 select * into q from public.production_order_operations where production_order_id=o.id and status='completed' and quality_status='approved' order by sequence_no desc limit 1;
 if accepted<o.qty then
   if q.rejected_quantity is distinct from o.qty-accepted or coalesce(q.rework_quantity,0)<>0 then raise exception 'Reconcile final rejected and rework quantities before costing'; end if;
   select normal_loss_pct into pct from private.production_loss_policies where order_id=o.id;
   if not found then raise exception 'Approve normal output loss policy before releasing production order'; end if;
   if not private.accounting_source_event_in_scope(coalesce(new.posted_at::date,current_date)) then raise exception 'Production loss requires accounting posting scope'; end if;
 else
   select normal_loss_pct into pct from private.production_loss_policies where order_id=o.id;
   pct:=coalesce(pct,0);
 end if;
 total:=round((new.metadata->>'capitalized_total_cost')::numeric,2);
 if accepted<o.qty then
   wip_account:=private.accounting_resolve_mapping('production_wip','global','');
   select coalesce(sum(l.debit-l.credit),0) into wip_total from public.production_material_issues i join public.production_material_requirements r on r.id=i.requirement_id join public.accounting_source_links sl on sl.source_module='production' and sl.source_event='production_material_issue_posted' and sl.source_record_id=i.id::text and sl.link_status='active' join public.accounting_journal_entries j on j.id=sl.journal_entry_id and j.status='posted' join public.accounting_journal_lines l on l.journal_entry_id=j.id and l.account_id=wip_account where r.production_order_id=o.id;
   if abs(wip_total+round(coalesce((new.metadata->>'effective_labor_cost')::numeric,o.labor_cost,0),2)+round(coalesce((new.metadata->>'effective_overhead_cost')::numeric,o.overhead_cost,0),2)-total)>0.02 then raise exception 'Production WIP does not reconcile to manufacturing cost'; end if;
 end if;
 split:=private.production_loss_split(o.qty,accepted,pct,total);
 new.unit_cost:=round((split->>'capitalized_total_cost')::numeric/accepted,4);
 new.metadata:=new.metadata||split||jsonb_build_object('cost_basis','quality_output_loss_split_v1');
 return new;
end $function$;

CREATE OR REPLACE FUNCTION private.accounting_production_receipt_gl_trigger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid:=coalesce(auth.uid(),new.posted_by);
  production_order public.production_orders%rowtype;
  event_date date:=coalesce(new.posted_at::date,current_date);
  wip_account uuid;
  inventory_account uuid;
  labor_clearing_account uuid;
  overhead_clearing_account uuid;
  variance_account uuid;
  waste_account uuid;
  abnormal_loss_base numeric(18,2);
  labor_base numeric(18,2);
  overhead_base numeric(18,2);
  absorption_base numeric(18,2);
  material_wip_base numeric(18,2);
  expected_wip_base numeric(18,2);
  receipt_base numeric(18,2);
  variance_base numeric(18,2);
  reference_value text;
  absorption_lines jsonb:='[]'::jsonb;
  completion_lines jsonb:='[]'::jsonb;
begin
  if new.movement_type<>'production_receipt'
     or new.production_order_id is null then
    return new;
  end if;

  if not private.accounting_source_event_in_scope(event_date) then
    return new;
  end if;

  select * into production_order
  from public.production_orders
  where id=new.production_order_id;

  if not found then
    raise exception using errcode='23503',message='Production order was not found for finished-goods receipt';
  end if;

  wip_account:=private.accounting_resolve_mapping('production_wip','global','');
  inventory_account:=private.accounting_resolve_mapping('inventory','global','');

  labor_base:=round(coalesce((new.metadata->>'effective_labor_cost')::numeric,production_order.labor_cost,0),2);
  overhead_base:=round(coalesce((new.metadata->>'effective_overhead_cost')::numeric,production_order.overhead_cost,0),2);

  if labor_base<0 or overhead_base<0 then
    raise exception using errcode='23514',message='Negative production labor or overhead cost is not allowed';
  end if;

  absorption_base:=labor_base+overhead_base;

  select coalesce(sum(line.debit-line.credit),0)::numeric(18,2)
  into material_wip_base
  from public.production_material_issues issue
  join public.production_material_requirements requirement
    on requirement.id=issue.requirement_id
  join public.accounting_source_links source_link
    on lower(btrim(source_link.source_module))='production'
   and lower(btrim(source_link.source_event))='production_material_issue_posted'
   and source_link.source_record_id=issue.id::text
   and source_link.source_line_id is null
   and source_link.source_revision=1
   and source_link.link_status='active'
  join public.accounting_journal_entries journal
    on journal.id=source_link.journal_entry_id
   and journal.status='posted'
  join public.accounting_journal_lines line
    on line.journal_entry_id=journal.id
   and line.account_id=wip_account
  where requirement.production_order_id=new.production_order_id;

  expected_wip_base:=round(material_wip_base+absorption_base,2);
  receipt_base:=round(abs(coalesce(new.quantity_delta,0))*coalesce(new.unit_cost,0),2);

  if material_wip_base<0 or expected_wip_base<0 then
    raise exception using errcode='23514',message='Production WIP balance cannot be negative at completion';
  end if;
  if receipt_base<=0 then
    raise exception using errcode='23514',message='Positive finished-goods receipt value is required for accounting posting';
  end if;

  reference_value:=coalesce(
    new.movement_number,
    'production_receipt:'||new.id::text
  );

  if absorption_base>0 then
    absorption_lines:=jsonb_build_array(
      jsonb_build_object(
        'account_id',wip_account,
        'debit',absorption_base,
        'credit',0,
        'description','تحميل عمالة وتكاليف غير مباشرة على الإنتاج تحت التشغيل',
        'project_id',production_order.project_id,
        'source_line_id','production_wip_absorption',
        'reference',reference_value
      )
    );

    if labor_base>0 and new.metadata->>'actual_daily_labor_cost' is not null then
      select absorption_lines||coalesce(jsonb_agg(jsonb_build_object('account_id',a.expense_account_id,'debit',0,'credit',a.amount,'description','تحميل استحقاق عمالة يومية فعلي على الإنتاج','source_line_id','labor_clearing','reference',reference_value||':'||a.shift_id::text) order by a.shift_id),'[]'::jsonb)
      into absorption_lines from private.production_daily_labor_allocations a where a.order_id=production_order.id and a.released_at is null;
    elsif labor_base>0 then
      labor_clearing_account:=private.accounting_resolve_mapping(
        'production_labor_clearing','global',''
      );
      absorption_lines:=absorption_lines||jsonb_build_array(jsonb_build_object(
        'account_id',labor_clearing_account,
        'debit',0,
        'credit',labor_base,
        'description','مقاصة عمالة الإنتاج',
        'project_id',production_order.project_id,
        'source_line_id','labor_clearing',
        'reference',reference_value
      ));
    end if;

    if overhead_base>0 and new.metadata->>'actual_variable_overhead_cost' is not null then
      select absorption_lines||coalesce(jsonb_agg(jsonb_build_object('account_id',a.expense_account_id,'debit',0,'credit',a.amount,'description','تحميل التكاليف الصناعية المتغيرة الفعلية','source_line_id','overhead_clearing','reference',reference_value||':'||a.expense_id::text) order by a.expense_id),'[]'::jsonb)
      into absorption_lines from private.production_overhead_allocations a where a.order_id=production_order.id and a.released_at is null;
    elsif overhead_base>0 then
      overhead_clearing_account:=private.accounting_resolve_mapping(
        'production_overhead_clearing','global',''
      );
      absorption_lines:=absorption_lines||jsonb_build_array(jsonb_build_object(
        'account_id',overhead_clearing_account,
        'debit',0,
        'credit',overhead_base,
        'description','مقاصة التكاليف غير المباشرة للإنتاج',
        'project_id',production_order.project_id,
        'source_line_id','overhead_clearing',
        'reference',reference_value
      ));
    end if;

    perform private.accounting_post_source_journal(
      'production',
      'production_labor_overhead_absorbed',
      new.id::text,
      event_date,
      'تحميل تكاليف الإنتاج — '||new.production_order_id::text,
      reference_value,
      production_order.project_id,
      absorption_lines,
      actor
    );
  end if;

  abnormal_loss_base:=coalesce((new.metadata->>'abnormal_loss_cost')::numeric,0);
  if abnormal_loss_base<0 or abnormal_loss_base>expected_wip_base then raise exception 'Invalid abnormal loss cost'; end if;
  variance_base:=round(receipt_base+abnormal_loss_base-expected_wip_base,2);

  completion_lines:=jsonb_build_array(jsonb_build_object(
    'account_id',inventory_account,
    'debit',receipt_base,
    'credit',0,
    'description','استلام منتج تام من الإنتاج',
    'project_id',production_order.project_id,
    'source_line_id','finished_goods_inventory',
    'reference',reference_value
  ));

  if expected_wip_base>0 then
    completion_lines:=completion_lines||jsonb_build_array(jsonb_build_object(
      'account_id',wip_account,
      'debit',0,
      'credit',expected_wip_base,
      'description','إقفال الإنتاج تحت التشغيل',
      'project_id',production_order.project_id,
      'source_line_id','production_wip_close',
      'reference',reference_value
    ));
  end if;

  if abnormal_loss_base>0 then
    waste_account:=private.accounting_resolve_mapping('production_abnormal_loss','global','');
    completion_lines:=completion_lines||jsonb_build_array(jsonb_build_object('account_id',waste_account,'debit',abnormal_loss_base,'credit',0,'description','خسائر الهالك غير الطبيعي للإنتاج','project_id',production_order.project_id,'source_line_id','production_abnormal_loss','reference',reference_value));
  end if;
  if variance_base<>0 then
    variance_account:=private.accounting_resolve_mapping(
      'production_cost_variance','global',''
    );
    completion_lines:=completion_lines||jsonb_build_array(jsonb_build_object(
      'account_id',variance_account,
      'debit',case when variance_base<0 then abs(variance_base) else 0 end,
      'credit',case when variance_base>0 then variance_base else 0 end,
      'description','فرق إقفال تكلفة الإنتاج',
      'project_id',production_order.project_id,
      'source_line_id','production_cost_variance',
      'reference',reference_value
    ));
  end if;

  perform private.accounting_post_source_journal(
    'production',
    'production_completion_posted',
    new.id::text,
    event_date,
    'إتمام إنتاج — '||new.production_order_id::text,
    reference_value,
    production_order.project_id,
    completion_lines,
    actor
  );

  return new;
end
$function$;

CREATE OR REPLACE FUNCTION private.production_cost_sheet_data(target_order uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
declare
  o public.production_orders%rowtype;
  snapshot jsonb;
  baseline_source text;
  baseline_at timestamptz;
  materials numeric;
  material_value numeric;
  receipts_qty numeric;
  receipts_value numeric;
  issues jsonb;
  receipts jsonb;
  gl jsonb;
  planned_total numeric;
begin
  select * into o from public.production_orders where id=target_order;
  if not found then raise exception using errcode='P0002',message='Production order not found'; end if;
  select a.new_data,a.created_at into snapshot,baseline_at
  from public.audit_log a
  where a.table_name='production_orders' and a.record_id=o.id::text
    and a.action='production_order_released'
    and a.new_data ?& array['materials_cost','labor_cost','overhead_cost','total_cost','qty']
  order by a.created_at,a.id limit 1;
  if snapshot is not null then baseline_source:='release_audit';
  elsif o.status in ('draft','planned') then
    snapshot:=to_jsonb(o);baseline_source:='provisional';
  else baseline_source:='unavailable'; end if;
  planned_total:=(snapshot->>'total_cost')::numeric;
  select coalesce(sum(abs(m.quantity_delta)*m.unit_cost),0),
    coalesce(sum(abs(m.value_delta)),0),
    coalesce(jsonb_agg(jsonb_build_object('movement',m.movement_number,'item',it.name,'quantity',abs(m.quantity_delta),'unit_cost',m.unit_cost,'value',abs(m.value_delta)) order by m.posted_at,m.id),'[]'::jsonb)
  into materials,material_value,issues
  from public.production_material_requirements r
  join public.production_material_issues i on i.requirement_id=r.id
  join public.inventory_movements m on m.id=i.inventory_movement_id
  join public.inventory_items it on it.id=m.inventory_item_id
  where r.production_order_id=o.id
    and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id);
  select coalesce(sum(m.quantity_delta),0),coalesce(sum(m.value_delta),0),
    coalesce(jsonb_agg(jsonb_build_object('movement',m.movement_number,'quantity',m.quantity_delta,'unit_cost',m.unit_cost,'value',m.value_delta) order by m.posted_at,m.id),'[]'::jsonb)
  into receipts_qty,receipts_value,receipts
  from public.inventory_movements m where m.production_order_id=o.id and m.movement_type='production_receipt'
    and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id);
  with sources as (
    select i.id::text id,'production_material_issue_posted' event from public.production_material_issues i
    join public.production_material_requirements r on r.id=i.requirement_id
    where r.production_order_id=o.id and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=i.inventory_movement_id)
    union all
    select m.id::text,v.event from public.inventory_movements m
    cross join (values ('production_labor_overhead_absorbed'),('production_completion_posted')) v(event)
    where m.production_order_id=o.id and m.movement_type='production_receipt'
      and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id)
  ), journals as (
    select distinct j.id,j.entry_number,j.source_event from sources s
    join public.accounting_source_links sl on sl.source_module='production' and sl.source_event=s.event
      and sl.source_record_id=s.id and sl.link_status='active'
    join public.accounting_journal_entries j on j.id=sl.journal_entry_id and j.status='posted'
  ), amounts as (
    select count(distinct j.id) journal_count,
      sum(l.debit-l.credit) filter(where l.source_line_id='production_wip') material_wip,
      sum(l.debit-l.credit) filter(where l.source_line_id in ('production_wip','production_wip_absorption','production_wip_close')) net_wip,
      sum(l.credit-l.debit) filter(where l.source_line_id='labor_clearing') labor_absorbed,
      sum(l.credit-l.debit) filter(where l.source_line_id='overhead_clearing') overhead_absorbed,
      sum(l.debit-l.credit) filter(where l.source_line_id='finished_goods_inventory') fg,
      sum(l.debit-l.credit) filter(where l.source_line_id='production_abnormal_loss') abnormal_loss,
      sum(l.debit-l.credit) filter(where l.source_line_id='production_cost_variance') posting_variance
    from journals j join public.accounting_journal_lines l on l.journal_entry_id=j.id
  )
  select to_jsonb(amounts)||jsonb_build_object('journals',coalesce((select jsonb_agg(jsonb_build_object('number',entry_number,'event',source_event) order by entry_number) from journals),'[]'::jsonb)) into gl from amounts;
  return jsonb_build_object('order_id',o.id,'status',o.status,'baseline_source',baseline_source,'baseline_at',baseline_at,
    'planned',case when snapshot is null then null else jsonb_build_object('materials',(snapshot->>'materials_cost')::numeric,'labor',(snapshot->>'labor_cost')::numeric,'overhead',(snapshot->>'overhead_cost')::numeric,'total',planned_total,'quantity',(snapshot->>'qty')::numeric) end,
    'material_actual',round(materials,2),'material_inventory_value',material_value,
    'actual_labor_linked',(select sum(a.amount) from private.production_daily_labor_allocations a where a.order_id=o.id and a.released_at is null),
    'labor_sources',coalesce((select jsonb_agg(jsonb_build_object('shift_id',a.shift_id,'worker_name',d.worker_name,'work_date',d.work_date,'amount',a.amount,'journal',j.entry_number) order by d.work_date,a.shift_id) from private.production_daily_labor_allocations a join public.daily_labor d on d.id=a.shift_id join public.accounting_journal_entries j on j.id=a.journal_id where a.order_id=o.id and a.released_at is null),'[]'::jsonb),
    'actual_overhead_linked',(select sum(a.amount) from private.production_overhead_allocations a where a.order_id=o.id and a.released_at is null),
    'overhead_sources',coalesce((select jsonb_agg(jsonb_build_object('expense_id',a.expense_id,'amount',a.amount,'hours',a.hours,'total_hours',p.total_hours,'basis',p.basis,'basis_note',p.basis_note,'journal',j.entry_number,'expense_date',e.expense_date,'notes',e.notes) order by e.expense_date,a.expense_id) from private.production_overhead_allocations a join private.production_overhead_pools p on p.expense_id=a.expense_id join public.expenses e on e.id=a.expense_id join public.accounting_journal_entries j on j.id=p.journal_id where a.order_id=o.id and a.released_at is null),'[]'::jsonb),
    'labor_estimated_current',o.labor_cost,'overhead_estimated_current',o.overhead_cost,
    'output_quantity',receipts_qty,'output_value',receipts_value,
    'output_unit_cost',case when receipts_qty>0 then round(receipts_value/receipts_qty,4) end,
    'loaded_total',case when o.status='completed' and receipts_qty>0 then receipts_value end,
    'loaded_variance',case when o.status='completed' and receipts_qty>0 and baseline_source='release_audit' then round(receipts_value+coalesce((select sum((m.metadata->>'abnormal_loss_cost')::numeric) from public.inventory_movements m where m.production_order_id=o.id and m.movement_type='production_receipt' and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id)),0)-planned_total,2) end,
    'normal_loss_policy',(select normal_loss_pct from private.production_loss_policies where order_id=o.id),
    'project_mode',o.project_id is not null,
    'loss_details',(select jsonb_build_object('normal_quantity',m.metadata->'normal_loss_quantity','abnormal_quantity',m.metadata->'abnormal_loss_quantity','abnormal_cost',m.metadata->'abnormal_loss_cost','normal_pct',m.metadata->'normal_loss_pct','rejected_quantity',m.metadata->'quality_rejected_quantity') from public.inventory_movements m where m.production_order_id=o.id and m.movement_type='production_receipt' and m.metadata ? 'abnormal_loss_cost' and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id) order by m.posted_at desc limit 1),
    'material_issues',issues,'receipts',receipts,'gl',gl);
end $function$;

-- RELEASE SOURCE: docs/uat-fixed-asset-interim-scrap.sql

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

-- RELEASE SOURCE: docs/uat-production-daily-labor-split.sql

alter table private.production_daily_labor_allocations add column hours numeric(12,2);

update private.production_daily_labor_allocations a set hours=d.total_hours from public.daily_labor d where d.id=a.shift_id;

alter table private.production_daily_labor_allocations alter column hours set not null,add constraint production_daily_labor_positive_hours check(hours>0);

drop index private.production_daily_labor_single_active;

create unique index production_daily_labor_order_shift_active on private.production_daily_labor_allocations(order_id,shift_id) where released_at is null;

create index production_daily_labor_shift_active on private.production_daily_labor_allocations(shift_id) where released_at is null;

CREATE OR REPLACE FUNCTION private.production_daily_labor_candidates(target_order uuid)
 RETURNS TABLE(shift_id uuid, worker_name text, work_date date, amount numeric, journal_id uuid, journal_number text, expense_account_id uuid)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select d.id,d.worker_name,d.work_date,l.debit,j.id,j.entry_number,l.account_id
 from public.production_orders o join public.daily_labor d on d.work_date between o.order_date and current_date
 join public.accounting_source_links sl on sl.source_module='daily_labor' and sl.source_event='daily_labor_accrual_posted' and sl.source_record_id=d.id::text and sl.link_status='active' and sl.source_line_id is null
 join public.accounting_journal_entries j on j.id=sl.journal_entry_id and j.status='posted' and j.reversed_by_entry_id is null and not j.master_overridden
 join public.accounting_journal_lines l on l.journal_entry_id=j.id and l.source_line_id='daily_labor_expense'
 join public.accounting_accounts ac on ac.id=l.account_id and ac.is_active and ac.is_posting and ac.account_type='expense'
 where o.id=target_order and o.project_id is null and o.status in ('released','in_progress') and d.project_id is null
 and d.review_status='approved' and d.actual_cost_entry_id is null and d.cost_posting_status='not_posted'
 and date_trunc('month',d.work_date)=date_trunc('month',current_date) and j.entry_date=d.work_date
 and l.credit=0 and l.debit>0 and l.debit=round(coalesce(d.net_amount,0)+coalesce(d.deduction_amount,0),2)
 and (select count(*) from public.accounting_journal_lines x where x.journal_entry_id=j.id and x.source_line_id='daily_labor_expense')=1
 and d.total_hours>0
 and not exists(select 1 from private.production_daily_labor_allocations a where a.shift_id=d.id and a.order_id=o.id and a.released_at is null)
 and d.total_hours>(select coalesce(sum(a.hours),0) from private.production_daily_labor_allocations a where a.shift_id=d.id and a.released_at is null)
 and l.debit>(select coalesce(sum(a.amount),0) from private.production_daily_labor_allocations a where a.shift_id=d.id and a.released_at is null)
$function$;

CREATE OR REPLACE FUNCTION public.get_production_daily_labor_options(target_order uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if auth.uid() is null or public.current_identity_role() not in ('owner','manager') or not private.production_action_allowed('production_complete') then raise exception using errcode='42501',message='Production labor allocation access required'; end if;
 return coalesce((select jsonb_agg(to_jsonb(x)||jsonb_build_object('total_hours',d.total_hours,'remaining_hours',d.total_hours-u.hours,'remaining_amount',x.amount-u.amount) order by x.work_date,x.worker_name) from private.production_daily_labor_candidates(target_order) x join public.daily_labor d on d.id=x.shift_id cross join lateral(select coalesce(sum(a.hours),0) hours,coalesce(sum(a.amount),0) amount from private.production_daily_labor_allocations a where a.shift_id=x.shift_id and a.released_at is null) u),'[]'::jsonb);
end $function$;

CREATE OR REPLACE FUNCTION public.unlink_production_daily_labor(target_order uuid, target_shift uuid, reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare o public.production_orders%rowtype; actor uuid:=auth.uid();
begin
 if actor is null or public.current_identity_role() not in ('owner','manager') or not private.production_action_allowed('production_complete') then raise exception using errcode='42501',message='Production labor allocation access required'; end if;
 if nullif(btrim(reason),'') is null then raise exception 'Labor unlink reason required'; end if;
 select * into o from public.production_orders where id=target_order for update;
 if not found or o.status not in ('released','in_progress') then raise exception 'Released stock production order required for labor allocation'; end if;
 perform 1 from public.daily_labor where id=target_shift for update;
 update private.production_daily_labor_allocations set released_at=now(),released_by=actor,release_reason=btrim(reason) where order_id=o.id and shift_id=target_shift and released_at is null;
 if found then insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('production_orders',o.id::text,'production_daily_labor_unlinked',actor,jsonb_build_object('shift_id',target_shift,'reason',reason)); end if;
 return jsonb_build_object('ok',true);
end $function$;

CREATE OR REPLACE FUNCTION private.release_cancelled_production_labor()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if new.status='cancelled' and old.status is distinct from new.status then perform 1 from public.daily_labor d where d.id in (select a.shift_id from private.production_daily_labor_allocations a where a.order_id=new.id and a.released_at is null) order by d.id for update; update private.production_daily_labor_allocations set released_at=now(),released_by=auth.uid(),release_reason='Production order cancelled' where order_id=new.id and released_at is null; end if;return new;
end $function$;

CREATE OR REPLACE FUNCTION private.guard_allocated_daily_labor()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if exists(select 1 from private.production_daily_labor_allocations where shift_id=old.id and released_at is null) then
  if tg_op='DELETE' then raise exception 'Daily labor allocated to production is protected'; end if;
  -- net_amount is a stored generated column, unavailable in BEFORE UPDATE.
  -- Compare the source columns instead, preserving financial and operational immutability.
  if new.review_status is distinct from old.review_status
     or new.project_id is distinct from old.project_id
     or new.actual_cost_entry_id is distinct from old.actual_cost_entry_id
     or new.cost_posting_status is distinct from old.cost_posting_status
     or new.work_date is distinct from old.work_date
     or new.total_hours is distinct from old.total_hours
     or new.total_amount is distinct from old.total_amount
     or new.addition_amount is distinct from old.addition_amount
     or new.deduction_amount is distinct from old.deduction_amount then
    raise exception 'Daily labor allocated to production is protected';
  end if;
 end if;
 if tg_op='DELETE' then return old;end if;return new;
end $function$;

CREATE OR REPLACE FUNCTION private.production_linked_labor_cost(target_order uuid, posting_date date)
 RETURNS numeric
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
declare n integer; valid_n integer; total numeric;
begin
 select count(*),sum(a.amount) into n,total from private.production_daily_labor_allocations a where a.order_id=target_order and a.released_at is null;
 if n=0 then return null; end if;
 select count(*) into valid_n from private.production_daily_labor_allocations a
 join public.daily_labor d on d.id=a.shift_id and d.review_status='approved' and d.project_id is null and d.actual_cost_entry_id is null and d.cost_posting_status='not_posted'
 join public.accounting_journal_entries j on j.id=a.journal_id and j.status='posted' and j.reversed_by_entry_id is null and not j.master_overridden and j.entry_date=d.work_date
 join public.accounting_source_links sl on sl.journal_entry_id=j.id and sl.source_module='daily_labor' and sl.source_event='daily_labor_accrual_posted' and sl.source_record_id=d.id::text and sl.link_status='active'
 join public.accounting_journal_lines l on l.journal_entry_id=j.id and l.source_line_id='daily_labor_expense' and l.account_id=a.expense_account_id and l.debit=round(coalesce(d.net_amount,0)+coalesce(d.deduction_amount,0),2) and l.credit=0
 where a.order_id=target_order and a.released_at is null and date_trunc('month',d.work_date)=date_trunc('month',posting_date) and d.work_date<=posting_date and a.hours>0 and a.amount>0
 and (select count(*) from public.accounting_journal_lines x where x.journal_entry_id=j.id and x.source_line_id='daily_labor_expense')=1
 and (select sum(x.hours) from private.production_daily_labor_allocations x where x.shift_id=d.id and x.released_at is null)<=d.total_hours
 and (select sum(x.amount) from private.production_daily_labor_allocations x where x.shift_id=d.id and x.released_at is null)<=l.debit;
 if n<>valid_n then raise exception 'Linked labor accrual invalid or outside completion month'; end if;
 return total;
end $function$;

CREATE OR REPLACE FUNCTION private.production_cost_sheet_data(target_order uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
declare
  o public.production_orders%rowtype;
  snapshot jsonb;
  baseline_source text;
  baseline_at timestamptz;
  materials numeric;
  material_value numeric;
  receipts_qty numeric;
  receipts_value numeric;
  issues jsonb;
  receipts jsonb;
  gl jsonb;
  planned_total numeric;
begin
  select * into o from public.production_orders where id=target_order;
  if not found then raise exception using errcode='P0002',message='Production order not found'; end if;
  select a.new_data,a.created_at into snapshot,baseline_at
  from public.audit_log a
  where a.table_name='production_orders' and a.record_id=o.id::text
    and a.action='production_order_released'
    and a.new_data ?& array['materials_cost','labor_cost','overhead_cost','total_cost','qty']
  order by a.created_at,a.id limit 1;
  if snapshot is not null then baseline_source:='release_audit';
  elsif o.status in ('draft','planned') then
    snapshot:=to_jsonb(o);baseline_source:='provisional';
  else baseline_source:='unavailable'; end if;
  planned_total:=(snapshot->>'total_cost')::numeric;
  select coalesce(sum(abs(m.quantity_delta)*m.unit_cost),0),
    coalesce(sum(abs(m.value_delta)),0),
    coalesce(jsonb_agg(jsonb_build_object('movement',m.movement_number,'item',it.name,'quantity',abs(m.quantity_delta),'unit_cost',m.unit_cost,'value',abs(m.value_delta)) order by m.posted_at,m.id),'[]'::jsonb)
  into materials,material_value,issues
  from public.production_material_requirements r
  join public.production_material_issues i on i.requirement_id=r.id
  join public.inventory_movements m on m.id=i.inventory_movement_id
  join public.inventory_items it on it.id=m.inventory_item_id
  where r.production_order_id=o.id
    and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id);
  select coalesce(sum(m.quantity_delta),0),coalesce(sum(m.value_delta),0),
    coalesce(jsonb_agg(jsonb_build_object('movement',m.movement_number,'quantity',m.quantity_delta,'unit_cost',m.unit_cost,'value',m.value_delta) order by m.posted_at,m.id),'[]'::jsonb)
  into receipts_qty,receipts_value,receipts
  from public.inventory_movements m where m.production_order_id=o.id and m.movement_type='production_receipt'
    and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id);
  with sources as (
    select i.id::text id,'production_material_issue_posted' event from public.production_material_issues i
    join public.production_material_requirements r on r.id=i.requirement_id
    where r.production_order_id=o.id and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=i.inventory_movement_id)
    union all
    select m.id::text,v.event from public.inventory_movements m
    cross join (values ('production_labor_overhead_absorbed'),('production_completion_posted')) v(event)
    where m.production_order_id=o.id and m.movement_type='production_receipt'
      and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id)
  ), journals as (
    select distinct j.id,j.entry_number,j.source_event from sources s
    join public.accounting_source_links sl on sl.source_module='production' and sl.source_event=s.event
      and sl.source_record_id=s.id and sl.link_status='active'
    join public.accounting_journal_entries j on j.id=sl.journal_entry_id and j.status='posted'
  ), amounts as (
    select count(distinct j.id) journal_count,
      sum(l.debit-l.credit) filter(where l.source_line_id='production_wip') material_wip,
      sum(l.debit-l.credit) filter(where l.source_line_id in ('production_wip','production_wip_absorption','production_wip_close')) net_wip,
      sum(l.credit-l.debit) filter(where l.source_line_id='labor_clearing') labor_absorbed,
      sum(l.credit-l.debit) filter(where l.source_line_id='overhead_clearing') overhead_absorbed,
      sum(l.debit-l.credit) filter(where l.source_line_id='finished_goods_inventory') fg,
      sum(l.debit-l.credit) filter(where l.source_line_id='production_abnormal_loss') abnormal_loss,
      sum(l.debit-l.credit) filter(where l.source_line_id='production_cost_variance') posting_variance
    from journals j join public.accounting_journal_lines l on l.journal_entry_id=j.id
  )
  select to_jsonb(amounts)||jsonb_build_object('journals',coalesce((select jsonb_agg(jsonb_build_object('number',entry_number,'event',source_event) order by entry_number) from journals),'[]'::jsonb)) into gl from amounts;
  return jsonb_build_object('order_id',o.id,'status',o.status,'baseline_source',baseline_source,'baseline_at',baseline_at,
    'planned',case when snapshot is null then null else jsonb_build_object('materials',(snapshot->>'materials_cost')::numeric,'labor',(snapshot->>'labor_cost')::numeric,'overhead',(snapshot->>'overhead_cost')::numeric,'total',planned_total,'quantity',(snapshot->>'qty')::numeric) end,
    'material_actual',round(materials,2),'material_inventory_value',material_value,
    'actual_labor_linked',(select sum(a.amount) from private.production_daily_labor_allocations a where a.order_id=o.id and a.released_at is null),
    'labor_sources',coalesce((select jsonb_agg(jsonb_build_object('shift_id',a.shift_id,'worker_name',d.worker_name,'work_date',d.work_date,'amount',a.amount,'hours',a.hours,'shift_hours',d.total_hours,'journal',j.entry_number) order by d.work_date,a.shift_id) from private.production_daily_labor_allocations a join public.daily_labor d on d.id=a.shift_id join public.accounting_journal_entries j on j.id=a.journal_id where a.order_id=o.id and a.released_at is null),'[]'::jsonb),
    'actual_overhead_linked',(select sum(a.amount) from private.production_overhead_allocations a where a.order_id=o.id and a.released_at is null),
    'overhead_sources',coalesce((select jsonb_agg(jsonb_build_object('expense_id',a.expense_id,'amount',a.amount,'hours',a.hours,'total_hours',p.total_hours,'basis',p.basis,'basis_note',p.basis_note,'journal',j.entry_number,'expense_date',e.expense_date,'notes',e.notes) order by e.expense_date,a.expense_id) from private.production_overhead_allocations a join private.production_overhead_pools p on p.expense_id=a.expense_id join public.expenses e on e.id=a.expense_id join public.accounting_journal_entries j on j.id=p.journal_id where a.order_id=o.id and a.released_at is null),'[]'::jsonb),
    'labor_estimated_current',o.labor_cost,'overhead_estimated_current',o.overhead_cost,
    'output_quantity',receipts_qty,'output_value',receipts_value,
    'output_unit_cost',case when receipts_qty>0 then round(receipts_value/receipts_qty,4) end,
    'loaded_total',case when o.status='completed' and receipts_qty>0 then receipts_value end,
    'loaded_variance',case when o.status='completed' and receipts_qty>0 and baseline_source='release_audit' then round(receipts_value+coalesce((select sum((m.metadata->>'abnormal_loss_cost')::numeric) from public.inventory_movements m where m.production_order_id=o.id and m.movement_type='production_receipt' and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id)),0)-planned_total,2) end,
    'normal_loss_policy',(select normal_loss_pct from private.production_loss_policies where order_id=o.id),
    'project_mode',o.project_id is not null,
    'loss_details',(select jsonb_build_object('normal_quantity',m.metadata->'normal_loss_quantity','abnormal_quantity',m.metadata->'abnormal_loss_quantity','abnormal_cost',m.metadata->'abnormal_loss_cost','normal_pct',m.metadata->'normal_loss_pct','rejected_quantity',m.metadata->'quality_rejected_quantity') from public.inventory_movements m where m.production_order_id=o.id and m.movement_type='production_receipt' and m.metadata ? 'abnormal_loss_cost' and not exists(select 1 from public.inventory_movements rev where rev.reversed_movement_id=m.id) order by m.posted_at desc limit 1),
    'material_issues',issues,'receipts',receipts,'gl',gl);
end $function$;

CREATE OR REPLACE FUNCTION public.link_production_daily_labor(target_order uuid,target_shift uuid,allocation_hours numeric)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $fn$
declare o public.production_orders%rowtype; d public.daily_labor%rowtype; src record; actor uuid:=auth.uid(); a private.production_daily_labor_allocations%rowtype; used_hours numeric; used_amount numeric; portion numeric;
begin
 if actor is null or public.current_identity_role() not in ('owner','manager') or not private.production_action_allowed('production_complete') then raise exception using errcode='42501',message='Production labor allocation access required';end if;
 if allocation_hours is null or allocation_hours::text in ('NaN','Infinity','-Infinity') or allocation_hours<=0 or allocation_hours<>round(allocation_hours,2) then raise exception 'Valid daily labor allocation hours required';end if;
 select * into o from public.production_orders where id=target_order for update;
 if not found or o.project_id is not null or o.status not in ('released','in_progress') then raise exception 'Released stock production order required for labor allocation';end if;
 select * into d from public.daily_labor where id=target_shift for update;
 if not found then raise exception 'Approved posted unallocated daily labor shift required';end if;
 select * into a from private.production_daily_labor_allocations where shift_id=target_shift and order_id=o.id and released_at is null;
 if found then if a.hours=allocation_hours then return jsonb_build_object('amount',a.amount,'hours',a.hours);end if;raise exception 'Daily labor allocation already exists for this order; unlink first';end if;
 select * into src from private.production_daily_labor_candidates(o.id) where shift_id=target_shift;
 if not found then raise exception 'Approved posted unallocated daily labor shift required';end if;
 perform 1 from public.accounting_journal_entries where id=src.journal_id for update;
 select * into src from private.production_daily_labor_candidates(o.id) where shift_id=target_shift;
 if not found then raise exception 'Approved posted unallocated daily labor shift required';end if;
 select coalesce(sum(hours),0),coalesce(sum(amount),0) into used_hours,used_amount from private.production_daily_labor_allocations where shift_id=target_shift and released_at is null;
 if allocation_hours>d.total_hours-used_hours then raise exception 'Daily labor allocation exceeds remaining shift hours';end if;
 portion:=case when allocation_hours=d.total_hours-used_hours then src.amount-used_amount else least(trunc(src.amount*allocation_hours/d.total_hours,2),src.amount-used_amount) end;
 if portion<=0 then raise exception 'Daily labor allocation amount must be positive';end if;
 insert into private.production_daily_labor_allocations(order_id,shift_id,journal_id,expense_account_id,amount,hours,allocated_by) values(o.id,target_shift,src.journal_id,src.expense_account_id,portion,allocation_hours,actor);
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('production_orders',o.id::text,'production_daily_labor_linked',actor,jsonb_build_object('shift_id',target_shift,'journal_id',src.journal_id,'amount',portion,'hours',allocation_hours,'shift_hours',d.total_hours,'gross_amount',src.amount));
 return jsonb_build_object('amount',portion,'hours',allocation_hours);
end $fn$;

CREATE OR REPLACE FUNCTION public.link_production_daily_labor(target_order uuid,target_shift uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $fn$
declare h numeric;
begin
 if auth.uid() is null or public.current_identity_role() not in ('owner','manager') or not private.production_action_allowed('production_complete') then raise exception using errcode='42501',message='Production labor allocation access required';end if;
 select total_hours into h from public.daily_labor where id=target_shift;
 return public.link_production_daily_labor(target_order,target_shift,h);
end $fn$;

revoke all on function public.link_production_daily_labor(uuid,uuid,numeric) from public,anon;

grant execute on function public.link_production_daily_labor(uuid,uuid,numeric) to authenticated;

-- RELEASE SOURCE: docs/uat-production-rework-normal.sql

alter table public.production_operation_events drop constraint production_operation_events_event_type_check;

alter table public.production_operation_events add constraint production_operation_events_event_type_check check(event_type in ('assigned','started','paused','resumed','completed','quality_submitted','quality_approved','quality_rejected','rework_material_issued','rework_submitted','rework_approved','rework_rejected'));

create unique index production_rework_review_once on public.production_operation_events ((event_data->>'submission_id')) where event_type in ('rework_approved','rework_rejected');

create or replace function private.production_rework_context(target_operation uuid)
returns public.production_order_operations language plpgsql set search_path to '' as $fn$
declare o public.production_orders%rowtype; op public.production_order_operations%rowtype; oid uuid;
begin
 select production_order_id into oid from public.production_order_operations where id=target_operation;
 select * into o from public.production_orders where id=oid for update;
 if not found or o.project_id is not null or o.status<>'in_progress' then raise exception 'Open stock production order required for rework';end if;
 select * into op from public.production_order_operations where id=target_operation for update;
 if not found or op.status<>'completed' or op.quality_status<>'approved' or op.rework_quantity<=0 or op.rework_quantity>op.rejected_quantity or op.accepted_quantity+op.rejected_quantity<>o.qty then raise exception 'Quality-approved pending rework quantities required';end if;
 if exists(select 1 from public.production_order_operations x where x.production_order_id=o.id and x.sequence_no>op.sequence_no and x.status<>'skipped') then raise exception 'Rework currently supported only at final stock operation';end if;
 if exists(select 1 from public.production_order_operations x where x.production_order_id=o.id and x.id<>op.id and (x.status not in ('completed','skipped') or (x.status='completed' and x.quality_status<>'approved') or x.rework_quantity>0)) then raise exception 'Complete earlier operations and quality before rework';end if;
 return op;
end $fn$;

create or replace function private.production_rework_pending(target_operation uuid)
returns uuid language sql stable set search_path to '' as $fn$
 select e.id from public.production_operation_events e where e.operation_id=target_operation and e.event_type='rework_submitted' and not exists(select 1 from public.production_operation_events r where r.event_type in ('rework_approved','rework_rejected') and r.event_data->>'submission_id'=e.id::text) order by e.occurred_at,e.id limit 1
$fn$;

create or replace function public.submit_production_rework(target_operation uuid,recovered_quantity numeric,discarded_quantity numeric,actual_rework_minutes numeric,rework_reason text,command_id uuid)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare op public.production_order_operations%rowtype; old_event public.production_operation_events%rowtype; actor uuid:=auth.uid(); payload jsonb;
begin
 if actor is null or not private.can_operate_assigned_operation(target_operation) or not private.production_action_allowed('production_operation_update') then raise exception using errcode='42501',message='Rework operation access required';end if;
 if command_id is null or recovered_quantity is null or discarded_quantity is null or actual_rework_minutes is null or recovered_quantity::text in ('NaN','Infinity','-Infinity') or discarded_quantity::text in ('NaN','Infinity','-Infinity') or actual_rework_minutes::text in ('NaN','Infinity','-Infinity') or recovered_quantity<0 or discarded_quantity<0 or recovered_quantity+discarded_quantity<=0 or recovered_quantity<>round(recovered_quantity,4) or discarded_quantity<>round(discarded_quantity,4) or actual_rework_minutes<0 or actual_rework_minutes<>round(actual_rework_minutes,2) or nullif(btrim(rework_reason),'') is null then raise exception 'Valid rework quantities, time and reason required';end if;
 payload:=jsonb_build_object('recovered_quantity',recovered_quantity,'discarded_quantity',discarded_quantity,'actual_minutes',actual_rework_minutes,'cost_class','normal','reason',btrim(rework_reason));
 select * into old_event from public.production_operation_events where id=command_id;
 if found then if old_event.operation_id=target_operation and old_event.actor_id=actor and old_event.event_type='rework_submitted' and old_event.event_data=payload then return to_jsonb(old_event);end if;raise exception 'Rework command already used';end if;
 op:=private.production_rework_context(target_operation);
 if private.production_rework_pending(op.id) is not null then raise exception 'Review pending rework submission first';end if;
 if recovered_quantity+discarded_quantity>op.rework_quantity then raise exception 'Rework quantities exceed pending units';end if;
 insert into public.production_operation_events(id,operation_id,event_type,reason,event_data,actor_id) values(command_id,op.id,'rework_submitted',btrim(rework_reason),payload,actor) returning * into old_event;
 return to_jsonb(old_event);
end $fn$;

create or replace function public.review_production_rework(target_submission uuid,approve boolean,review_reason text)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare op public.production_order_operations%rowtype; ev public.production_operation_events%rowtype; previous public.production_operation_events%rowtype; actor uuid:=auth.uid(); recovered numeric; discarded numeric;
begin
 if actor is null or public.current_identity_role() not in ('owner','manager') or not private.production_action_allowed('production_complete') then raise exception using errcode='42501',message='Rework quality approval access required';end if;
 if approve is null or nullif(btrim(review_reason),'') is null then raise exception 'Rework review reason required';end if;
 select * into ev from public.production_operation_events where id=target_submission and event_type='rework_submitted';
 if not found then raise exception 'Pending rework submission required';end if;
 select * into previous from public.production_operation_events where event_type in ('rework_approved','rework_rejected') and event_data->>'submission_id'=ev.id::text;
 if found then if previous.event_type=(case when approve then 'rework_approved' else 'rework_rejected' end) then return to_jsonb(previous);end if;raise exception 'Rework review already decided';end if;
 op:=private.production_rework_context(ev.operation_id);
 if private.production_rework_pending(op.id) is distinct from ev.id then raise exception 'Pending rework submission required';end if;
 recovered:=(ev.event_data->>'recovered_quantity')::numeric;discarded:=(ev.event_data->>'discarded_quantity')::numeric;
 if recovered+discarded>op.rework_quantity then raise exception 'Rework quantities exceed pending units';end if;
 if approve then
   update public.production_order_operations set accepted_quantity=accepted_quantity+recovered,rejected_quantity=rejected_quantity-recovered,rework_quantity=rework_quantity-recovered-discarded where id=op.id returning * into op;
 end if;
 insert into public.production_operation_events(operation_id,event_type,reason,event_data,actor_id) values(op.id,case when approve then 'rework_approved' else 'rework_rejected' end,btrim(review_reason),jsonb_build_object('submission_id',ev.id,'recovered_quantity',recovered,'discarded_quantity',discarded,'accepted_after',op.accepted_quantity,'rejected_after',op.rejected_quantity,'pending_after',op.rework_quantity),actor) returning * into previous;
 return to_jsonb(previous);
end $fn$;

create or replace function public.issue_production_rework_material(target_operation uuid,target_requirement uuid,extra_quantity numeric,issue_reason text,command_id uuid)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare op public.production_order_operations%rowtype; req public.production_material_requirements%rowtype; ev public.production_operation_events%rowtype; actor uuid:=auth.uid(); result jsonb;
begin
 if actor is null or public.current_identity_role() not in ('owner','manager') or not private.production_action_allowed('production_material_issue') then raise exception using errcode='42501',message='Rework material issue access required';end if;
 if command_id is null or extra_quantity is null or extra_quantity::text in ('NaN','Infinity','-Infinity') or extra_quantity<=0 or extra_quantity<>round(extra_quantity,4) or nullif(btrim(issue_reason),'') is null then raise exception 'Valid additional rework quantity and reason required';end if;
 select * into ev from public.production_operation_events where id=command_id;
 if found then if ev.operation_id=target_operation and ev.actor_id=actor and ev.event_type='rework_material_issued' and ev.event_data->>'requirement_id'=target_requirement::text and (ev.event_data->>'quantity')::numeric=extra_quantity and ev.reason=btrim(issue_reason) then return to_jsonb(ev);end if;raise exception 'Rework command already used';end if;
 op:=private.production_rework_context(target_operation);
 if private.production_rework_pending(op.id) is not null then raise exception 'Review pending rework submission first';end if;
 if not private.accounting_source_event_in_scope(current_date) then raise exception 'Rework material issue requires accounting posting scope';end if;
 if exists(select 1 from public.production_material_requirements where production_order_id=op.production_order_id and issued_quantity<required_quantity) then raise exception 'Issue all original materials before additional rework materials';end if;
 select * into req from public.production_material_requirements where id=target_requirement and production_order_id=op.production_order_id for update;
 if not found then raise exception 'Existing order material requirement required';end if;
 update public.production_material_requirements set required_quantity=required_quantity+extra_quantity where id=req.id;
 result:=public.issue_production_material(req.id,extra_quantity,'Normal rework: '||btrim(issue_reason));
 insert into public.production_operation_events(id,operation_id,event_type,reason,event_data,actor_id) values(command_id,op.id,'rework_material_issued',btrim(issue_reason),jsonb_build_object('requirement_id',req.id,'quantity',extra_quantity,'issue_id',result->'issue'->>'id','movement_id',result->'inventory_movement'->>'id','cost_class','normal'),actor) returning * into ev;
 return to_jsonb(ev);
end $fn$;

revoke all on function public.submit_production_rework(uuid,numeric,numeric,numeric,text,uuid) from public,anon;

grant execute on function public.submit_production_rework(uuid,numeric,numeric,numeric,text,uuid) to authenticated;

revoke all on function public.review_production_rework(uuid,boolean,text) from public,anon;

grant execute on function public.review_production_rework(uuid,boolean,text) to authenticated;

revoke all on function public.issue_production_rework_material(uuid,uuid,numeric,text,uuid) from public,anon;

grant execute on function public.issue_production_rework_material(uuid,uuid,numeric,text,uuid) to authenticated;

revoke all on function private.production_rework_context(uuid),private.production_rework_pending(uuid) from public,anon,authenticated;

CREATE OR REPLACE FUNCTION public.record_production_operation_event(target_operation uuid, target_event text, event_reason text DEFAULT NULL::text, good_quantity numeric DEFAULT NULL::numeric, bad_quantity numeric DEFAULT NULL::numeric, rework_qty numeric DEFAULT NULL::numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid:=(select auth.uid());
  current_row record;
  saved public.production_order_operations%rowtype;
  paused_minutes numeric:=0;
begin
  if actor is null or not private.can_operate_assigned_operation(target_operation) then
    raise exception using errcode='42501',message='Assigned production operation access required';
  end if;
  if target_event not in ('start','pause','resume','complete','submit_quality') then
    raise exception 'Invalid production event';
  end if;
  select o.*,po.qty order_quantity,po.status order_status
  into current_row
  from public.production_order_operations o
  join public.production_orders po on po.id=o.production_order_id
  where o.id=target_operation
  for update of o,po;
  if not found or current_row.order_status not in ('released','in_progress') then
    raise exception 'Released or in-progress production order required';
  end if;

  if target_event='start' then
    if current_row.status<>'ready' or current_row.paused_at is not null then
      raise exception 'Ready operation required';
    end if;
    update public.production_order_operations
    set status='in_progress',started_at=coalesce(started_at,now())
    where id=target_operation returning * into saved;
    update public.production_orders
    set status='in_progress',started_at=coalesce(started_at,now())
    where id=current_row.production_order_id and status='released';
  elsif target_event='pause' then
    if current_row.status<>'in_progress' or current_row.paused_at is not null then
      raise exception 'Running operation required';
    end if;
    if btrim(coalesce(event_reason,''))='' then
      raise exception 'Pause reason required';
    end if;
    update public.production_order_operations
    set paused_at=now()
    where id=target_operation returning * into saved;
  elsif target_event='resume' then
    if current_row.status<>'in_progress' or current_row.paused_at is null then
      raise exception 'Paused operation required';
    end if;
    paused_minutes:=greatest(
      extract(epoch from (now()-current_row.paused_at))/60,0
    );
    update public.production_order_operations
    set paused_at=null,
        total_paused_minutes=total_paused_minutes+paused_minutes
    where id=target_operation returning * into saved;
  elsif target_event='complete' then
    if current_row.status<>'in_progress' or current_row.paused_at is not null then
      raise exception 'Running operation required';
    end if;
    if coalesce(good_quantity,-1)<0 or coalesce(bad_quantity,-1)<0
       or coalesce(rework_qty,-1)<0 then
      raise exception 'Valid production quantities required';
    end if;
    if good_quantity+bad_quantity<>current_row.order_quantity then
      raise exception 'Accepted and rejected quantities must equal production order quantity';
    end if;
    if rework_qty>0 and exists(select 1 from public.production_orders po where po.id=current_row.production_order_id and po.project_id is null) and exists(select 1 from public.production_order_operations op where op.production_order_id=current_row.production_order_id and op.sequence_no>current_row.sequence_no and op.status<>'skipped') then
      raise exception 'Rework currently supported only at final stock operation';
    end if;
    if rework_qty>bad_quantity then
      raise exception 'Rework quantity cannot exceed rejected quantity';
    end if;
    if (bad_quantity>0 or rework_qty>0)
       and btrim(coalesce(event_reason,''))='' then
      raise exception 'Rejection or rework reason required';
    end if;
    update public.production_order_operations
    set status='completed',
        completed_at=now(),
        actual_minutes=greatest(
          extract(epoch from (now()-coalesce(started_at,now())))/60
          -total_paused_minutes,0
        ),
        accepted_quantity=good_quantity,
        rejected_quantity=bad_quantity,
        rework_quantity=rework_qty,
        quality_status='awaiting_review',
        note=coalesce(nullif(btrim(event_reason),''),note)
    where id=target_operation returning * into saved;
  else
    if current_row.status<>'completed'
       or current_row.quality_status not in ('pending','rejected') then
      raise exception 'Completed operation requiring quality submission required';
    end if;
    update public.production_order_operations
    set quality_status='awaiting_review'
    where id=target_operation returning * into saved;
  end if;

  insert into public.production_operation_events(
    operation_id,event_type,reason,event_data,actor_id
  ) values(
    target_operation,
    case target_event
      when 'start' then 'started'
      when 'pause' then 'paused'
      when 'resume' then 'resumed'
      when 'complete' then 'completed'
      else 'quality_submitted'
    end,
    nullif(btrim(coalesce(event_reason,'')),''),
    jsonb_build_object(
      'accepted_quantity',good_quantity,
      'rejected_quantity',bad_quantity,
      'rework_quantity',rework_qty
    ),
    actor
  );
  return to_jsonb(saved);
end $function$;

CREATE OR REPLACE FUNCTION public.complete_production_order(target_order uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid:=(select auth.uid());
  saved public.production_orders%rowtype;
  product_row public.products%rowtype;
  output_item uuid;
  output_warehouse uuid;
  warehouse_count integer;
  actual_material_cost numeric:=0;
  output_unit_cost numeric:=0;
  receipt public.inventory_movements%rowtype;
begin
  if not private.production_action_allowed('production_complete') then
    raise exception using errcode='42501',message='Production completion access required';
  end if;

  select * into saved
  from public.production_orders
  where id=target_order
  for update;

  if not found then raise exception 'Production order not found'; end if;
  if saved.status='completed' then return to_jsonb(saved); end if;
  if saved.status<>'in_progress' then
    raise exception 'In-progress production order required';
  end if;

  if exists(
    select 1 from public.production_material_requirements
    where production_order_id=target_order
      and issued_quantity<required_quantity
  ) then
    raise exception 'All required materials must be issued before completion';
  end if;

  if exists(
    select 1 from public.production_order_operations
    where production_order_id=target_order
      and status not in ('completed','skipped')
  ) then
    raise exception 'All operations must be completed or skipped';
  end if;

  if exists(
    select 1 from public.production_order_operations
    where production_order_id=target_order
      and status='completed'
      and quality_status<>'approved'
  ) then
    raise exception 'All completed operations require approved quality review';
  end if;

  if saved.project_id is null and exists(select 1 from public.production_order_operations where production_order_id=target_order and rework_quantity>0) then
    raise exception 'Resolve pending rework quantities before completion';
  end if;

  select count(distinct warehouse_id)
  into warehouse_count
  from public.production_material_requirements
  where production_order_id=target_order;

  select warehouse_id
  into output_warehouse
  from public.production_material_requirements
  where production_order_id=target_order
  order by warehouse_id::text
  limit 1;

  if output_warehouse is null then
    raise exception 'Finished goods warehouse is required';
  end if;
  if warehouse_count<>1 then
    raise exception 'Production order materials must use one warehouse before completion';
  end if;

  select * into product_row from public.products where id=saved.product_id;
  if not found then raise exception 'Product not found'; end if;

  select id into output_item
  from public.inventory_items
  where product_id=saved.product_id and active
  limit 1
  for update;

  if output_item is null then
    select id into output_item
    from public.inventory_items
    where product_id is null
      and material_id is null
      and active
      and (
        lower(name)=lower(product_row.name)
        or (product_row.sku is not null and sku=product_row.sku)
      )
    order by case when product_row.sku is not null and sku=product_row.sku then 0 else 1 end,id
    limit 1
    for update;

    if output_item is not null then
      update public.inventory_items
      set product_id=saved.product_id
      where id=output_item;
    else
      insert into public.inventory_items(sku,name,unit,active,product_id)
      values(
        'FG-'||replace(saved.product_id::text,'-',''),
        product_row.name,
        'وحدة',
        true,
        saved.product_id
      )
      returning id into output_item;
    end if;
  end if;

  select coalesce(sum(abs(m.quantity_delta)*m.unit_cost),0)
  into actual_material_cost
  from public.production_material_issues i
  join public.production_material_requirements r on r.id=i.requirement_id
  join public.inventory_movements m on m.id=i.inventory_movement_id
  where r.production_order_id=target_order
    and not exists(
      select 1 from public.inventory_movements rev
      where rev.reversed_movement_id=m.id
    );

  output_unit_cost:=round(
    (actual_material_cost+coalesce(saved.labor_cost,0)+coalesce(saved.overhead_cost,0))
    /nullif(saved.qty,0),
    4
  );

  insert into public.inventory_movements(
    movement_type,inventory_item_id,warehouse_id,quantity_delta,unit_cost,
    project_id,production_order_id,reason,posted_by,metadata
  ) values(
    'production_receipt',output_item,output_warehouse,saved.qty,output_unit_cost,
    saved.project_id,saved.id,'استلام منتج تام من أمر الإنتاج',actor,
    jsonb_build_object(
      'source','production_order_completion',
      'production_order_id',saved.id,
      'product_id',saved.product_id,
      'actual_material_cost',actual_material_cost
    )
  )
  returning * into receipt;

  update public.production_orders
  set status='completed',completed_at=now(),completed_by=actor
  where id=target_order
  returning * into saved;

  insert into public.audit_log(
    table_name,record_id,action,actor_id,new_data,metadata
  ) values(
    'production_orders',saved.id::text,'production_order_completed',
    actor,to_jsonb(saved),jsonb_build_object(
      'finished_goods_inventory_item_id',output_item,
      'finished_goods_movement_id',receipt.id,
      'finished_goods_quantity',receipt.quantity_delta,
      'finished_goods_unit_cost',receipt.unit_cost
    )
  );

  return jsonb_build_object(
    'order',to_jsonb(saved),
    'finished_goods_receipt',to_jsonb(receipt)
  );
end $function$;

CREATE OR REPLACE FUNCTION private.align_production_receipt_with_quality()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  order_row public.production_orders%rowtype;
  accepted_output numeric;
  actual_material_cost numeric:=0;
  total_output_cost numeric:=0;
  actual_labor numeric;
  effective_labor numeric;
  actual_overhead numeric;
  effective_overhead numeric;
begin
  if new.movement_type<>'production_receipt' then return new; end if;
  if new.production_order_id is null then raise exception using errcode='23514',message='Production receipt requires an order'; end if;

  select * into order_row from public.production_orders where id=new.production_order_id for update;
  if not found then raise exception using errcode='23503',message='Production order not found'; end if;

  if order_row.project_id is null and exists(select 1 from public.production_order_operations where production_order_id=order_row.id and rework_quantity>0) then
    raise exception 'Resolve pending rework quantities before completion';
  end if;

  select operation.accepted_quantity into accepted_output
  from public.production_order_operations operation
  where operation.production_order_id=new.production_order_id
    and operation.status='completed' and operation.quality_status='approved'
  order by operation.sequence_no desc
  limit 1;

  if accepted_output is null or accepted_output<=0 or accepted_output>order_row.qty then
    raise exception using errcode='23514',message='A positive quality-approved final output is required';
  end if;

  select coalesce(sum(abs(movement.quantity_delta)*movement.unit_cost),0)
  into actual_material_cost
  from public.production_material_issues issue
  join public.production_material_requirements requirement on requirement.id=issue.requirement_id
  join public.inventory_movements movement on movement.id=issue.inventory_movement_id
  where requirement.production_order_id=new.production_order_id
    and not exists(select 1 from public.inventory_movements reversal where reversal.reversed_movement_id=movement.id);

  actual_labor:=private.production_linked_labor_cost(order_row.id,coalesce(new.posted_at::date,current_date));
  effective_labor:=coalesce(actual_labor,order_row.labor_cost,0);
  if actual_labor is not null and not private.accounting_source_event_in_scope(coalesce(new.posted_at::date,current_date)) then raise exception 'Linked labor requires active accounting scope'; end if;
  actual_overhead:=private.production_linked_overhead_cost(order_row.id,coalesce(new.posted_at::date,current_date));
  effective_overhead:=coalesce(actual_overhead,order_row.overhead_cost,0);
  if actual_overhead is not null and not private.accounting_source_event_in_scope(coalesce(new.posted_at::date,current_date)) then raise exception 'Linked overhead requires active accounting scope'; end if;
  total_output_cost:=actual_material_cost+effective_labor+effective_overhead;
  new.quantity_delta:=accepted_output;
  new.unit_cost:=round(total_output_cost/accepted_output,4);
  new.metadata:=coalesce(new.metadata,'{}'::jsonb)||jsonb_build_object(
    'planned_quantity',order_row.qty,
    'quality_accepted_quantity',accepted_output,
    'quality_rejected_quantity',order_row.qty-accepted_output,
    'capitalized_total_cost',total_output_cost,
    'actual_daily_labor_cost',actual_labor,
    'effective_labor_cost',effective_labor,
    'actual_variable_overhead_cost',actual_overhead,
    'effective_overhead_cost',effective_overhead,
    'cost_basis','actual_material_plus_order_labor_overhead'
  );
  return new;
end
$function$;

-- RELEASE SOURCE: docs/uat-project-commercial.sql

create table private.project_quotations (
 id uuid primary key default gen_random_uuid(),
 project_id uuid not null references public.projects(id) on delete restrict,
 budget_version_id uuid not null references public.project_budget_versions(id) on delete restrict,
 version_no integer not null check(version_no>0),
 quotation_number text not null unique,
 customer_id uuid not null references public.customers(id) on delete restrict,
 customer_name text not null,
 project_name text not null,
 project_code text not null,
 location text,
 delivery_date date,
 currency text not null,
 estimated_cost numeric(18,2) not null check(estimated_cost>0),
 budget_price numeric(18,2) not null check(budget_price>0),
 sale_price numeric(18,2) not null check(sale_price>0),
 price_reason text,
 tax_rate numeric(7,4) not null check(tax_rate between 0 and 100),
 tax_amount numeric(18,2) generated always as (round(sale_price*tax_rate/100,2)) stored,
 total_amount numeric(18,2) generated always as (sale_price+round(sale_price*tax_rate/100,2)) stored,
 scope_text text not null check(length(btrim(scope_text))>=5),
 payment_terms text not null check(length(btrim(payment_terms))>=5),
 deposit_pct numeric(7,4) not null check(deposit_pct between 0 and 100),
 valid_until date not null,
 status text not null default 'draft' check(status in ('draft','approved','sent','accepted','declined','withdrawn','contracted')),
 created_by uuid not null references public.profiles(id),
 created_at timestamptz not null default now(),
 unique(project_id,version_no)
);

create unique index project_quotation_one_open on private.project_quotations(project_id) where status in ('draft','approved','sent','accepted','contracted');

create table private.project_quotation_events(
 id uuid primary key default gen_random_uuid(),
 quotation_id uuid not null references private.project_quotations(id) on delete restrict,
 event_type text not null,
 reason text not null,
 actor_id uuid not null references public.profiles(id),
 occurred_at timestamptz not null default now(),
 unique(quotation_id,event_type)
);

create table private.project_contracts(
 id uuid primary key default gen_random_uuid(),
 project_id uuid not null unique references public.projects(id) on delete restrict,
 quotation_id uuid not null unique references private.project_quotations(id) on delete restrict,
 contract_number text not null unique,
 signed_reference text not null check(length(btrim(signed_reference))>=3),
 signed_date date not null,
 created_by uuid not null references public.profiles(id),
 created_at timestamptz not null default now()
);

alter table private.project_quotations enable row level security;

alter table private.project_quotation_events enable row level security;

alter table private.project_contracts enable row level security;

revoke all on private.project_quotations,private.project_quotation_events,private.project_contracts from public,anon,authenticated;

create function private.project_commercial_allowed(target_project uuid, action_name text)
returns boolean language sql stable security definer set search_path to '' as $fn$
 select auth.uid() is not null and private.project_can_view(target_project) and private.project_has_permission('project_financials_view') and private.project_budget_has_permission('project_budget_view_financials') and
 case action_name when 'view' then true
 when 'create' then private.project_budget_has_permission('project_budget_create') and private.project_can_manage(target_project,'projects_edit')
 when 'approve' then public.current_identity_role() in ('owner','manager') and private.project_budget_has_permission('project_budget_approve')
 when 'contract' then public.current_identity_role() in ('owner','manager') and private.project_budget_has_permission('project_budget_approve')
 else false end
$fn$;

create function private.project_commercial_guard()
returns trigger language plpgsql security definer set search_path to '' as $fn$
begin
 if new.customer_id is distinct from old.customer_id and exists(select 1 from private.project_quotations q where q.project_id=old.id and q.status in ('draft','approved','sent','accepted','contracted')) then raise exception 'Project customer locked by active quotation or contract';end if;
 if new.lifecycle='cancelled' and old.lifecycle is distinct from new.lifecycle and exists(select 1 from private.project_contracts c where c.project_id=old.id) then raise exception 'Contracted project requires formal contract cancellation';end if;
 return new;
end $fn$;

create trigger project_commercial_guard before update of customer_id,lifecycle on public.projects for each row execute function private.project_commercial_guard();

create function public.get_project_commercial(target_project uuid)
returns jsonb language plpgsql stable security definer set search_path to '' as $fn$
begin
 if not private.project_commercial_allowed(target_project,'view') then raise exception using errcode='42501',message='Project commercial access required';end if;
 return jsonb_build_object(
 'today',current_date,
 'budget',(select jsonb_build_object('id',b.id,'version_no',b.version_number,'currency',b.currency,'estimated_cost',b.expected_total_cost,'target_price',b.target_sale_price) from public.project_budget_versions b where b.project_id=target_project and b.status='approved' and b.expected_total_cost>0 and b.target_sale_price>0 order by b.version_number desc limit 1),
 'quotations',coalesce((select jsonb_agg(to_jsonb(q) order by q.version_no desc) from private.project_quotations q where q.project_id=target_project),'[]'::jsonb),
 'events',coalesce((select jsonb_agg(to_jsonb(e) order by e.occurred_at,e.id) from private.project_quotation_events e join private.project_quotations q on q.id=e.quotation_id where q.project_id=target_project),'[]'::jsonb),
 'contract',(select to_jsonb(c) from private.project_contracts c where c.project_id=target_project),
 'capabilities',jsonb_build_object('create',private.project_commercial_allowed(target_project,'create'),'approve',private.project_commercial_allowed(target_project,'approve'),'contract',private.project_commercial_allowed(target_project,'contract'))
 );
end $fn$;

create function public.create_project_quotation(target_project uuid,target_budget uuid,quoted_price numeric,tax_pct numeric,valid_through date,customer_scope text,terms text,advance_pct numeric,price_change_reason text,command_id uuid)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare p public.projects%rowtype;b public.project_budget_versions%rowtype;q private.project_quotations%rowtype;customer_name text; v integer; actor uuid:=auth.uid(); price numeric;
begin
 if not private.project_commercial_allowed(target_project,'create') then raise exception using errcode='42501',message='Project quotation create access required';end if;
 if command_id is null or valid_through is null or length(btrim(coalesce(customer_scope,''))) not between 5 and 8000 or length(btrim(coalesce(terms,''))) not between 5 and 4000 or tax_pct is null or tax_pct::text in ('NaN','Infinity','-Infinity') or tax_pct<0 or tax_pct>100 or tax_pct<>round(tax_pct,4) or advance_pct is null or advance_pct::text in ('NaN','Infinity','-Infinity') or advance_pct<0 or advance_pct>100 or advance_pct<>round(advance_pct,4) or (quoted_price is not null and (quoted_price::text in ('NaN','Infinity','-Infinity') or quoted_price<=0 or quoted_price<>round(quoted_price,2) or quoted_price>999999999999)) then raise exception 'Valid quotation scope, price, tax, payment terms and validity required';end if;
 -- Lock budget before project, consistent with approve_project_budget.
 select * into b from public.project_budget_versions where id=target_budget and project_id=target_project for update;
 if not found then raise exception 'Approved project budget required';end if;
 select * into p from public.projects where id=target_project for update;
 if not found then raise exception 'Project not found';end if;
 price:=coalesce(quoted_price,b.target_sale_price);
 select * into q from private.project_quotations where id=command_id;
 if found then
   if q.project_id=target_project and q.budget_version_id=target_budget and q.created_by=actor and q.sale_price=price and q.tax_rate=tax_pct and q.valid_until=valid_through and q.scope_text=btrim(customer_scope) and q.payment_terms=btrim(terms) and q.deposit_pct=advance_pct and q.price_reason is not distinct from nullif(btrim(price_change_reason),'') then return to_jsonb(q);end if;
   raise exception 'Quotation command already used';
 end if;
 if p.lifecycle not in ('draft','planning','ready_for_activation','active','on_hold') then raise exception 'Open project required for commercial changes';end if;
 if b.status<>'approved' or b.expected_total_cost<=0 or b.target_sale_price<=0 or not exists(select 1 from public.project_budget_items i where i.budget_version_id=b.id and i.total_with_waste>0) then raise exception 'Approved project budget required';end if;
 select c.name into customer_name from public.customers c where c.id=p.customer_id and c.archived_at is null;
 if customer_name is null then raise exception 'Active project customer required';end if;
 if valid_through<current_date then raise exception 'Quotation validity cannot be in the past';end if;
 if price<>b.target_sale_price and length(btrim(coalesce(price_change_reason,'')))<5 then raise exception 'Quotation price override reason required';end if;
 if exists(select 1 from private.project_quotations x where x.project_id=p.id and x.status in ('draft','approved','sent','accepted','contracted')) then raise exception 'Resolve the existing quotation before creating a new version';end if;
 select coalesce(max(version_no),0)+1 into v from private.project_quotations where project_id=p.id;
 insert into private.project_quotations(id,project_id,budget_version_id,version_no,quotation_number,customer_id,customer_name,project_name,project_code,location,delivery_date,currency,estimated_cost,budget_price,sale_price,price_reason,tax_rate,scope_text,payment_terms,deposit_pct,valid_until,created_by)
 values(command_id,p.id,b.id,v,'QT-'||p.project_code||'-'||lpad(v::text,3,'0'),p.customer_id,customer_name,p.project_name,p.project_code,p.location,p.delivery_date,b.currency,b.expected_total_cost,b.target_sale_price,price,nullif(btrim(price_change_reason),''),tax_pct,btrim(customer_scope),btrim(terms),advance_pct,valid_through,actor) returning * into q;
 insert into private.project_quotation_events(quotation_id,event_type,reason,actor_id) values(q.id,'draft','إنشاء عرض سعر من ميزانية معتمدة',actor);
 perform private.project_budget_activity(p.id,'quotation_created','تم إنشاء عرض سعر',jsonb_build_object('quotation_id',q.id,'quotation_number',q.quotation_number));
 return to_jsonb(q);
end $fn$;

create function public.advance_project_quotation(target_quotation uuid,target_status text,decision_reason text)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare q private.project_quotations%rowtype;p public.projects%rowtype; actor uuid:=auth.uid(); pid uuid; bstatus text;
begin
 select project_id into pid from private.project_quotations where id=target_quotation;
 if not private.project_commercial_allowed(pid,case when target_status in ('approved','accepted','declined','withdrawn') then 'approve' else 'create' end) then raise exception using errcode='42501',message='Project quotation decision access required';end if;
 if target_status is null or target_status not in ('approved','sent','accepted','declined','withdrawn') or length(btrim(coalesce(decision_reason,''))) not between 3 and 2000 then raise exception 'Documented quotation decision required';end if;
 select * into p from public.projects where id=pid for update;
 select * into q from private.project_quotations where id=target_quotation for update;
 if not found then raise exception 'Quotation not found';end if;
 if q.status=target_status then return to_jsonb(q);end if;
 if p.lifecycle not in ('draft','planning','ready_for_activation','active','on_hold') then raise exception 'Open project required for commercial changes';end if;
 if not ((q.status='draft' and target_status in ('approved','withdrawn')) or (q.status='approved' and target_status in ('sent','withdrawn')) or (q.status='sent' and target_status in ('accepted','declined','withdrawn'))) then raise exception 'Invalid quotation status transition';end if;
 if target_status in ('approved','sent','accepted') and q.valid_until<current_date then raise exception 'Quotation has expired';end if;
 if target_status in ('approved','sent','accepted') and (p.customer_id is distinct from q.customer_id or not exists(select 1 from public.customers c where c.id=q.customer_id and c.archived_at is null)) then raise exception 'Active project customer required';end if;
 if target_status in ('approved','sent') and not exists(select 1 from public.project_budget_versions b where b.id=q.budget_version_id and b.status='approved') then raise exception 'Quotation budget has been superseded';end if;
 update private.project_quotations set status=target_status where id=q.id returning * into q;
 insert into private.project_quotation_events(quotation_id,event_type,reason,actor_id) values(q.id,target_status,btrim(decision_reason),actor);
 perform private.project_budget_activity(pid,'quotation_'||target_status,'تحديث حالة عرض السعر',jsonb_build_object('quotation_id',q.id,'quotation_number',q.quotation_number,'status',target_status));
 return to_jsonb(q);
end $fn$;

create function public.confirm_project_contract(target_quotation uuid,signed_reference text,signed_date date)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare q private.project_quotations%rowtype;p public.projects%rowtype;c private.project_contracts%rowtype;pid uuid;actor uuid:=auth.uid();accepted_on date;
begin
 select project_id into pid from private.project_quotations where id=target_quotation;
 if not private.project_commercial_allowed(pid,'contract') then raise exception using errcode='42501',message='Project contract approval access required';end if;
 if length(btrim(coalesce(signed_reference,''))) not between 3 and 2000 or signed_date is null or signed_date>current_date then raise exception 'Signed contract reference and valid date required';end if;
 select * into p from public.projects where id=pid for update;
 select * into q from private.project_quotations where id=target_quotation for update;
 select * into c from private.project_contracts where project_id=pid;
 if found then
   if c.quotation_id=q.id and c.signed_reference=btrim($2) and c.signed_date=$3 then return to_jsonb(c);end if;
   raise exception 'Project already has a contract';
 end if;
 if p.lifecycle not in ('draft','planning','ready_for_activation','active','on_hold') then raise exception 'Open project required for commercial changes';end if;
 if q.status is distinct from 'accepted' then raise exception 'Customer accepted quotation required';end if;
 select e.occurred_at::date into accepted_on from private.project_quotation_events e where e.quotation_id=q.id and e.event_type='accepted';
 if accepted_on is null or signed_date<accepted_on then raise exception 'Contract date cannot precede recorded customer acceptance';end if;
 if p.customer_id is distinct from q.customer_id or not exists(select 1 from public.customers c2 where c2.id=q.customer_id and c2.archived_at is null) then raise exception 'Active project customer required';end if;
 insert into private.project_contracts(project_id,quotation_id,contract_number,signed_reference,signed_date,created_by) values(pid,q.id,'CT-'||q.quotation_number,btrim($2),$3,actor) returning * into c;
 update private.project_quotations set status='contracted' where id=q.id;
 insert into private.project_quotation_events(quotation_id,event_type,reason,actor_id) values(q.id,'contracted',btrim($2),actor);
 perform private.project_budget_activity(pid,'contract_confirmed','تم توثيق التعاقد',jsonb_build_object('contract_id',c.id,'contract_number',c.contract_number,'quotation_id',q.id));
 return to_jsonb(c);
end $fn$;

revoke all on function private.project_commercial_allowed(uuid,text),private.project_commercial_guard() from public,anon,authenticated;

revoke all on function public.get_project_commercial(uuid) from public,anon;

grant execute on function public.get_project_commercial(uuid) to authenticated;

revoke all on function public.create_project_quotation(uuid,uuid,numeric,numeric,date,text,text,numeric,text,uuid) from public,anon;

grant execute on function public.create_project_quotation(uuid,uuid,numeric,numeric,date,text,text,numeric,text,uuid) to authenticated;

revoke all on function public.advance_project_quotation(uuid,text,text) from public,anon;

grant execute on function public.advance_project_quotation(uuid,text,text) to authenticated;

revoke all on function public.confirm_project_contract(uuid,text,date) from public,anon;

grant execute on function public.confirm_project_contract(uuid,text,date) to authenticated;

-- RELEASE SOURCE: docs/uat-procurement-workflow-policy.sql

create table private.procurement_policy_versions(
 version_no bigint primary key,
 mode text not null check(mode in ('standard','quick')),
 max_order_amount numeric(18,2) not null check(max_order_amount>=0),
 allow_manager boolean not null,
 currency text not null,
 reason text not null,
 changed_by uuid references public.profiles(id),
 changed_at timestamptz not null default now(),
 check((mode='standard' and max_order_amount=0 and not allow_manager) or (mode='quick' and max_order_amount>0))
);

insert into private.procurement_policy_versions(version_no,mode,max_order_amount,allow_manager,currency,reason)
values(1,'standard',0,false,private.current_base_currency(),'Initial policy: existing procurement workflow unchanged');

create table private.procurement_quick_commands(
 command_id uuid primary key,
 order_id uuid not null unique references public.purchase_orders(id) on delete restrict,
 request_id uuid not null unique references public.purchase_requests(id) on delete restrict,
 policy_version bigint not null references private.procurement_policy_versions(version_no),
 actor_id uuid not null references public.profiles(id),
 payload jsonb not null,
 created_at timestamptz not null default now()
);

alter table private.procurement_policy_versions enable row level security;

alter table private.procurement_quick_commands enable row level security;

revoke all on private.procurement_policy_versions,private.procurement_quick_commands from public,anon,authenticated;

create function public.get_procurement_workflow_policy()
returns jsonb language plpgsql stable security definer set search_path to '' as $fn$
declare p private.procurement_policy_versions%rowtype; role_name text:=public.current_identity_role();
begin
 if auth.uid() is null or not public.is_current_profile_active() or coalesce(role_name,'') not in ('owner','manager','accountant','production') then raise exception using errcode='42501',message='Procurement access required';end if;
 select * into p from private.procurement_policy_versions order by version_no desc limit 1;
 return jsonb_build_object('version_no',p.version_no,'mode',p.mode,'max_order_amount',p.max_order_amount,'allow_manager',p.allow_manager,'currency',p.currency,'current_currency',private.current_base_currency(),'can_configure',role_name='owner','can_quick',p.mode='quick' and p.currency=private.current_base_currency() and (role_name='owner' or (role_name='manager' and p.allow_manager)), 'history',case when role_name='owner' then (select coalesce(jsonb_agg(to_jsonb(v) order by v.version_no desc),'[]'::jsonb) from private.procurement_policy_versions v) else '[]'::jsonb end);
end $fn$;

create function public.save_procurement_workflow_policy(expected_version bigint,new_mode text,max_amount numeric,manager_allowed boolean,change_reason text)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare old_policy private.procurement_policy_versions%rowtype; new_policy private.procurement_policy_versions%rowtype;actor uuid:=auth.uid();
begin
 if actor is null or not public.is_current_profile_active() or public.current_identity_role() is distinct from 'owner' then raise exception using errcode='42501',message='Owner only procurement policy';end if;
 if new_mode is null or new_mode not in ('standard','quick') or max_amount is null or max_amount::text in ('NaN','Infinity','-Infinity') or max_amount<0 or max_amount<>round(max_amount,2) or max_amount>999999999999 or manager_allowed is null or length(btrim(coalesce(change_reason,''))) not between 5 and 2000 or (new_mode='standard' and (max_amount<>0 or manager_allowed)) or (new_mode='quick' and max_amount<=0) then raise exception 'Invalid procurement policy settings';end if;
 perform pg_catalog.pg_advisory_xact_lock(913406,1);
 select * into old_policy from private.procurement_policy_versions order by version_no desc limit 1;
 if old_policy.version_no is distinct from expected_version then raise exception 'Procurement policy changed; refresh';end if;
 if old_policy.mode=new_mode and old_policy.max_order_amount=max_amount and old_policy.allow_manager=manager_allowed and old_policy.currency=private.current_base_currency() then return public.get_procurement_workflow_policy();end if;
 insert into private.procurement_policy_versions(version_no,mode,max_order_amount,allow_manager,currency,reason,changed_by)
 values(old_policy.version_no+1,new_mode,max_amount,manager_allowed,private.current_base_currency(),btrim(change_reason),actor) returning * into new_policy;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data,metadata)
 values('procurement_policy_versions',new_policy.version_no::text,'procurement_policy_changed',actor,to_jsonb(old_policy),to_jsonb(new_policy),jsonb_build_object('source','procurement_workflow_policy'));
 return public.get_procurement_workflow_policy();
end $fn$;

create function public.create_quick_purchase_order(payload jsonb,expected_policy_version bigint,command_id uuid)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare policy private.procurement_policy_versions%rowtype; cmd private.procurement_quick_commands%rowtype; actor uuid:=auth.uid();role_name text:=public.current_identity_role(); pid uuid:=nullif(payload->>'project_id','')::uuid; supplier uuid:=nullif(payload->>'supplier_id','')::uuid; req uuid; po public.purchase_orders%rowtype; line jsonb; mat public.materials%rowtype; qty numeric;price numeric;tax_pct numeric; net numeric; vat numeric; total numeric:=0; subtotal numeric:=0; tax_total numeric:=0; seq integer:=0; req_lines jsonb:='[]'::jsonb; normalized jsonb:='[]'::jsonb; budget_id uuid; req_result jsonb; base_currency text:=private.current_base_currency(); r public.purchase_request_items%rowtype; bid uuid;
begin
 if actor is null or not public.is_current_profile_active() or coalesce(role_name,'') not in ('owner','manager') then raise exception using errcode='42501',message='Quick purchase access denied';end if;
 if command_id is null or expected_policy_version is null then raise exception 'Quick purchase command required';end if;
 perform pg_catalog.pg_advisory_xact_lock(913406,1);
 select * into cmd from private.procurement_quick_commands c where c.command_id=$3;
 if found then
   if cmd.actor_id=actor and cmd.payload=payload and cmd.policy_version=expected_policy_version then return (select to_jsonb(o)||jsonb_build_object('idempotent_replay',true) from public.purchase_orders o where o.id=cmd.order_id);end if;
   raise exception 'Quick purchase command already used';
 end if;
 select * into policy from private.procurement_policy_versions order by version_no desc limit 1;
 if policy.version_no<>expected_policy_version then raise exception 'Procurement policy changed; refresh';end if;
 if policy.mode<>'quick' or (role_name='manager' and not policy.allow_manager) then raise exception using errcode='42501',message='Quick purchase disabled for this role';end if;
 if policy.currency<>base_currency then raise exception 'Procurement policy currency changed; refresh policy';end if;
 if payload->>'currency' is distinct from base_currency then raise exception 'Quick purchase requires base currency';end if;
 if length(btrim(coalesce(payload->>'display_name',''))) not between 3 and 200 or length(btrim(coalesce(payload->>'reason',''))) not between 3 and 2000 or supplier is null or jsonb_typeof(payload->'items') is distinct from 'array' then raise exception 'Quick purchase details required';end if;
 if jsonb_array_length(payload->'items') not between 1 and 50 then raise exception 'Quick purchase details required';end if;
 if not exists(select 1 from public.suppliers s where s.id=supplier and s.archived_at is null) then raise exception 'Active supplier required';end if;
 if pid is not null then
   perform 1 from public.projects p where p.id=pid and p.lifecycle='active' for update;
   if not found then raise exception 'Active project required';end if;
   select id into bid from public.project_budget_versions where project_id=pid and status='approved' order by version_number desc limit 1;
   if bid is null then raise exception 'Quick purchase requires approved project budget';end if;
 end if;
 for line in select value from jsonb_array_elements(payload->'items') loop
   seq:=seq+1;
   select * into mat from public.materials where id=nullif(line->>'material_id','')::uuid and active;
   if not found or not exists(select 1 from public.inventory_items i where i.material_id=mat.id and i.active) then raise exception 'Quick purchase requires active stock material';end if;
   qty:=(line->>'quantity')::numeric;price:=(line->>'unit_price')::numeric;tax_pct:=(line->>'tax_rate')::numeric;budget_id:=nullif(line->>'budget_item_id','')::uuid;
   if qty is null or price is null or tax_pct is null or qty::text in ('NaN','Infinity','-Infinity') or price::text in ('NaN','Infinity','-Infinity') or tax_pct::text in ('NaN','Infinity','-Infinity') or qty<=0 or price<=0 or qty>1000000000 or price>1000000000 or qty<>round(qty,4) or price<>round(price,4) or tax_pct<0 or tax_pct>100 or tax_pct<>round(tax_pct,4) then raise exception 'Invalid quick purchase quantity or price';end if;
   if pid is not null and (budget_id is null or not exists(select 1 from public.project_budget_items i where i.id=budget_id and i.budget_version_id=bid and btrim(i.unit)=btrim(mat.unit))) then raise exception 'Quick purchase requires matching approved budget item and unit';end if;
   if pid is null and budget_id is not null then raise exception 'Quick purchase budget item requires project';end if;
   net:=round(qty*price,2);vat:=round(qty*price*tax_pct/100,2);
   if net<=0 then raise exception 'Invalid quick purchase quantity or price';end if;
   subtotal:=subtotal+net;tax_total:=tax_total+vat;total:=total+net+vat;
   req_lines:=req_lines||jsonb_build_array(jsonb_build_object('material_id',mat.id,'description',mat.name,'quantity',qty,'unit',mat.unit,'estimated_unit_cost',price,'budget_item_id',budget_id,'sequence',seq));
   normalized:=normalized||jsonb_build_array(jsonb_build_object('sequence',seq,'unit_price',price,'tax_amount',vat));
 end loop;
 if total>policy.max_order_amount then raise exception 'Quick purchase exceeds policy limit';end if;
 req_result:=public.save_purchase_request_v2(jsonb_build_object('display_name',btrim(payload->>'display_name'),'project_id',pid,'priority','normal','justification','شراء مباشر: '||btrim(payload->>'reason'),'items',req_lines));
 req:=(req_result->>'id')::uuid;
 perform public.submit_purchase_request(req);
 if jsonb_array_length(private.purchase_request_budget_variances(req))>0 then raise exception 'Quick purchase budget exception requires standard workflow';end if;
 perform public.decide_purchase_request(req,true,null);
 insert into public.purchase_orders(id,purchase_request_id,selected_quote_id,supplier_id,project_id,currency,base_currency,exchange_rate,rate_date,base_total_amount,status,subtotal,tax_amount,total_amount,discount_amount,created_by,display_name,notes)
 values(command_id,req,null,supplier,pid,base_currency,base_currency,1,current_date,total,'draft',subtotal,tax_total,total,0,actor,btrim(payload->>'display_name'),'شراء مباشر دون عرض مورد منفصل: '||btrim(payload->>'reason')) returning * into po;
 for r in select * from public.purchase_request_items where purchase_request_id=req order by sequence loop
   select value into line from jsonb_array_elements(normalized) where (value->>'sequence')::integer=r.sequence;
   insert into public.purchase_order_items(purchase_order_id,purchase_request_item_id,material_id,description,quantity,unit,unit_price,discount_amount,tax_amount,budget_item_id,sequence)
   values(po.id,r.id,r.material_id,r.description,r.quantity,r.unit,(line->>'unit_price')::numeric,0,(line->>'tax_amount')::numeric,r.budget_item_id,r.sequence);
 end loop;
 if (select sum(line_total) from public.purchase_order_items where purchase_order_id=po.id)<>total then raise exception 'Quick purchase total mismatch';end if;
 perform public.approve_purchase_order(po.id);
 update public.purchase_requests set status='converted',converted_at=now(),updated_at=now() where id=req;
 insert into private.procurement_quick_commands(command_id,order_id,request_id,policy_version,actor_id,payload) values(command_id,po.id,req,policy.version_no,actor,payload);
 select * into po from public.purchase_orders where id=po.id;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata) values('purchase_orders',po.id::text,'quick_purchase_approved',actor,to_jsonb(po),jsonb_build_object('policy_version',policy.version_no,'limit',policy.max_order_amount,'reason',btrim(payload->>'reason'),'request_id',req,'supplier_quote_required',false,'approval','authorized_same_actor'));
 return to_jsonb(po);
end $fn$;

revoke all on function public.get_procurement_workflow_policy() from public,anon;

grant execute on function public.get_procurement_workflow_policy() to authenticated;

revoke all on function public.save_procurement_workflow_policy(bigint,text,numeric,boolean,text) from public,anon;

grant execute on function public.save_procurement_workflow_policy(bigint,text,numeric,boolean,text) to authenticated;

revoke all on function public.create_quick_purchase_order(jsonb,bigint,uuid) from public,anon;

grant execute on function public.create_quick_purchase_order(jsonb,bigint,uuid) to authenticated;

-- RELEASE SOURCE: docs/uat-unified-supplier-settlement.sql

-- Preserve the asset-only reporting view; expand only settlement document discovery.
create or replace function private.commercial_settlement_document_rows()
returns table(document_type text,id uuid,party_type text,party_id uuid,asset_code text,event_kind text,reference text,entry_date date,due_date date,amount numeric,vat numeric,total numeric,allocated numeric,unallocated numeric,journal_id uuid)
language sql stable set search_path to ''
as $fn$
 select * from private.fa_credit_document_rows()
 union all
 select 'purchase'::text,i.id,'supplier'::text,i.supplier_id,'—'::text,'procurement'::text,i.invoice_number,i.invoice_date,i.due_date,i.subtotal-i.discount_amount,i.tax_amount,i.total_amount,
 i.total_amount-private.supplier_advance_target_remaining('supplier_invoice',i.id,i.supplier_id),
 private.supplier_advance_target_remaining('supplier_invoice',i.id,i.supplier_id),null::uuid
 from public.supplier_invoices i
 where i.status in ('approved','paid') and i.total_amount>0
 and i.currency=i.base_currency and i.exchange_rate=1
 and not exists(select 1 from private.asset_capitalizations c where c.supplier_invoice_id=i.id);
$fn$;

revoke all on function private.commercial_settlement_document_rows() from public,anon,authenticated;

CREATE OR REPLACE FUNCTION public.get_commercial_advance_workspace(party_type text, target_party uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  result jsonb;
  project_targets jsonb:='[]'::jsonb;
  normalized_allocations jsonb:='[]'::jsonb;
begin
  result:=public.get_commercial_advance_workspace_core(party_type,target_party);
  if party_type='supplier' then
    if not private.commercial_page_allowed('suppliers') then raise exception using errcode='42501',message='Commercial party permission required';end if;
    return jsonb_set(result,'{transactions}',(select coalesce(jsonb_agg(t||jsonb_build_object('has_active_allocations',coalesce((t->>'has_active_allocations')::boolean,false) or exists(select 1 from private.fa_credit_allocations_active() x where x.supplier_payment_id=(t->>'id')::uuid)) order by t->>'date' desc),'[]'::jsonb) from jsonb_array_elements(result->'transactions') t),true);
  end if;
  if party_type<>'customer' then return result; end if;

  select coalesce(jsonb_agg(jsonb_build_object(
    'type','project',
    'id',p.id,
    'date',coalesce(p.project_closed_at,p.lifecycle_changed_at,p.delivery_date::timestamptz,p.updated_at)::date,
    'label','مشروع · '||coalesce(p.project_code||' · ','')||coalesce(p.project_name,'مشروع'),
    'document_amount',p.revenue,
    'remaining_amount',private.customer_advance_target_remaining('project',p.id,target_party)
  ) order by coalesce(p.project_closed_at,p.lifecycle_changed_at,p.updated_at),p.project_code),'[]'::jsonb)
  into project_targets
  from public.projects p
  where p.customer_id=target_party
    and p.lifecycle='closed'
    and coalesce(p.revenue,0)>0
    and private.customer_advance_target_remaining('project',p.id,target_party)>0;

  result:=jsonb_set(
    result,
    '{targets}',
    coalesce(result->'targets','[]'::jsonb)||project_targets,
    true
  );

  select coalesce(jsonb_agg(
    case when allocation->>'target_type'='project'
      then jsonb_set(allocation,'{target_label}',to_jsonb('مشروع'::text),true)
      else allocation end
  ),'[]'::jsonb)
  into normalized_allocations
  from jsonb_array_elements(coalesce(result->'allocations','[]'::jsonb)) allocation;

  result:=jsonb_set(result,'{allocations}',normalized_allocations,true);
  return result;
end
$function$;

CREATE OR REPLACE FUNCTION public.get_fixed_asset_credit_settlement_workspace(party_type text, target_party uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare result jsonb;docs jsonb;sources jsonb;allocs jsonb;
begin
 if party_type not in ('supplier','customer') or not private.commercial_payment_allowed() or not private.commercial_page_allowed(case when party_type='supplier' then 'suppliers' else 'customers' end) then raise exception using errcode='42501',message='Commercial party permission required';end if;
 select coalesce(jsonb_agg(to_jsonb(d) order by d.entry_date,d.reference),'[]'::jsonb) into docs from private.commercial_settlement_document_rows() d where d.party_type=get_fixed_asset_credit_settlement_workspace.party_type and d.party_id=target_party;
 if party_type='supplier' then
 select coalesce(jsonb_agg(to_jsonb(x) order by x.date,x.id),'[]'::jsonb) into sources from (
 select p.id,p.payment_date date,p.amount,p.settlement_amount,p.note,p.settlement_amount-coalesce((select sum(a.amount) from private.fa_credit_allocations_active() a where a.supplier_payment_id=p.id),0) available
 from public.supplier_payments p where p.supplier_id=target_party and p.status='posted' and p.transaction_classification is not null and p.settlement_amount>0 and not exists(select 1 from private.asset_capitalizations c where c.supplier_payment_id=p.id)) x where x.available>0;
 else
 select coalesce(jsonb_agg(to_jsonb(x) order by x.date,x.id),'[]'::jsonb) into sources from (
 select p.id,p.receipt_date date,p.amount,p.settlement_amount,p.note,p.settlement_amount-coalesce((select sum(a.amount) from private.fa_credit_allocations_active() a where a.customer_receipt_id=p.id),0) available
 from public.customer_receipts p where p.customer_id=target_party and p.status='posted' and p.transaction_classification is not null and p.settlement_amount>0) x where x.available>0;
 end if;
 select coalesce(jsonb_agg(to_jsonb(a)||jsonb_build_object('active',coalesce(p.status='posted' or r.status='posted',false) and a.unlinked_at is null,'reference',d.reference,'source_date',coalesce(p.payment_date,r.receipt_date)) order by a.created_at desc),'[]'::jsonb) into allocs
 from private.fixed_asset_credit_allocations a join private.commercial_settlement_document_rows() d on (a.lifecycle_event_id=d.id and d.document_type='lifecycle') or (a.supplier_invoice_id=d.id and d.document_type='purchase')
 left join public.supplier_payments p on p.id=a.supplier_payment_id left join public.customer_receipts r on r.id=a.customer_receipt_id
 where d.party_type=get_fixed_asset_credit_settlement_workspace.party_type and d.party_id=target_party;
 return jsonb_build_object('documents',docs,'sources',sources,'allocations',allocs,'can_unlink',public.is_current_profile_active() and public.current_identity_role() in ('owner','manager'),'party_due',case when party_type='supplier' then private.supplier_due(target_party) else private.customer_due(target_party) end);
end $function$;

CREATE OR REPLACE FUNCTION public.link_fixed_asset_credit_settlement(document_type text, target_document uuid, source_transaction uuid, allocation_amount numeric, command_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare d record;a private.fixed_asset_credit_allocations%rowtype;p public.supplier_payments%rowtype;r public.customer_receipts%rowtype;available numeric;source_date date;
begin
 if not private.commercial_payment_allowed() or not public.is_current_profile_active() then raise exception using errcode='42501',message='Finance payment permission required';end if;
 if document_type not in ('purchase','lifecycle') or target_document is null or source_transaction is null or command_id is null or allocation_amount is null or allocation_amount::text in ('NaN','Infinity','-Infinity') or allocation_amount<=0 or allocation_amount<>round(allocation_amount,2) then raise exception using errcode='22023',message='Valid settlement allocation required';end if;
 perform private.fa_depreciation_lock();
 select * into d from private.commercial_settlement_document_rows() x where x.document_type=link_fixed_asset_credit_settlement.document_type and x.id=target_document;
 if not found then raise exception using errcode='23514',message='Posted credit document required';end if;
 if not private.commercial_page_allowed(case when d.party_type='supplier' then 'suppliers' else 'customers' end) then raise exception using errcode='42501',message='Commercial party permission required';end if;
 -- Serialize against native allocations and settlement reversals.
 if d.party_type='supplier' then
 perform 1 from public.suppliers where id=d.party_id for update;
 select * into strict p from public.supplier_payments where id=source_transaction for update;
 if p.supplier_id<>d.party_id or p.status<>'posted' or p.transaction_classification is null or exists(select 1 from private.asset_capitalizations c where c.supplier_payment_id=p.id) then raise exception using errcode='23514',message='Posted settlement for the same supplier required';end if;
 available:=p.settlement_amount-coalesce((select sum(x.amount) from private.fa_credit_allocations_active() x where x.supplier_payment_id=p.id),0);source_date:=p.payment_date;
 else
 perform 1 from public.customers where id=d.party_id for update;
 select * into strict r from public.customer_receipts where id=source_transaction for update;
 if r.customer_id<>d.party_id or r.status<>'posted' or r.transaction_classification is null then raise exception using errcode='23514',message='Posted settlement for the same customer required';end if;
 available:=r.settlement_amount-coalesce((select sum(x.amount) from private.fa_credit_allocations_active() x where x.customer_receipt_id=r.id),0);source_date:=r.receipt_date;
 end if;
 select * into a from private.fixed_asset_credit_allocations q where q.command_id=link_fixed_asset_credit_settlement.command_id;
 if found then
 if a.created_by=auth.uid() and coalesce(a.lifecycle_event_id,a.supplier_invoice_id)=target_document and coalesce(a.supplier_payment_id,a.customer_receipt_id)=source_transaction and a.amount=allocation_amount then if a.unlinked_at is not null then raise exception using errcode='23514',message='Settlement allocation was unlinked; use a new command';end if;return a.id;end if;
 raise exception using errcode='23514',message='Settlement allocation command already used';end if;
 if d.party_type='supplier' and document_type='purchase' then
   perform 1 from public.supplier_invoices i where i.id=target_document and i.supplier_id=d.party_id and i.status in ('approved','paid') for update;
   if not found then raise exception 'Posted supplier invoice required';end if;
 end if;
 select * into strict d from private.commercial_settlement_document_rows() x where x.document_type=link_fixed_asset_credit_settlement.document_type and x.id=target_document;
 if source_date<d.entry_date or allocation_amount>least(available,d.unallocated) then raise exception using errcode='23514',message='Allocation exceeds document or available settlement, or payment predates invoice';end if;
 insert into private.fixed_asset_credit_allocations(command_id,lifecycle_event_id,supplier_invoice_id,supplier_payment_id,customer_receipt_id,amount,created_by)
 values(command_id,case when document_type='lifecycle' then target_document end,case when document_type='purchase' then target_document end,case when d.party_type='supplier' then source_transaction end,case when d.party_type='customer' then source_transaction end,allocation_amount,auth.uid()) returning * into a;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('fixed_asset_credit_allocations',a.id::text,'fixed_asset_credit_settlement_linked',auth.uid(),to_jsonb(a));
 return a.id;
end $function$;

CREATE OR REPLACE FUNCTION public.unlink_fixed_asset_credit_settlement(target_allocation uuid, reason text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare a private.fixed_asset_credit_allocations%rowtype;q private.fixed_asset_credit_allocations%rowtype;d record;why text:=btrim(reason);
begin
 if not private.commercial_payment_allowed() or not public.is_current_profile_active() or public.current_identity_role() not in ('owner','manager') then raise exception using errcode='42501',message='Owner or manager payment permission required';end if;
 if why is null or length(regexp_replace(why,'[[:space:]]','','g'))<10 or length(why)>2000 then raise exception using errcode='22023',message='Decision reason requires 10 non-whitespace characters';end if;
 perform private.fa_depreciation_lock();
 select * into strict a from private.fixed_asset_credit_allocations where id=target_allocation for update;
 if a.unlinked_at is not null then return a.id;end if;
 select * into strict d from private.commercial_settlement_document_rows() x where x.id=coalesce(a.lifecycle_event_id,a.supplier_invoice_id) and x.document_type=case when a.lifecycle_event_id is not null then 'lifecycle' else 'purchase' end;
 if d.party_type='supplier' then perform 1 from public.suppliers where id=d.party_id for update;else perform 1 from public.customers where id=d.party_id for update;end if;
 update private.fixed_asset_credit_allocations set unlinked_by=auth.uid(),unlinked_at=now(),unlink_reason=why where id=a.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_asset_credit_allocations',a.id::text,'fixed_asset_credit_settlement_unlinked',auth.uid(),to_jsonb(a),to_jsonb(q));
 return a.id;
end $function$;


-- Existing settlement links use the same source pool, so neither old nor new UI can double-allocate.
create or replace function private.guard_linked_supplier_settlement()
returns trigger language plpgsql security definer set search_path to '' as $fn$
begin
 if tg_table_name='supplier_payments' then
  if (tg_op='DELETE' or (old.status='posted' and new.status is distinct from 'posted'))
   and exists(select 1 from private.fa_credit_allocations_active() a where a.supplier_payment_id=old.id)
  then raise exception using errcode='23514',message='Unlink active supplier settlement allocations first';end if;
 elsif tg_table_name='supplier_invoices' then
  if (tg_op='DELETE' or (new.status not in ('approved','paid') or new.total_amount is distinct from old.total_amount or new.supplier_id is distinct from old.supplier_id or new.currency is distinct from old.currency or new.base_currency is distinct from old.base_currency or new.exchange_rate is distinct from old.exchange_rate))
   and exists(select 1 from private.fa_credit_allocations_active() a where a.supplier_invoice_id=old.id)
  then raise exception using errcode='23514',message='Unlink active supplier settlement allocations before changing invoice';end if;
 end if;
 if tg_op='DELETE' then return old;end if;return new;
end $fn$;

revoke all on function private.guard_linked_supplier_settlement() from public,anon,authenticated;

drop trigger if exists guard_linked_supplier_settlement_payment on public.supplier_payments;

create trigger guard_linked_supplier_settlement_payment before delete or update of status on public.supplier_payments for each row execute function private.guard_linked_supplier_settlement();

drop trigger if exists guard_linked_supplier_settlement_invoice on public.supplier_invoices;

create trigger guard_linked_supplier_settlement_invoice before delete or update of status,total_amount,supplier_id,currency,base_currency,exchange_rate on public.supplier_invoices for each row execute function private.guard_linked_supplier_settlement();

-- RELEASE SOURCE: docs/uat-procurement-independent-approvals.sql

alter table private.procurement_policy_versions
 add column if not exists request_merge_limit numeric(18,2) not null default 0 check(request_merge_limit>=0),
 add column if not exists request_merge_manager boolean not null default false,
 add column if not exists order_merge_limit numeric(18,2) not null default 0 check(order_merge_limit>=0),
 add column if not exists order_merge_manager boolean not null default false;

CREATE OR REPLACE FUNCTION public.get_procurement_workflow_policy()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare p private.procurement_policy_versions%rowtype; role_name text:=public.current_identity_role();
begin
 if auth.uid() is null or not public.is_current_profile_active() or coalesce(role_name,'') not in ('owner','manager','accountant','production') then raise exception using errcode='42501',message='Procurement access required';end if;
 select * into p from private.procurement_policy_versions order by version_no desc limit 1;
 return jsonb_build_object('version_no',p.version_no,'mode',p.mode,'max_order_amount',p.max_order_amount,'allow_manager',p.allow_manager,'currency',p.currency,'current_currency',private.current_base_currency(),'can_configure',role_name='owner','can_quick',p.mode='quick' and p.currency=private.current_base_currency() and (role_name='owner' or (role_name='manager' and p.allow_manager)), 'request_merge_limit',p.request_merge_limit,'request_merge_manager',p.request_merge_manager,'order_merge_limit',p.order_merge_limit,'order_merge_manager',p.order_merge_manager,'can_merge_request',p.request_merge_limit>0 and p.currency=private.current_base_currency() and (role_name='owner' or (role_name='manager' and p.request_merge_manager)),'can_merge_order',p.order_merge_limit>0 and p.currency=private.current_base_currency() and (role_name='owner' or (role_name='manager' and p.order_merge_manager)), 'history',case when role_name='owner' then (select coalesce(jsonb_agg(to_jsonb(v) order by v.version_no desc),'[]'::jsonb) from private.procurement_policy_versions v) else '[]'::jsonb end);
end $function$;

CREATE OR REPLACE FUNCTION public.save_procurement_workflow_policy_v2(expected_version bigint, new_mode text, max_amount numeric, manager_allowed boolean, change_reason text, request_limit numeric, request_manager boolean, order_limit numeric, order_manager boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare old_policy private.procurement_policy_versions%rowtype; new_policy private.procurement_policy_versions%rowtype;actor uuid:=auth.uid();
begin
 if actor is null or not public.is_current_profile_active() or public.current_identity_role() is distinct from 'owner' then raise exception using errcode='42501',message='Owner only procurement policy';end if;
 if new_mode is null or new_mode not in ('standard','quick') or max_amount is null or max_amount::text in ('NaN','Infinity','-Infinity') or max_amount<0 or max_amount<>round(max_amount,2) or max_amount>999999999999 or manager_allowed is null or length(btrim(coalesce(change_reason,''))) not between 5 and 2000 or (new_mode='standard' and (max_amount<>0 or manager_allowed)) or (new_mode='quick' and max_amount<=0) then raise exception 'Invalid procurement policy settings';end if;
 if request_limit is null or order_limit is null or request_manager is null or order_manager is null or request_limit::text in ('NaN','Infinity','-Infinity') or order_limit::text in ('NaN','Infinity','-Infinity') or request_limit<0 or order_limit<0 or request_limit>999999999999 or order_limit>999999999999 or request_limit<>round(request_limit,2) or order_limit<>round(order_limit,2) or (request_limit=0 and request_manager) or (order_limit=0 and order_manager) then raise exception 'Invalid stage approval settings';end if;
 perform pg_catalog.pg_advisory_xact_lock(913406,1);
 select * into old_policy from private.procurement_policy_versions order by version_no desc limit 1;
 if old_policy.version_no is distinct from expected_version then raise exception 'Procurement policy changed; refresh';end if;
 if old_policy.mode=new_mode and old_policy.max_order_amount=max_amount and old_policy.allow_manager=manager_allowed and old_policy.currency=private.current_base_currency() and old_policy.request_merge_limit=request_limit and old_policy.request_merge_manager=request_manager and old_policy.order_merge_limit=order_limit and old_policy.order_merge_manager=order_manager then return public.get_procurement_workflow_policy();end if;
 insert into private.procurement_policy_versions(version_no,mode,max_order_amount,allow_manager,currency,reason,changed_by,request_merge_limit,request_merge_manager,order_merge_limit,order_merge_manager)
 values(old_policy.version_no+1,new_mode,max_amount,manager_allowed,private.current_base_currency(),btrim(change_reason),actor,request_limit,request_manager,order_limit,order_manager) returning * into new_policy;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data,metadata)
 values('procurement_policy_versions',new_policy.version_no::text,'procurement_policy_changed',actor,to_jsonb(old_policy),to_jsonb(new_policy),jsonb_build_object('source','procurement_workflow_policy'));
 return public.get_procurement_workflow_policy();
end $function$;

create or replace function public.save_procurement_workflow_policy(expected_version bigint,new_mode text,max_amount numeric,manager_allowed boolean,change_reason text)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare p private.procurement_policy_versions%rowtype;
begin
 if auth.uid() is null or not public.is_current_profile_active() or public.current_identity_role() is distinct from 'owner' then raise exception using errcode='42501',message='Owner only procurement policy';end if;
 perform pg_catalog.pg_advisory_xact_lock(913406,1);
 select * into p from private.procurement_policy_versions order by version_no desc limit 1;
 return public.save_procurement_workflow_policy_v2(expected_version,new_mode,max_amount,manager_allowed,change_reason,p.request_merge_limit,p.request_merge_manager,p.order_merge_limit,p.order_merge_manager);
end $fn$;

-- Explicit combined actions only: ordinary manual approval paths remain available.
create or replace function public.submit_and_approve_purchase_request(target_request uuid,expected_policy_version bigint)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare p private.procurement_policy_versions%rowtype;r public.purchase_requests%rowtype;actor uuid:=auth.uid();role_name text:=public.current_identity_role();amount numeric;result jsonb;
begin
 if actor is null or not public.is_current_profile_active() or coalesce(role_name,'') not in ('owner','manager') then raise exception using errcode='42501',message='Procurement stage approval denied';end if;
 perform pg_catalog.pg_advisory_xact_lock(913406,1);
 select * into p from private.procurement_policy_versions order by version_no desc limit 1;
 if p.version_no is distinct from expected_policy_version then raise exception 'Procurement policy changed; refresh';end if;
 if p.request_merge_limit<=0 or p.currency<>private.current_base_currency() or (role_name='manager' and not p.request_merge_manager) then raise exception 'Combined request approval disabled for this role';end if;
 select * into r from public.purchase_requests where id=target_request for update;
 if not found or r.status<>'draft' then raise exception 'Draft request required';end if;
 if r.project_id is not null then raise exception 'Project procurement requires separate approval';end if;
 select coalesce(sum(i.estimated_total),0) into amount from public.purchase_request_items i where i.purchase_request_id=r.id;
 if amount<=0 or amount>p.request_merge_limit or exists(select 1 from public.purchase_request_items i where i.purchase_request_id=r.id and coalesce(i.estimated_unit_cost,0)<=0) then raise exception 'Request estimate exceeds stage limit or contains unpriced items';end if;
 perform public.submit_purchase_request(r.id);
 result:=public.decide_purchase_request(r.id,true,null);
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata) values('purchase_requests',r.id::text,'purchase_request_combined_approval',actor,result,jsonb_build_object('policy_version',p.version_no,'limit',p.request_merge_limit,'estimated_net',amount,'approval','authorized_same_actor'));
 return result;
end $fn$;

create or replace function public.create_and_approve_purchase_order(target_quote uuid,order_display_name text,expected_policy_version bigint)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare p private.procurement_policy_versions%rowtype;q public.supplier_quotes%rowtype;r public.purchase_requests%rowtype;actor uuid:=auth.uid();role_name text:=public.current_identity_role();draft jsonb;result jsonb;amount numeric;
begin
 if actor is null or not public.is_current_profile_active() or coalesce(role_name,'') not in ('owner','manager') then raise exception using errcode='42501',message='Procurement stage approval denied';end if;
 perform pg_catalog.pg_advisory_xact_lock(913406,1);
 select * into p from private.procurement_policy_versions order by version_no desc limit 1;
 if p.version_no is distinct from expected_policy_version then raise exception 'Procurement policy changed; refresh';end if;
 if p.order_merge_limit<=0 or p.currency<>private.current_base_currency() or (role_name='manager' and not p.order_merge_manager) then raise exception 'Combined order approval disabled for this role';end if;
 select * into q from public.supplier_quotes where id=target_quote for update;
 if not found or q.status not in ('received','selected') then raise exception 'Received quote required';end if;
 select * into r from public.purchase_requests where id=q.purchase_request_id for update;
 if not found or r.status<>'approved' then raise exception 'Approved request required';end if;
 if r.project_id is not null then raise exception 'Project procurement requires separate approval';end if;
 if q.currency<>p.currency or q.base_currency<>p.currency or q.exchange_rate<>1 then raise exception 'Combined approval requires base currency';end if;
 if not exists(select 1 from public.suppliers s where s.id=q.supplier_id and s.archived_at is null) then raise exception 'Active supplier required';end if;
 draft:=public.create_purchase_order_draft_from_quote(target_quote,order_display_name);
 amount:=(draft->>'total_amount')::numeric;
 if amount<=0 or amount>p.order_merge_limit then raise exception 'Purchase order exceeds stage approval limit';end if;
 result:=public.approve_purchase_order((draft->>'id')::uuid);
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata) values('purchase_orders',result->>'id','purchase_order_combined_approval',actor,result,jsonb_build_object('policy_version',p.version_no,'limit',p.order_merge_limit,'gross_amount',amount,'approval','authorized_same_actor'));
 return result;
end $fn$;

revoke all on function public.save_procurement_workflow_policy_v2(bigint,text,numeric,boolean,text,numeric,boolean,numeric,boolean),public.submit_and_approve_purchase_request(uuid,bigint),public.create_and_approve_purchase_order(uuid,text,bigint) from public,anon;

grant execute on function public.save_procurement_workflow_policy_v2(bigint,text,numeric,boolean,text,numeric,boolean,numeric,boolean),public.submit_and_approve_purchase_request(uuid,bigint),public.create_and_approve_purchase_order(uuid,text,bigint) to authenticated;

-- RELEASE SOURCE: supabase/migrations/20261216134338_uat_procurement_user_permissions.sql
-- Per-user procurement operation permissions. Owner-managed; role defaults are unchanged.
create table if not exists private.procurement_user_permissions (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  role_at_grant text not null check(role_at_grant in ('manager','accountant')),
  permissions jsonb not null check(jsonb_typeof(permissions)='object'),
  updated_by uuid not null,
  updated_at timestamptz not null default now()
);

alter table private.procurement_user_permissions enable row level security;

revoke all on private.procurement_user_permissions from public, anon, authenticated;

create or replace function private.procurement_role_defaults(r text) returns jsonb
language sql immutable set search_path='' as $$ select jsonb_build_object('request',r in ('owner','manager','accountant','production'),'submit_request',r in ('owner','manager','accountant','production'),'approve_request',r in ('owner','manager'),'reject_request',r in ('owner','manager'),'quote',r in ('owner','manager','accountant'),'order',r in ('owner','manager'),'approve_order',r in ('owner','manager'),'send_order',r in ('owner','manager','accountant'),'receive',r in ('owner','manager','accountant'),'invoice',r in ('owner','manager')) $$;

create or replace function private.procurement_permissions_for(target_user uuid) returns jsonb
language sql stable security definer set search_path='' as $$
 select coalesce((select case when p.status='active' then private.procurement_role_defaults(p.role)
   || coalesce(case when p.role in ('manager','accountant') and o.role_at_grant=p.role then o.permissions end,'{}'::jsonb)
   else private.procurement_role_defaults('none') end
 from public.profiles p left join private.procurement_user_permissions o on o.user_id=p.id where p.id=target_user),
 private.procurement_role_defaults('none'))
$$;

create or replace function private.procurement_allowed(operation text) returns boolean
language sql stable security definer set search_path='' as $$
 select coalesce((private.procurement_permissions_for(auth.uid())->>operation)::boolean,false)
$$;

revoke all on function private.procurement_role_defaults(text),private.procurement_permissions_for(uuid),private.procurement_allowed(text) from public,anon,authenticated;

create or replace function public.get_procurement_user_permissions(target_user uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare target_role text; saved jsonb;
begin
 if auth.uid() is null or not public.is_current_profile_active() or public.current_identity_role() is distinct from 'owner' then raise exception using errcode='42501',message='Active owner required'; end if;
 select role into target_role from public.profiles where id=target_user;
 if coalesce(target_role,'') not in ('manager','accountant') then raise exception 'Only manager and accountant permissions can be customized'; end if;
 select permissions into saved from private.procurement_user_permissions where user_id=target_user and role_at_grant=target_role;
 return jsonb_build_object('role',target_role,'permissions',private.procurement_role_defaults(target_role)||coalesce(saved,'{}'::jsonb),'defaults',private.procurement_role_defaults(target_role));
end $$;

create or replace function public.save_procurement_user_permissions(target_user uuid, expected_role text, expected_permissions jsonb, new_permissions jsonb, reason text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare target_role text; previous jsonb; actor uuid:=auth.uid();
begin
 if actor is null or not public.is_current_profile_active() or public.current_identity_role() is distinct from 'owner' then raise exception using errcode='42501',message='Active owner required'; end if;
 if nullif(btrim(reason),'') is null then raise exception 'Permission change reason required'; end if;
 select role into target_role from public.profiles where id=target_user for update;
 if coalesce(target_role,'') not in ('manager','accountant') or target_role is distinct from expected_role then raise exception 'User role changed; reload permissions'; end if;
 if jsonb_typeof(new_permissions) is distinct from 'object' then raise exception 'Invalid permissions'; end if;
 if (select count(*) from jsonb_each(new_permissions))<>10 or exists(select 1 from jsonb_each(new_permissions) e where e.key not in ('request','submit_request','approve_request','reject_request','quote','order','approve_order','send_order','receive','invoice') or jsonb_typeof(e.value)<>'boolean') then raise exception 'Invalid procurement permission keys or values'; end if;
 previous:=public.get_procurement_user_permissions(target_user)->'permissions';
 if previous is distinct from expected_permissions then raise exception 'Permissions changed; reload'; end if;
 if previous=new_permissions then return public.get_procurement_user_permissions(target_user); end if;
 insert into private.procurement_user_permissions(user_id,role_at_grant,permissions,updated_by)
 values(target_user,target_role,new_permissions,actor)
 on conflict(user_id) do update set role_at_grant=excluded.role_at_grant,permissions=excluded.permissions,updated_by=excluded.updated_by,updated_at=now();
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data,metadata)
 values('profiles',target_user::text,'procurement_permissions_changed',actor,previous,new_permissions,jsonb_build_object('reason',btrim(reason),'role',target_role));
 return public.get_procurement_user_permissions(target_user);
end $$;

revoke all on function public.get_procurement_user_permissions(uuid),public.save_procurement_user_permissions(uuid,text,jsonb,jsonb,text) from public,anon,authenticated;

grant execute on function public.get_procurement_user_permissions(uuid),public.save_procurement_user_permissions(uuid,text,jsonb,jsonb,text) to authenticated;

create or replace function private.clear_procurement_permissions_on_role_change() returns trigger
language plpgsql security definer set search_path='' as $$
begin
 if old.role is distinct from new.role then delete from private.procurement_user_permissions where user_id=new.id; end if;
 return new;
end $$;

revoke all on function private.clear_procurement_permissions_on_role_change() from public,anon,authenticated;

drop trigger if exists clear_procurement_permissions_on_role_change on public.profiles;

create trigger clear_procurement_permissions_on_role_change after update of role on public.profiles for each row execute function private.clear_procurement_permissions_on_role_change();


CREATE OR REPLACE FUNCTION public.save_purchase_request(payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$ declare actor uuid:=auth.uid(); role_name text:=public.current_identity_role(); target uuid; saved public.purchase_requests%rowtype; item jsonb; begin
 if not private.procurement_allowed('request') then raise exception using errcode='42501',message='Procurement operation permission required: request'; end if;
 if actor is null or role_name not in('owner','manager','accountant','production') then raise exception 'Procurement access required'; end if; target:=nullif(payload->>'id','')::uuid; if target is null then insert into public.purchase_requests(project_id,requested_by,department_id,required_date,priority,justification) values(nullif(payload->>'project_id','')::uuid,actor,nullif(payload->>'department_id','')::uuid,nullif(payload->>'required_date','')::date,coalesce(nullif(payload->>'priority',''),'normal'),payload->>'justification') returning * into saved; else select * into saved from public.purchase_requests where id=target for update; if not found or saved.status<>'draft' then raise exception 'Only draft purchase requests can be edited'; end if; if saved.requested_by<>actor and role_name not in('owner','manager') then raise exception 'Request access denied'; end if; update public.purchase_requests set project_id=nullif(payload->>'project_id','')::uuid,department_id=nullif(payload->>'department_id','')::uuid,required_date=nullif(payload->>'required_date','')::date,priority=coalesce(nullif(payload->>'priority',''),priority),justification=payload->>'justification',updated_at=now() where id=target returning * into saved; delete from public.purchase_request_items where purchase_request_id=target; end if; for item in select * from jsonb_array_elements(coalesce(payload->'items','[]'::jsonb)) loop insert into public.purchase_request_items(purchase_request_id,material_id,description,quantity,unit,estimated_unit_cost,budget_item_id,milestone_id,cost_center_reference,notes,sequence) values(saved.id,nullif(item->>'material_id','')::uuid,item->>'description',(item->>'quantity')::numeric,coalesce(nullif(item->>'unit',''),'وحدة'),coalesce((item->>'estimated_unit_cost')::numeric,0),nullif(item->>'budget_item_id','')::uuid,nullif(item->>'milestone_id','')::uuid,item->>'cost_center_reference',item->>'notes',coalesce((item->>'sequence')::int,0)); end loop; if not exists(select 1 from public.purchase_request_items where purchase_request_id=saved.id) then raise exception 'At least one request item is required'; end if; return to_jsonb(saved); end $function$;


CREATE OR REPLACE FUNCTION public.set_purchase_request_display_name(target_id uuid, new_display_name text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare actor uuid:=auth.uid(); saved public.purchase_requests%rowtype;
begin
 if not private.procurement_allowed('request') then raise exception using errcode='42501',message='Procurement operation permission required: request'; end if;

  if actor is null then raise exception using errcode='42501',message='Authentication required'; end if;
  if btrim(coalesce(new_display_name,''))='' then raise exception 'Purchase request name required'; end if;
  select * into saved from public.purchase_requests where id=target_id for update;
  if not found then raise exception 'Purchase request not found'; end if;
  if saved.requested_by<>actor and public.current_identity_role() not in('owner','manager') then raise exception using errcode='42501',message='Request access denied'; end if;
  update public.purchase_requests set display_name=btrim(new_display_name),updated_at=now() where id=target_id returning * into saved;
  insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata)
  values('purchase_requests',saved.id::text,'purchase_request_renamed',actor,to_jsonb(saved),jsonb_build_object('source','procurement_workflow'));
  return to_jsonb(saved);
end $function$;


CREATE OR REPLACE FUNCTION public.submit_purchase_request(target_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$ declare actor uuid:=auth.uid(); saved public.purchase_requests%rowtype; begin
 if not private.procurement_allowed('submit_request') then raise exception using errcode='42501',message='Procurement operation permission required: submit_request'; end if;
 select * into saved from public.purchase_requests where id=target_id for update; if not found or saved.status<>'draft' then raise exception 'Draft request required'; end if; if saved.requested_by<>actor and public.current_identity_role() not in('owner','manager') then raise exception 'Request access denied'; end if; if not exists(select 1 from public.purchase_request_items where purchase_request_id=target_id) then raise exception 'Request has no items'; end if; update public.purchase_requests set status='submitted',submitted_at=now(),updated_at=now() where id=target_id returning * into saved; return to_jsonb(saved); end $function$;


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
begin
  if not private.procurement_allowed(case when approve then 'approve_request' else 'reject_request' end) then raise exception using errcode='42501',message='Owner or manager role required'; end if;
  select * into saved from public.purchase_requests where id=target_id for update;
  if not found or saved.status<>'submitted' then raise exception 'Submitted request required'; end if;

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
  return to_jsonb(saved)||jsonb_build_object('budget_variances',coalesce(variances,'[]'::jsonb));
end
$function$;


CREATE OR REPLACE FUNCTION public.save_supplier_quote(payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid:=auth.uid(); q public.supplier_quotes%rowtype; item jsonb; req_status text;
  document_currency text:=upper(nullif(btrim(payload->>'currency'),''));
  base_currency text:=upper(nullif(btrim(payload->>'base_currency'),''));
  rate numeric:=nullif(payload->>'exchange_rate','')::numeric;
  rate_on date:=nullif(payload->>'rate_date','')::date;
  quote_total numeric;
begin
 if not private.procurement_allowed('quote') then raise exception using errcode='42501',message='Procurement operation permission required: quote'; end if;

  if actor is null or public.current_identity_role() not in('owner','manager','accountant') then raise exception using errcode='42501',message='Procurement access required'; end if;
  if document_currency !~ '^[A-Z]{3}$' or base_currency !~ '^[A-Z]{3}$' then raise exception using errcode='22023',message='Valid document and base currency codes are required'; end if;
  if rate is null or rate<=0 then raise exception using errcode='22023',message='A positive exchange rate is required'; end if;
  if document_currency=base_currency and rate<>1 then raise exception using errcode='22023',message='Exchange rate must equal 1 when currencies match'; end if;
  if document_currency<>base_currency and rate_on is null then raise exception using errcode='22023',message='Exchange-rate date is required for foreign currency'; end if;
  select status into req_status from public.purchase_requests where id=(payload->>'purchase_request_id')::uuid;
  if req_status<>'approved' then raise exception 'Approved purchase request required'; end if;
  insert into public.supplier_quotes(purchase_request_id,supplier_id,supplier_reference,quote_date,valid_until,currency,base_currency,exchange_rate,rate_date,base_total_amount,status,payment_terms,delivery_days,notes,created_by)
  values((payload->>'purchase_request_id')::uuid,(payload->>'supplier_id')::uuid,payload->>'supplier_reference',coalesce(nullif(payload->>'quote_date','')::date,current_date),nullif(payload->>'valid_until','')::date,document_currency,base_currency,rate,coalesce(rate_on,current_date),0,'received',payload->>'payment_terms',nullif(payload->>'delivery_days','')::int,payload->>'notes',actor) returning * into q;
  for item in select * from jsonb_array_elements(coalesce(payload->'items','[]'::jsonb)) loop
    if (item->>'quantity')::numeric<=0 or (item->>'unit_price')::numeric<=0 then raise exception using errcode='22023',message='Quote quantity and unit price must be positive'; end if;
    insert into public.supplier_quote_items(supplier_quote_id,purchase_request_item_id,quantity,unit_price,discount_amount,tax_amount,notes)
    values(q.id,(item->>'purchase_request_item_id')::uuid,(item->>'quantity')::numeric,(item->>'unit_price')::numeric,coalesce((item->>'discount_amount')::numeric,0),coalesce((item->>'tax_amount')::numeric,0),item->>'notes');
  end loop;
  select coalesce(sum(line_total),0) into quote_total from public.supplier_quote_items where supplier_quote_id=q.id;
  if quote_total<=0 then raise exception 'Quote items with positive total are required'; end if;
  update public.supplier_quotes set base_total_amount=round(quote_total*rate,2),updated_at=now() where id=q.id returning * into q;
  insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata)
  values('supplier_quotes',q.id::text,'supplier_quote_currency_contract',actor,to_jsonb(q),jsonb_build_object('document_total',quote_total,'currency',document_currency,'base_currency',base_currency,'exchange_rate',rate,'rate_date',q.rate_date));
  return to_jsonb(q);
end
$function$;


CREATE OR REPLACE FUNCTION public.create_purchase_order_draft_from_quote(target_quote uuid, order_display_name text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid:=auth.uid();
  q public.supplier_quotes%rowtype;
  req public.purchase_requests%rowtype;
  po public.purchase_orders%rowtype;
  effective_name text;
begin
  if not private.procurement_allowed('order') then
    raise exception using errcode='42501',message='Owner or manager role required';
  end if;
  select * into q from public.supplier_quotes where id=target_quote for update;
  if not found or q.status not in('received','selected') then raise exception 'Received quote required'; end if;
  if q.base_currency is null or q.exchange_rate is null or q.exchange_rate<=0 or q.rate_date is null or q.base_total_amount is null then raise exception 'Quote currency conversion contract is incomplete'; end if;
  if q.currency=q.base_currency and q.exchange_rate<>1 then raise exception 'Exchange rate must equal 1 when currencies match'; end if;
  select * into req from public.purchase_requests where id=q.purchase_request_id for update;
  if req.status<>'approved' then raise exception 'Approved request required'; end if;
  if exists(select 1 from public.purchase_orders where selected_quote_id=q.id and status<>'cancelled') then raise exception 'Purchase order already exists for this quote'; end if;
  effective_name:=coalesce(nullif(btrim(order_display_name),''),nullif(btrim(req.display_name),''),req.request_number);

  insert into public.purchase_orders(
    purchase_request_id,selected_quote_id,supplier_id,project_id,currency,base_currency,
    exchange_rate,rate_date,base_total_amount,status,payment_terms,created_by,display_name
  )
  values(
    req.id,q.id,q.supplier_id,req.project_id,q.currency,q.base_currency,
    q.exchange_rate,q.rate_date,0,'draft',q.payment_terms,actor,effective_name
  ) returning * into po;

  insert into public.purchase_order_items(purchase_order_id,purchase_request_item_id,material_id,description,quantity,unit,unit_price,discount_amount,tax_amount,budget_item_id,milestone_id,cost_center_reference,sequence)
  select po.id,ri.id,ri.material_id,ri.description,qi.quantity,ri.unit,qi.unit_price,qi.discount_amount,qi.tax_amount,ri.budget_item_id,ri.milestone_id,ri.cost_center_reference,ri.sequence
  from public.supplier_quote_items qi
  join public.purchase_request_items ri on ri.id=qi.purchase_request_item_id
  where qi.supplier_quote_id=q.id;

  update public.purchase_orders p set
    subtotal=x.subtotal,
    discount_amount=x.discount_amount,
    tax_amount=x.tax_amount,
    total_amount=x.total_amount,
    base_total_amount=round(x.total_amount*q.exchange_rate,2),
    updated_at=now()
  from(
    select coalesce(sum(quantity*unit_price),0) subtotal,
           coalesce(sum(discount_amount),0) discount_amount,
           coalesce(sum(tax_amount),0) tax_amount,
           coalesce(sum(line_total),0) total_amount
    from public.purchase_order_items
    where purchase_order_id=po.id
  )x
  where p.id=po.id returning p.* into po;

  if po.total_amount<=0 then raise exception 'Purchase order total must be positive'; end if;
  update public.supplier_quotes set status=case when id=q.id then 'selected' else 'rejected' end where purchase_request_id=req.id and status in('received','selected');
  update public.purchase_requests set status='converted',updated_at=now() where id=req.id;
  insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata)
  values('purchase_orders',po.id::text,'purchase_order_draft_created',actor,to_jsonb(po),jsonb_build_object('quote_id',q.id,'request_id',req.id,'currency_contract_preserved',true));
  return to_jsonb(po);
end
$function$;


CREATE OR REPLACE FUNCTION public.set_purchase_order_display_name(target_id uuid, new_display_name text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare actor uuid:=auth.uid(); saved public.purchase_orders%rowtype;
begin
  if actor is null then raise exception using errcode='42501',message='Authentication required'; end if;
  if btrim(coalesce(new_display_name,''))='' then raise exception 'Purchase order name required'; end if;
  if not private.procurement_allowed('order') then
    raise exception using errcode='42501',message='Owner or manager role required';
  end if;
  select * into saved from public.purchase_orders where id=target_id for update;
  if not found then raise exception 'Purchase order not found'; end if;
  if saved.status<>'draft' then raise exception 'Only draft purchase orders can be renamed'; end if;
  update public.purchase_orders
  set display_name=btrim(new_display_name),updated_at=now()
  where id=target_id returning * into saved;
  insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata)
  values('purchase_orders',saved.id::text,'purchase_order_renamed',actor,to_jsonb(saved),jsonb_build_object('source','procurement_workflow'));
  return to_jsonb(saved);
end $function$;


CREATE OR REPLACE FUNCTION public.approve_purchase_order(target_order uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare actor uuid:=auth.uid(); saved public.purchase_orders%rowtype;
begin
  if not private.procurement_allowed('approve_order') then raise exception using errcode='42501',message='Owner or manager role required'; end if;
  select * into saved from public.purchase_orders where id=target_order for update;
  if not found or saved.status<>'draft' then raise exception 'Draft purchase order required'; end if;
  if not exists(select 1 from public.purchase_order_items where purchase_order_id=target_order) then raise exception 'Purchase order has no items'; end if;
  update public.purchase_orders set status='approved',approved_by=actor,approved_at=now(),updated_at=now() where id=target_order returning * into saved;
  insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata)
  values('purchase_orders',saved.id::text,'purchase_order_approved',actor,to_jsonb(saved),jsonb_build_object('source','procurement_workflow'));
  return to_jsonb(saved);
end $function$;


CREATE OR REPLACE FUNCTION public.mark_purchase_order_sent(target_order uuid, send_reference text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare actor uuid:=auth.uid(); saved public.purchase_orders%rowtype;
begin
 if not private.procurement_allowed('send_order') then raise exception using errcode='42501',message='Procurement operation permission required: send_order'; end if;

  if public.current_identity_role() not in('owner','manager','accountant') then raise exception using errcode='42501',message='Procurement sending access required'; end if;
  select * into saved from public.purchase_orders where id=target_order for update;
  if not found or saved.status<>'approved' then raise exception 'Approved purchase order required'; end if;
  update public.purchase_orders set status='sent',sent_by=actor,sent_at=now(),supplier_send_reference=nullif(btrim(send_reference),''),updated_at=now() where id=target_order returning * into saved;
  insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata)
  values('purchase_orders',saved.id::text,'purchase_order_sent',actor,to_jsonb(saved),jsonb_build_object('send_reference',saved.supplier_send_reference,'source','procurement_workflow'));
  return to_jsonb(saved);
end $function$;


CREATE OR REPLACE FUNCTION public.confirm_goods_receipt(payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid:=auth.uid(); po_id uuid:=(payload->>'purchase_order_id')::uuid; gr public.goods_receipts%rowtype; po public.purchase_orders%rowtype; po_item public.purchase_order_items%rowtype; item jsonb; item_id uuid; delivered numeric; accepted numeric; remaining numeric; condition_value text; line_count integer:=0;
begin
 if not private.procurement_allowed('receive') then raise exception using errcode='42501',message='Procurement operation permission required: receive'; end if;

  if actor is null or public.current_identity_role() not in ('owner','manager','accountant') or not public.is_current_profile_active() then raise exception using errcode='42501',message='Receiving access required'; end if;
  select * into po from public.purchase_orders where id=po_id for update;
  if not found or po.status not in ('approved','sent','partially_received') then raise exception using errcode='23514',message='Receivable purchase order required'; end if;
  insert into public.goods_receipts(purchase_order_id,received_by,status,supplier_delivery_reference,notes,confirmed_by,confirmed_at)
  values(po_id,actor,'confirmed',nullif(btrim(payload->>'supplier_delivery_reference'),''),nullif(btrim(payload->>'notes'),''),actor,statement_timestamp()) returning * into gr;
  for item in select value from jsonb_array_elements(coalesce(payload->'items','[]'::jsonb)) loop
    item_id:=(item->>'purchase_order_item_id')::uuid; delivered:=(item->>'quantity_received')::numeric; accepted:=coalesce((item->>'accepted_quantity')::numeric,delivered); condition_value:=coalesce(nullif(item->>'condition',''),'accepted');
    if delivered is null or delivered<=0 or accepted is null or accepted<0 or accepted>delivered then raise exception using errcode='22023',message='Receipt quantities are invalid'; end if;
    if condition_value not in ('accepted','partially_rejected','rejected','damaged') then raise exception using errcode='22023',message='Receipt condition is invalid'; end if;
    if accepted=delivered and condition_value<>'accepted' then raise exception using errcode='22023',message='Accepted receipt condition is inconsistent'; end if;
    if accepted<delivered and condition_value='accepted' then raise exception using errcode='22023',message='Rejected quantity requires a rejection condition'; end if;
    select * into po_item from public.purchase_order_items where id=item_id and purchase_order_id=po_id for update;
    if not found then raise exception using errcode='23503',message='Receipt item does not belong to purchase order'; end if;
    remaining:=po_item.quantity-po_item.received_quantity; if accepted>remaining then raise exception using errcode='23514',message='Accepted quantity exceeds purchase order remainder'; end if;
    insert into public.goods_receipt_items(goods_receipt_id,purchase_order_item_id,quantity_received,accepted_quantity,condition,notes) values(gr.id,item_id,delivered,accepted,condition_value,nullif(btrim(item->>'notes'),''));
    update public.purchase_order_items set received_quantity=received_quantity+accepted where id=item_id; line_count:=line_count+1;
  end loop;
  if line_count=0 then raise exception using errcode='22023',message='Receipt items required'; end if;
  update public.purchase_orders set status=case when not exists(select 1 from public.purchase_order_items where purchase_order_id=po_id and received_quantity<quantity) then 'fully_received' else 'partially_received' end,updated_at=statement_timestamp() where id=po_id;
  insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata) values('goods_receipts',gr.id::text,'goods_receipt_confirmed',actor,to_jsonb(gr),jsonb_build_object('purchase_order_id',po_id,'line_count',line_count));
  return to_jsonb(gr);
end $function$;


CREATE OR REPLACE FUNCTION public.confirm_goods_receipt_to_inventory(payload jsonb, target_warehouse uuid, target_location uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare receipt jsonb; receipt_id uuid; line record; target_item uuid; movement jsonb; movements jsonb:='[]'::jsonb; missing_material text;
begin
 if not private.procurement_allowed('receive') then raise exception using errcode='42501',message='Procurement operation permission required: receive'; end if;

 if auth.uid() is null or public.current_identity_role() not in ('owner','manager','accountant') or not public.is_current_profile_active() then raise exception using errcode='42501',message='Receiving access required'; end if;
 if target_warehouse is null or not exists(select 1 from public.inventory_warehouses where id=target_warehouse and active) then raise exception using errcode='23514',message='Active warehouse required'; end if;
 if target_location is not null and not exists(select 1 from public.inventory_locations where id=target_location and warehouse_id=target_warehouse and active) then raise exception using errcode='23514',message='Active warehouse location required'; end if;
 select coalesce(material.name,order_item.description) into missing_material from jsonb_array_elements(coalesce(payload->'items','[]'::jsonb)) item join public.purchase_order_items order_item on order_item.id=(item->>'purchase_order_item_id')::uuid left join public.materials material on material.id=order_item.material_id left join public.inventory_items inventory_item on inventory_item.material_id=order_item.material_id and inventory_item.active where coalesce((item->>'accepted_quantity')::numeric,(item->>'quantity_received')::numeric)>0 and (order_item.material_id is null or inventory_item.id is null) order by order_item.sequence limit 1;
 if missing_material is not null then raise exception 'يجب ربط المادة "%" بصنف مخزون نشط قبل تأكيد الاستلام',missing_material; end if;
 receipt:=public.confirm_goods_receipt(payload); receipt_id:=(receipt->>'id')::uuid;
 for line in select receipt_item.id receipt_item_id,order_item.material_id from public.goods_receipt_items receipt_item join public.purchase_order_items order_item on order_item.id=receipt_item.purchase_order_item_id where receipt_item.goods_receipt_id=receipt_id and receipt_item.accepted_quantity>0 order by receipt_item.id loop
   select inventory_item.id into target_item from public.inventory_items inventory_item where inventory_item.material_id=line.material_id and inventory_item.active order by inventory_item.created_at limit 1;
   movement:=public.post_goods_receipt_to_inventory(line.receipt_item_id,target_item,target_warehouse,target_location); movements:=movements||jsonb_build_array(movement);
 end loop;
 return jsonb_build_object('receipt',receipt,'inventory_movements',movements,'inventory_posted',jsonb_array_length(movements)>0);
end $function$;


CREATE OR REPLACE FUNCTION public.post_goods_receipt_to_inventory(target_goods_receipt_item uuid, target_inventory_item uuid, target_warehouse uuid, target_location uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare actor uuid:=auth.uid(); role_name text:=public.current_identity_role(); line record; saved public.inventory_movements%rowtype; effective_cost numeric;
begin
 if not private.procurement_allowed('receive') then raise exception using errcode='42501',message='Procurement operation permission required: receive'; end if;

 if actor is null or not public.is_current_profile_active() or role_name not in ('owner','manager','accountant') then raise exception using errcode='42501',message='Inventory receiving access required'; end if;
 select gri.accepted_quantity,gr.status,poi.unit_price,poi.discount_amount,poi.quantity,poi.material_id,l.warehouse_id into line from public.goods_receipt_items gri join public.goods_receipts gr on gr.id=gri.goods_receipt_id join public.purchase_order_items poi on poi.id=gri.purchase_order_item_id left join public.inventory_locations l on l.id=target_location where gri.id=target_goods_receipt_item;
 if not found or line.status<>'confirmed' or line.accepted_quantity<=0 then raise exception 'Confirmed accepted receipt item required'; end if;
 if target_location is not null and line.warehouse_id<>target_warehouse then raise exception 'Location does not belong to warehouse'; end if;
 if not exists(select 1 from public.inventory_items i where i.id=target_inventory_item and i.active and (i.material_id is null or line.material_id is null or i.material_id=line.material_id)) then raise exception 'Inventory item does not match receipt material'; end if;
 effective_cost:=round((line.unit_price-(line.discount_amount/nullif(line.quantity,0))),4);
 insert into public.inventory_movements(movement_type,inventory_item_id,warehouse_id,location_id,quantity_delta,unit_cost,goods_receipt_item_id,posted_by,metadata) values('receipt',target_inventory_item,target_warehouse,target_location,line.accepted_quantity,effective_cost,target_goods_receipt_item,actor,jsonb_build_object('source','procurement_receipt')) returning * into saved;
 return to_jsonb(saved);
end $function$;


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


CREATE OR REPLACE FUNCTION public.approve_supplier_invoice_impl_20260907(payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  actor uuid:=auth.uid();
  inv public.supplier_invoices%rowtype;
  item jsonb;
  line_id uuid;
  entry jsonb;
  po public.purchase_orders%rowtype;
  po_item public.purchase_order_items%rowtype;
  received numeric;
  line_total_value numeric;
  base_line_total numeric;
  qty_variance boolean:=false;
  price_variance boolean:=false;
  effective_base_currency text;
  effective_rate numeric;
  effective_rate_date date;
begin
  if not private.procurement_allowed('invoice') then raise exception 'Owner or manager role required'; end if;

  select * into po from public.purchase_orders where id=(payload->>'purchase_order_id')::uuid for update;
  if not found or po.status not in('fully_received','partially_received') then raise exception 'Received purchase order required'; end if;

  effective_base_currency:=nullif(po.base_currency,'');
  effective_rate:=po.exchange_rate;
  effective_rate_date:=po.rate_date;
  if effective_base_currency is null or effective_rate is null or effective_rate_date is null then
    raise exception 'Purchase order currency contract is incomplete; repair metadata explicitly before invoice approval';
  end if;
  if effective_rate<=0 then raise exception 'A positive exchange rate is required before invoice approval'; end if;
  if po.currency=effective_base_currency and effective_rate<>1 then raise exception 'Exchange rate must equal 1 when document and base currencies match'; end if;

  insert into public.supplier_invoices(
    invoice_number,supplier_id,purchase_order_id,project_id,invoice_date,due_date,
    currency,base_currency,exchange_rate,rate_date,base_total_amount,status,notes,created_by
  ) values(
    payload->>'invoice_number',po.supplier_id,po.id,po.project_id,(payload->>'invoice_date')::date,
    nullif(payload->>'due_date','')::date,po.currency,effective_base_currency,effective_rate,effective_rate_date,
    0,'submitted',payload->>'notes',actor
  ) returning * into inv;

  for item in select * from jsonb_array_elements(coalesce(payload->'items','[]'::jsonb)) loop
    select * into po_item from public.purchase_order_items
    where id=(item->>'purchase_order_item_id')::uuid and purchase_order_id=po.id;
    if not found then raise exception 'Invoice line purchase order mismatch'; end if;

    select coalesce(sum(gri.accepted_quantity),0) into received
    from public.goods_receipt_items gri
    join public.goods_receipts gr on gr.id=gri.goods_receipt_id
    where gr.purchase_order_id=po.id and gr.status='confirmed' and gri.purchase_order_item_id=po_item.id;

    if (item->>'quantity')::numeric>received then qty_variance:=true; end if;
    if (item->>'unit_price')::numeric<>po_item.unit_price then price_variance:=true; end if;

    line_total_value:=round(
      ((item->>'quantity')::numeric*(item->>'unit_price')::numeric)
      -coalesce((item->>'discount_amount')::numeric,0)
      +coalesce((item->>'tax_amount')::numeric,0),2
    );
    if line_total_value<0 then raise exception 'Invoice line total cannot be negative'; end if;
    base_line_total:=round(line_total_value*effective_rate,2);

    insert into public.supplier_invoice_lines(
      supplier_invoice_id,purchase_order_item_id,goods_receipt_item_id,description,quantity,unit_price,
      discount_amount,tax_amount,budget_item_id,milestone_id,cost_center_reference
    ) values(
      inv.id,po_item.id,nullif(item->>'goods_receipt_item_id','')::uuid,item->>'description',
      (item->>'quantity')::numeric,(item->>'unit_price')::numeric,
      coalesce((item->>'discount_amount')::numeric,0),coalesce((item->>'tax_amount')::numeric,0),
      coalesce(nullif(item->>'budget_item_id','')::uuid,po_item.budget_item_id),
      coalesce(nullif(item->>'milestone_id','')::uuid,po_item.milestone_id),
      coalesce(item->>'cost_center_reference',po_item.cost_center_reference)
    ) returning id into line_id;

    if po.project_id is not null then
      entry:=public.save_project_actual_cost(jsonb_build_object(
        'project_id',po.project_id,'cost_category','purchase_invoice','source_type','purchase_invoice_line',
        'source_id',line_id,'source_line_reference','main','source_revision',1,
        'source_reference_key','purchase_invoice_line:'||line_id::text||':main:1',
        'description',item->>'description','quantity',1,'unit','سطر فاتورة','unit_cost',base_line_total,
        'cost_date',(payload->>'invoice_date')::date,
        'budget_item_id',coalesce(nullif(item->>'budget_item_id','')::uuid,po_item.budget_item_id),
        'milestone_id',coalesce(nullif(item->>'milestone_id','')::uuid,po_item.milestone_id),
        'metadata',jsonb_build_object(
          'supplier_invoice_id',inv.id,'po_item_id',po_item.id,'document_amount',line_total_value,
          'document_currency',po.currency,'base_amount',base_line_total,'base_currency',effective_base_currency,
          'exchange_rate',effective_rate,'rate_date',effective_rate_date
        )
      ));
      perform public.submit_project_actual_cost((entry->>'id')::uuid);
      perform public.approve_project_actual_cost((entry->>'id')::uuid);
      update public.supplier_invoice_lines set actual_cost_entry_id=(entry->>'id')::uuid where id=line_id;
    end if;
  end loop;

  if not exists(select 1 from public.supplier_invoice_lines where supplier_invoice_id=inv.id) then
    raise exception 'Invoice lines required';
  end if;

  update public.supplier_invoices s
  set subtotal=x.subtotal,
      discount_amount=x.discount_amount,
      tax_amount=x.tax_amount,
      total_amount=x.total_amount,
      base_total_amount=round(x.total_amount*effective_rate,2),
      status='approved',
      match_status=case
        when qty_variance and price_variance then 'both_variance'
        when qty_variance then 'quantity_variance'
        when price_variance then 'price_variance'
        else 'matched'
      end,
      approved_by=actor,approved_at=now(),updated_at=now()
  from(
    select coalesce(sum(quantity*unit_price),0) subtotal,
           coalesce(sum(discount_amount),0) discount_amount,
           coalesce(sum(tax_amount),0) tax_amount,
           coalesce(sum(line_total),0) total_amount
    from public.supplier_invoice_lines where supplier_invoice_id=inv.id
  ) x
  where s.id=inv.id
  returning s.* into inv;

  update public.purchase_orders set status='invoiced',updated_at=now() where id=po.id;
  return to_jsonb(inv);
end
$function$;


CREATE OR REPLACE FUNCTION public.get_procurement_workspace_v2(target_project uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare role_name text:=public.current_identity_role();
begin
 if auth.uid() is null or not public.is_current_profile_active() or role_name not in ('owner','manager','accountant') then raise exception using errcode='42501',message='Procurement access required'; end if;
 if target_project is not null and not private.project_can_view(target_project) then raise exception using errcode='42501',message='Project access denied'; end if;
 return jsonb_build_object(
  'requests',coalesce((select jsonb_agg(to_jsonb(r) order by r.created_at desc) from public.purchase_requests r where target_project is null or r.project_id=target_project),'[]'::jsonb),
  'request_items',coalesce((select jsonb_agg(to_jsonb(i) order by i.purchase_request_id,i.sequence) from public.purchase_request_items i join public.purchase_requests r on r.id=i.purchase_request_id where target_project is null or r.project_id=target_project),'[]'::jsonb),
  'request_history',coalesce((select jsonb_agg(to_jsonb(h) order by h.changed_at desc) from public.purchase_request_status_history h join public.purchase_requests r on r.id=h.purchase_request_id where target_project is null or r.project_id=target_project),'[]'::jsonb),
  'quotes',coalesce((select jsonb_agg(to_jsonb(q) order by q.created_at desc) from public.supplier_quotes q join public.purchase_requests r on r.id=q.purchase_request_id where target_project is null or r.project_id=target_project),'[]'::jsonb),
  'quote_items',coalesce((select jsonb_agg(to_jsonb(i)) from public.supplier_quote_items i join public.supplier_quotes q on q.id=i.supplier_quote_id join public.purchase_requests r on r.id=q.purchase_request_id where target_project is null or r.project_id=target_project),'[]'::jsonb),
  'orders',coalesce((select jsonb_agg(to_jsonb(o) order by o.created_at desc) from public.purchase_orders o where target_project is null or o.project_id=target_project),'[]'::jsonb),
  'order_items',coalesce((select jsonb_agg(to_jsonb(i) order by i.purchase_order_id,i.sequence) from public.purchase_order_items i join public.purchase_orders o on o.id=i.purchase_order_id where target_project is null or o.project_id=target_project),'[]'::jsonb),
  'order_audit',coalesce((select jsonb_agg(to_jsonb(a) order by a.created_at desc) from public.audit_log a join public.purchase_orders o on o.id::text=a.record_id where a.table_name='purchase_orders' and (target_project is null or o.project_id=target_project)),'[]'::jsonb),
  'receipts',coalesce((select jsonb_agg(to_jsonb(g) order by g.created_at desc) from public.goods_receipts g join public.purchase_orders o on o.id=g.purchase_order_id where target_project is null or o.project_id=target_project),'[]'::jsonb),
  'receipt_items',coalesce((select jsonb_agg(to_jsonb(i)) from public.goods_receipt_items i join public.goods_receipts g on g.id=i.goods_receipt_id join public.purchase_orders o on o.id=g.purchase_order_id where target_project is null or o.project_id=target_project),'[]'::jsonb),
  'invoices',coalesce((select jsonb_agg(to_jsonb(i) order by i.created_at desc) from public.supplier_invoices i where target_project is null or i.project_id=target_project),'[]'::jsonb),
  'invoice_lines',coalesce((select jsonb_agg(to_jsonb(l)) from public.supplier_invoice_lines l join public.supplier_invoices i on i.id=l.supplier_invoice_id where target_project is null or i.project_id=target_project),'[]'::jsonb),
  'capabilities',private.procurement_permissions_for(auth.uid())
 );
end
$function$;


CREATE OR REPLACE FUNCTION public.get_procurement_workflow_policy()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare p private.procurement_policy_versions%rowtype; role_name text:=public.current_identity_role();
begin
 if auth.uid() is null or not public.is_current_profile_active() or coalesce(role_name,'') not in ('owner','manager','accountant','production') then raise exception using errcode='42501',message='Procurement access required';end if;
 select * into p from private.procurement_policy_versions order by version_no desc limit 1;
 return jsonb_build_object('version_no',p.version_no,'mode',p.mode,'max_order_amount',p.max_order_amount,'allow_manager',p.allow_manager,'currency',p.currency,'current_currency',private.current_base_currency(),'can_configure',role_name='owner','can_quick',private.procurement_allowed('request') and private.procurement_allowed('submit_request') and private.procurement_allowed('approve_request') and private.procurement_allowed('order') and private.procurement_allowed('approve_order') and p.mode='quick' and p.currency=private.current_base_currency() and (role_name='owner' or (role_name='manager' and p.allow_manager)), 'request_merge_limit',p.request_merge_limit,'request_merge_manager',p.request_merge_manager,'order_merge_limit',p.order_merge_limit,'order_merge_manager',p.order_merge_manager,'can_merge_request',private.procurement_allowed('submit_request') and private.procurement_allowed('approve_request') and p.request_merge_limit>0 and p.currency=private.current_base_currency() and (role_name='owner' or (role_name='manager' and p.request_merge_manager)),'can_merge_order',private.procurement_allowed('order') and private.procurement_allowed('approve_order') and p.order_merge_limit>0 and p.currency=private.current_base_currency() and (role_name='owner' or (role_name='manager' and p.order_merge_manager)), 'history',case when role_name='owner' then (select coalesce(jsonb_agg(to_jsonb(v) order by v.version_no desc),'[]'::jsonb) from private.procurement_policy_versions v) else '[]'::jsonb end);
end $function$;


CREATE OR REPLACE FUNCTION public.create_quick_purchase_order(payload jsonb, expected_policy_version bigint, command_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare policy private.procurement_policy_versions%rowtype; cmd private.procurement_quick_commands%rowtype; actor uuid:=auth.uid();role_name text:=public.current_identity_role(); pid uuid:=nullif(payload->>'project_id','')::uuid; supplier uuid:=nullif(payload->>'supplier_id','')::uuid; req uuid; po public.purchase_orders%rowtype; line jsonb; mat public.materials%rowtype; qty numeric;price numeric;tax_pct numeric; net numeric; vat numeric; total numeric:=0; subtotal numeric:=0; tax_total numeric:=0; seq integer:=0; req_lines jsonb:='[]'::jsonb; normalized jsonb:='[]'::jsonb; budget_id uuid; req_result jsonb; base_currency text:=private.current_base_currency(); r public.purchase_request_items%rowtype; bid uuid;
begin
 if not (private.procurement_allowed('request') and private.procurement_allowed('submit_request') and private.procurement_allowed('approve_request') and private.procurement_allowed('order') and private.procurement_allowed('approve_order')) then raise exception using errcode='42501',message='Required procurement operations not permitted';end if;

 if actor is null or not public.is_current_profile_active() or coalesce(role_name,'') not in ('owner','manager') then raise exception using errcode='42501',message='Quick purchase access denied';end if;
 if command_id is null or expected_policy_version is null then raise exception 'Quick purchase command required';end if;
 perform pg_catalog.pg_advisory_xact_lock(913406,1);
 select * into cmd from private.procurement_quick_commands c where c.command_id=$3;
 if found then
   if cmd.actor_id=actor and cmd.payload=payload and cmd.policy_version=expected_policy_version then return (select to_jsonb(o)||jsonb_build_object('idempotent_replay',true) from public.purchase_orders o where o.id=cmd.order_id);end if;
   raise exception 'Quick purchase command already used';
 end if;
 select * into policy from private.procurement_policy_versions order by version_no desc limit 1;
 if policy.version_no<>expected_policy_version then raise exception 'Procurement policy changed; refresh';end if;
 if policy.mode<>'quick' or (role_name='manager' and not policy.allow_manager) then raise exception using errcode='42501',message='Quick purchase disabled for this role';end if;
 if policy.currency<>base_currency then raise exception 'Procurement policy currency changed; refresh policy';end if;
 if payload->>'currency' is distinct from base_currency then raise exception 'Quick purchase requires base currency';end if;
 if length(btrim(coalesce(payload->>'display_name',''))) not between 3 and 200 or length(btrim(coalesce(payload->>'reason',''))) not between 3 and 2000 or supplier is null or jsonb_typeof(payload->'items') is distinct from 'array' then raise exception 'Quick purchase details required';end if;
 if jsonb_array_length(payload->'items') not between 1 and 50 then raise exception 'Quick purchase details required';end if;
 if not exists(select 1 from public.suppliers s where s.id=supplier and s.archived_at is null) then raise exception 'Active supplier required';end if;
 if pid is not null then
   perform 1 from public.projects p where p.id=pid and p.lifecycle='active' for update;
   if not found then raise exception 'Active project required';end if;
   select id into bid from public.project_budget_versions where project_id=pid and status='approved' order by version_number desc limit 1;
   if bid is null then raise exception 'Quick purchase requires approved project budget';end if;
 end if;
 for line in select value from jsonb_array_elements(payload->'items') loop
   seq:=seq+1;
   select * into mat from public.materials where id=nullif(line->>'material_id','')::uuid and active;
   if not found or not exists(select 1 from public.inventory_items i where i.material_id=mat.id and i.active) then raise exception 'Quick purchase requires active stock material';end if;
   qty:=(line->>'quantity')::numeric;price:=(line->>'unit_price')::numeric;tax_pct:=(line->>'tax_rate')::numeric;budget_id:=nullif(line->>'budget_item_id','')::uuid;
   if qty is null or price is null or tax_pct is null or qty::text in ('NaN','Infinity','-Infinity') or price::text in ('NaN','Infinity','-Infinity') or tax_pct::text in ('NaN','Infinity','-Infinity') or qty<=0 or price<=0 or qty>1000000000 or price>1000000000 or qty<>round(qty,4) or price<>round(price,4) or tax_pct<0 or tax_pct>100 or tax_pct<>round(tax_pct,4) then raise exception 'Invalid quick purchase quantity or price';end if;
   if pid is not null and (budget_id is null or not exists(select 1 from public.project_budget_items i where i.id=budget_id and i.budget_version_id=bid and btrim(i.unit)=btrim(mat.unit))) then raise exception 'Quick purchase requires matching approved budget item and unit';end if;
   if pid is null and budget_id is not null then raise exception 'Quick purchase budget item requires project';end if;
   net:=round(qty*price,2);vat:=round(qty*price*tax_pct/100,2);
   if net<=0 then raise exception 'Invalid quick purchase quantity or price';end if;
   subtotal:=subtotal+net;tax_total:=tax_total+vat;total:=total+net+vat;
   req_lines:=req_lines||jsonb_build_array(jsonb_build_object('material_id',mat.id,'description',mat.name,'quantity',qty,'unit',mat.unit,'estimated_unit_cost',price,'budget_item_id',budget_id,'sequence',seq));
   normalized:=normalized||jsonb_build_array(jsonb_build_object('sequence',seq,'unit_price',price,'tax_amount',vat));
 end loop;
 if total>policy.max_order_amount then raise exception 'Quick purchase exceeds policy limit';end if;
 req_result:=public.save_purchase_request_v2(jsonb_build_object('display_name',btrim(payload->>'display_name'),'project_id',pid,'priority','normal','justification','شراء مباشر: '||btrim(payload->>'reason'),'items',req_lines));
 req:=(req_result->>'id')::uuid;
 perform public.submit_purchase_request(req);
 if jsonb_array_length(private.purchase_request_budget_variances(req))>0 then raise exception 'Quick purchase budget exception requires standard workflow';end if;
 perform public.decide_purchase_request(req,true,null);
 insert into public.purchase_orders(id,purchase_request_id,selected_quote_id,supplier_id,project_id,currency,base_currency,exchange_rate,rate_date,base_total_amount,status,subtotal,tax_amount,total_amount,discount_amount,created_by,display_name,notes)
 values(command_id,req,null,supplier,pid,base_currency,base_currency,1,current_date,total,'draft',subtotal,tax_total,total,0,actor,btrim(payload->>'display_name'),'شراء مباشر دون عرض مورد منفصل: '||btrim(payload->>'reason')) returning * into po;
 for r in select * from public.purchase_request_items where purchase_request_id=req order by sequence loop
   select value into line from jsonb_array_elements(normalized) where (value->>'sequence')::integer=r.sequence;
   insert into public.purchase_order_items(purchase_order_id,purchase_request_item_id,material_id,description,quantity,unit,unit_price,discount_amount,tax_amount,budget_item_id,sequence)
   values(po.id,r.id,r.material_id,r.description,r.quantity,r.unit,(line->>'unit_price')::numeric,0,(line->>'tax_amount')::numeric,r.budget_item_id,r.sequence);
 end loop;
 if (select sum(line_total) from public.purchase_order_items where purchase_order_id=po.id)<>total then raise exception 'Quick purchase total mismatch';end if;
 perform public.approve_purchase_order(po.id);
 update public.purchase_requests set status='converted',converted_at=now(),updated_at=now() where id=req;
 insert into private.procurement_quick_commands(command_id,order_id,request_id,policy_version,actor_id,payload) values(command_id,po.id,req,policy.version_no,actor,payload);
 select * into po from public.purchase_orders where id=po.id;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata) values('purchase_orders',po.id::text,'quick_purchase_approved',actor,to_jsonb(po),jsonb_build_object('policy_version',policy.version_no,'limit',policy.max_order_amount,'reason',btrim(payload->>'reason'),'request_id',req,'supplier_quote_required',false,'approval','authorized_same_actor'));
 return to_jsonb(po);
end $function$;


CREATE OR REPLACE FUNCTION public.submit_and_approve_purchase_request(target_request uuid, expected_policy_version bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare p private.procurement_policy_versions%rowtype;r public.purchase_requests%rowtype;actor uuid:=auth.uid();role_name text:=public.current_identity_role();amount numeric;result jsonb;
begin
 if not (private.procurement_allowed('submit_request') and private.procurement_allowed('approve_request')) then raise exception using errcode='42501',message='Required procurement operations not permitted';end if;

 if actor is null or not public.is_current_profile_active() or coalesce(role_name,'') not in ('owner','manager') then raise exception using errcode='42501',message='Procurement stage approval denied';end if;
 perform pg_catalog.pg_advisory_xact_lock(913406,1);
 select * into p from private.procurement_policy_versions order by version_no desc limit 1;
 if p.version_no is distinct from expected_policy_version then raise exception 'Procurement policy changed; refresh';end if;
 if p.request_merge_limit<=0 or p.currency<>private.current_base_currency() or (role_name='manager' and not p.request_merge_manager) then raise exception 'Combined request approval disabled for this role';end if;
 select * into r from public.purchase_requests where id=target_request for update;
 if not found or r.status<>'draft' then raise exception 'Draft request required';end if;
 if r.project_id is not null then raise exception 'Project procurement requires separate approval';end if;
 select coalesce(sum(i.estimated_total),0) into amount from public.purchase_request_items i where i.purchase_request_id=r.id;
 if amount<=0 or amount>p.request_merge_limit or exists(select 1 from public.purchase_request_items i where i.purchase_request_id=r.id and coalesce(i.estimated_unit_cost,0)<=0) then raise exception 'Request estimate exceeds stage limit or contains unpriced items';end if;
 perform public.submit_purchase_request(r.id);
 result:=public.decide_purchase_request(r.id,true,null);
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata) values('purchase_requests',r.id::text,'purchase_request_combined_approval',actor,result,jsonb_build_object('policy_version',p.version_no,'limit',p.request_merge_limit,'estimated_net',amount,'approval','authorized_same_actor'));
 return result;
end $function$;


CREATE OR REPLACE FUNCTION public.create_and_approve_purchase_order(target_quote uuid, order_display_name text, expected_policy_version bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare p private.procurement_policy_versions%rowtype;q public.supplier_quotes%rowtype;r public.purchase_requests%rowtype;actor uuid:=auth.uid();role_name text:=public.current_identity_role();draft jsonb;result jsonb;amount numeric;
begin
 if not (private.procurement_allowed('order') and private.procurement_allowed('approve_order')) then raise exception using errcode='42501',message='Required procurement operations not permitted';end if;

 if actor is null or not public.is_current_profile_active() or coalesce(role_name,'') not in ('owner','manager') then raise exception using errcode='42501',message='Procurement stage approval denied';end if;
 perform pg_catalog.pg_advisory_xact_lock(913406,1);
 select * into p from private.procurement_policy_versions order by version_no desc limit 1;
 if p.version_no is distinct from expected_policy_version then raise exception 'Procurement policy changed; refresh';end if;
 if p.order_merge_limit<=0 or p.currency<>private.current_base_currency() or (role_name='manager' and not p.order_merge_manager) then raise exception 'Combined order approval disabled for this role';end if;
 select * into q from public.supplier_quotes where id=target_quote for update;
 if not found or q.status not in ('received','selected') then raise exception 'Received quote required';end if;
 select * into r from public.purchase_requests where id=q.purchase_request_id for update;
 if not found or r.status<>'approved' then raise exception 'Approved request required';end if;
 if r.project_id is not null then raise exception 'Project procurement requires separate approval';end if;
 if q.currency<>p.currency or q.base_currency<>p.currency or q.exchange_rate<>1 then raise exception 'Combined approval requires base currency';end if;
 if not exists(select 1 from public.suppliers s where s.id=q.supplier_id and s.archived_at is null) then raise exception 'Active supplier required';end if;
 draft:=public.create_purchase_order_draft_from_quote(target_quote,order_display_name);
 amount:=(draft->>'total_amount')::numeric;
 if amount<=0 or amount>p.order_merge_limit then raise exception 'Purchase order exceeds stage approval limit';end if;
 result:=public.approve_purchase_order((draft->>'id')::uuid);
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data,metadata) values('purchase_orders',result->>'id','purchase_order_combined_approval',actor,result,jsonb_build_object('policy_version',p.version_no,'limit',p.order_merge_limit,'gross_amount',amount,'approval','authorized_same_actor'));
 return result;
end $function$;


-- Obsolete direct approval endpoint bypassed the policy. Keep definition for history, remove client access.
revoke execute on function public.create_purchase_order_from_quote(uuid) from public,anon,authenticated;

-- RELEASE SOURCE: supabase/migrations/20261216141500_uat_procurement_decision_audit_and_project_invoice_guard.sql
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

-- RELEASE SOURCE: supabase/migrations/20261216142000_uat_project_purchase_cost_excludes_input_vat.sql
-- Input VAT is posted separately to vat_input. Project cost uses net after discount, in base currency.
-- No changes to existing invoices, costs, or accounting journals.
CREATE OR REPLACE FUNCTION public.approve_supplier_invoice_impl_20260907(payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  actor uuid:=auth.uid();
  inv public.supplier_invoices%rowtype;
  item jsonb;
  line_id uuid;
  entry jsonb;
  po public.purchase_orders%rowtype;
  po_item public.purchase_order_items%rowtype;
  received numeric;
  line_total_value numeric;
  base_line_total numeric;
  line_net_value numeric;
  base_project_cost numeric;
  qty_variance boolean:=false;
  price_variance boolean:=false;
  effective_base_currency text;
  effective_rate numeric;
  effective_rate_date date;
begin
  if not private.procurement_allowed('invoice') then raise exception 'Owner or manager role required'; end if;

  select * into po from public.purchase_orders where id=(payload->>'purchase_order_id')::uuid for update;
  if not found or po.status not in('fully_received','partially_received') then raise exception 'Received purchase order required'; end if;
  if po.project_id is not null then
    if not (private.actual_cost_has_permission('project_actual_cost_create') and private.actual_cost_has_permission('project_actual_cost_submit') and private.actual_cost_has_permission('project_actual_cost_approve')) then
      raise exception using errcode='42501',message='Project invoice approval requires project actual cost create, submit and approve permissions';
    end if;
    if not private.project_can_view(po.project_id) then raise exception using errcode='42501',message='Project invoice approval requires access to the assigned project'; end if;
  end if;

  effective_base_currency:=nullif(po.base_currency,'');
  effective_rate:=po.exchange_rate;
  effective_rate_date:=po.rate_date;
  if effective_base_currency is null or effective_rate is null or effective_rate_date is null then
    raise exception 'Purchase order currency contract is incomplete; repair metadata explicitly before invoice approval';
  end if;
  if effective_rate<=0 then raise exception 'A positive exchange rate is required before invoice approval'; end if;
  if po.currency=effective_base_currency and effective_rate<>1 then raise exception 'Exchange rate must equal 1 when document and base currencies match'; end if;

  insert into public.supplier_invoices(
    invoice_number,supplier_id,purchase_order_id,project_id,invoice_date,due_date,
    currency,base_currency,exchange_rate,rate_date,base_total_amount,status,notes,created_by
  ) values(
    payload->>'invoice_number',po.supplier_id,po.id,po.project_id,(payload->>'invoice_date')::date,
    nullif(payload->>'due_date','')::date,po.currency,effective_base_currency,effective_rate,effective_rate_date,
    0,'submitted',payload->>'notes',actor
  ) returning * into inv;

  for item in select * from jsonb_array_elements(coalesce(payload->'items','[]'::jsonb)) loop
    select * into po_item from public.purchase_order_items
    where id=(item->>'purchase_order_item_id')::uuid and purchase_order_id=po.id;
    if not found then raise exception 'Invoice line purchase order mismatch'; end if;

    select coalesce(sum(gri.accepted_quantity),0) into received
    from public.goods_receipt_items gri
    join public.goods_receipts gr on gr.id=gri.goods_receipt_id
    where gr.purchase_order_id=po.id and gr.status='confirmed' and gri.purchase_order_item_id=po_item.id;

    if (item->>'quantity')::numeric>received then qty_variance:=true; end if;
    if (item->>'unit_price')::numeric<>po_item.unit_price then price_variance:=true; end if;

    line_total_value:=round(
      ((item->>'quantity')::numeric*(item->>'unit_price')::numeric)
      -coalesce((item->>'discount_amount')::numeric,0)
      +coalesce((item->>'tax_amount')::numeric,0),2
    );
    if line_total_value<0 then raise exception 'Invoice line total cannot be negative'; end if;
    base_line_total:=round(line_total_value*effective_rate,2);
    line_net_value:=round((item->>'quantity')::numeric*(item->>'unit_price')::numeric-coalesce((item->>'discount_amount')::numeric,0),2);
    base_project_cost:=round(line_net_value*effective_rate,2);
    if line_net_value<0 then raise exception using errcode='23514',message='Supplier invoice net line amount cannot be negative'; end if;

    insert into public.supplier_invoice_lines(
      supplier_invoice_id,purchase_order_item_id,goods_receipt_item_id,description,quantity,unit_price,
      discount_amount,tax_amount,budget_item_id,milestone_id,cost_center_reference
    ) values(
      inv.id,po_item.id,nullif(item->>'goods_receipt_item_id','')::uuid,item->>'description',
      (item->>'quantity')::numeric,(item->>'unit_price')::numeric,
      coalesce((item->>'discount_amount')::numeric,0),coalesce((item->>'tax_amount')::numeric,0),
      coalesce(nullif(item->>'budget_item_id','')::uuid,po_item.budget_item_id),
      coalesce(nullif(item->>'milestone_id','')::uuid,po_item.milestone_id),
      coalesce(item->>'cost_center_reference',po_item.cost_center_reference)
    ) returning id into line_id;

    if po.project_id is not null and base_project_cost>0 then
      entry:=public.save_project_actual_cost(jsonb_build_object(
        'project_id',po.project_id,'cost_category','purchase_invoice','source_type','purchase_invoice_line',
        'source_id',line_id,'source_line_reference','main','source_revision',1,
        'source_reference_key','purchase_invoice_line:'||line_id::text||':main:1',
        'description',item->>'description','quantity',1,'unit','سطر فاتورة','unit_cost',base_project_cost,
        'cost_date',(payload->>'invoice_date')::date,
        'budget_item_id',coalesce(nullif(item->>'budget_item_id','')::uuid,po_item.budget_item_id),
        'milestone_id',coalesce(nullif(item->>'milestone_id','')::uuid,po_item.milestone_id),
        'metadata',jsonb_build_object(
          'supplier_invoice_id',inv.id,'po_item_id',po_item.id,'document_amount',line_net_value,
          'document_gross_amount',line_total_value,'document_input_tax',coalesce((item->>'tax_amount')::numeric,0),
          'document_currency',po.currency,'base_amount',base_project_cost,'base_gross_amount',base_line_total,'cost_basis','net_excluding_input_vat','base_currency',effective_base_currency,
          'exchange_rate',effective_rate,'rate_date',effective_rate_date
        )
      ));
      perform public.submit_project_actual_cost((entry->>'id')::uuid);
      perform public.approve_project_actual_cost((entry->>'id')::uuid);
      update public.supplier_invoice_lines set actual_cost_entry_id=(entry->>'id')::uuid where id=line_id;
    end if;
  end loop;

  if not exists(select 1 from public.supplier_invoice_lines where supplier_invoice_id=inv.id) then
    raise exception 'Invoice lines required';
  end if;

  update public.supplier_invoices s
  set subtotal=x.subtotal,
      discount_amount=x.discount_amount,
      tax_amount=x.tax_amount,
      total_amount=x.total_amount,
      base_total_amount=round(x.total_amount*effective_rate,2),
      status='approved',
      match_status=case
        when qty_variance and price_variance then 'both_variance'
        when qty_variance then 'quantity_variance'
        when price_variance then 'price_variance'
        else 'matched'
      end,
      approved_by=actor,approved_at=now(),updated_at=now()
  from(
    select coalesce(sum(quantity*unit_price),0) subtotal,
           coalesce(sum(discount_amount),0) discount_amount,
           coalesce(sum(tax_amount),0) tax_amount,
           coalesce(sum(line_total),0) total_amount
    from public.supplier_invoice_lines where supplier_invoice_id=inv.id
  ) x
  where s.id=inv.id
  returning s.* into inv;

  update public.purchase_orders set status='invoiced',updated_at=now() where id=po.id;
  return to_jsonb(inv);
end
$function$;


CREATE OR REPLACE FUNCTION public.prepare_purchase_line_project_costs(target_invoice_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  actor uuid:=auth.uid();
  invoice public.supplier_invoices%rowtype;
  line record;
  allocation record;
  line_base_amount numeric(18,2);
  total_allocated numeric(18,2);
  entry jsonb;
  results jsonb:='[]'::jsonb;
  created_count integer:=0;
begin
  if actor is null or public.current_identity_role() not in ('owner','manager','accountant') then
    raise exception 'Owner, manager, or accountant role required';
  end if;
  select * into invoice from public.supplier_invoices
  where id=target_invoice_id for update;
  if not found or invoice.status not in ('approved','paid') then
    raise exception 'Approved supplier invoice required';
  end if;

  for line in
    select sil.* from public.supplier_invoice_lines sil
    where sil.supplier_invoice_id=target_invoice_id order by sil.id
  loop
    if exists(select 1 from public.purchase_line_project_allocations a
      where a.supplier_invoice_line_id=line.id and a.actual_cost_entry_id is not null) then
      continue;
    end if;
    select coalesce(sum(a.allocated_amount),0) into total_allocated
    from public.purchase_line_project_allocations a where a.supplier_invoice_line_id=line.id;
    if total_allocated=0 then continue; end if;
    line_base_amount:=round(round(line.quantity*line.unit_price-coalesce(line.discount_amount,0),2)*invoice.exchange_rate,2);
    if round(total_allocated,2)<>line_base_amount then
      raise exception 'Project allocations must equal invoice line net amount excluding input VAT in base currency for line %',line.id;
    end if;

    for allocation in
      select a.* from public.purchase_line_project_allocations a
      where a.supplier_invoice_line_id=line.id order by a.id
    loop
      entry:=public.save_project_actual_cost(jsonb_build_object(
        'project_id',allocation.project_id,'cost_category','purchase_invoice',
        'source_type','purchase_invoice_allocation','source_id',line.id,
        'source_line_reference',allocation.id::text,'source_revision',1,
        'source_reference_key','purchase_invoice_allocation:'||allocation.id::text||':1',
        'description',line.description,'quantity',1,'unit','حصة فاتورة شراء',
        'unit_cost',allocation.allocated_amount,'cost_date',invoice.invoice_date,
        'budget_item_id',line.budget_item_id,'milestone_id',line.milestone_id,
        'metadata',jsonb_build_object('supplier_invoice_id',target_invoice_id,
          'invoice_line_id',line.id,'allocation_id',allocation.id,
          'exchange_rate',invoice.exchange_rate,'base_currency',invoice.base_currency,'cost_basis','net_excluding_input_vat')
      ));
      perform public.submit_project_actual_cost((entry->>'id')::uuid);
      update public.purchase_line_project_allocations
        set actual_cost_entry_id=(entry->>'id')::uuid,cost_posting_status='submitted'
        where id=allocation.id;
      results:=results||jsonb_build_array(entry);
      created_count:=created_count+1;
    end loop;
  end loop;
  return jsonb_build_object('invoice_id',target_invoice_id,'entries',results,'created_count',created_count);
end
$function$;


CREATE OR REPLACE FUNCTION public.save_purchase_invoice_project_allocations(target_invoice_id uuid, target_allocations jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  actor uuid:=auth.uid();
  invoice public.supplier_invoices%rowtype;
  source_po public.purchase_orders%rowtype;
  line record;
  item jsonb;
  allocation jsonb;
  project_id_value uuid;
  allocation_amount numeric(18,2);
  line_total_allocated numeric(18,2);
  allocation_id uuid;
  line_allocations jsonb;
  result jsonb;
begin
  if actor is null or public.current_identity_role() not in ('owner','manager','accountant') then
    raise exception 'Owner, manager, or accountant role required';
  end if;
  if coalesce(jsonb_typeof(target_allocations),'')<>'array' or coalesce(jsonb_array_length(target_allocations),0)=0 then
    raise exception 'Invoice line project allocations are required';
  end if;
  if (select count(*) from jsonb_array_elements(target_allocations)) <>
     (select count(distinct (value->>'purchase_order_item_id')::uuid) from jsonb_array_elements(target_allocations)) then
    raise exception 'Duplicate purchase order item allocation payload';
  end if;
  select * into invoice from public.supplier_invoices
  where id=target_invoice_id for update;
  if not found or invoice.status not in ('approved','paid') then
    raise exception 'Approved supplier invoice required';
  end if;
  select * into source_po from public.purchase_orders where id=invoice.purchase_order_id;
  if source_po.project_id is not null then
    raise exception 'Use the existing direct-project cost workflow for project purchase orders';
  end if;
  if exists(select 1 from public.purchase_line_project_allocations a
    join public.supplier_invoice_lines sil on sil.id=a.supplier_invoice_line_id
    where sil.supplier_invoice_id=target_invoice_id and a.actual_cost_entry_id is not null) then
    if (select count(*) from public.purchase_line_project_allocations a
        join public.supplier_invoice_lines sil on sil.id=a.supplier_invoice_line_id
        where sil.supplier_invoice_id=target_invoice_id) <>
       (select coalesce(sum(jsonb_array_length(value->'allocations')),0)
        from jsonb_array_elements(target_allocations))
       or exists(
         select 1 from jsonb_array_elements(target_allocations) payload_line
         cross join jsonb_array_elements(payload_line->'allocations') expected
         where not exists(
           select 1 from public.supplier_invoice_lines sil
           join public.purchase_line_project_allocations a on a.supplier_invoice_line_id=sil.id
           where sil.supplier_invoice_id=target_invoice_id
             and sil.purchase_order_item_id=(payload_line->>'purchase_order_item_id')::uuid
             and a.project_id=(expected->>'project_id')::uuid
             and a.allocated_amount=round((expected->>'allocated_amount')::numeric,2)
             and a.actual_cost_entry_id is not null
         )
       ) then
      raise exception 'Invoice already has different submitted project allocations; reverse them before changing amounts';
    end if;
    select coalesce(jsonb_agg(to_jsonb(cost_entry) order by cost_entry.id),'[]'::jsonb)
    into result
    from public.purchase_line_project_allocations a
    join public.supplier_invoice_lines sil on sil.id=a.supplier_invoice_line_id
    join public.project_actual_cost_entries cost_entry on cost_entry.id=a.actual_cost_entry_id
    where sil.supplier_invoice_id=target_invoice_id;
    return jsonb_build_object('invoice_id',target_invoice_id,'entries',result,
      'created_count',jsonb_array_length(result),'allocations_saved',true,'idempotent_replay',true);
  end if;
  delete from public.purchase_line_project_allocations a
  using public.supplier_invoice_lines sil
  where a.supplier_invoice_line_id=sil.id and sil.supplier_invoice_id=target_invoice_id;

  for line in
    select sil.* from public.supplier_invoice_lines sil
    where sil.supplier_invoice_id=target_invoice_id order by sil.id
  loop
    select value into item from jsonb_array_elements(target_allocations)
    where (value->>'purchase_order_item_id')::uuid=line.purchase_order_item_id
    limit 1;
    if item is null then
      raise exception 'Every invoice line must have a project allocation';
    end if;
    line_allocations:=item->'allocations';
    if jsonb_typeof(line_allocations) is distinct from 'array' then
      raise exception 'Invoice line project allocations must be an array';
    end if;
    if jsonb_array_length(line_allocations)=0 and round(round(line.quantity*line.unit_price-coalesce(line.discount_amount,0),2)*invoice.exchange_rate,2)<>0 then
      raise exception 'Every positive net invoice line must include at least one project';
    end if;
    line_total_allocated:=0;
    for allocation in select * from jsonb_array_elements(line_allocations)
    loop
      project_id_value:=(allocation->>'project_id')::uuid;
      allocation_amount:=round((allocation->>'allocated_amount')::numeric,2);
      if allocation_amount<=0 then raise exception 'Allocated project amounts must be positive'; end if;
      perform 1 from public.projects
      where id=project_id_value and lifecycle not in ('closed','cancelled') for update;
      if not found or not private.project_can_view(project_id_value) then
        raise exception 'Project is unavailable or access denied';
      end if;
      insert into public.purchase_line_project_allocations(
        supplier_invoice_line_id,project_id,allocation_method,allocation_value,allocated_amount,created_by
      ) values(
        line.id,project_id_value,'fixed_amount',allocation_amount,allocation_amount,actor
      ) returning id into allocation_id;
      line_total_allocated:=line_total_allocated+allocation_amount;
    end loop;
    if round(line_total_allocated,2)<>round(
      round(line.quantity*line.unit_price-coalesce(line.discount_amount,0),2)*invoice.exchange_rate,2
    ) then
      raise exception 'Project allocations must equal invoice line net amount excluding input VAT in base currency for PO item %',line.purchase_order_item_id;
    end if;
  end loop;

  result:=public.prepare_purchase_line_project_costs(target_invoice_id);
  return result||jsonb_build_object('allocations_saved',true);
end
$function$;
DO $nextep_preflight$ DECLARE c bigint; h text; BEGIN
SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) INTO c,h FROM (SELECT md5((to_jsonb(t))::text) row_hash FROM public.accounting_journal_entries t) q; IF NOT EXISTS(SELECT 1 FROM nextep_release_preflight_snapshot WHERE name='accounting_journal_entries' AND row_count=c AND digest=h) THEN RAISE EXCEPTION 'Release changed pre-existing rows: accounting_journal_entries'; END IF;
SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) INTO c,h FROM (SELECT md5((to_jsonb(t))::text) row_hash FROM public.accounting_journal_lines t) q; IF NOT EXISTS(SELECT 1 FROM nextep_release_preflight_snapshot WHERE name='accounting_journal_lines' AND row_count=c AND digest=h) THEN RAISE EXCEPTION 'Release changed pre-existing rows: accounting_journal_lines'; END IF;
SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) INTO c,h FROM (SELECT md5((to_jsonb(t))::text) row_hash FROM public.accounting_source_links t) q; IF NOT EXISTS(SELECT 1 FROM nextep_release_preflight_snapshot WHERE name='accounting_source_links' AND row_count=c AND digest=h) THEN RAISE EXCEPTION 'Release changed pre-existing rows: accounting_source_links'; END IF;
SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) INTO c,h FROM (SELECT md5((to_jsonb(t))::text) row_hash FROM public.inventory_movements t) q; IF NOT EXISTS(SELECT 1 FROM nextep_release_preflight_snapshot WHERE name='inventory_movements' AND row_count=c AND digest=h) THEN RAISE EXCEPTION 'Release changed pre-existing rows: inventory_movements'; END IF;
SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) INTO c,h FROM (SELECT md5((to_jsonb(t))::text) row_hash FROM public.inventory_balances t) q; IF NOT EXISTS(SELECT 1 FROM nextep_release_preflight_snapshot WHERE name='inventory_balances' AND row_count=c AND digest=h) THEN RAISE EXCEPTION 'Release changed pre-existing rows: inventory_balances'; END IF;
SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) INTO c,h FROM (SELECT md5((to_jsonb(t))::text) row_hash FROM public.sales t) q; IF NOT EXISTS(SELECT 1 FROM nextep_release_preflight_snapshot WHERE name='sales' AND row_count=c AND digest=h) THEN RAISE EXCEPTION 'Release changed pre-existing rows: sales'; END IF;
SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) INTO c,h FROM (SELECT md5((to_jsonb(t))::text) row_hash FROM public.purchase_orders t) q; IF NOT EXISTS(SELECT 1 FROM nextep_release_preflight_snapshot WHERE name='purchase_orders' AND row_count=c AND digest=h) THEN RAISE EXCEPTION 'Release changed pre-existing rows: purchase_orders'; END IF;
SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) INTO c,h FROM (SELECT md5((to_jsonb(t))::text) row_hash FROM public.supplier_invoices t) q; IF NOT EXISTS(SELECT 1 FROM nextep_release_preflight_snapshot WHERE name='supplier_invoices' AND row_count=c AND digest=h) THEN RAISE EXCEPTION 'Release changed pre-existing rows: supplier_invoices'; END IF;
SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) INTO c,h FROM (SELECT md5((to_jsonb(t))::text) row_hash FROM public.purchase_requests t) q; IF NOT EXISTS(SELECT 1 FROM nextep_release_preflight_snapshot WHERE name='purchase_requests' AND row_count=c AND digest=h) THEN RAISE EXCEPTION 'Release changed pre-existing rows: purchase_requests'; END IF;
SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) INTO c,h FROM (SELECT md5((to_jsonb(t)-ARRAY['payment_cash_bank_account_id']::text[])::text) row_hash FROM public.payroll t) q; IF NOT EXISTS(SELECT 1 FROM nextep_release_preflight_snapshot WHERE name='payroll' AND row_count=c AND digest=h) THEN RAISE EXCEPTION 'Release changed pre-existing rows: payroll'; END IF;
SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) INTO c,h FROM (SELECT md5((to_jsonb(t)-ARRAY['wage_tiers','payment_cash_bank_account_id']::text[])::text) row_hash FROM public.daily_labor t) q; IF NOT EXISTS(SELECT 1 FROM nextep_release_preflight_snapshot WHERE name='daily_labor' AND row_count=c AND digest=h) THEN RAISE EXCEPTION 'Release changed pre-existing rows: daily_labor'; END IF;
SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) INTO c,h FROM (SELECT md5((to_jsonb(t)-ARRAY['expense_account_id']::text[])::text) row_hash FROM public.expenses t) q; IF NOT EXISTS(SELECT 1 FROM nextep_release_preflight_snapshot WHERE name='expenses' AND row_count=c AND digest=h) THEN RAISE EXCEPTION 'Release changed pre-existing rows: expenses'; END IF;
SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) INTO c,h FROM (SELECT md5((to_jsonb(t))::text) row_hash FROM public.profiles t) q; IF NOT EXISTS(SELECT 1 FROM nextep_release_preflight_snapshot WHERE name='profiles' AND row_count=c AND digest=h) THEN RAISE EXCEPTION 'Release changed pre-existing rows: profiles'; END IF;
SELECT count(*)::bigint,md5(coalesce(string_agg(row_hash,'' ORDER BY row_hash),'')) INTO c,h FROM (SELECT md5((to_jsonb(t)-ARRAY['financial_deferred']::text[])::text) row_hash FROM public.asset_maintenance_orders t) q; IF NOT EXISTS(SELECT 1 FROM nextep_release_preflight_snapshot WHERE name='asset_maintenance_orders' AND row_count=c AND digest=h) THEN RAISE EXCEPTION 'Release changed pre-existing rows: asset_maintenance_orders'; END IF;
IF EXISTS(SELECT 1 FROM nextep_release_preflight_coa s LEFT JOIN public.accounting_accounts a ON a.id=s.id WHERE a.id IS NULL OR md5(to_jsonb(a)::text)<>s.digest) THEN RAISE EXCEPTION 'Release changed existing chart of accounts'; END IF;
IF NOT EXISTS(SELECT 1 FROM public.accounting_account_mappings m JOIN public.accounting_accounts a ON a.id=m.account_id WHERE m.mapping_key='salary_advances_receivable' AND m.is_active AND a.account_code='1.1.12' AND a.name_en='Salary Advances') THEN RAISE EXCEPTION 'Salary advances account mapping not correct'; END IF;
END $nextep_preflight$;
DO $nextep_rpc_check$ DECLARE missing text; exposed text; unprotected text; BEGIN
SELECT string_agg(n,', ' ORDER BY n) INTO missing FROM unnest(ARRAY['activate_fixed_asset','advance_project_quotation','approve_fixed_asset_depreciation','archive_daily_labor_wage_template','archive_depreciation_profile','archive_fixed_asset_draft','cancel_depreciation_policy_request','cancel_fixed_asset_depreciation','cancel_fixed_asset_estimate','cancel_fixed_asset_lifecycle','confirm_project_contract','create_and_approve_purchase_order','create_depreciation_profile','create_project_quotation','create_quick_purchase_order','get_daily_labor_payment_accounts','get_daily_labor_wage_templates','get_depreciation_policy_workspace','get_fixed_asset_capitalization_reconciliation','get_fixed_asset_capitalization_workspace','get_fixed_asset_credit_documents','get_fixed_asset_credit_settlement_workspace','get_fixed_asset_depreciation_run','get_fixed_asset_depreciation_workspace','get_fixed_asset_foundation','get_fixed_asset_lifecycle_workspace','get_payroll_payment_accounts','get_procurement_user_permissions','get_procurement_workflow_policy','get_production_cost_sheet','get_production_daily_labor_options','get_production_overhead_options','get_project_commercial','get_salary_advance_workspace','issue_production_rework_material','link_fixed_asset_credit_settlement','link_production_daily_labor','link_production_overhead','mark_payroll_paid_from_account','pay_daily_labor_from_account','post_expense_to_account','post_fixed_asset_depreciation','post_fixed_asset_lifecycle','prepare_fixed_asset_depreciation','prepare_fixed_asset_draft','preview_fixed_asset_depreciation','purchase_fixed_asset','recognize_fixed_asset_opening','record_salary_advance','repay_salary_advance','request_depreciation_policy','request_fixed_asset_credit_lifecycle','request_fixed_asset_estimate','request_fixed_asset_lifecycle','reverse_salary_advance','review_depreciation_policy_request','review_fixed_asset_estimate','review_fixed_asset_lifecycle','review_production_rework','save_daily_labor_wage_template','save_fixed_asset_category','save_procurement_user_permissions','save_procurement_workflow_policy_v2','set_fixed_asset_depreciation_charge','set_production_normal_loss_policy','submit_and_approve_purchase_request','submit_production_rework','unlink_fixed_asset_credit_settlement','unlink_production_daily_labor','unlink_production_overhead']) n WHERE NOT EXISTS(SELECT 1 FROM pg_proc p JOIN pg_namespace s ON s.oid=p.pronamespace WHERE s.nspname='public' AND p.proname=n AND has_function_privilege('authenticated',p.oid,'EXECUTE'));
IF missing IS NOT NULL THEN RAISE EXCEPTION 'Missing or unauthorized candidate RPCs: %',missing; END IF;
SELECT string_agg(distinct p.proname,', ') INTO exposed FROM pg_proc p JOIN pg_namespace s ON s.oid=p.pronamespace WHERE s.nspname='public' AND p.proname=ANY(ARRAY['activate_fixed_asset','advance_project_quotation','approve_fixed_asset_depreciation','archive_daily_labor_wage_template','archive_depreciation_profile','archive_fixed_asset_draft','cancel_depreciation_policy_request','cancel_fixed_asset_depreciation','cancel_fixed_asset_estimate','cancel_fixed_asset_lifecycle','confirm_project_contract','create_and_approve_purchase_order','create_depreciation_profile','create_project_quotation','create_quick_purchase_order','get_daily_labor_payment_accounts','get_daily_labor_wage_templates','get_depreciation_policy_workspace','get_fixed_asset_capitalization_reconciliation','get_fixed_asset_capitalization_workspace','get_fixed_asset_credit_documents','get_fixed_asset_credit_settlement_workspace','get_fixed_asset_depreciation_run','get_fixed_asset_depreciation_workspace','get_fixed_asset_foundation','get_fixed_asset_lifecycle_workspace','get_payroll_payment_accounts','get_procurement_user_permissions','get_procurement_workflow_policy','get_production_cost_sheet','get_production_daily_labor_options','get_production_overhead_options','get_project_commercial','get_salary_advance_workspace','issue_production_rework_material','link_fixed_asset_credit_settlement','link_production_daily_labor','link_production_overhead','mark_payroll_paid_from_account','pay_daily_labor_from_account','post_expense_to_account','post_fixed_asset_depreciation','post_fixed_asset_lifecycle','prepare_fixed_asset_depreciation','prepare_fixed_asset_draft','preview_fixed_asset_depreciation','purchase_fixed_asset','recognize_fixed_asset_opening','record_salary_advance','repay_salary_advance','request_depreciation_policy','request_fixed_asset_credit_lifecycle','request_fixed_asset_estimate','request_fixed_asset_lifecycle','reverse_salary_advance','review_depreciation_policy_request','review_fixed_asset_estimate','review_fixed_asset_lifecycle','review_production_rework','save_daily_labor_wage_template','save_fixed_asset_category','save_procurement_user_permissions','save_procurement_workflow_policy_v2','set_fixed_asset_depreciation_charge','set_production_normal_loss_policy','submit_and_approve_purchase_request','submit_production_rework','unlink_fixed_asset_credit_settlement','unlink_production_daily_labor','unlink_production_overhead']) AND has_function_privilege('anon',p.oid,'EXECUTE');
IF exposed IS NOT NULL THEN RAISE EXCEPTION 'New finance RPCs callable by anon: %',exposed; END IF;
SELECT string_agg(c.relname,', ') INTO unprotected FROM pg_class c JOIN pg_namespace s ON s.oid=c.relnamespace WHERE s.nspname='private' AND c.relkind='r' AND (c.relname LIKE 'fixed_asset%' OR c.relname LIKE 'salary_advance%' OR c.relname LIKE 'production_%allocations' OR c.relname LIKE 'procurement_%' OR c.relname LIKE 'project_quotation%' OR c.relname IN ('depreciation_profiles','depreciation_policy_requests','asset_capitalizations','daily_labor_wage_templates','project_contracts','production_overhead_pools','production_loss_policies')) AND (NOT c.relrowsecurity OR has_table_privilege('anon',c.oid,'SELECT') OR has_table_privilege('authenticated',c.oid,'SELECT'));
IF unprotected IS NOT NULL THEN RAISE EXCEPTION 'New private tables not isolated: %',unprotected; END IF;
END $nextep_rpc_check$;
SELECT 'NEXTEP_RPC_AND_DATA_PREFLIGHT_PASSED' AS result;
ROLLBACK;