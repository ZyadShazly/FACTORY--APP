import test from 'node:test';
import assert from 'node:assert/strict';
import {depreciationAccounts} from '../src/assets/depreciationAccounts.mjs';
for (const code of ['6.11','6.16']) test('use the designated depreciation expense '+code,()=>{
 const designation={code,contra:false};
 assert.deepEqual(depreciationAccounts([{code:'1.2.01'},designation,{code:'1.2.90.01',contra:true}]),[designation]);
});
test('never guess between expense accounts',()=>{
 assert.deepEqual(depreciationAccounts([{code:'6.11'},{code:'6.16'}]),[]);
 assert.deepEqual(depreciationAccounts([{code:'6.11',contra:true}]),[]);
});
