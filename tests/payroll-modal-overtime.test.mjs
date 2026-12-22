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
  for(const action of ["create","save"]) assert.match(ui,new RegExp('error=\\{formError\\} setError=\\{setFormError\\} onSubmit=\\{'+action+'\\}'));
  assert.match(ui,/function PayrollForm[\s\S]+?<PayrollModalError error=\{error\}/);
  assert.match(ui,/رفض مسودة الراتب[\s\S]+?<PayrollModalError error=\{rejectError\}/);
  assert.match(ui,/function PayrollDetails[\s\S]+?<PayrollModalError error=\{error\}/);
  assert.match(ui,/حذف مسودة الراتب[\s\S]+?error=\{deleteError\} onCancel/);
  assert.doesNotMatch(ui,/<ErrorState error=\{error\}/);
  assert.match(ui,/role="alert" aria-live="assertive"/);
});
test("legacy aggregate cannot silently change when entering dates",()=>{
  assert.match(ui,/changedLegacy&&!legacyConfirmed/);
  assert.match(ui,/أؤكد تعديل الإجمالي/);
  assert.match(ui,/إجمالي مسجل سابقًا/);
});

const formatters=vm.runInNewContext(ui.slice(ui.indexOf("const DUPLICATE_PAYROLL"),ui.indexOf("function validate("))+"\n({friendlyError,findExistingPayroll})",{userFacingError:(e,fallback)=>fallback});
test("duplicate employee and month explains the exact constraint without technical names",()=>{
  const msg=formatters.friendlyError({code:"23505",message:'duplicate key value violates unique constraint "payroll_employee_id_payroll_month_key"'},"إنشاء المسير");
  assert.match(msg,/يوجد مسير راتب محفوظ/);
  assert.match(msg,/افتح المسير الموجود/);
  assert.doesNotMatch(msg,/unique constraint|payroll_employee/);
  const rows=[{employee_id:"A",payroll_month:"2026-12-01",status:"approved"}];
  assert.equal(formatters.findExistingPayroll(rows,"A","2026-12"),rows[0]);
  assert.equal(formatters.findExistingPayroll(rows,"A","2026-11"),null);
  assert.match(ui,/if\(existingPayroll\) return setFormError\(DUPLICATE_PAYROLL\)/);
  assert.match(ui,/فتح المسير الموجود/);
  assert.match(ui,/disabled=\{busy\|\|Boolean\(existingPayroll\)\}/);
});
test("unclassified server errors retain a useful action and safe reference",()=>{
  assert.match(formatters.friendlyError({code:"42702",message:"column reference is ambiguous"},"اعتماد المسير"),/اعتماد المسير.*42702/);
  assert.match(formatters.friendlyError({code:"23502",message:"not null violation"},"حفظ المسير"),/حقل إلزامي/);
  assert.match(formatters.friendlyError({code:"XX000",message:"internal SQL failure"},"حفظ المسير"),/حفظ المسير.*XX000/);
  assert.match(formatters.friendlyError({code:"P0001",message:"قيد الراتب غير صالح"},"اعتماد المسير"),/قيد الراتب غير صالح/);
});
test("salary advance operations render errors in their active panel",()=>{
  const adv=fs.readFileSync("src/operational/SalaryAdvanceWorkspace.jsx","utf8");
  assert.match(adv,/setActionErr\(errorText\(r.error,action\)\)/);
  assert.equal((adv.match(/role="alert"><Notice type="error">\{actionErr\}/g)||[]).length,3);
});
