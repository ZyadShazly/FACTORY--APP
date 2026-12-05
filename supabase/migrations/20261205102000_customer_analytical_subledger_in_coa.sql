-- Customer analytical subledger in the chart of accounts.
-- Customer rows are derived from posted journal lines; they are not GL accounts
-- and this migration does not create or alter journal entries or account balances.

create or replace function public.get_accounting_accounts()
returns jsonb
language plpgsql
stable
security definer
set search_path=''
as $function$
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
  )
  select coalesce(jsonb_agg(
    to_jsonb(t)
    || jsonb_build_object(
      'child_count',extra.real_child_count + jsonb_array_length(extra.partner_subaccounts),
      'has_activity',extra.has_activity,
      'partner_subaccounts',extra.partner_subaccounts,
      'balance_debit',extra.balance_debit,
      'balance_credit',extra.balance_credit
    )
    order by t.sort_path
  ),'[]'::jsonb)
  into result
  from tree t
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
              and e.status='posted'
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
              and e.status='posted'
              and not exists (
                select 1 from public.customers c
                where l.partner_type='customer'
                  and c.id=l.partner_id
              )
          ) totals
          where totals.debit<>0 or totals.credit<>0
        ) p
      ),'[]'::jsonb) else '[]'::jsonb end as partner_subaccounts,
      case when exists(
        select 1
        from public.accounting_account_mappings m
        where m.account_id=t.id
          and m.mapping_key in ('accounts_receivable','customer_advances')
          and m.scope_type='global'
          and m.scope_value=''
          and m.is_active
      ) then (
        select coalesce(sum(l.debit),0)
        from public.accounting_journal_lines l
        join public.accounting_journal_entries e on e.id=l.journal_entry_id
        where l.account_id=t.id and e.status='posted'
      ) else null end as balance_debit,
      case when exists(
        select 1
        from public.accounting_account_mappings m
        where m.account_id=t.id
          and m.mapping_key in ('accounts_receivable','customer_advances')
          and m.scope_type='global'
          and m.scope_value=''
          and m.is_active
      ) then (
        select coalesce(sum(l.credit),0)
        from public.accounting_journal_lines l
        join public.accounting_journal_entries e on e.id=l.journal_entry_id
        where l.account_id=t.id and e.status='posted'
      ) else null end as balance_credit
  ) extra;

  return result;
end
$function$;

revoke all on function public.get_accounting_accounts() from public,anon;
grant execute on function public.get_accounting_accounts() to authenticated;
