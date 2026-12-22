import React,{useEffect,useState} from "react";
import {supabase} from "../supabaseClient";
import {Button,Field,Notice,inputStyle} from "./ui";
import {Plus,Wallet,Briefcase,Users,RefreshCw} from "lucide-react";
import "./salaryAdvanceWorkspace.css";
const money=v=>new Intl.NumberFormat("en-US",{minimumFractionDigits:2,maximumFractionDigits:2}).format(Number(v||0));
import "./employeeCashCustody.css";
const today=()=>{const d=new Date();return new Date(d.getTime()-d.getTimezoneOffset()*60000).toISOString().slice(0,10)};
const initial=()=>({employee:"",amount:"",account:"",date:today(),notes:"",command:""});
const empty={advances:[],recoveries:[],employees:[],accounts:[],open_custodies:[]};
const errorText=(e,action="تحميل سجل السلف")=>{const m=String(e?.message||e||"");
 if(/^[\u0600-\u06FF]/.test(m))return m;
 if(m.includes("exceeds"))return "المبلغ يتجاوز رصيد السلفة المتاح أو التاريخ غير صحيح.";
 if(m.includes("Reverse active"))return "لا يمكن إلغاء سلفة لها أقساط مستردة. اعكس السداد النقدي أولًا؛ أقساط الرواتب المعتمدة تحتاج مسار تصحيح المسير.";
 if(m.includes("permission"))return "ليست لديك صلاحية تنفيذ العملية.";
 if(m.includes("period")||m.includes("accounting date"))return "راجع تاريخ الحركة والفترة المحاسبية المفتوحة.";
 if(m.includes("payload mismatch"))return "بيانات المحاولة لا تطابق الحركة السابقة؛ حدّث الصفحة وراجع السجل.";
 if(m.includes("required")||m.includes("positive"))return "أكمل الموظف والمبلغ والحساب والبيان والتاريخ.";
 if(e?.code==="23505")return "توجد حركة سلفة مسجلة بنفس المرجع. راجع السجل قبل إعادة المحاولة.";
 if(e?.code==="23503")return "الموظف أو حساب البنك أو السلفة المرتبطة لم تعد متاحة.";
 if(e?.code==="23514")return "القيمة أو حالة السلفة لا توافق قواعد الترحيل.";
 if(/failed to fetch|network|timeout/i.test(m))return "تعذر الاتصال بالخادم. تحقق من سجل السلف قبل تكرار الحركة.";
 return `تعذر ${action}؛ لم يتم تأكيد النتيجة. راجع سجل السلف قبل إعادة المحاولة وأبلغ الدعم${e?.code?" (مرجع الخطأ: "+e.code+")":""}.`;
};
function Account({data,value,onChange}){return <select style={inputStyle} value={value} onChange={onChange}><option value="">اختر البنك أو الخزينة</option>{data.accounts.map(a=><option key={a.id} value={a.id}>{a.account_code} · {a.name_ar||a.name_en}</option>)}</select>}
export function SalaryAdvanceWorkspace(){
 const[data,setData]=useState(empty),[form,setForm]=useState(initial),[repay,setRepay]=useState(null),[reverse,setReverse]=useState(null),[busy,setBusy]=useState(false),[err,setErr]=useState(""),[actionErr,setActionErr]=useState(""),[ok,setOk]=useState(""),[showIssue,setShowIssue]=useState(false),[loading,setLoading]=useState(true);
 async function load(){setLoading(true);try{const r=await supabase.rpc("get_salary_advance_workspace");if(r.error){setErr(errorText(r.error));return false;}setData({...empty,...r.data});return true;}catch(e){setErr(errorText(e));return false;}finally{setLoading(false);}}
 useEffect(()=>{void load()},[]);
 function patch(k,v){setForm(f=>({...f,[k]:v,command:""}))}
 function patchRepay(k,v){setRepay(f=>({...f,[k]:v,command:""}))}
 async function execute(name,args,done){if(busy)return;setBusy(true);setActionErr("");setErr("");setOk("");const action={record_salary_advance:"صرف السلفة",repay_salary_advance:"سداد السلفة",reverse_salary_advance:"عكس الحركة"}[name]||"تسجيل حركة السلفة";try{const r=await supabase.rpc(name,args);if(r.error){setActionErr(errorText(r.error,action));return;}done();const refreshed=await load();setOk(refreshed?"تم تسجيل الحركة وترحيل القيد.":"تم تسجيل الحركة، لكن تعذر تحديث العرض. لا تكرر التسجيل؛ حدّث الصفحة.");}catch(e){setActionErr(errorText(e,action));}finally{setBusy(false)}}
 function issue(){const v=Number(form.amount);if(!form.employee||!form.account||!form.notes.trim()||!form.date||!Number.isFinite(v)||v<=0){setActionErr("أكمل الموظف والمبلغ الموجب وحساب الصرف والتاريخ والبيان.");return;}const command=form.command||crypto.randomUUID();setForm(f=>({...f,command}));void execute("record_salary_advance",{target_employee:form.employee,advance_amount:v,issued_on:form.date,cash_bank_account:form.account,advance_notes:form.notes,command_id:command},()=>{setForm(initial());setShowIssue(false);});}
 function repayment(){const v=Number(repay.amount);if(!repay.account||!repay.notes.trim()||!repay.date||!Number.isFinite(v)||v<=0||v>Number(repay.remaining)){setActionErr("راجع المبلغ المتاح والحساب والبيان والتاريخ؛ لا تتجاوز رصيد السلفة المتبقي.");return;}const command=repay.command||crypto.randomUUID();setRepay(f=>({...f,command}));void execute("repay_salary_advance",{target_advance:repay.id,repayment_amount:v,repaid_on:repay.date,cash_bank_account:repay.account,repayment_notes:repay.notes,command_id:command},()=>setRepay(null));}
 const employeeBalances=Array.from(new Set([...data.advances.map(a=>a.employee_id),...data.open_custodies.map(c=>c.employee_id),...(form.employee?[form.employee]:[])])).map(id=>({id,name:data.employees.find(e=>e.id===id)?.full_name||data.advances.find(a=>a.employee_id===id)?.employee_name||data.open_custodies.find(c=>c.employee_id===id)?.employee_name||id,salary:data.advances.filter(a=>a.employee_id===id).reduce((s,a)=>s+Number(a.remaining||0),0),custody:data.open_custodies.filter(c=>c.employee_id===id).reduce((s,c)=>s+Number(c.remaining||0),0)})).filter(e=>e.salary>0||e.custody>0||e.id===form.employee);
 const salaryTotal=data.advances.reduce((s,a)=>s+Number(a.remaining||0),0);
 const custodyTotal=data.open_custodies.reduce((s,c)=>s+Number(c.remaining||0),0);
 const activeCount=new Set(data.advances.filter(a=>Number(a.remaining)>0&&!a.cancelled_at).map(a=>a.employee_id).concat(data.open_custodies.map(c=>c.employee_id))).size;
 const status=a=>a.cancelled_at?"ملغاة":Number(a.remaining)===0?"مسددة":Number(a.remaining)<Number(a.amount)?"مسددة جزئيًا":"مفتوحة";
 const amount=v=><bdi className="sa-money">{money(v)}</bdi>;
 const cellStatus=(label,kind)=><span className={"sa-status sa-status-"+kind}>{label}</span>;
 const headers=labels=><thead><tr>{labels.map(h=><th key={h} scope="col">{h}</th>)}</tr></thead>;
 return <section className="salary-advance-workspace" dir="rtl" aria-label="سلف الرواتب والعهد">
  <header className="sa-header"><div><h2>سلف الرواتب والعهد</h2><p>متابعة أرصدة الموظفين واسترداد السلف من الرواتب أو نقدًا.</p></div><div className="sa-actions"><button type="button" className="sa-secondary" disabled={loading||busy} onClick={()=>{setErr("");void load()}}><RefreshCw size={16}/> تحديث</button><button type="button" className="sa-primary" disabled={busy} aria-expanded={showIssue} onClick={()=>{setActionErr("");setRepay(null);setReverse(null);setShowIssue(v=>!v)}}><Plus size={17}/> صرف سلفة جديدة</button></div></header>
  {err&&<Notice type="error">{err}</Notice>}{ok&&<Notice>{ok}</Notice>}
  <div className="sa-kpis">
   <div className="sa-kpi"><div><Wallet size={17}/><span>سلف الرواتب المتبقية</span></div><strong>{loading?"—":amount(salaryTotal)} <small>ج.م</small></strong></div>
   <div className="sa-kpi"><div><Briefcase size={17}/><span>العهد النقدية المفتوحة</span></div><strong>{loading?"—":amount(custodyTotal)} <small>ج.م</small></strong></div>
   <div className="sa-kpi"><div><Users size={17}/><span>موظفون لديهم أرصدة</span></div><strong>{loading?"—":activeCount}</strong></div>
  </div>
  {showIssue&&<section className="sa-panel"><h3>صرف سلفة راتب</h3><div className="custody-form-grid sa-form">
   <Field label="الموظف"><select style={inputStyle} value={form.employee} onChange={e=>patch("employee",e.target.value)}><option value="">اختر الموظف</option>{data.employees.map(e=><option key={e.id} value={e.id}>{e.full_name}</option>)}</select></Field>
   <Field label="مبلغ السلفة"><input style={inputStyle} type="number" min=".01" step=".01" value={form.amount} onChange={e=>patch("amount",e.target.value)}/></Field>
   <Field label="حساب الصرف"><Account data={data} value={form.account} onChange={e=>patch("account",e.target.value)}/></Field>
   <Field label="التاريخ"><input style={inputStyle} type="date" value={form.date} onChange={e=>patch("date",e.target.value)}/></Field>
   <div className="custody-form-notes"><Field label="بيان السلفة"><input style={inputStyle} value={form.notes} onChange={e=>patch("notes",e.target.value)}/></Field></div>
   {actionErr&&<div className="custody-form-notes" role="alert"><Notice type="error">{actionErr}</Notice></div>}<div className="custody-form-actions"><Button disabled={busy||loading} onClick={issue}>صرف سلفة راتب</Button><Button tone="ghost" disabled={busy} onClick={()=>{setActionErr("");setShowIssue(false)}}>إغلاق</Button></div>
  </div></section>}
  {repay&&<section className="sa-panel"><h3>سداد نقدي — المتبقي {amount(repay.remaining)}</h3><div className="custody-form-grid sa-form"><Field label="المبلغ"><input style={inputStyle} type="number" step=".01" min=".01" max={repay.remaining} value={repay.amount} onChange={e=>patchRepay("amount",e.target.value)}/></Field><Field label="حساب الاستلام"><Account data={data} value={repay.account} onChange={e=>patchRepay("account",e.target.value)}/></Field><Field label="التاريخ"><input style={inputStyle} type="date" value={repay.date} onChange={e=>patchRepay("date",e.target.value)}/></Field><div className="custody-form-notes"><Field label="بيان السداد"><input style={inputStyle} value={repay.notes} onChange={e=>patchRepay("notes",e.target.value)}/></Field></div>{actionErr&&<div className="custody-form-notes" role="alert"><Notice type="error">{actionErr}</Notice></div>}<div className="custody-form-actions"><Button disabled={busy} onClick={repayment}>اعتماد السداد</Button><Button tone="ghost" disabled={busy} onClick={()=>{setActionErr("");setRepay(null)}}>إلغاء</Button></div></div></section>}
  {reverse&&<section className="sa-panel"><h3>تأكيد عكس الحركة</h3><div className="custody-form-grid sa-form"><Field label="سبب العكس"><input style={inputStyle} value={reverse.reason} onChange={e=>setReverse({...reverse,reason:e.target.value})}/></Field>{actionErr&&<div className="custody-form-notes" role="alert"><Notice type="error">{actionErr}</Notice></div>}<div className="custody-form-actions"><Button tone="danger" disabled={busy||!reverse.reason.trim()} onClick={()=>execute("reverse_salary_advance",{target_id:reverse.id,target_kind:reverse.kind,reason:reverse.reason},()=>setReverse(null))}>تأكيد العكس</Button><Button tone="ghost" disabled={busy} onClick={()=>{setActionErr("");setReverse(null)}}>رجوع</Button></div></div></section>}
  <section className="sa-panel"><h3>أرصدة الموظفين</h3><p className="sa-note">العهد للمتابعة فقط؛ لا تدخل في رصيد قسط الراتب.</p>
   {loading?<p className="sa-empty">جاري تحميل الأرصدة...</p>:employeeBalances.length?<div className="sa-table-wrap"><table className="sa-table">{headers(["الموظف","سلف الرواتب المتبقية","العهد النقدية المفتوحة","إجمالي للمراجعة فقط"])}<tbody>{employeeBalances.map(e=><tr key={e.id}><td className="sa-name">{e.name}</td><td>{amount(e.salary)}</td><td>{amount(e.custody)}</td><td>{amount(e.salary+e.custody)}</td></tr>)}</tbody></table></div>:<p className="sa-empty">لا توجد أرصدة مفتوحة.</p>}
   {data.open_custodies.length>0&&<details className="sa-details"><summary>تفاصيل العهد المفتوحة ({data.open_custodies.length})</summary><div className="sa-table-wrap"><table className="sa-table">{headers(["الموظف","رقم العهدة","تاريخ الصرف","المتبقي"])}<tbody>{data.open_custodies.map(c=><tr key={c.id}><td className="sa-name">{c.employee_name}</td><td><bdi>{c.custody_number}</bdi></td><td><bdi>{c.issued_on}</bdi></td><td>{amount(c.remaining)}</td></tr>)}</tbody></table></div></details>}
  </section>
  <section className="sa-panel"><div className="sa-section-head"><h3>سجل سلف الرواتب</h3><span>{data.advances.length} حركة</span></div>
   {data.advances.length?<div className="sa-table-wrap"><table className="sa-table">{headers(["الموظف","التاريخ","البيان","الأصل","المتبقي","الحالة","الإجراءات"])}<tbody>{data.advances.map(a=><tr key={a.id}><td className="sa-name">{a.employee_name}</td><td><bdi>{a.issued_on}</bdi></td><td>{a.notes}</td><td>{amount(a.amount)}</td><td>{amount(a.remaining)}</td><td>{cellStatus(status(a),a.cancelled_at?"cancelled":Number(a.remaining)===0?"closed":"open")}</td><td>{!a.cancelled_at&&<div className="sa-row-actions">{Number(a.remaining)>0&&<button type="button" className="sa-secondary" disabled={busy} onClick={()=>{setActionErr("");setShowIssue(false);setReverse(null);setRepay({...initial(),id:a.id,remaining:a.remaining});}}>سداد نقدي</button>}{!data.recoveries.some(r=>r.advance_id===a.id&&!r.cancelled_at)&&<button type="button" className="sa-danger" disabled={busy} onClick={()=>{setActionErr("");setShowIssue(false);setRepay(null);setReverse({id:a.id,kind:"issue",reason:""});}}>إلغاء السلفة</button>}</div>}</td></tr>)}</tbody></table></div>:<p className="sa-empty">لا توجد سلف مسجلة.</p>}
  </section>
  <section className="sa-panel"><div className="sa-section-head"><h3>سجل الأقساط والسداد</h3><span>{data.recoveries.length} حركة</span></div>
   {data.recoveries.length?<div className="sa-table-wrap"><table className="sa-table">{headers(["الموظف","التاريخ","المبلغ","الطريقة","الحالة","الإجراء"])}<tbody>{data.recoveries.map(r=><tr key={r.id}><td className="sa-name">{data.advances.find(a=>a.id===r.advance_id)?.employee_name}</td><td><bdi>{r.recovered_on}</bdi></td><td>{amount(r.amount)}</td><td>{r.payroll_id?"خصم راتب":"سداد نقدي"}</td><td>{cellStatus(r.cancelled_at?"معكوس":"معتمد",r.cancelled_at?"cancelled":"closed")}</td><td>{!r.payroll_id&&!r.cancelled_at&&<button type="button" className="sa-danger" disabled={busy} onClick={()=>{setActionErr("");setShowIssue(false);setRepay(null);setReverse({id:r.id,kind:"repayment",reason:""});}}>عكس السداد</button>}</td></tr>)}</tbody></table></div>:<p className="sa-empty">لا توجد أقساط أو سدادات مسجلة حتى الآن.</p>}
  </section>
 </section>;
}

