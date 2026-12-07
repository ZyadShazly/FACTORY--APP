import test from "node:test";
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
const sql=readFileSync(new URL("../docs/uat-coa-all-account-balances.sql",import.meta.url),"utf8");
const ui=readFileSync(new URL("../src/accounting/AccountingWorkspace.jsx",import.meta.url),"utf8");
test("chart balances roll up real descendants using posted and reversed journals through current date",()=>{
 assert.match(sql,/descendants as/);
 assert.match(sql,/d\.ancestor_id,c\.id/);
 assert.match(sql,/e\.status in \('posted','reversed'\) and e\.entry_date<=current_date/);
 assert.match(sql,/left join direct x on x\.account_id=d\.descendant_id/);
 assert.match(sql,/'balance_debit',b\.debit/);
 assert.match(sql,/'balance_credit',b\.credit/);
 assert.match(sql,/'balance_as_of',current_date/);
 assert.match(sql,/coalesce\(sum\(x\.debit\),0\)/);
 assert.match(sql,/private\.accounting_permission_allowed\('accounting_view'\)/);
 assert.match(sql,/revoke all on function public\.get_accounting_accounts\(\) from public,anon/);
 assert.doesNotMatch(sql,/\b(insert into|delete from|update) public\.accounting_(journal|accounts)/i);
 assert.match(ui,/accounts\[0\]\?\.balance_as_of/);
});
