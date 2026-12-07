import React,{useEffect,useState} from "react";
import {supabase} from "../supabaseClient";
import {Button,Field,Panel,Notice,inputStyle,money} from "./ui";
import "./employeeCashCustody.css";
const today=()=>{const d=new Date();return new Date(d.getTime()-d.getTimezoneOffset()*60000).toISOString().slice(0,10)};
const initial=()=>({employee:"",amount:"",account:"",date:today(),notes:"",command:""});
const empty={advances:[],recoveries:[],employees:[],accounts:[]};
const errorText=e=>{const m=String(e?.message||e||"");
 if(m.includes("exceeds"))return "المبلغ يتجاوز رصيد السلفة المتاح أو التاريخ غير صحيح.";
 if(m.includes("Reverse active"))return "لا يمكن إلغاء سلفة لها أقساط مستردة. اعكس السداد النقدي أولًا؛ أقساط الرواتب المعتمدة تحتاج مسار تصحيح المسير.";
 if(m.includes("permission"))return "ليست لديك صلاحية تنفيذ العملية.";
 if(m.includes("period")||m.includes("accounting date"))return "راجع تاريخ الحركة والفترة المحاسبية المفتوحة.";
 if(m.includes("payload mismatch"))return "بيانات المحاولة لا تطابق الحركة السابقة؛ حدّث الصفحة وراجع السجل.";
 if(m.includes("required")||m.includes("positive"))return "أكمل الموظف والمبلغ والحساب والبيان والتاريخ.";
 return "تعذر تنفيذ العملية. راجع سجل السلف قبل إعادة المحاولة. "+(e?.code?"("+e.code+")":"");
};
function Account({data,value,onChange}){return <select style={inputStyle} value={value} onChange={onChange}><option value="">اختر البنك أو الخزينة</option>{data.accounts.map(a=><option key={a.id} value={a.id}>{a.account_code} · {a.name_ar||a.name_en}</option>)}</select>}
export function SalaryAdvanceWorkspace(){
 const[data,setData]=useState(empty),[form,setForm]=useState(initial),[repay,setRepay]=useState(null),[reverse,setReverse]=useState(null),[busy,setBusy]=useState(false),[err,setErr]=useState(""),[ok,setOk]=useState("");
 async function load(){const r=await supabase.rpc("get_salary_advance_workspace");if(r.error){setErr(errorText(r.error));return false;}setData({...empty,...r.data});return true;}
 useEffect(()=>{void load()},[]);
 function patch(k,v){setForm(f=>({...f,[k]:v,command:""}))}
 function patchRepay(k,v){setRepay(f=>({...f,[k]:v,command:""}))}
 async function execute(name,args,done){if(busy)return;setBusy(true);setErr("");setOk("");try{const r=await supabase.rpc(name,args);if(r.error){setErr(errorText(r.error));return;}done();const refreshed=await load();setOk(refreshed?"تم تسجيل الحركة وترحيل القيد.":"تم تسجيل الحركة، لكن تعذر تحديث العرض. لا تكرر التسجيل؛ حدّث الصفحة.");}catch(e){setErr(errorText(e));}finally{setBusy(false)}}
 function issue(){const v=Number(form.amount);if(!form.employee||!form.account||!form.notes.trim()||!form.date||!Number.isFinite(v)||v<=0){setErr("أكمل بيانات السلفة بمبلغ موجب وبيان واضح.");return;}const command=form.command||crypto.randomUUID();setForm(f=>({...f,command}));void execute("record_salary_advance",{target_employee:form.employee,advance_amount:v,issued_on:form.date,cash_bank_account:form.account,advance_notes:form.notes,command_id:command},()=>setForm(initial()));}
 function repayment(){const v=Number(repay.amount);if(!repay.account||!repay.notes.trim()||!repay.date||!Number.isFinite(v)||v<=0||v>Number(repay.remaining)){setErr("راجع المبلغ المتاح والحساب والبيان.");return;}const command=repay.command||crypto.randomUUID();setRepay(f=>({...f,command}));void execute("repay_salary_advance",{target_advance:repay.id,repayment_amount:v,repaid_on:repay.date,cash_bank_account:repay.account,repayment_notes:repay.notes,command_id:command},()=>setRepay(null));}
 return <Panel title="سلف الرواتب — مستقلة عن العهد النقدية">
 <p>السلفة أصل على الموظف وليست مصروفًا. استرداد القسط عند اعتماد المسير يخصم أقدم سلفة مستحقة أولًا.</p>
 {err&&<Notice type="error">{err}</Notice>}{ok&&<Notice>{ok}</Notice>}
 <div className="custody-form-grid">
 <Field label="الموظف"><select style={inputStyle} value={form.employee} onChange={e=>patch("employee",e.target.value)}><option value="">اختر الموظف</option>{data.employees.map(e=><option key={e.id} value={e.id}>{e.full_name}</option>)}</select></Field>
 <Field label="مبلغ السلفة"><input style={inputStyle} type="number" min=".01" step=".01" value={form.amount} onChange={e=>patch("amount",e.target.value)}/></Field>
 <Field label="حساب الصرف"><Account data={data} value={form.account} onChange={e=>patch("account",e.target.value)}/></Field>
 <Field label="التاريخ"><input style={inputStyle} type="date" value={form.date} onChange={e=>patch("date",e.target.value)}/></Field>
 <div className="custody-form-notes"><Field label="بيان السلفة"><input style={inputStyle} value={form.notes} onChange={e=>patch("notes",e.target.value)}/></Field></div>
 <div className="custody-form-actions"><Button disabled={busy} onClick={issue}>صرف سلفة راتب</Button></div>
 </div>
 {repay&&<Panel title={"سداد نقدي — المتبقي "+money(repay.remaining)}><div className="custody-form-grid"><Field label="المبلغ"><input style={inputStyle} type="number" step=".01" min=".01" max={repay.remaining} value={repay.amount} onChange={e=>patchRepay("amount",e.target.value)}/></Field><Field label="حساب الاستلام"><Account data={data} value={repay.account} onChange={e=>patchRepay("account",e.target.value)}/></Field><Field label="التاريخ"><input style={inputStyle} type="date" value={repay.date} onChange={e=>patchRepay("date",e.target.value)}/></Field><div className="custody-form-notes"><Field label="بيان السداد"><input style={inputStyle} value={repay.notes} onChange={e=>patchRepay("notes",e.target.value)}/></Field></div><div className="custody-form-actions"><Button disabled={busy} onClick={repayment}>اعتماد السداد</Button><Button tone="ghost" disabled={busy} onClick={()=>setRepay(null)}>إلغاء</Button></div></div></Panel>}
 {reverse&&<Panel title="تأكيد عكس الحركة"><div className="custody-form-grid"><Field label="سبب العكس"><input style={inputStyle} value={reverse.reason} onChange={e=>setReverse({...reverse,reason:e.target.value})}/></Field><div className="custody-form-actions"><Button tone="danger" disabled={busy||!reverse.reason.trim()} onClick={()=>execute("reverse_salary_advance",{target_id:reverse.id,target_kind:reverse.kind,reason:reverse.reason},()=>setReverse(null))}>تأكيد العكس</Button><Button tone="ghost" disabled={busy} onClick={()=>setReverse(null)}>رجوع</Button></div></div></Panel>}
 <h3>السلف وأرصدة الموظفين</h3><p>إجمالي المتبقي: {money(data.advances.reduce((s,a)=>s+Number(a.remaining||0),0))}</p>
 <div style={{overflowX:"auto"}}><table style={{width:"100%",fontSize:13,borderSpacing:"8px"}}><thead><tr>{["الموظف","التاريخ","البيان","الأصل","المتبقي","الحالة","الإجراءات"].map(h=><th key={h}>{h}</th>)}</tr></thead><tbody>{data.advances.map(a=><tr key={a.id}><td>{a.employee_name}</td><td>{a.issued_on}</td><td>{a.notes}</td><td>{money(a.amount)}</td><td>{money(a.remaining)}</td><td>{a.cancelled_at?"ملغاة":Number(a.remaining)===0?"مسددة": "مفتوحة"}</td><td>{!a.cancelled_at&&<div style={{display:"flex",gap:6,flexWrap:"wrap"}}>{Number(a.remaining)>0&&<Button tone="ghost" disabled={busy} onClick={()=>{setReverse(null);setRepay({...initial(),id:a.id,remaining:a.remaining});}}>سداد نقدي</Button>}{!data.recoveries.some(r=>r.advance_id===a.id&&!r.cancelled_at)&&<Button tone="ghost" disabled={busy} onClick={()=>{setRepay(null);setReverse({id:a.id,kind:"issue",reason:""});}}>إلغاء السلفة</Button>}</div>}</td></tr>)}</tbody></table></div>
 <h3>سجل الأقساط والسداد</h3><div style={{overflowX:"auto"}}><table style={{width:"100%",fontSize:13,borderSpacing:"8px"}}><thead><tr>{["الموظف","التاريخ","المبلغ","الطريقة","الحالة","الإجراء"].map(h=><th key={h}>{h}</th>)}</tr></thead><tbody>{data.recoveries.map(r=><tr key={r.id}><td>{data.advances.find(a=>a.id===r.advance_id)?.employee_name}</td><td>{r.recovered_on}</td><td>{money(r.amount)}</td><td>{r.payroll_id?"خصم راتب":"سداد نقدي"}</td><td>{r.cancelled_at?"معكوس":"معتمد"}</td><td>{!r.payroll_id&&!r.cancelled_at&&<Button tone="ghost" disabled={busy} onClick={()=>{setRepay(null);setReverse({id:r.id,kind:"repayment",reason:""});}}>عكس السداد</Button>}</td></tr>)}</tbody></table></div>
 </Panel>;
}
