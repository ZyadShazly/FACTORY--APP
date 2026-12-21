import React,{useCallback,useEffect,useState} from "react";
import {supabase} from "../supabaseClient";
import {Button,Field,Input,Select,money} from "../v22/shared";
import {userFacingError} from "../userExperience";

export function PayrollPeriodCost({orderId=null,projectId=null,canSubmit=true,onRefresh}){
 const [open,setOpen]=useState(false),[options,setOptions]=useState(null),[mode,setMode]=useState("period"),[employee,setEmployee]=useState(""),[from,setFrom]=useState(""),[to,setTo]=useState(""),[month,setMonth]=useState(""),[amount,setAmount]=useState(""),[allocationDate,setAllocationDate]=useState(""),[quote,setQuote]=useState(null),[reconciliation,setReconciliation]=useState(null),[error,setError]=useState(""),[busy,setBusy]=useState(false),[release,setRelease]=useState(null),[reason,setReason]=useState("");
 const args={target_order:orderId,target_project:projectId};
 const load=useCallback(async()=>{
  setError("");
  try{const r=await supabase.rpc("get_payroll_period_cost_options",{target_order:orderId,target_project:projectId});if(r.error)throw r.error;setOptions(r.data);}
  catch(e){setError(userFacingError(e,"تعذر تحميل بيانات الرواتب داخل شاشة تحميل التكلفة."));}
 },[orderId,projectId]);
 useEffect(()=>{if(open)load();},[open,load]);
 function change(set,value){set(value);setQuote(null);setError("");}
 async function run(send){
  setBusy(true);setError("");
  try{
   const direct=mode==="amount";
   const rpc=direct
    ? (send?"submit_payroll_amount_cost":"preview_payroll_amount_cost")
    : (send?"submit_payroll_period_cost":"preview_payroll_period_cost");
   const payload=direct
    ? {...args,target_employee:employee,target_month:`${month}-01`,target_amount:Number(amount),allocation_date:allocationDate}
    : {...args,target_employee:employee,from_date:from,to_date:to};
   const r=await supabase.rpc(rpc,payload);
   if(r.error)throw r.error;
   if(send){setQuote(null);await load();await onRefresh?.();}else setQuote(r.data);
  }catch(e){setError(userFacingError(e,"تعذر تحميل تكلفة الراتب داخل الشاشة الحالية."));}finally{setBusy(false);}
 }
 async function reconcile(allocationId){
  setBusy(true);setError("");setReconciliation(null);
  try{const r=await supabase.rpc("reconcile_payroll_period_cost",{target_allocation:allocationId});if(r.error)throw r.error;setReconciliation(r.data);await load();await onRefresh?.();}
  catch(e){setError(userFacingError(e,"تعذر إعادة احتساب تكلفة الراتب داخل الشاشة الحالية."));}finally{setBusy(false);}
 }
 async function unlink(){
  setBusy(true);setError("");
  try{const r=await supabase.rpc("release_payroll_period_cost",{target_allocation:release,reason:reason.trim()});if(r.error)throw r.error;setRelease(null);setReason("");await load();await onRefresh?.();}
  catch(e){setError(userFacingError(e,"تعذر فك تحميل الراتب داخل الشاشة الحالية."));}finally{setBusy(false);}
 }
 return <section style={{border:"1px solid var(--border, #d7dde4)",borderRadius:8,padding:12,margin:"12px 0"}}>
  <div style={{display:"flex",justifyContent:"space-between",alignItems:"center",gap:8,flexWrap:"wrap"}}><h3 style={{margin:0}}>تحميل تكلفة الرواتب</h3><Button variant="ghost" onClick={()=>setOpen(v=>!v)}>{open?"إخفاء":"عرض وتحميل تكلفة راتب"}</Button></div>
  {open&&<div style={{display:"grid",gap:10,marginTop:12}}>{error&&<div role="alert" aria-live="assertive" style={{padding:"10px 12px",border:"1px solid #ef9a9a",borderRadius:6,background:"#fff5f5",color:"#991b1b",fontWeight:600}}>{error}</div>}
   {canSubmit&&options&&<>
    <Field label="طريقة التحميل"><Select value={mode} onChange={e=>change(setMode,e.target.value)}><option value="period">بالفترة والأيام</option><option value="amount">بالمبلغ مباشرة</option></Select></Field>
    <div className="v22-form-grid">
     <Field label="الموظف"><Select value={employee} onChange={e=>change(setEmployee,e.target.value)}><option value="">اختر الموظف</option>{options.employees.map(e=><option key={e.id} value={e.id}>{e.name}</option>)}</Select></Field>
     {mode==="period"?<><Field label="من تاريخ"><Input type="date" value={from} onChange={e=>change(setFrom,e.target.value)}/></Field><Field label="إلى تاريخ"><Input type="date" value={to} onChange={e=>change(setTo,e.target.value)}/></Field></>:<><Field label="شهر المسير"><Input type="month" value={month} onChange={e=>change(setMonth,e.target.value)}/></Field><Field label="المبلغ المطلوب تحميله"><Input type="number" min="0.01" step="0.01" value={amount} onChange={e=>change(setAmount,e.target.value)} placeholder="مثال: 3250"/></Field><Field label="تاريخ إثبات التكلفة"><Input type="date" value={allocationDate} onChange={e=>change(setAllocationDate,e.target.value)}/></Field></>}
    </div>
    <div><Button disabled={busy||!employee||(mode==="period"?(!from||!to||from>to):(!month||!allocationDate||!amount||Number(amount)<=0))} onClick={()=>run(false)}>{mode==="period"?"احسب التكلفة":"تحقق من المبلغ"}</Button></div>
    <small>{mode==="period"?"الراتب الثابت والبدلات ÷ 30 × الأيام التقويمية، بالإضافة إلى الإضافي المؤرخ.":"اكتب مبلغًا مباشرًا؛ النظام يوزعه على الراتب والإضافي المتاحين، ويمنع تجاوز الراتب أو تكرار التحميل."}</small>
    {quote&&<div style={{display:"grid",gap:6,padding:12,border:"1px solid var(--border, #d7dde4)",borderRadius:6}}>
     {mode==="period"?<span>المدة: <strong>{quote.days} يوم</strong> · تكلفة اليوم: {money(quote.daily_rate)}</span>:<span>المبلغ المطلوب: <strong>{money(quote.requested_amount)}</strong> · تاريخ التكلفة: {quote.from}</span>}
     <span>حصة الراتب: <strong>{money(quote.salary_amount)}</strong></span>
     <span>الإضافي: {quote.overtime_hours} ساعة — <strong>{money(quote.overtime_amount)}</strong></span>
     <strong>الإجمالي: {money(quote.amount)}</strong>
     {!quote.ready&&<span role="status">{quote.issue}</span>}
     <div><Button disabled={busy||!quote.ready} onClick={()=>run(true)}>{projectId?"إرسال للتكلفة الفعلية":"اعتماد وربط تكلفة الراتب"}</Button></div>
    </div>}
   </>}
   {options?.allocations?.length>0?<div style={{overflowX:"auto"}}><table style={{width:"100%",textAlign:"start",fontSize:13}}><thead><tr><th>الموظف</th><th>الطريقة</th><th>الفترة/التاريخ</th><th>الراتب</th><th>الإضافي</th><th>الإجمالي</th><th>قيد الاستحقاق</th>{canSubmit&&<th>الإجراء</th>}</tr></thead><tbody>{options.allocations.map(a=><tr key={a.id}><td>{a.employee_name}</td><td>{a.allocation_basis==="amount"?"مبلغ مباشر":"فترة"}</td><td>{a.date_from} — {a.date_to}</td><td>{money(a.salary_amount)}</td><td>{money(a.overtime_amount)}</td><td>{money(a.amount)}</td><td>{a.journal}</td>{canSubmit&&<td><div style={{display:"flex",gap:6,flexWrap:"wrap"}}>{a.allocation_basis==="period"&&<Button variant="ghost" disabled={busy} onClick={()=>reconcile(a.id)}>إعادة احتساب</Button>}{orderId&&<Button variant="ghost" disabled={busy} onClick={()=>{setRelease(a.id);setReason("");}}>فك التحميل</Button>}</div></td>}</tr>)}</tbody></table></div>:options&&<small>لا توجد تحميلات راتب مرتبطة.</small>}
   {reconciliation&&<div role="status" style={{padding:10,border:"1px solid var(--border, #d7dde4)",borderRadius:6}}>تمت إعادة الاحتساب: القديم {money(reconciliation.old_amount)} · الجديد {money(reconciliation.new_amount)} · الفرق {money(reconciliation.difference)}</div>}
   {release&&<div style={{display:"flex",alignItems:"center",gap:8,flexWrap:"wrap"}}><Input placeholder="سبب فك التحميل" value={reason} onChange={e=>setReason(e.target.value)}/><Button disabled={busy||!reason.trim()} onClick={unlink}>تأكيد الفك</Button><Button variant="ghost" onClick={()=>setRelease(null)}>إلغاء</Button></div>}
   {error&&<p role="alert" style={{color:"var(--color-danger,#b91c1c)",margin:0}}>{error}</p>}
  </div>}
 </section>;
}
