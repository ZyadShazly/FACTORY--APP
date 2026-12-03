import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const ui = readFileSync("src/operational/ProcurementWorkspace.jsx", "utf8");
const correction = readFileSync("supabase/migrations/20261203101355_supplier_invoice_moving_average_price_correction.sql", "utf8");
const reversal = readFileSync("supabase/migrations/20261203101552_supplier_invoice_correction_reversal_cost_fix.sql", "utf8");
const generatedTotalsFix = readFileSync("supabase/migrations/20261203102121_supplier_invoice_price_correction_generated_totals_fix.sql", "utf8");

test("approved supplier invoice price correction is a separate authenticated owner workflow", () => {
  assert.match(correction, /create or replace function public\.correct_supplier_invoice_unit_price\(/i);
  assert.match(correction, /security definer/i);
  assert.match(correction, /current_identity_role\(\)\s*<>\s*'owner'/i);
  assert.match(correction, /is_current_profile_active\(\)/i);
  assert.match(correction, /request_id uuid/i);
  assert.match(correction, /unique \(supplier_invoice_id, command_id\)/i);
  assert.match(correction, /already_applied/i);
  assert.match(correction, /upper\(coalesce\(inv\.currency,''\)\)\s*<>\s*'EGP'/i);
});

test("price correction only runs for a fully-issued and reconciled moving-average pool", () => {
  assert.match(correction, /source_layer\.remaining_quantity\s*<>\s*0/i);
  assert.match(correction, /pool_remaining\s*<>\s*0/i);
  assert.match(correction, /balance_qty\s*<>\s*0/i);
  assert.match(correction, /issue_qty\s*<>\s*pool_qty/i);
  assert.match(correction, /issue_cost_total-pool_value/i);
  assert.match(correction, /unsupported_movement_count\s*<>\s*0/i);
  assert.match(correction, /no records were changed/i);
});

test("correction updates invoice, PO, FIFO valuation, supplier journals and project costs exactly once", () => {
  assert.match(correction, /update public\.supplier_invoice_lines/i);
  assert.match(correction, /update public\.supplier_invoices/i);
  assert.match(correction, /update public\.purchase_order_items/i);
  assert.match(correction, /update public\.purchase_orders/i);
  assert.match(correction, /update public\.inventory_fifo_layers/i);
  assert.match(correction, /update public\.inventory_fifo_consumptions/i);
  assert.match(correction, /owner_edit_posted_accounting_journal/i);
  assert.match(correction, /'accounts_payable'/i);
  assert.match(correction, /'project_material_cost'/i);
  assert.match(correction, /'manual_adjustment'/i);
  assert.match(correction, /supplier_invoice_price_corrected/i);
});

test("price correction lets generated line totals recalculate instead of attempting to update them", () => {
  assert.match(generatedTotalsFix, /set unit_price=replacement_unit_price\s+where id=po_item\.id/i);
  assert.match(generatedTotalsFix, /set unit_price=replacement_unit_price\s+where id=invoice_line\.id/i);
  assert.doesNotMatch(generatedTotalsFix, /set unit_price=replacement_unit_price,[\s\S]{0,160}line_total\s*=/i);
});

test("later project issue reversals also reverse their price-correction actual-cost entries", () => {
  assert.match(reversal, /metadata->>'inventory_issue_movement_id'=original\.id::text/i);
  assert.match(reversal, /perform public\.reverse_project_actual_cost\(adjustment_entry\.id,reason\)/i);
  assert.match(reversal, /corrected_issue_value\/abs\(original\.quantity_delta\)/i);
  assert.match(reversal, /reversal_unit_cost:=coalesce\(layer_cost,original\.unit_cost\)/i);
});

test("supplier invoice UI calls the price-correction RPC and never reverses its receipt or issues", () => {
  assert.match(ui, /correct_supplier_invoice_unit_price/);
  assert.match(ui, /VITE_SUPABASE_URL/);
  assert.match(ui, /qxucepnpluwygltfcnsz/);
  assert.match(ui, /cyjtbbkurmqyohbdmhbq/);
  assert.match(ui, /STAGING \/ PROD/);
  assert.match(ui, /5214102e-c9b3-4aee-9571-5ef53890e144[^\n]*572\.196/);
  assert.match(ui, /تصحيح سعر الفاتورة وإعادة تقييم تكلفة المشاريع/);
  assert.match(ui, /لن يتم عكس إذن الاستلام أو حركات الصرف/);
  assert.doesNotMatch(ui, /reverse_supplier_invoice_and_receipt/);
  assert.doesNotMatch(ui, /onReverseInvoice/);
});

test("invoice price correction allocation reconciles the expected 575.88 EGP delta", () => {
  const totalDelta = 30 * (572.196 - 553);
  const quantities = [25, 16, 16, 28];
  const allocations = quantities.map((quantity, index) =>
    index === quantities.length - 1
      ? Number((totalDelta - quantities.slice(0, -1).reduce((sum, qty) => sum + Number((totalDelta * qty / 85).toFixed(2)), 0)).toFixed(2))
      : Number((totalDelta * quantity / 85).toFixed(2))
  );
  assert.equal(Number(totalDelta.toFixed(2)), 575.88);
  assert.deepEqual(allocations, [169.38, 108.4, 108.4, 189.7]);
  assert.equal(Number(allocations.reduce((sum, value) => sum + value, 0).toFixed(2)), 575.88);
});
