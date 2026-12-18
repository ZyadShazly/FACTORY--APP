import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';

const migration = fs.readFileSync(
  new URL('../supabase/migrations/20260802121708_expense_financial_lifecycle.sql', import.meta.url),
  'utf8',
);
const ui = fs.readFileSync(new URL('../src/AppMonolith.jsx', import.meta.url), 'utf8');

test('expense history is cancelled or reversed instead of deleted', () => {
  assert.match(migration, /before update or delete on public\.expenses/);
  assert.match(migration, /Expense history cannot be deleted; use cancel_expense/);
  assert.match(migration, /perform public\.reverse_project_actual_cost/);
  assert.match(migration, /perform public\.reject_project_actual_cost/);
  assert.match(migration, /Cancellation reason is required/);
  assert.match(migration, /expenses_cancelled_by_idx/);
});

test('expense policies require an active finance role without permissive ALL bypass', () => {
  assert.match(migration, /drop policy if exists active_profile_restriction on public\.expenses/);
  assert.match(migration, /as restrictive[\s\S]*for all to authenticated/);
  assert.match(migration, /drop policy if exists expenses_delete_manager/);
});

test('expense RPC is not anonymously executable', () => {
  assert.match(migration, /revoke all on function public\.cancel_expense\(uuid,text\)[\s\S]*from public,anon,authenticated/);
  assert.match(migration, /grant execute on function public\.cancel_expense\(uuid,text\) to authenticated/);
});

test('expense UI captures project and exposes protected financial actions', () => {
  assert.match(ui, /target_project: form\.projectId \|\| null/);
  assert.match(ui, /post_expense/);
  assert.match(ui, /prepare_operational_source_actual_cost/);
  assert.match(ui, /cancel_expense/);
  assert.match(ui, /المشروع \(اختياري\)/);
  assert.match(ui, /مصروف عام بدون مشروع/);
  assert.doesNotMatch(ui, /deleteRow\("expenses"/);
});

test('expense cancellation keeps failed server decisions visible and respects owner-only reversal', () => {
  assert.match(ui, /if \(error\) \{ setErr\(error\.message\); return false; \}/);
  assert.match(ui, /if \(saved\) \{ setCancellingExpense\(null\)/);
  assert.match(ui, /profileRole === "owner" \|\| \(profileRole === "manager" && e\.cost_posting_status !== "posted"\)/);
});
