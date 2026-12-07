import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";

const migration = fs.readFileSync(
  "supabase/migrations/20261205102000_customer_analytical_subledger_in_coa.sql",
  "utf8",
);
const ui = fs.readFileSync("src/accounting/AccountingWorkspace.jsx", "utf8");
const tree = fs.readFileSync("src/accounting/accountTree.js", "utf8");

test("customer subledger derives balances only from posted journal lines tagged to customers", () => {
  assert.match(migration, /l\.partner_type='customer'/);
  assert.match(migration, /l\.partner_id=c\.id/);
  assert.match(migration, /e\.status='posted'/);
  assert.match(migration, /حركات غير مرتبطة بعميل/);
});

test("customer subledger reconciles unlinked activity to the mapped control account", () => {
  assert.match(migration, /accounts_receivable/);
  assert.match(migration, /customer_advances/);
  assert.match(migration, /balance_debit/);
  assert.match(migration, /balance_credit/);
  assert.match(migration, /not exists \([\s\S]*partner_type='customer'/);
});

test("customer rows are analytical only and never create GL accounts or journal entries", () => {
  assert.match(tree, /is_partner_subaccount: true/);
  assert.match(tree, /is_posting: false/);
  assert.match(ui, /!row\.is_partner_subaccount && canManage/);
  assert.doesNotMatch(migration, /insert into public\.accounting_accounts/i);
  assert.doesNotMatch(migration, /insert into public\.accounting_journal_entries/i);
  assert.doesNotMatch(migration, /insert into public\.accounting_journal_lines/i);
});

test("customer subledger RPC preserves authenticated accounting-view access", () => {
  assert.match(migration, /private\.accounting_permission_allowed\('accounting_view'\)/);
  assert.match(migration, /revoke all on function public\.get_accounting_accounts\(\) from public,anon/);
  assert.match(migration, /grant execute on function public\.get_accounting_accounts\(\) to authenticated/);
});
