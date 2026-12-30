import test from "node:test";
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
const sql=readFileSync(new URL("../supabase/migrations/20261230154000_manufactured_fixed_asset_posting.sql",import.meta.url),"utf8");
const ui=readFileSync(new URL("../src/assets/ManufacturedAssetPreview.jsx",import.meta.url),"utf8");
test("manufactured source posting is explicit, owner gated and idempotent",()=>{
 assert.match(sql,/auth\.uid\(\)/);
 assert.match(sql,/current_identity_role\(\) is distinct from 'owner'/);
 assert.match(sql,/private\.fixed_asset_post_allowed\(\)/);
 assert.match(sql,/c\.source_kind='manufactured' and c\.request_payload=req/);
 assert.match(sql,/total<>expected_amount/);
 assert.match(sql,/revoke all on function public\.post_manufactured_fixed_asset/);
 assert.match(sql,/grant execute on function public\.post_manufactured_fixed_asset/);
});
test("accounting is a new linked entry, not a journal reversal",()=>{
 assert.match(sql,/private\.accounting_post_source_journal\('fixed_assets','asset_manufacture_posted'/);
 assert.match(sql,/asset_manufacture_issue/);
 assert.match(sql,/manufactured_asset_reclassification/);
 assert.match(sql,/private\.manufactured_asset_sources/);
 assert.match(sql,/abs\(m\.quantity_delta\)-used\.quantity/);
 assert.match(sql,/Stock capitalization must use current business date/);
 assert.doesNotMatch(sql,/accounting_reverse_source_journal\(/);
});
test("UI posts only the selected draft after explicit confirmation",()=>{
 assert.match(ui,/supabase\.rpc\("post_manufactured_fixed_asset"/);
 assert.match(ui,/posting\.confirmed/);
 assert.match(ui,/target_fixed_asset:posting\.asset/);
 assert.match(ui,/expected_amount:Number\(result\.gross_material_cost\)/);
 assert.match(ui,/لا تستخدم المعاينة الشاملة لأكثر من أصل/);
});