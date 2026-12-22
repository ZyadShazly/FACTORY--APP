import test from 'node:test';
import assert from 'node:assert/strict';
import {summarizeProjectMaterials} from '../src/v22/projectMaterialConsumption.js';
const issue=(id,qty,value,extra={})=>({id,movement_type:'project_issue',inventory_item_id:'mdf',item_name:'MDF',unit:'لوح',quantity_delta:-qty,value_delta:-value,actual_cost_entry_id:'c'+id,...extra});
const cost=(id,amount,status='approved')=>({id:'c'+id,source_type:'warehouse_issue_line',source_id:id,status,amount});
test('historical unit costs and reversal are kept; net quantities and approved cost do not double count',()=>{
 const m=[issue('1',2,2,{unit_cost:1}),issue('2',2,2,{unit_cost:1}),{id:'r',movement_type:'project_issue_reversal',reversed_movement_id:'2',inventory_item_id:'mdf',quantity_delta:2,value_delta:2,unit_cost:1}];
 const result=summarizeProjectMaterials(m,[cost('1',2),cost('2',2,'reversed')]);
 assert.deepEqual(result.items.map(({issued,returned,net,stockValue,approvedCost,mismatch})=>({issued,returned,net,stockValue,approvedCost,mismatch})),[{issued:4,returned:2,net:2,stockValue:2,approvedCost:2,mismatch:false}]);
 assert.equal(result.details.get('c2').returns[0].id,'r');
});
test('price corrections change approved cost, not historic movement value; production receipts are ignored',()=>{
 const result=summarizeProjectMaterials([issue('1',2,205.42,{unit_cost:102.7091}),{movement_type:'production_receipt',quantity_delta:1,value_delta:999}], [cost('1',205.42),{source_type:'manual_adjustment',status:'approved',amount:4.58,metadata:{inventory_issue_movement_id:'1'}}]);
 assert.equal(result.items[0].stockValue,205.42);assert.equal(result.items[0].approvedCost,210);
 assert.equal(result.details.get('c1').movement.unit_cost,102.7091);
});
test('legacy missing links, cost-only reversals and different units are flagged or separated',()=>{
 const result=summarizeProjectMaterials([issue('1',2,2),issue('2',1,3,{unit:'متر'}),{id:'r',movement_type:'project_issue_reversal',reversed_movement_id:'missing',quantity_delta:1,value_delta:3}], [cost('1',2,'reversed'),cost('3',8)]);
 assert.equal(result.items.length,2);assert.ok(result.items.every(x=>x.mismatch));
 assert.equal(result.unmatchedCosts.length,1);assert.equal(result.unmatchedReturns.length,1);
});
