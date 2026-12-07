import test from "node:test";
import assert from "node:assert/strict";
import { buildVisibleRows } from "../src/accounting/accountTree.js";
const accounts = [
  {id:"root",account_code:"1",name_ar:"الأصول",account_type:"asset",child_count:1},
  {id:"ar",parent_id:"root",account_code:"1.1.03",name_ar:"العملاء / الذمم المدينة",account_type:"asset",child_count:2,partner_subaccounts:[{partner_id:"a",name_ar:"أحمد",debit:800,credit:800},{partner_id:"b",name_ar:"محمد",debit:100,credit:0}]},
  {id:"cash",parent_id:"root",account_code:"1.1.01",name_ar:"الخزينة",account_type:"asset",child_count:0},
];
const ids = (rows) => rows.map(r=>r.id);
test("control account search retains all analytical children including zero balance",()=>{
 for(const query of ["العملاء","1.1.03","1103"]) assert.deepEqual(ids(buildVisibleRows(accounts,new Set(),query,"")),["root","ar","partner:ar:a","partner:ar:b"]);
});
test("search by individual customer retains ancestors without unrelated siblings",()=>{
 assert.deepEqual(ids(buildVisibleRows(accounts,new Set(),"محمد","")),["root","ar","partner:ar:b"]);
});
test("manual expansion and account type filter preserve hierarchy",()=>{
 assert.deepEqual(ids(buildVisibleRows(accounts,new Set(["root","ar"]),"","")),["root","cash","ar","partner:ar:a","partner:ar:b"]);
 assert.deepEqual(ids(buildVisibleRows(accounts,new Set(),"العملاء","liability")),[]);
});
