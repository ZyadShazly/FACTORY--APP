import React,{useState} from "react";
import {supabase} from "../supabaseClient";
import {Button,DataTable,EmptyState,ErrorState,Field,Input,Panel,Select,StatCard,TextArea} from "../v22/shared";
const money=n=>Number(n||0).toLocaleString("en-US",{minimumFractionDigits:2,maximumFractionDigits:2});
const num=n=>Number(n||0).toLocaleString("en-US",{maximumFractionDigits:4});
export function ManufacturedAssetPreview({currency="",drafts=[],businessDate="",onChanged}){
 const [open,setOpen]=useState(false),[catalog,setCatalog]=useState(null),[selection,setSelection]=useState({}),[result,setResult]=useState(null),[busy,setBusy]=useState(false),[error,setError]=useState(""),[filter,setFilter]=useState("");
 const [posting,setPosting]=useState({asset:"",date:businessDate,reference:"",evidence:"",confirmed:false});
 const postField=(key,value)=>setPosting(p=>({...p,[key]:value,confirmed:key==="confirmed"?value:false}));
 const rows=catalog?.sources||[];
 const selected=rows.filter(r=>selection[r.source_key]!==undefined&&selection[r.source_key]!=="").map(r=>({source_key:r.source_key,quantity:Number(selection[r.source_key]),max:Number(r.available_quantity)}));
 const valid=selected.length>0&&selected.length<=100&&selected.every(r=>Number.isFinite(r.quantity)&&r.quantity>0&&r.quantity<=r.max);
 const change=(key,value)=>{setSelection(s=>({...s,[key]:value}));setResult(null);setError("")};
 async function request(sources){
   setBusy(true);setError("");setResult(null);setPosting(p=>({...p,confirmed:false}));
   try{
     const {data,error:rpcError}=await supabase.rpc("preview_manufactured_fixed_asset",{selected_sources:sources});
     if(rpcError)throw rpcError;
     setCatalog(data);if(sources.length)setResult(data);else setSelection({});
   }catch(e){setError(e.message||String(e))}finally{setBusy(false)}
 }
 async function postCapitalization(){
   if(busy||!result||!posting.confirmed||!posting.asset||!posting.date||!posting.reference.trim()||!posting.evidence.trim())return;
   setBusy(true);setError("");
   try{
     const {error:rpcError}=await supabase.rpc("post_manufactured_fixed_asset",{
       target_fixed_asset:posting.asset,selected_sources:selected.map(({source_key,quantity})=>({source_key,quantity})),
       recognition_date:posting.date,expected_amount:Number(result.gross_material_cost),
       source_reference:posting.reference.trim(),evidence_reference:posting.evidence.trim(),verified:true
     });
     if(rpcError)throw rpcError;
     setResult(null);setCatalog(null);setSelection({});setPosting({asset:"",date:businessDate,reference:"",evidence:"",confirmed:false});setOpen(false);
     await onChanged?.();
   }catch(e){setError(e.message||String(e))}finally{setBusy(false)}
 }
 const stockSelected=(result?.selected||[]).some(r=>r.kind==="stock");
 const minDate=stockSelected?businessDate:(result?.selected||[]).filter(r=>r.kind==="project").map(r=>r.source_date).sort().at(-1)||"";
 const displayed=rows.filter(r=>[r.item_name,r.sku,r.source_name,r.source_reference,r.journal_reference].join(" ").toLowerCase().includes(filter.toLowerCase()));
 return <Panel>
   <div className="v22-actions"><h3>رسملة أصول مصنعة داخليًا — معاينة</h3><Button type="button" variant="ghost" disabled={busy} onClick={()=>{if(open){setOpen(false);return}setOpen(true);if(!catalog)request([])}}>{open?"إغلاق":"فتح المعاينة"}</Button></div>
   {open&&<>
   <p className="fa-note">معاينة فقط: اختر الكميات التي دخلت فعليًا في تصنيع الأصل من المخزون أو من صرف خامات سبق تحميله على المشاريع. لا تُنشئ المعاينة أصلًا أو حركة مخزون أو قيدًا، ولا تغير رصيد البنك. لا تشمل المصروفات غير الموثقة أو الإهلاك أو تكاليف العمالة.</p>
   <ErrorState error={error}/>
   <div className="v22-actions"><Field label="بحث بالصنف أو المشروع أو المرجع"><Input value={filter} onChange={e=>setFilter(e.target.value)}/></Field><Button type="button" variant="ghost" disabled={busy} onClick={()=>request([])}>إعادة تحميل المصادر ومسح الاختيار</Button></div>
   {busy&&!catalog?<p>جار تحميل مصادر التكلفة...</p>:displayed.length?<DataTable headers={["الصنف","مصدر التكلفة","المستند / القيد","المتاح الدفتري","قيمة المتاح","كمية الرسملة"]}>{displayed.map(r=><tr key={r.source_key}>
      <td>{r.item_name}<small className="table-sub">{r.sku} · {r.unit}</small></td>
      <td>{r.kind==="stock"?"مخزون":"تكلفة مشروع"}<small className="table-sub">{r.source_name}</small></td>
      <td>{r.source_reference}<small className="table-sub">{r.journal_reference||"—"}</small></td>
      <td>{num(r.available_quantity)}</td><td>{money(r.available_amount)} {currency}</td>
      <td><Input aria-label={"كمية "+r.item_name+" "+r.source_reference} type="number" min="0.0001" max={r.available_quantity} step="0.0001" disabled={busy} value={selection[r.source_key]??""} onChange={e=>change(r.source_key,e.target.value)}/></td>
   </tr>)}</DataTable>:<EmptyState title="لا توجد مصادر مطابقة مؤهلة"/>}
   {catalog&&catalog.stock_valuation!=="moving_average"&&<p className="fa-note">معاينة المخزون متاحة حاليًا للمتوسط المتحرك فقط؛ لا يتم تقدير تكلفة FIFO تلقائيًا.</p>}
   <div className="v22-actions"><Button type="button" disabled={busy||!valid} onClick={()=>request(selected.map(({source_key,quantity})=>({source_key,quantity})))}>احسب معاينة الرسملة ({selected.length})</Button></div>
   {result&&<>
     <div className="v22-grid cols-3"><StatCard label="من المخزون" value={money(result.stock_amount)+" "+currency}/><StatCard label="من تكلفة المشاريع" value={money(result.project_amount)+" "+currency}/><StatCard label="إجمالي الخامات المقترحة" value={money(result.gross_material_cost)+" "+currency}/></div>
     <DataTable headers={["الصنف","المصدر","كمية معتمدة في المعاينة","تكلفة الوحدة التاريخية / المتوسطة","القيمة"]}>{(result.selected||[]).map(r=><tr key={r.source_key}><td>{r.item_name}</td><td>{r.source_name} · {r.source_reference}</td><td>{num(r.selected_quantity)}</td><td>{Number(r.historical_unit_cost).toLocaleString("en-US",{maximumFractionDigits:8})}</td><td>{money(r.selected_amount)} {currency}</td></tr>)}</DataTable>
     <p className="fa-note">أثر البنك في إعادة التصنيف: صفر. القيمة المقترحة ليست أصلًا مرحلًا. يلزم إثبات الجرد ومراجعة الاستخدام السابق قبل أي ترحيل.</p>
     <h4>اعتماد أصل واحد</h4>
     <p className="fa-note">اختيار المخزون الحالي يتطلب تاريخ الأعمال الحالي. المواد المصروفة للمشاريع لا ترسمل قبل تاريخ مصدرها؛ تاريخ الرسملة هو تاريخ الجاهزية. لا تستخدم المعاينة الشاملة لأكثر من أصل في عملية اعتماد واحدة.</p>
     <div className="fa-form">
       <Field label="مسودة الأصل"><Select disabled={busy} value={posting.asset} onChange={e=>postField("asset",e.target.value)}><option value="">اختر المسودة</option>{drafts.map(d=><option value={d.id} key={d.id}>{d.asset_code} · {d.asset_name} · {d.quantity}</option>)}</Select></Field>
       <Field label="تاريخ الرسملة والجاهزية"><Input disabled={busy} type="date" min={minDate} max={businessDate} value={posting.date} onChange={e=>postField("date",e.target.value)}/></Field>
       <Field label="مرجع مستند التصنيع"><Input disabled={busy} maxLength={200} value={posting.reference} onChange={e=>postField("reference",e.target.value)}/></Field>
       <div className="fa-wide"><Field label="مصدر التحقق والجرد وأساس التوزيع"><TextArea disabled={busy} maxLength={2000} value={posting.evidence} onChange={e=>postField("evidence",e.target.value)}/></Field></div>
     </div>
     <label className="fa-confirm"><input type="checkbox" disabled={busy} checked={posting.confirmed} onChange={e=>postField("confirmed",e.target.checked)}/> أؤكد أن هذا الأصل جاهز للاستخدام وأن المصادر والكميات والتكلفة المؤهلة مثبتة بالمستندات ولم تُرسمل سابقًا، وأن الترحيل لا يمثل سدادًا بنكيًا.</label>
     <Button type="button" disabled={busy||!posting.confirmed||!posting.asset||!posting.date||posting.date<minDate||posting.date>businessDate||!posting.reference.trim()||!posting.evidence.trim()} onClick={postCapitalization}>اعتماد الرسملة وترحيل {money(result.gross_material_cost)} {currency}</Button>
   </>}
   </>}
 </Panel>
}
