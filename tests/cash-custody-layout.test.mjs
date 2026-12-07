import test from "node:test";import assert from "node:assert/strict";import {readFileSync} from "node:fs";
const ui=readFileSync(new URL("../src/operational/EmployeeCashCustodyWorkspace.jsx",import.meta.url),"utf8");
const css=readFileSync(new URL("../src/operational/employeeCashCustody.css",import.meta.url),"utf8");
test("issue, settlement and return use responsive grid with constrained field widths",()=>{
 assert.equal((ui.match(/className="custody-form-grid"/g)||[]).length,3);
 assert.equal((ui.match(/className="custody-form-notes"/g)||[]).length,3);
 assert.equal((ui.match(/className="custody-form-actions"/g)||[]).length,3);
 assert.match(css,/minmax\(min\(100%,260px\),1fr\)/);
 assert.match(css,/min-width:0!important;max-width:100%/);
 assert.match(css,/label>select/);
 assert.match(css,/width:100%;min-width:0;max-width:100%;min-height:46px/);
 assert.match(css,/\.custody-form-notes,\.custody-form-actions\{grid-column:1 \/ -1\}/);
});
