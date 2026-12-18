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