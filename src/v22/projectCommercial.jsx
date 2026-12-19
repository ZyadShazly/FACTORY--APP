import React,{useEffect,useRef,useState} from "react";
import {supabase} from "../supabaseClient";
import {Button,Panel,Field,Input,TextArea,ErrorState,SuccessState} from "./shared";
import {friendlyError} from "../operational/ui";
import "./projectCommercial.css";
const labels={draft:"مسودة",approved:"معتمد داخليًا",sent:"مرسل للعميل",accepted:"وافق العميل",declined:"رفض العميل",withdrawn:"مسحوب",contracted:"تم التعاقد"};
const openStatuses=["draft","approved","sent","accepted","contracted"];
const empty={price:"",tax:"",valid:"",scope:"",terms:"",deposit:"",override:""};
const cash=(n,c)=>Number(n||0).toLocaleString("en-US",{minimumFractionDigits:2,maximumFractionDigits:2})+" "+c;
const round=n=>Math.round((n+Number.EPSILON)*100)/100;
const finite=(n,d)=>Number.isFinite(n)&&Math.abs(n*10**d-Math.round(n*10**d))<0.00001;
function printQuotation(q){
  const w=window.open("","_blank");
  if(!w)return false;
  w.opener=null;
  const d=w.document;d.title=q.quotation_number;d.documentElement.lang="ar";d.documentElement.dir="rtl";
  const style=d.createElement("style");style.textContent="body{font:16px Arial,sans-serif;color:#182333;max-width:780px;margin:40px auto;padding:24px;line-height:1.6}h1{border-bottom:2px solid #182333;padding-bottom:12px}h2{font-size:18px}table{border-collapse:collapse;width:100%;margin:20px 0}td{padding:10px;border:1px solid #ccc}p{white-space:pre-wrap;overflow-wrap:anywhere}button{padding:10px 24px}@media print{button{display:none}body{margin:0;max-width:none;padding:0}}";
  d.head.appendChild(style);const root=d.body;
  const add=(tag,value,parent=root)=>{const el=d.createElement(tag);el.textContent=String(value??"");parent.appendChild(el);return el};
  add("h1","عرض سعر");add("p",q.quotation_number+" | "+q.created_at.slice(0,10));
  add("p","العميل: "+q.customer_name+"\nالمشروع: "+q.project_name+" ("+q.project_code+")\nالموقع: "+(q.location||"—")+"\nالتسليم: "+(q.delivery_date||"حسب الاتفاق")+"\nصالح حتى: "+q.valid_until);
  add("h2","نطاق الأعمال");add("p",q.scope_text);
  const table=add("table","");for(const [label,value] of [["قيمة الأعمال قبل الضريبة",cash(q.sale_price,q.currency)],["الضريبة ("+q.tax_rate+"%)",cash(q.tax_amount,q.currency)],["إجمالي العرض",cash(q.total_amount,q.currency)]]){const tr=add("tr","",table);add("td",label,tr);add("td",value,tr)}
  add("h2","شروط الدفع");add("p",q.payment_terms+"\nالدفعة المقدمة من الإجمالي: "+q.deposit_pct+"% = "+cash(round(Number(q.total_amount)*Number(q.deposit_pct)/100),q.currency));
  add("p","عرض سعر وليس فاتورة ضريبية. ");const button=add("button","طباعة / حفظ PDF");button.onclick=()=>w.print();return true;
}
export function ProjectCommercialTab({project}){
 const [snapshot,setSnapshot]=useState(null),[revenueSnapshot,setRevenueSnapshot]=useState(null),[form,setForm]=useState(empty),[error,setError]=useState(""),[notice,setNotice]=useState(""),[busy,setBusy]=useState(false),[action,setAction]=useState(null),[reason,setReason]=useState(""),[signedDate,setSignedDate]=useState(""),[revenueAmount,setRevenueAmount]=useState(""),[revenueTax,setRevenueTax]=useState(""),[revenueReason,setRevenueReason]=useState("اعتماد تسليم المشروع"),[wipAmount,setWipAmount]=useState(""),[wipReason,setWipReason]=useState("تجميع تكلفة المشروع تحت التشغيل");
 const flight=useRef(false),command=useRef(null);
 async function load(){const [result,revenue]=await Promise.all([supabase.rpc("get_project_commercial",{target_project:project.id}),supabase.rpc("get_project_revenue_workspace",{target_project:project.id})]);if(result.error){setError(friendlyError(result.error));return false}if(revenue.error){setError(friendlyError(revenue.error));return false}setSnapshot(result.data);setRevenueSnapshot(revenue.data);return true}
 useEffect(()=>{setSnapshot(null);setForm(empty);setAction(null);setError("");setNotice("");load()},[project.id,project.updated_at]);
 const b=snapshot?.budget,quotes=snapshot?.quotations||[],contract=snapshot?.contract,cap=snapshot?.capabilities||{};
 const revenueCap=revenueSnapshot?.capabilities||{};
 const open=quotes.find(q=>openStatuses.includes(q.status)),contractQuote=quotes.find(q=>q.id===contract?.quotation_id);
 const editable=["draft","planning","ready_for_activation","active","on_hold"].includes(project.lifecycle);
 const price=form.price===""?Number(b?.target_price):Number(form.price),tax=Number(form.tax),deposit=Number(form.deposit),total=price+round(price*tax/100);
 const valid=!!(b&&price>0&&finite(price,2)&&form.tax!==""&&tax>=0&&tax<=100&&finite(tax,4)&&form.deposit!==""&&deposit>=0&&deposit<=100&&finite(deposit,4)&&form.valid>=snapshot.today&&form.scope.trim().length>=5&&form.terms.trim().length>=5&&(price===Number(b.target_price)||form.override.trim().length>=5));
 const change=(key,value)=>setForm(x=>({...x,[key]:value}));
 async function mutate(name,args,success,create=false){
  if(flight.current)return;flight.current=true;setBusy(true);setError("");setNotice("");
  try{
   if(create){const key=JSON.stringify(args);if(command.current?.key!==key)command.current={key,id:globalThis.crypto.randomUUID()};args={...args,command_id:command.current.id}}
   const result=await supabase.rpc(name,args);
   if(result.error){setError(friendlyError(result.error));return}
   command.current=null;setForm(empty);setAction(null);setReason("");setNotice(success);
   if(!await load())setError("تم حفظ العملية، لكن تعذر تحديث البيانات. حدّث الشاشة قبل تكرارها.");
  }catch{setError("تعذر التحقق من نتيجة العملية. حدّث البيانات قبل المحاولة مرة أخرى.")}finally{flight.current=false;setBusy(false)}
 }
 function startAction(q,status){setAction({q,status});setReason("");setSignedDate(snapshot.today);setError("")}
 function runRevenue(name,args,success){mutate(name,{...args,command_id:globalThis.crypto.randomUUID()},success,true)}
 function allowedActions(q){
  if(!editable)return [];
  const stale=q.valid_until<snapshot.today, a=[];
  if(q.status==="draft"&&cap.approve&&!stale)a.push(["approved","اعتماد العرض داخليًا"]);
  if(q.status==="approved"&&cap.create&&!stale)a.push(["sent","تسجيل إرسال العرض"]);
  if(q.status==="sent"&&cap.approve){if(!stale)a.push(["accepted","تسجيل موافقة العميل"]);a.push(["declined","تسجيل رفض العميل"])}
  if(["draft","approved","sent"].includes(q.status)&&cap.approve)a.push(["withdrawn","سحب العرض"]);
  if(q.status==="accepted"&&cap.contract)a.push(["contracted","توثيق التعاقد"]);
  return a
 }
 return <div className="project-commercial" dir="rtl">
  <div className="workspace-section-head"><div><h3>عروض الأسعار والتعاقدات</h3><p>عرض سعر إجمالي لنطاق أعمال الـBooth، مبني على آخر ميزانية معتمدة. لا يُنشئ التعاقد قيد إيراد أو فاتورة أو سند قبض.</p></div><Button variant="ghost" disabled={busy} onClick={load}>تحديث البيانات</Button></div>
  <ErrorState error={error}/><SuccessState message={notice}/>
  {!snapshot&&!error&&<Panel>جارٍ تحميل البيانات…</Panel>}
  {snapshot&&<>
   {contract&&contractQuote&&<Panel className="commercial-contract"><h3>التعاقد المؤكد · {contract.contract_number}</h3><div className="commercial-summary"><span>قيمة التعاقد قبل الضريبة<strong>{cash(contractQuote.sale_price,contractQuote.currency)}</strong></span><span>شامل الضريبة<strong>{cash(contractQuote.total_amount,contractQuote.currency)}</strong></span><span>المقدم المتفق عليه<strong>{cash(round(Number(contractQuote.total_amount)*Number(contractQuote.deposit_pct)/100),contractQuote.currency)}</strong></span><span>تاريخ التوقيع<strong>{contract.signed_date}</strong></span></div><p>مرجع المستند الموقع: {contract.signed_reference}</p><p>شروط الدفع: {contractQuote.payment_terms}</p><small>هذه قيم تعاقدية وليست مبالغ محصلة أو إيرادًا محققًا. العقد مرتبط بنسخة العرض المقبولة، ولا يمكن تعديله هنا.</small></Panel>}
   {revenueSnapshot&&<Panel className="commercial-contract project-revenue-cycle"><div className="workspace-section-head"><div><h3>دورة إيراد المشروع وWIP</h3><p>الإيراد يثبت عند اعتماد التسليم، والتحصيل الجزئي يظل سلفة أو تسوية ذمة حسب التخصيص.</p></div><Button variant="ghost" disabled={busy} onClick={load}>تحديث</Button></div>
    <div className="commercial-summary"><span>الإيراد المعترف به<strong>{cash(revenueSnapshot.recognized_net||0,contractQuote?.currency||"")}</strong></span><span>الضريبة<strong>{cash(revenueSnapshot.recognized_tax||0,contractQuote?.currency||"")}</strong></span><span>إجمالي الذمة<strong>{cash(revenueSnapshot.recognized_gross||0,contractQuote?.currency||"")}</strong></span><span>WIP المتاح<strong>{cash(revenueSnapshot.wip_available||0,contractQuote?.currency||"")}</strong></span></div>
    <p className="commercial-scope">التكلفة الفعلية المعتمدة {cash(revenueSnapshot.wip_approved_cost||0,contractQuote?.currency||"")} · المتجمع في WIP {cash(revenueSnapshot.wip_accumulated||0,contractQuote?.currency||"")} · الخارج من WIP {cash(revenueSnapshot.wip_released||0,contractQuote?.currency||"")}</p>
    {revenueCap.accumulate_wip&&<div className="commercial-action"><h4>تجميع تكلفة معتمدة في WIP</h4><div className="v22-form-grid"><Field label="المبلغ"><Input type="number" min="0.01" step="0.01" value={wipAmount} disabled={busy} onChange={e=>setWipAmount(e.target.value)}/></Field><Field label="سبب الترحيل"><TextArea value={wipReason} disabled={busy} onChange={e=>setWipReason(e.target.value)}/></Field></div><Button disabled={busy||!(Number(wipAmount)>0)||wipReason.trim().length<3} onClick={()=>runRevenue("post_project_wip",{target_project:project.id,target_amount:Number(wipAmount),event_date:new Date().toISOString().slice(0,10),reason:wipReason.trim()},"تم تجميع التكلفة في WIP.")}>ترحيل إلى WIP</Button></div>}
    {revenueCap.recognize&&<div className="commercial-action"><h4>إثبات إيراد التسليم</h4><div className="v22-form-grid"><Field label="صافي الإيراد (اتركه فارغًا للباقي)" ><Input type="number" min="0.01" step="0.01" value={revenueAmount} disabled={busy} onChange={e=>setRevenueAmount(e.target.value)}/></Field><Field label="نسبة الضريبة %"><Input type="number" min="0" max="100" step="0.0001" value={revenueTax} placeholder={String(contractQuote?.tax_rate||0)} disabled={busy} onChange={e=>setRevenueTax(e.target.value)}/></Field><Field label="مبرر الإثبات" wide><TextArea value={revenueReason} disabled={busy} onChange={e=>setRevenueReason(e.target.value)}/></Field></div><Button disabled={busy||revenueReason.trim().length<3} onClick={()=>runRevenue("recognize_project_revenue",{target_project:project.id,recognition_date:new Date().toISOString().slice(0,10),target_net_amount:revenueAmount===""?null:Number(revenueAmount),target_tax_rate:revenueTax===""?null:Number(revenueTax),recognition_type:"delivery",reason:revenueReason.trim(),release_wip_amount:null},"تم إثبات إيراد التسليم وإخراج WIP المتاح.")}>إثبات الإيراد</Button></div>}
    {revenueSnapshot.recognitions?.length>0&&<details><summary>سجل إثباتات الإيراد ({revenueSnapshot.recognitions.length})</summary>{revenueSnapshot.recognitions.map(row=><p key={row.id}>{row.recognition_date} · {cash(row.gross_amount,contractQuote?.currency||"")} · {row.status}</p>)}</details>}
   </Panel>}
   {!open&&editable&&cap.create&&<Panel><h3>إنشاء عرض سعر</h3>{!b?<p>اعتمد ميزانية تقديرية موجبة أولًا من تبويب الميزانية.</p>:<>
    <div className="commercial-summary"><span>نسخة الميزانية<strong>{b.version_no}</strong></span><span>التكلفة التقديرية<strong>{cash(b.estimated_cost,b.currency)}</strong></span><span>سعر البيع المقترح<strong>{cash(b.target_price,b.currency)}</strong></span></div>
    <div className="v22-form-grid">
      <Field label={"سعر البيع قبل الضريبة ("+b.currency+")"}><Input type="number" step="0.01" min="0.01" value={form.price} placeholder={String(b.target_price)} onChange={e=>change("price",e.target.value)} disabled={busy}/></Field>
      <Field label="نسبة الضريبة % (أدخل صفرًا عند عدم التطبيق)"><Input type="number" step="0.0001" min="0" max="100" value={form.tax} onChange={e=>change("tax",e.target.value)} disabled={busy}/></Field>
      <Field label="صالح حتى"><Input type="date" min={snapshot.today} value={form.valid} onChange={e=>change("valid",e.target.value)} disabled={busy}/></Field>
      <Field label="نسبة المقدم من الإجمالي شامل الضريبة %"><Input type="number" min="0" max="100" step="0.0001" value={form.deposit} onChange={e=>change("deposit",e.target.value)} disabled={busy}/></Field>
      {price!==Number(b.target_price)&&<Field label="سبب تغيير السعر المقترح (مطلوب)" wide><TextArea value={form.override} onChange={e=>change("override",e.target.value)} disabled={busy}/></Field>}
      <Field label="نطاق الأعمال والمقاسات والتوريد والتركيب" wide><TextArea value={form.scope} onChange={e=>change("scope",e.target.value)} disabled={busy}/></Field>
      <Field label="شروط الدفعات ومواعيدها والاستثناءات" wide><TextArea value={form.terms} onChange={e=>change("terms",e.target.value)} disabled={busy}/></Field>
    </div>
    <div className="commercial-summary"><span>الضريبة<strong>{cash(round(price*tax/100),b.currency)}</strong></span><span>الإجمالي<strong>{cash(total,b.currency)}</strong></span><span>الربح التقديري قبل الضريبة<strong>{cash(price-Number(b.estimated_cost),b.currency)}</strong></span><span>المقدم المتفق عليه<strong>{cash(round(total*deposit/100),b.currency)}</strong></span></div>
    <p>اترك السعر فارغًا لاستخدام السعر المقترح. يتم حفظ نسخة مستقلة؛ لتغيير عرض محفوظ اسحبه وأنشئ نسخة جديدة.</p>
    <Button disabled={busy||!valid} onClick={()=>mutate("create_project_quotation",{target_project:project.id,target_budget:b.id,quoted_price:form.price===""?null:price,tax_pct:tax,valid_through:form.valid,customer_scope:form.scope.trim(),terms:form.terms.trim(),advance_pct:deposit,price_change_reason:form.override.trim()||null},"تم حفظ مسودة العرض.",true)}>حفظ عرض السعر</Button>
   </>}</Panel>}
   {!quotes.length&&(!editable||!cap.create)&&<Panel>لا توجد عروض أسعار متاحة.</Panel>}
   {quotes.map(q=><Panel key={q.id}><div className="commercial-title"><h3>{q.quotation_number} · نسخة {q.version_no}</h3><strong>{labels[q.status]||q.status}</strong></div>
    <p>{q.customer_name} · صالح حتى {q.valid_until} {q.valid_until<snapshot.today&&["draft","approved","sent"].includes(q.status)?"(انتهت الصلاحية)":""}</p>
    <div className="commercial-summary"><span>التكلفة التقديرية<strong>{cash(q.estimated_cost,q.currency)}</strong></span><span>سعر البيع<strong>{cash(q.sale_price,q.currency)}</strong></span><span>الضريبة<strong>{cash(q.tax_amount,q.currency)}</strong></span><span>الإجمالي<strong>{cash(q.total_amount,q.currency)}</strong></span><span>الربح التقديري<strong>{cash(Number(q.sale_price)-Number(q.estimated_cost),q.currency)}</strong></span><span>المقدم المتفق عليه<strong>{cash(round(Number(q.total_amount)*Number(q.deposit_pct)/100),q.currency)}</strong></span></div>
    {q.price_reason&&<p>سبب تعديل السعر: {q.price_reason}</p>}<p className="commercial-scope"><strong>نطاق الأعمال: </strong>{q.scope_text}</p><p className="commercial-scope"><strong>شروط الدفع: </strong>{q.payment_terms}</p>
    <div className="v22-actions">{allowedActions(q).map(([status,label])=><Button key={status} disabled={busy} variant={["declined","withdrawn"].includes(status)?"ghost":"primary"} onClick={()=>startAction(q,status)}>{label}</Button>)}{["approved","sent","accepted","contracted"].includes(q.status)&&<Button variant="ghost" disabled={busy} onClick={()=>{if(!printQuotation(q))setError("اسمح بفتح نافذة الطباعة في المتصفح.")}}>طباعة عرض العميل</Button>}</div>
    {action?.q.id===q.id&&<div className="commercial-action"><h4>{allowedActions(q).find(a=>a[0]===action.status)?.[1]}</h4><Field label={action.status==="contracted"?"مرجع العقد الموقع / المستند المؤيد":"سبب القرار أو مرجع إثباته"}><TextArea value={reason} disabled={busy} onChange={e=>setReason(e.target.value)}/></Field>{action.status==="contracted"&&<Field label="تاريخ التوقيع"><Input type="date" max={snapshot.today} value={signedDate} disabled={busy} onChange={e=>setSignedDate(e.target.value)}/></Field>}<ErrorState error={error}/><div className="v22-actions"><Button variant="ghost" disabled={busy} onClick={()=>setAction(null)}>رجوع</Button><Button disabled={busy||reason.trim().length<3||(action.status==="contracted"&&!signedDate)} onClick={()=>action.status==="contracted"?mutate("confirm_project_contract",{target_quotation:q.id,signed_reference:reason.trim(),signed_date:signedDate},"تم توثيق التعاقد."):mutate("advance_project_quotation",{target_quotation:q.id,target_status:action.status,decision_reason:reason.trim()},"تم تسجيل القرار.")}>تأكيد القرار</Button></div></div>}
    <details><summary>سجل العرض</summary>{snapshot.events.filter(e=>e.quotation_id===q.id).map(e=><p key={e.id}>{labels[e.event_type]||e.event_type} · {e.occurred_at.slice(0,10)} · {e.reason}</p>)}</details>
   </Panel>)}
  </>}
 </div>
}

