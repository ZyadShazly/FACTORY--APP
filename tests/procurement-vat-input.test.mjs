import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";

const source=fs.readFileSync("src/operational/ProcurementWorkspace.jsx","utf8");

test("each supplier quote item has independent price and VAT inputs",()=>{
  assert.match(source,/selectedQuoteItems\.map\(\(item,index\)=>/);
  assert.match(source,/quoteLines\[item\.id\]\?\.unit_price/);
  assert.match(source,/quoteLines\[item\.id\]\?\.tax_rate/);
  assert.match(source,/min="0" max="100"/);
  assert.match(source,/validNumber\(line\.tax_rate,0,100\)/);
});

test("supplier quote tax amount is calculated per request line",()=>{
  assert.match(source,/unitPrice=Number\(quoteLines\[item\.id\]\.unit_price\)/);
  assert.match(source,/taxRate=Number\(quoteLines\[item\.id\]\.tax_rate\)/);
  assert.match(source,/tax_amount:roundMoney\(quantity\*unitPrice\*taxRate\/100\)/);
  assert.match(source,/purchase_request_item_id:item\.id,quantity,unit_price:unitPrice/);
  assert.doesNotMatch(source,/Number\(quote\.unit_price/);
  assert.doesNotMatch(source,/Number\(quote\.tax_rate/);
});

test("request form supports independent material lines and saves all together",()=>{
  assert.match(source,/requestLines\.map\(\(line,index\)=>/);
  assert.match(source,/إضافة صنف/);
  assert.match(source,/حذف الصنف/);
  assert.match(source,/items:requestLines\.map\(\(l,index\)=>/);
  assert.match(source,/material_id:l\.material_id/);
  assert.match(source,/quantity:Number\(l\.quantity\)/);
  assert.match(source,/estimated_unit_cost:Number\(l\.estimated_unit_cost\|\|0\)/);
  assert.match(source,/sequence:index\+1/);
});
