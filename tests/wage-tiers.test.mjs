import test from "node:test";import assert from "node:assert/strict";import {calculateWageTiers} from "../src/v22/wageTierCalculation.js";
const tier=(from,to,rate,rest=0,from_day=0,to_day=0)=>({from,to,rate,break_minutes:rest,from_day,to_day});
test("wage tiers: 8 basic hours plus 2 extra",()=>{const x=calculateWageTiers([tier("08:00","17:00",50,60),tier("17:00","19:00",75)]);assert.equal(x.totalHours,10);assert.equal(x.totalAmount,550)});
test("cross midnight with gaps and fractional cents",()=>{const x=calculateWageTiers([tier("22:00","23:00",50),tier("00:00","00:01",1,0,1,1)]);assert.equal(x.totalAmount,50.02);assert.equal(x.totalHours,1.02)});
test("reject overlap, zero duration, excessive breaks, negative price",()=>{for(const t of [[tier("08:00","17:00",50),tier("16:00","19:00",75)],[tier("08:00","08:00",50)],[tier("08:00","09:00",50,60)],[tier("08:00","09:00",-1)]])assert.ok(calculateWageTiers(t).error)});
