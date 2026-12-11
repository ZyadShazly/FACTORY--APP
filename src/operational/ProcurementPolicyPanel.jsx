import React,{useEffect,useRef,useState}from"react";
import{supabase}from"../supabaseClient";
import{quickPurchaseName,effectiveProcurementName}from"./procurementNames";
import{formatDocumentMoney}from"../userExperience";
import{Button,Field,Notice,Panel,friendlyError,inputStyle}from"./ui";
const layout={display:"flex",flexWrap:"wrap",gap:10,alignItems:"end"};
const num=(value)=>Number(value||0);
const round=(value)=>Math.round((value+Number.EPSILON)*100)/100;
const newLine=()=>({key:globalThis.crypto.randomUUID(),material_id:"",budget_item_id:"",quantity:"",unit_price:"",tax_rate:""});
export function ProcurementPolicyPanel({data,projects,activeSuppliers,materials,onCreated}){
 const[policy,setPolicy]=useState(null),[error,setError]=useState(""),[success,setSuccess]=useState(""),[busy,setBusy]=useState(false),[settings,setSettings]=useState(false),[quick,setQuick]=useState(false);
 const[config,setConfig]=useState({mode:"standard",limit:"",allowManager:false,reason:""});
 const[form,setForm]=useState({display_name:"",supplier_id:"",project_id:"",reason:""});
 const[lines,setLines]=useState([]),[budgets,setBudgets]=useState([]),[budgetLoading,setBudgetLoading]=useState(false);
 const flight=useRef(false),command=useRef(null);
 const activeMaterials=materials.filter(m=>m.active!==false);
 const chosenProject=projects.find(p=>p.id===form.project_id),chosenSupplier=activeSuppliers.find(s=>s.id===form.supplier_id);
 const autoName=quickPurchaseName({projectName:chosenProject?.project_name||chosenProject?.name,supplierName:chosenSupplier?.name,items:lines.map(l=>activeMaterials.find(m=>m.id===l.material_id)).filter(Boolean)});
 async function load(){try{const r=await supabase.rpc("get_procurement_workflow_policy");if(r.error){setError(friendlyError(r.error));return}setPolicy(r.data);return r.data}catch{setError("تعذر تحميل سياسة المشتريات.")}}
 useEffect(()=>{void load()},[]);
 useEffect(()=>{let alive=true;setBudgets([]);if(!form.project_id){setBudgetLoading(false);return}setBudgetLoading(true);supabase.rpc("get_procurement_budget_items",{target_project:form.project_id}).then(r=>{if(!alive)return;setBudgetLoading(false);if(r.error)setError(friendlyError(r.error));else setBudgets(Array.isArray(r.data)?r.data:[])}).catch(()=>{if(alive){setBudgetLoading(false);setError("تعذر تحميل بنود الميزانية.")}});return()=>{alive=false}},[form.project_id]);
 function editSettings(){setConfig({mode:policy.mode,limit:String(policy.max_order_amount||""),allowManager:policy.allow_manager,reason:""});setSettings(!settings);setError("");setSuccess("")}
 async function savePolicy(){if(flight.current)return;flight.current=true;setBusy(true);setError("");setSuccess("");
  try{const r=await supabase.rpc("save_procurement_workflow_policy",{expected_version:policy.version_no,new_mode:config.mode,max_amount:config.mode==="quick"?num(config.limit):0,manager_allowed:config.mode==="quick"&&config.allowManager,change_reason:config.reason.trim()});if(r.error){setError(friendlyError(r.error));return}setPolicy(r.data);setSettings(false);setQuick(false);setSuccess("تم حفظ سياسة المشتريات. المستندات السابقة لم تتغير.");}catch{setError("تعذر التحقق من حفظ السياسة. حدّث البيانات قبل إعادة المحاولة.")}finally{flight.current=false;setBusy(false)}}
 const total=lines.reduce((sum,l)=>sum+round(num(l.quantity)*num(l.unit_price))+round(num(l.quantity)*num(l.unit_price)*num(l.tax_rate)/100),0);
 const fmt=n=>formatDocumentMoney(n,policy?.currency||"EGP");
 const updateLine=(key,patch)=>setLines(old=>old.map(l=>l.key===key?{...l,...patch}:l));
 function startQuick(){setQuick(!quick);setSettings(false);setError("");setSuccess("");if(!lines.length)setLines([newLine()])}
 const valid=policy?.can_quick&&effectiveProcurementName(form.display_name,autoName).length>=3&&form.supplier_id&&form.reason.trim().length>=3&&lines.length>0&&!budgetLoading&&lines.every(l=>l.material_id&&num(l.quantity)>0&&num(l.unit_price)>0&&l.tax_rate!==""&&num(l.tax_rate)>=0&&num(l.tax_rate)<=100&&(!form.project_id||l.budget_item_id))&&total>0&&total<=num(policy.max_order_amount);
 async function create(){if(!valid||flight.current)return;flight.current=true;setBusy(true);setError("");setSuccess("");
  try{const payload={display_name:effectiveProcurementName(form.display_name,autoName),supplier_id:form.supplier_id,project_id:form.project_id||null,currency:policy.currency,reason:form.reason.trim(),items:lines.map(l=>({material_id:l.material_id,quantity:num(l.quantity),unit_price:num(l.unit_price),tax_rate:num(l.tax_rate),budget_item_id:l.budget_item_id||null}))};
   const key=JSON.stringify([payload,policy.version_no]);if(command.current?.key!==key)command.current={key,id:globalThis.crypto.randomUUID()};
   const r=await supabase.rpc("create_quick_purchase_order",{payload,expected_policy_version:policy.version_no,command_id:command.current.id});if(r.error){setError(friendlyError(r.error));return}
   command.current=null;setQuick(false);setForm({display_name:"",supplier_id:"",project_id:"",reason:""});setLines([]);setSuccess("تم إنشاء أمر الشراء واعتماده: "+r.data.order_number+". استلام الخامات خطوة مستقلة.");await onCreated(r.data);
  }catch{setError("تعذر التحقق من نتيجة العملية. حدّث المستندات قبل إعادة المحاولة.")}finally{flight.current=false;setBusy(false)}}
 if(!policy)return error?<Notice type="error">{error} <Button tone="ghost" onClick={load}>إعادة التحميل</Button></Notice>:null;
 const configValid=config.reason.trim().length>=5&&(config.mode==="standard"||Number.isFinite(num(config.limit))&&num(config.limit)>0);
 return <Panel title="سياسة تشغيل المشتريات" actions={<div className="procurement-form" style={layout}>{policy.can_configure&&<Button tone="ghost" disabled={busy} onClick={editSettings}>إعدادات الاعتمادات</Button>}{policy.can_quick&&<Button disabled={busy} onClick={startQuick}>{quick?"إغلاق الشراء المباشر":"+ شراء مباشر"}</Button>}</div>}>
  <p>{policy.mode==="quick"?"الوضع المبسط متاح بجانب الدورة الكاملة · السقف شامل الضريبة: "+fmt(policy.max_order_amount)+" · "+(policy.allow_manager?"المالك والمدير":"المالك فقط"):"الدورة الكاملة مفعّلة. لا يوجد اختصار للاعتماد."}</p>
  {policy.mode==="quick"&&policy.currency!==policy.current_currency&&<Notice type="error">تغيرت العملة الأساسية؛ يلزم تحديث السياسة قبل الشراء المباشر.</Notice>}
  {error&&<Notice type="error">{error}</Notice>}{success&&<Notice>{success}</Notice>}
  {settings&&policy.can_configure&&<div style={{display:"grid",gap:10}}>
   <div className="procurement-form" style={layout}><Field label="طريقة التشغيل"><select disabled={busy} style={inputStyle} value={config.mode} onChange={e=>setConfig({...config,mode:e.target.value})}><option value="standard">دورة كاملة</option><option value="quick">دورة كاملة + شراء مباشر</option></select></Field>
   {config.mode==="quick"&&<><Field label={"سقف أمر الشراء شامل الضريبة ("+policy.current_currency+")"}><input disabled={busy} style={inputStyle} type="number" min="0.01" step="0.01" value={config.limit} onChange={e=>setConfig({...config,limit:e.target.value})}/></Field><Field label="المفوض بالشراء المباشر"><select disabled={busy} style={inputStyle} value={config.allowManager?"manager":"owner"} onChange={e=>setConfig({...config,allowManager:e.target.value==="manager"})}><option value="owner">المالك فقط</option><option value="manager">المالك والمدير</option></select></Field></>}
   <Field label="سبب تغيير السياسة"><input disabled={busy} style={inputStyle} value={config.reason} onChange={e=>setConfig({...config,reason:e.target.value})}/></Field><Button disabled={busy||!configValid} onClick={savePolicy}>حفظ السياسة</Button></div>
   <small>الشراء المباشر يُنشئ طلبًا داخليًا موثقًا وأمر شراء معتمدًا، دون اختلاق عرض مورد. لا يتجاوز الميزانية، ولا يرحّل المخزون أو الفاتورة أو السداد تلقائيًا. السقف لكل أمر شراء وليس سقفًا يوميًا.</small>
   <details><summary>سجل سياسات الاعتماد</summary>{(policy.history||[]).map(v=><p key={v.version_no}>نسخة {v.version_no} · {v.mode==="quick"?"مبسط · "+formatDocumentMoney(v.max_order_amount,v.currency):"كامل"} · {String(v.changed_at).slice(0,10)} · {data.profiles?.find(p=>p.id===v.changed_by)?.full_name||v.changed_by||"إعداد افتراضي"} · {v.reason}</p>)}</details>
  </div>}
  {quick&&policy.can_quick&&<div style={{display:"grid",gap:12}}>
    <Notice>أدخل الطلب الفعلي مرة واحدة. الضغط على «إنشاء واعتماد» يُسجل موافقتك على الشراء، ولا يعني استلام الخامات.</Notice>
    <div className="procurement-form" style={layout}><Field label="اسم أمر الشراء (تلقائي، قابل للتعديل)"><input maxLength={200} disabled={busy} style={inputStyle} value={form.display_name} placeholder={autoName} onChange={e=>setForm({...form,display_name:e.target.value})}/><small>الاسم المستخدم: {effectiveProcurementName(form.display_name,autoName)}</small></Field>
    <Field label="المورد"><select disabled={busy} style={inputStyle} value={form.supplier_id} onChange={e=>setForm({...form,supplier_id:e.target.value})}><option value="">اختر المورد</option>{activeSuppliers.map(s=><option key={s.id} value={s.id}>{s.name}</option>)}</select></Field>
    <Field label="المشروع"><select disabled={busy} style={inputStyle} value={form.project_id} onChange={e=>{setForm({...form,project_id:e.target.value});setLines(old=>old.map(l=>({...l,budget_item_id:""})))}}><option value="">مشتريات مخزون عامة</option>{projects.map(p=><option key={p.id} value={p.id}>{p.project_name||p.name}</option>)}</select></Field>
    <Field label="سبب الشراء"><input disabled={busy} style={inputStyle} value={form.reason} onChange={e=>setForm({...form,reason:e.target.value})}/></Field></div>
    {lines.map((l,index)=>{const m=activeMaterials.find(x=>x.id===l.material_id);return <div key={l.key} style={{border:"1px solid var(--color-border)",padding:12,borderRadius:10}}><strong>البند {index+1}</strong><div className="procurement-form" style={layout}>
     <Field label="المادة"><select disabled={busy} style={inputStyle} value={l.material_id} onChange={e=>updateLine(l.key,{material_id:e.target.value,budget_item_id:""})}><option value="">اختر المادة</option>{activeMaterials.map(m=><option key={m.id} value={m.id}>{m.name} · {m.unit}</option>)}</select></Field>
     {form.project_id&&<Field label="بند الميزانية"><select disabled={busy||budgetLoading} style={inputStyle} value={l.budget_item_id} onChange={e=>updateLine(l.key,{budget_item_id:e.target.value})}><option value="">{budgetLoading?"جارٍ التحميل":"اختر بندًا معتمدًا"}</option>{budgets.filter(b=>!m||String(b.unit).trim()===String(m.unit).trim()).map(b=><option key={b.id} value={b.id}>{b.description} · {b.unit}</option>)}</select></Field>}
     <Field label={"الكمية "+(m?.unit||"")}><input disabled={busy} style={inputStyle} type="number" min="0.0001" step="0.0001" value={l.quantity} onChange={e=>updateLine(l.key,{quantity:e.target.value})}/></Field>
     <Field label="سعر الوحدة قبل الضريبة"><input disabled={busy} style={inputStyle} type="number" min="0.0001" step="0.0001" value={l.unit_price} onChange={e=>updateLine(l.key,{unit_price:e.target.value})}/></Field>
     <Field label="الضريبة % (صفر عند عدم التطبيق)"><input disabled={busy} style={inputStyle} type="number" min="0" max="100" step="0.0001" value={l.tax_rate} onChange={e=>updateLine(l.key,{tax_rate:e.target.value})}/></Field>
     {lines.length>1&&<Button disabled={busy} tone="ghost" onClick={()=>setLines(old=>old.filter(x=>x.key!==l.key))}>إزالة</Button>}
    </div></div>})}
    <div className="procurement-form" style={layout}><Button disabled={busy||lines.length>=50} tone="ghost" onClick={()=>setLines(old=>[...old,newLine()])}>+ إضافة مادة</Button><strong>الإجمالي شامل الضريبة: {fmt(total)}</strong><Button disabled={busy||!valid} onClick={create}>إنشاء واعتماد أمر الشراء</Button></div>
    {total>num(policy.max_order_amount)&&<Notice type="error">الإجمالي يتجاوز السقف المسموح؛ استخدم الدورة الكاملة. لا تقسّم الطلب لتجاوز السقف.</Notice>}
    {form.project_id&&!budgetLoading&&!budgets.length&&<Notice type="error">لا توجد ميزانية معتمدة متاحة لهذا المشروع. استخدم الدورة الكاملة لمعالجة الاستثناء.</Notice>}
  </div>}
 </Panel>
}
