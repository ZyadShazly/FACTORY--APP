import test from "node:test";import assert from "node:assert/strict";import {readFileSync} from "node:fs";
const css=readFileSync(new URL("../src/ui/searchableDropdown.css",import.meta.url),"utf8");
const app=readFileSync(new URL("../src/AppMonolith.jsx",import.meta.url),"utf8");
const picker=readFileSync(new URL("../src/ui/SearchableDropdown.jsx",import.meta.url),"utf8");
test("expense form wraps responsive fields and gives picker no intrinsic width overflow",()=>{
 assert.match(app,/className="expense-form-grid"/);
 assert.match(css,/repeat\(auto-fit,minmax\(min\(100%,260px\),1fr\)\)/);
 assert.match(css,/\.searchable-dropdown-input\{flex:1 1 0;width:0;min-width:0/);
 assert.match(css,/\.searchable-dropdown-toggle\{flex:0 0 34px/);
 assert.match(picker,/className="searchable-dropdown-control"/);
 assert.doesNotMatch(picker,/minWidth:190/);
});
