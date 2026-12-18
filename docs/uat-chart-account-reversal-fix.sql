-- UAT applied migration 20261206174447
-- uat_chart_account_balances_include_reversed_journals
-- Apply only to reviewed UAT-compatible schemas; do not auto-deploy to production.
-- Original journal entries marked reversed and their posted reversal entries
-- must both contribute to balances, consistent with official GL reports.
-- Exact guarded replacement preserves existing ownership, ACL and access checks.
DO $patch$
DECLARE
  definition text := pg_get_functiondef('public.get_accounting_accounts()'::regprocedure);
  old_filter constant text := 'e.status=''posted''';
  new_filter constant text := 'e.status in (''posted'',''reversed'')';
  hits integer;
BEGIN
  hits := (length(definition)-length(replace(definition,old_filter,'')))/length(old_filter);
  IF hits = 0 AND (length(definition)-length(replace(definition,new_filter,'')))/length(new_filter)=4 THEN
    RETURN;
  END IF;
  IF hits <> 4 THEN
    RAISE EXCEPTION 'Unexpected chart-account function definition; review before applying';
  END IF;
  EXECUTE replace(definition,old_filter,new_filter);
END
$patch$;

-- UAT evidence: JE-2026-000051 (700 revenue, 98 output VAT, 798 AR);
-- JE-2026-000052 (400 COGS); cancelled with RV-2026-000053 and 000054.
-- Sale archived, one linked inventory return of 2 at 200.
-- Before fix chart calculation gave customer AR 798 credit; after fix,
-- authenticated SU RPC returned AR zero, advance 1250 credit.
-- All mapped account gross debit/credit totals checked against posted+reversed GL.
-- Production profile denied; anon has no EXECUTE; ACL unchanged.
-- 54 journals, 119 journal lines, 67 inventory movements unchanged.
-- Full-row hashes of journals and journal lines unchanged.
-- Browser display verification remains pending; existing advisor findings remain.
