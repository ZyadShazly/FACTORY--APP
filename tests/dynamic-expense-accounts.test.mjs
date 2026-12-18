import test from "node:test";
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import {expenseAccountOptions,filterDropdownOptions} from "../src/ui/dropdownSearch.js";
const options=expenseAccountOptions([{id:"c",account_code:"6.11",name_ar:"الضيافة"},{id:"a",account_code:"6.7",name_ar:"الصيانة",name_en:"Maintenance"},{id:"b",account_code:"6.9",name_ar:"مصروفات أخرى"}]);
test("expense dropdown sorts numeric codes and searches Arabic, English and code",()=>{
 assert.deepEqual(options.map(o=>o.value),["a","b","c"]);
 for(const q of ["الصيانه","صِيَانَة","٦.٧","67","maintenance"])assert.deepEqual(filterDropdownOptions(options,q).map(o=>o.value),["a"]);
 assert.equal(filterDropdownOptions(options,"").length,3);
 assert.equal(filterDropdownOptions(options,"غير موجود").length,0);
});
test("both workflows select stable account ids through the shared dropdown",()=>{
 const app=readFileSync(new URL("../src/AppMonolith.jsx",import.meta.url),"utf8");
 const custody=readFileSync(new URL("../src/operational/EmployeeCashCustodyWorkspace.jsx",import.meta.url),"utf8");
 assert.match(app,/post_expense_to_account/);assert.match(app,/expense_account: form\.expenseAccountId/);assert.match(app,/get_expense_posting_accounts/);assert.match(app,/<SearchableDropdown label="بند المصروف"/);
 assert.match(custody,/<SearchableDropdown label="حساب المصروف"/);assert.match(custody,/expense_account:settlement\.expenseAccountId/);
});
