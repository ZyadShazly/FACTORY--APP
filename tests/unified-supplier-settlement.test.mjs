import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
const sql=fs.readFileSync("docs/uat-unified-supplier-settlement.sql","utf8");
const ui=fs.readFileSync("src/operational/SupplierSettlementPanel.jsx","utf8");
const app=fs.readFileSync("src/AppMonolith.jsx","utf8");
test("supplier documents share settlement allocation storage without changing asset-only reporting",()=>{
 assert.match(sql,/create or replace function private\.commercial_settlement_document_rows/);
 assert.match(sql,/select \* from private\.fa_credit_document_rows\(\)/);
 assert.match(sql,/from public\.supplier_invoices i/);
 assert.match(sql,/not exists\(select 1 from private\.asset_capitalizations/);
 assert.match(sql,/private\.supplier_advance_target_remaining\('supplier_invoice'/);
 assert.match(sql,/insert into private\.fixed_asset_credit_allocations/);
 assert.doesNotMatch(sql,/accounting_post_source_journal/);
});
test("shared pool and invoice/payment guards prevent duplicate or orphan settlement links",()=>{
 assert.match(sql,/p\.settlement_amount-coalesce/);
 assert.match(sql,/allocation_amount>least\(available,d\.unallocated\)/);
 assert.match(sql,/supplier_invoices i where i\.id=target_document[\s\S]*?for update/);
 assert.match(sql,/Unlink active supplier settlement allocations first/);
 assert.match(sql,/Unlink active supplier settlement allocations before changing invoice/);
 assert.match(sql,/revoke all on function private\.commercial_settlement_document_rows\(\) from public,anon,authenticated/);
});
test("one supplier form retains both settlement and advance semantics",()=>{
 assert.match(app,/<SupplierSettlementPanel partyId=\{s\.id\}/);
 assert.match(app,/CommercialAdvancesPanel partyType="supplier"[^>]*historyOnly/);
 assert.match(app,/FixedAssetCreditPanel partyType="customer"/);
 for(const name of ["link_fixed_asset_credit_settlement","allocate_supplier_advance","unlink_fixed_asset_credit_settlement","reverse_advance_allocation"])assert.ok(ui.includes(name));
 assert.match(ui,/source\.available/);
 assert.match(ui,/target\.remaining/);
 assert.doesNotMatch(ui,/record_supplier_payment/);
});
