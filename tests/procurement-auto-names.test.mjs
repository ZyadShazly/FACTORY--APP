import test from "node:test";
import assert from "node:assert/strict";
import {purchaseRequestName,quickPurchaseName,purchaseOrderName,effectiveProcurementName} from "../src/operational/procurementNames.js";
import {readFileSync} from "node:fs";

test("request name reflects project and materials, without requiring manual entry",()=>{
 assert.equal(purchaseRequestName({projectName:"Booth 6x4",items:[{description:"MDF"},{description:"دهان"}]}),"طلب شراء – Booth 6x4 – MDF (عدد البنود: 2)");
 assert.equal(purchaseRequestName({items:[{description:"MDF"}]}),"طلب شراء – مخزون عام – MDF");
});
test("direct purchase names include supplier and items",()=>{
 assert.equal(quickPurchaseName({supplierName:"UAT Supplier",items:[{name:"MDF"}]}),"توريد خامات – MDF – UAT Supplier");
});
test("standard purchase order inherits request name, with a useful fallback",()=>{
 assert.equal(purchaseOrderName({requestName:"  Booth wood  ",supplierName:"Supplier"}),"Booth wood");
 assert.equal(purchaseOrderName({supplierName:"Supplier",items:[{description:"MDF"}]}),"توريد خامات – MDF – Supplier");
});
test("manual names override generated ones; clearing restores auto mode; length is bounded",()=>{
 assert.equal(effectiveProcurementName("  Custom   order  ","Auto"),"Custom order");
 assert.equal(effectiveProcurementName(" ","Auto"),"Auto");
 assert.equal(Array.from(effectiveProcurementName("","X".repeat(250))).length,200);
});
test("all three forms send resolved display name instead of requiring manual text",()=>{
 const workspace=readFileSync("src/operational/ProcurementWorkspace.jsx","utf8");
 const direct=readFileSync("src/operational/ProcurementPolicyPanel.jsx","utf8");
 assert.ok(workspace.includes("display_name:effectiveProcurementName(request.display_name,requestAutoName)"));
 assert.ok(workspace.includes("order_display_name:effectiveProcurementName(draftOrder.display_name,orderAutoName)"));
 assert.ok(direct.includes("display_name:effectiveProcurementName(form.display_name,autoName)"));
 assert.ok(!workspace.includes("if(!request.display_name.trim())"));
 assert.ok(!workspace.includes("!draftOrder.display_name.trim()"));
 assert.ok(!direct.includes("form.display_name.trim().length"));
});
