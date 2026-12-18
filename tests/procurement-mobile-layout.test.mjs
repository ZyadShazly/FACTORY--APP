import test from "node:test";
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
const ui=readFileSync("src/operational/ProcurementWorkspace.jsx","utf8");
const quick=readFileSync("src/operational/ProcurementPolicyPanel.jsx","utf8");
const css=readFileSync("src/operational/procurementPrint.css","utf8");
test("long procurement select options cannot widen labels or controls",()=>{
 assert.match(css,/\.procurement-workspace label,[\s\S]*?min-width: 0 !important/);
 assert.match(css,/\.procurement-workspace label > :is\(input, select, textarea\),[\s\S]*?width: 100%/);
 assert.match(css,/\.procurement-workspace select,[\s\S]*?text-overflow: ellipsis/);
 assert.match(ui,/className="procurement-form" style=\{formStyle\}/);
 assert.match(quick,/className="procurement-form" style=\{layout\}/);
 assert.match(css,/@media screen and \(max-width: 760px\)[\s\S]*?grid-template-columns: minmax\(0, 1fr\)/);
});
test("receipt quantities are editable per item in bounded cards before submission",()=>{
 assert.match(ui,/className="procurement-receipt-grid"/);
 assert.match(ui,/className="procurement-receipt-card"/);
 assert.match(ui,/className="procurement-receipt-quantities"/);
 assert.ok(ui.indexOf('className="procurement-receipt-card"')<ui.indexOf('onClick={receiveOrder}'));
 assert.match(css,/\.procurement-receipt-quantities \{[\s\S]*?grid-template-columns: repeat\(2, minmax\(0, 1fr\)\)/);
 assert.match(css,/@media screen and \(max-width: 340px\)/);
 assert.match(ui,/disabled=\{!receipt\.order_id\|\|!receipt\.warehouse_id\|\|!selectedReceiptItems\.length\}/);
});
