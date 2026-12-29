import test from "node:test";
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
const sql=readFileSync(new URL("../supabase/migrations/20261230013000_manufactured_fixed_asset_preview.sql",import.meta.url),"utf8");
const ui=readFileSync(new URL("../src/assets/ManufacturedAssetPreview.jsx",import.meta.url),"utf8");
const parent=readFileSync(new URL("../src/assets/FixedAssetCapitalization.jsx",import.meta.url),"utf8");
test("manufacture preview is owner gated and read only",()=>{
 assert.match(sql,/auth\.uid\(\) is null/);
 assert.match(sql,/current_identity_role\(\) is distinct from 'owner'/);
 assert.match(sql,/stable\s+security definer\s+set search_path = ''/);
 assert.match(sql,/revoke all on function public\.preview_manufactured_fixed_asset\(jsonb\) from public,anon,authenticated/);
 assert.doesNotMatch(sql,/\b(?:insert\s+into|update\s+public\.|delete\s+from|alter\s+table|truncate\s+table|accounting_post_source_journal\()\b/i);
 assert.match(sql,/'bank_effect',0/);
});
test("source is tied to matching posted journal and project actual cost",()=>{
 assert.match(sql,/e\.amount=round\(abs\(m\.value_delta\),2\)/);
 assert.match(sql,/d\.debit_amount=e\.amount/);
 assert.match(sql,/j\.status='posted'/);
 assert.match(sql,/rev\.reversed_movement_id=m\.id/);
 assert.match(sql,/qty>max_qty/);
 assert.match(sql,/source_key=any\(seen\)/);
 assert.match(sql,/v\.valuation_method='moving_average'/);
});
test("UI is owner-only, preview RPC only, and identifies no posting",()=>{
 assert.match(parent,/data\.can_open&&<ManufacturedAssetPreview/);
 assert.match(ui,/supabase\.rpc\("preview_manufactured_fixed_asset"/);
 assert.match(ui,/لا تُنشئ المعاينة أصلًا أو حركة مخزون أو قيدًا/);
 assert.doesNotMatch(ui,/purchase_fixed_asset|recognize_fixed_asset_opening|activate_fixed_asset/);
});

test("historical supplier corrections are matched to the original issue and ledger once",()=>{
 const corrected=readFileSync(new URL("../supabase/migrations/20261230013100_manufactured_fixed_asset_linked_valuation_preview.sql",import.meta.url),"utf8");
 assert.match(corrected,/adj\.metadata->>'inventory_issue_movement_id'=m\.id::text/);
 assert.match(corrected,/adj\.metadata->>'original_actual_cost_entry_id'=e\.id::text/);
 assert.match(corrected,/d\.debit_amount=e\.amount\+correction\.amount/);
 assert.match(corrected,/round\(e\.amount\+correction\.amount,2\) as available_amount/);
});
