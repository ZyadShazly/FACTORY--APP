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