import test from "node:test";
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
const sql=readFileSync(new URL("../supabase/migrations/20261230160000_inventory_count_project_reclassification.sql",import.meta.url),"utf8");
const ui=readFileSync(new URL("../src/operational/CountProjectReclassification.jsx",import.meta.url),"utf8");
test("count reclassification preserves project source limits and original journals",()=>{
 assert.match(sql,/union all select quantity,amount,original_movement_id from private\.inventory_count_project_sources/);
 assert.match(sql,/hashtextextended\('manufactured_fixed_asset_post',0\)/);
 assert.match(sql,/selected_qty<>line\.variance_quantity/);
 assert.match(sql,/Stock changed; recount before posting/);
 assert.match(sql,/inventory_count_project_journal_guard before update or delete/);
 assert.match(sql,/new\.movement_type='count_project_cost_in'/);
 assert.match(sql,/revoke all on function public\.post_inventory_count_project_reclassification[\s\S]+from public,anon,authenticated/);
 assert.match(sql,/inventory_count_reclassification',source_id/);
 assert.doesNotMatch(sql,/perform private\.accounting_reverse_source_journal/);
});
test("count approval uses server preview and requires explicit evidence",()=>{
 assert.match(ui,/expected_amount:Number\(preview\.project_amount\)/);
 assert.match(ui,/verified:true/);
 assert.match(ui,/!confirmed\|\|!postingReason\.trim\(\)/);
 assert.match(ui,/quantitiesMatch/);
});
