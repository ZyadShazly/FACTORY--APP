import React,{useCallback,useEffect,useState} from "react";
import {supabase} from "../supabaseClient";
import {Button,Field,Input,Select,money} from "../v22/shared";

export function PayrollPeriodCost({orderId=null,projectId=null,canSubmit=true,onRefresh}){
 const [open,setOpen]=useState(false),[options,setOptions]=useState(null),[employee,setEmployee]=useState(""),[from,setFrom]=useState(""),[to,setTo]=useState(""),[quote,setQuote]=useState(null),[error,setError]=useState(""),[busy,setBusy]=useState(false),[release,setRelease]=useState(null),[reason,setReason]=useState("");
 const args={target_order:orderId,target_project:projectId};
 const load=useCallback(async()=>{
  setError("");
  try{const r=await supabase.rpc("get_payroll_period_cost_options",{target_order:orderId,target_project:projectId});if(r.error)throw r.error;setOptions(r.data);}
  catch(e){setError(e.message||"تعذر تحميل بيانات الرواتب.");}
 },[orderId,projectId]);
 useEffect(()=>{if(open)load();},[open,load]);
 function change(set,value){set(value);setQuote(null);setError("");}
 async function run(send){
  setBusy(true);setError("");
  try{
   const r=await supabase.rpc(send?"submit_payroll_period_cost":"preview_payroll_period_cost",{...args,target_employee:employee,from_date:from,to_date:to});
   if(r.error)throw r.error;
   if(send){setQuote(null);await load();await onRefresh?.();}else setQuote(r.data);
  }catch(e){setError(e.message||"تعذر تنفيذ العملية.");}finally{setBusy(false);}
 }
 async function unlink(){
  setBusy(true);setError("");
  try{const r=await supabase.rpc("release_payroll_period_cost",{target_allocation:release,reason:reason.trim()});if(r.error)throw r.error;setRelease(null);setReason("");await load();await onRefresh?.();}
  catch(e){setError(e.message||"تعذر فك التحميل.");}finally{setBusy(false);}
 }
 return <section style={{border:"1px solid var(--border, #d7dde4)",borderRadius:8,padding:12,margin:"12px 0"}}>
  <div style={{display:"flex",justifyContent:"space-between",alignItems:"center",gap:8,flexWrap:"wrap"}}><h3 style={{margin:0}}>تحميل الرواتب حسب الفترة</h3><Button variant="ghost" onClick={()=>setOpen(v=>!v)}>{open?"إخفاء":"عرض وتحميل تكلفة راتب"}</Button></div>
  {open&&<div style={{display:"grid",gap:10,marginTop:12}}>
   {canSubmit&&options&&<>
    <div className="v22-form-grid">
     <Field label="الموظف"><Select value={employee} onChange={e=>change(setEmployee,e.target.value)}><option value="">اختر الموظف</option>{options.employees.map(e=><option key={e.id} value={e.id}>{e.name}</option>)}</Select></Field>
     <Field label="من تاريخ"><Input type="date" value={from} onChange={e=>change(setFrom,e.target.value)}/></Field>
     <Field label="إلى تاريخ"><Input type="date" value={to} onChange={e=>change(setTo,e.target.value)}/></Field>
    </div>
    <div><Button disabled={busy||!employee||!from||!to||from>to} onClick={()=>run(false)}>احسب التكلفة</Button></div>
    <small>الراتب الثابت والبدلات ÷ 30 × الأيام التقويمية، بالإضافة إلى الإضافي المؤرخ. الفترات الممتدة بين شهرين تُحمّل على دفعتين.</small>
    {quote&&<div style={{display:"grid",gap:6,padding:12,border:"1px solid var(--border, #d7dde4)",borderRadius:6}}>
     <span>المدة: <strong>{quote.days} يوم</strong> · تكلفة اليوم: {money(quote.daily_rate)}</span>
     <span>حصة الراتب: <strong>{money(quote.salary_amount)}</strong></span>
     <span>الإضافي: {quote.overtime_hours} ساعة — <strong>{money(quote.overtime_amount)}</strong></span>
     <strong>الإجمالي: {money(quote.amount)}</strong>
     {!quote.ready&&<span role="status">{quote.issue}</span>}
     <div><Button disabled={busy||!quote.ready} onClick={()=>run(true)}>{projectId?"إرسال للتكلفة الفعلية":"اعتماد وربط تكلفة الراتب"}</Button></div>
    </div>}
   </>}
   {options?.allocations?.length>0?<div style={{overflowX:"auto"}}><table style={{width:"100%",textAlign:"start",fontSize:13}}><thead><tr><th>الموظف</th><th>الفترة</th><th>الراتب</th><th>الإضافي</th><th>الإجمالي</th><th>قيد الاستحقاق</th>{orderId&&canSubmit&&<th>الإجراء</th>}</tr></thead><tbody>{options.allocations.map(a=><tr key={a.id}><td>{a.employee_name}</td><td>{a.date_from} — {a.date_to}</td><td>{money(a.salary_amount)}</td><td>{money(a.overtime_amount)}</td><td>{money(a.amount)}</td><td>{a.journal}</td>{orderId&&canSubmit&&<td><Button variant="ghost" disabled={busy} onClick={()=>{setRelease(a.id);setReason("");}}>فك التحميل</Button></td>}</tr>)}</tbody></table></div>:options&&<small>لا توجد تحميلات راتب مرتبطة.</small>}
   {release&&<div style={{display:"flex",alignItems:"center",gap:8,flexWrap:"wrap"}}><Input placeholder="سبب فك التحميل" value={reason} onChange={e=>setReason(e.target.value)}/><Button disabled={busy||!reason.trim()} onClick={unlink}>تأكيد الفك</Button><Button variant="ghost" onClick={()=>setRelease(null)}>إلغاء</Button></div>}
   {error&&<p role="alert" style={{color:"var(--color-danger,#b91c1c)",margin:0}}>{error}</p>}
  </div>}
 </section>;
}
