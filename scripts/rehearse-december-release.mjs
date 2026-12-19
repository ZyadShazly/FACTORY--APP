// Build a rollback-only rehearsal for an isolated copy of the ERP database.
// node scripts/rehearse-december-release.mjs > rehearsal.sql
// Requires the two pinned commits in local Git history. No DB connection or deployment.
import {execFileSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import assert from 'node:assert/strict';
function source(ref,path,sha){
 const b=execFileSync('git',['show',ref+':'+path],{maxBuffer:2000000});
 assert.equal(createHash('sha1').update('blob '+b.length+'\0').update(b).digest('hex'),sha);
 return b.toString().replaceAll('\r\n','\n');
}
const base=source('414f0e7130030344e8d4a2411bdd29ceb22d8e3e','docs/production-release-339aecc-preflight.sql','ca778137b9a8915590b19811801351d3166b1fc4');
const payroll=source('a3eb8eec58a798127546277c213b15a9f7f07ad5','supabase/migrations/20261218183132_uat_payroll_period_cost_allocation.sql','3ef1181ba8ce4f99635ed880b944906cd46d752b');
const blocks=base.split('-- RELEASE SOURCE: ');
assert.equal(blocks.length,32);
const guard=blocks[0].slice(blocks[0].indexOf('BEGIN;')).replaceAll("-ARRAY['expense_account_id']::text[]",'');
const post=blocks[31].slice(blocks[31].indexOf('DO $nextep_preflight$'));
assert.ok(post.startsWith('DO $nextep_preflight$'));
const skip=['uat-dynamic-expense-accounts','uat-procurement-workflow-policy','uat-procurement-independent-approvals','20261216134338','20261216141500','20261216142000'];
const remaining=blocks.slice(1).filter(b=>!skip.some(k=>b.split('\n')[0].includes(k)));
assert.equal(remaining.length,25);
const pre=`
DO $before$ BEGIN
IF NOT EXISTS(SELECT FROM public.accounting_accounts WHERE account_code='6.11' AND name_ar='مستهلكات التركيب' AND is_posting AND is_active AND account_type='expense')
OR EXISTS(SELECT FROM public.accounting_accounts WHERE account_code IN ('6.12','6.13','6.14','6.15','6.16','4.5','1.2.02','1.2.03','1.2.04','1.2.05','1.2.06','1.2.07','1.2.08','1.2.90','1.2.91'))
THEN RAISE EXCEPTION 'Unexpected chart or reserved code collision'; END IF;
IF NOT EXISTS(SELECT FROM pg_trigger WHERE tgrelid='public.expenses'::regclass AND tgname='guard_expense_account_history' AND tgenabled='O')
OR to_regprocedure('public.post_expense_to_account(uuid,numeric,numeric,date,text,uuid,uuid,uuid)') IS NULL
OR NOT EXISTS(SELECT FROM information_schema.columns WHERE table_schema='public' AND table_name='expenses' AND column_name='expense_account_id')
THEN RAISE EXCEPTION 'Missing expense prerequisite'; END IF;
END $before$;
`;
const picker=`CREATE OR REPLACE FUNCTION public.get_expense_posting_accounts()
 RETURNS TABLE(id uuid, account_code text, name_ar text, name_en text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
select a.id,a.account_code,a.name_ar,a.name_en from private.manual_expense_posting_accounts() a
where private.commercial_page_allowed('expenses') or private.commercial_payment_allowed()
order by a.account_code
$function$
;`;
const after=`
DO $after$ BEGIN
IF NOT EXISTS(SELECT FROM private.manual_expense_posting_accounts() WHERE account_code='6.11')
OR EXISTS(SELECT FROM private.manual_expense_posting_accounts() WHERE account_code='6.16')
OR NOT EXISTS(SELECT FROM public.accounting_accounts WHERE account_code='6.16' AND name_en='Depreciation Expense')
OR EXISTS(SELECT FROM private.fixed_asset_categories c JOIN public.accounting_accounts a ON a.id=c.depreciation_expense_account_id WHERE a.account_code='6.11')
THEN RAISE EXCEPTION 'Expense/depreciation collision'; END IF;
END $after$;
`;
const extra=['get_payroll_period_cost_options','preview_payroll_period_cost','submit_payroll_period_cost','release_payroll_period_cost','get_expense_posting_accounts','post_expense_to_account'];
const checks=post.replaceAll("-ARRAY['expense_account_id']::text[]",'').replaceAll("ARRAY['payment_cash_bank_account_id']","ARRAY['payment_cash_bank_account_id','overtime_details']").replaceAll("'activate_fixed_asset'",extra.map(x=>"'"+x+"'").join(',')+",'activate_fixed_asset'").replaceAll("'production_loss_policies'","'production_loss_policies','payroll_period_allocations'");
const body=remaining.map(b=>'-- RELEASE SOURCE: '+b).join('\n').replaceAll("'6.11'","'6.16'")
 .replace('create function public.get_fixed_asset_credit_documents()', 'create or replace function public.get_fixed_asset_credit_documents()');
assert.ok(body.includes('create or replace function public.get_fixed_asset_credit_documents()'));
const result=['-- Isolated rehearsal only. No deployment. Stop on first error.',guard,pre,body,picker,payroll,after,checks].join('\n');
assert.deepEqual(result.match(/^(?:BEGIN|ROLLBACK|COMMIT);/gmi),['BEGIN;','ROLLBACK;']);
assert.ok(result.trim().endsWith('ROLLBACK;'));
assert.ok(!result.includes('add column expense_account_id'));
assert.ok(!body.includes("'6.11'"));
assert.equal(checks.split("'preview_payroll_period_cost'").length,3);
assert.equal(result.split("ARRAY['payment_cash_bank_account_id','overtime_details']").length,2);
assert.equal((result.match(/create table (?:if not exists )?private\./gi)||[]).length,22);
process.stdout.write(result);

