-- Propagate saved expense statements to historical expense journals.
-- Only descriptions are changed; amounts, accounts, dates, and references remain untouched.
begin;

create or replace function private.guard_production_overhead_journal()
returns trigger
language plpgsql
security definer
set search_path=''
as $function$
declare
  old_j uuid;
  new_j uuid;
  description_only_update boolean:=false;
begin
  if tg_table_name='accounting_journal_entries' then
    old_j:=old.id;
    if tg_op='UPDATE' then
      description_only_update:=(to_jsonb(old)-'description'-'updated_at')=(to_jsonb(new)-'description'-'updated_at');
    end if;
  else
    if tg_op<>'INSERT' then old_j:=old.journal_entry_id; end if;
    if tg_op<>'DELETE' then new_j:=new.journal_entry_id; end if;
    if tg_op='UPDATE' then
      description_only_update:=(to_jsonb(old)-'description'-'updated_at')=(to_jsonb(new)-'description'-'updated_at');
    end if;
  end if;

  if exists(
    select 1 from private.production_overhead_pools p
    join private.production_overhead_allocations a
      on a.expense_id=p.expense_id and a.released_at is null
    where p.journal_id in (old_j,new_j)
  ) then
    if tg_op='UPDATE' and description_only_update then return new; end if;
    raise exception 'Production overhead allocated journal is protected';
  end if;

  if tg_op='DELETE' then return old; end if;
  return new;
end
$function$;

create temporary table expense_description_backfill on commit drop as
select je.id as journal_entry_id,
       je.description as old_journal_description,
       nullif(btrim(e.notes),'') as new_description,
       e.id as expense_id
from public.accounting_journal_entries je
join public.expenses e on e.id::text=je.source_record_id
where je.source_module='expenses'
  and je.source_event='expense_posted'
  and nullif(btrim(e.notes),'') is not null
  and je.description is distinct from nullif(btrim(e.notes),'');

update public.accounting_journal_entries je
set description=b.new_description, updated_at=now()
from expense_description_backfill b
where je.id=b.journal_entry_id;

update public.accounting_journal_lines jl
set description=case
  when jl.source_line_id='expense' then b.new_description
  when jl.source_line_id='cash_bank' then 'سداد مصروف — '||b.new_description
  when jl.source_line_id='vat_input' then 'ضريبة قيمة مضافة مدخلات — '||b.new_description
  else jl.description
end,
updated_at=now()
from expense_description_backfill b
where jl.journal_entry_id=b.journal_entry_id
  and jl.source_line_id in ('expense','cash_bank','vat_input');

insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data,metadata)
select 'accounting_journal_entries',journal_entry_id::text,
       'expense_description_backfill',null,
       jsonb_build_object('description',old_journal_description),
       jsonb_build_object('description',new_description),
       jsonb_build_object('expense_id',expense_id,'scope','expense_posted_only','amounts_changed',false,'accounts_changed',false)
from expense_description_backfill;

commit;
