begin;

create or replace function public.get_accounting_journal_workspace(
  date_from date default null,
  date_to date default null
)
returns jsonb
language plpgsql
stable
security definer
set search_path=''
as $$
declare
  result jsonb;
  is_su boolean;
begin
  if not private.accounting_permission_allowed('accounting_view') then
    raise exception using errcode='42501',message='Accounting view permission required';
  end if;

  select exists(
    select 1
    from public.profiles p
    where p.id=auth.uid()
      and p.full_name='SU'
      and lower(p.email)='su@nextep.local'
      and p.role='owner'
      and p.status='active'
  ) into is_su;

  select jsonb_build_object(
    'settings',coalesce(
      (select to_jsonb(s) from public.accounting_settings s where s.id=true),
      '{}'::jsonb
    ),
    'periods',coalesce(
      (select jsonb_agg(to_jsonb(p) order by p.period_start desc) from public.accounting_periods p),
      '[]'::jsonb
    ),
    'journals',coalesce(
      (
        select jsonb_agg(
          to_jsonb(j)
          || jsonb_build_object(
            'lines',private.accounting_lines_json(j.id),
            'total_debit',coalesce((select sum(l.debit) from public.accounting_journal_lines l where l.journal_entry_id=j.id),0),
            'total_credit',coalesce((select sum(l.credit) from public.accounting_journal_lines l where l.journal_entry_id=j.id),0)
          )
          order by j.entry_date desc,j.entry_number desc
        )
        from public.accounting_journal_entries j
        where (date_from is null or j.entry_date>=date_from)
          and (date_to is null or j.entry_date<=date_to)
          and j.entry_origin is distinct from 'reversal'
      ),
      '[]'::jsonb
    ),
    'reversal_journals',case when is_su then coalesce(
      (
        select jsonb_agg(
          to_jsonb(j)
          || jsonb_build_object(
            'lines',private.accounting_lines_json(j.id),
            'total_debit',coalesce((select sum(l.debit) from public.accounting_journal_lines l where l.journal_entry_id=j.id),0),
            'total_credit',coalesce((select sum(l.credit) from public.accounting_journal_lines l where l.journal_entry_id=j.id),0)
          )
          order by j.entry_date desc,j.entry_number desc
        )
        from public.accounting_journal_entries j
        where (date_from is null or j.entry_date>=date_from)
          and (date_to is null or j.entry_date<=date_to)
          and j.entry_origin='reversal'
      ),
      '[]'::jsonb
    ) else '[]'::jsonb end
  ) into result;

  return result;
end
$$;

revoke all on function public.get_accounting_journal_workspace(date,date) from public,anon;
grant execute on function public.get_accounting_journal_workspace(date,date) to authenticated;

commit;
