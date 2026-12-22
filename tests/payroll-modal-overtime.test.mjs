import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import vm from "node:vm";
const ui=fs.readFileSync("src/v22/PayrollReviewTab.jsx","utf8");
const validate=vm.runInNewContext(ui.slice(ui.indexOf("function validate("),ui.indexOf("function PayrollModalError("))+"\nvalidate",{n:v=>Number(v)||0});
const base={payroll_month:"2026-12",overtime_hours:0,overtime_details:[],deductions:0,advances:0,bonuses:0};
test("overtime is optional, but existing undated hours require explicit daily details",()=>{
  assert.equal(validate(base),"");
  assert.match(validate({...base,overtime_hours:5}),/إضافة يوم إضافي/);
});
test("daily detail validation accepts fractional hours and rejects duplicates, wrong month, missing date and mismatched totals",()=>{
  const a={date:"2026-12-05",hours:"2.5"},b={date:"2026-12-08",hours:"3"};
  assert.equal(validate({...base,overtime_hours:5.5,overtime_details:[a,b]}),"");
  assert.match(validate({...base,overtime_hours:5,overtime_details:[a,b]}),/لا يطابق/);
  assert.match(validate({...base,overtime_hours:5,overtime_details:[a,{...a}]}),/لا تكرر/);
  assert.match(validate({...base,overtime_hours:2.5,overtime_details:[{...a,date:"2026-11-05"}]}),/داخل شهر/);
  assert.match(validate({...base,overtime_hours:2.5,overtime_details:[{...a,date:""}]}),/اختر تاريخ/);
  assert.match(validate({...base,overtime_hours:25,overtime_details:[{...a,hours:25}]}),/24 ساعة/);
  assert.match(validate({...base,overtime_hours:2.555,overtime_details:[{...a,hours:2.555}]}),/منزلتان/);
});
test("create, edit, rejection, details and deletion display errors inside the active window",()=>{
  for(const action of ["create","save"]) assert.match(ui,new RegExp('error=\\{error\\} setError=\\{setError\\} onSubmit=\\{'+action+'\\}'));
  assert.match(ui,/function PayrollForm[\s\S]+?<PayrollModalError error=\{error\}/);
  assert.match(ui,/رفض مسودة الراتب[\s\S]+?<PayrollModalError error=\{error\}/);
  assert.match(ui,/function PayrollDetails[\s\S]+?<PayrollModalError error=\{error\}/);
  assert.match(ui,/حذف مسودة الراتب[\s\S]+?error=\{error\} onCancel/);
  assert.match(ui,/!show && !edit && !selected && !reject && !pendingDelete && !pendingPaid && <ErrorState/);
  assert.match(ui,/role="alert" aria-live="assertive"/);
});
test("legacy aggregate cannot silently change when entering dates",()=>{
  assert.match(ui,/changedLegacy&&!legacyConfirmed/);
  assert.match(ui,/أؤكد تعديل الإجمالي/);
  assert.match(ui,/إجمالي مسجل سابقًا/);
});
