import React,{useEffect,useMemo,useRef,useState}from"react";
import{supabase}from"../supabaseClient";
import{
  ArchiveSection,Button,DetailsDrawer,Field,HelpText,KpiCard,KpiGrid,Notice,
  PageHeader,PrimaryActionBar,SearchFilterBar,StatusBadge,dateText,friendlyError,
  inputStyle,money
}from"./ui";
import{ConfirmDialog}from"../v22/shared";
import{runCriticalMutation}from"../v22/mutations";
import"./productionWorkspace.css";
import{PayrollPeriodCost}from"./PayrollPeriodCost";

const emptyWorkspace={orders:[],operations:[],requirements:[],events:[],employees:[],capabilities:{}};
const STATUS={
  draft:"مسودة",planned:"مخطط",released:"مُصدر",in_progress:"قيد التنفيذ",
  completed:"مكتمل",cancelled:"ملغي",pending:"معلق",ready:"جاهز",skipped:"متجاوز"
};
const QUALITY={pending:"لم يُرسل",awaiting_review:"بانتظار الجودة",approved:"معتمد",rejected:"مرفوض"};
const ACTIVE_ORDER=new Set(["draft","planned","released","in_progress"]);
const finishBlank={accepted:"",rejected:"0",rework:"0",reason:""};

function orderReference(order){return `PROD-${String(order.id||"").slice(0,8).toUpperCase()}`}
function ratio(done,total){return total?Math.min(100,Math.round((done/total)*100)):100}
const reworkEventLabels={rework_material_issued:"صرف خامات إصلاح",rework_submitted:"إرسال نتيجة الإصلاح للجودة",rework_approved:"اعتماد نتيجة الإصلاح",rework_rejected:"رفض نتيجة الإصلاح"};
function ProductionRework({order,operation,requirements,events,canOperate,canReview,canIssue,onRefresh}){
  const [material,setMaterial]=useState(""),[quantity,setQuantity]=useState(""),[materialReason,setMaterialReason]=useState("");
  const [recovered,setRecovered]=useState(""),[discarded,setDiscarded]=useState("0"),[minutes,setMinutes]=useState(""),[reason,setReason]=useState(""),[reviewReason,setReviewReason]=useState("");
  const [busy,setBusy]=useState(false),[error,setError]=useState(""),[notice,setNotice]=useState("");
  const flight=useRef(false),command=useRef(null);
  const history=events.filter(e=>reworkEventLabels[e.event_type]);
  const pending=history.find(e=>e.event_type==="rework_submitted"&&!history.some(r=>["rework_approved","rework_rejected"].includes(r.event_type)&&r.event_data?.submission_id===e.id));
  const units=Number(operation.rework_quantity||0),editable=order.status==="in_progress"&&operation.status==="completed"&&operation.quality_status==="approved"&&units>0;
  const rec=Number(recovered),scrap=Number(discarded),duration=Number(minutes),extra=Number(quantity);
  const finite=(n,d)=>Number.isFinite(n)&&Math.abs(n*10**d-Math.round(n*10**d))<0.00001;
  const validResult=recovered!==""&&discarded!==""&&minutes!==""&&finite(rec,4)&&finite(scrap,4)&&finite(duration,2)&&rec>=0&&scrap>=0&&duration>=0&&rec+scrap>0&&rec+scrap<=units&&reason.trim();
  async function send(name,args,success,needsCommand=false){
    if(flight.current)return;flight.current=true;setBusy(true);setError("");setNotice("");
    try{
      const key=JSON.stringify([name,args]);
      if(needsCommand){if(command.current?.key!==key)command.current={key,id:globalThis.crypto.randomUUID()};args={...args,command_id:command.current.id}}
      const {error}=await supabase.rpc(name,args);
      if(error){setError(friendlyError(error));return}
      command.current=null;
      setQuantity("");setMaterialReason("");setRecovered("");setDiscarded("0");setMinutes("");setReason("");setReviewReason("");
      setNotice(success);await onRefresh();
    }catch{setError("تعذر التحقق من نتيجة العملية. حدّث بيانات الأمر قبل إعادة المحاولة.")}finally{flight.current=false;setBusy(false)}
  }
  if(!units&&!history.length)return null;
  return <section className="production-detail-section" style={{margin:"12px 0"}}>
    <h3>إعادة التشغيل والإصلاح</h3>
    <HelpText>المرحلة الحالية للإصلاح الطبيعي فقط، في خطوة الجودة النهائية لأمر المخزون. تظل الوحدات المرفوضة خارج المخزون حتى اعتماد نتيجة الإصلاح وإتمام الأمر. تكلفة الخامات الإضافية تُصرف فعليًا، والعمالة الإضافية تُربط من قسم العمالة اليومية مرة واحدة. تكلفة الإصلاح غير الطبيعي تحتاج معالجة مستقلة وليست ضمن هذه المرحلة.</HelpText>
    <div className="production-detail-summary"><span>مقبول <strong>{operation.accepted_quantity}</strong></span><span>مرفوض <strong>{operation.rejected_quantity}</strong></span><span>بانتظار الإصلاح <strong>{units}</strong></span></div>
    {error&&<div role="alert"><Notice type="error">{error}</Notice></div>}{notice&&<div role="status"><Notice>{notice}</Notice></div>}
    {units>0&&!editable&&["released","in_progress"].includes(order.status)&&<HelpText>اعتمد الفحص الأول قبل تسجيل الإصلاح.</HelpText>}
    {editable&&!pending&&canIssue&&<div className="production-inline-action">
      <Field label="خامة إضافية للإصلاح الطبيعي"><select style={inputStyle} value={material} disabled={busy} onChange={e=>setMaterial(e.target.value)}><option value="">اختر من خامات الأمر</option>{requirements.map(r=><option key={r.id} value={r.id}>{r.inventory_item_name} · {r.inventory_item_unit}</option>)}</select></Field>
      <Field label="الكمية الإضافية"><input style={inputStyle} type="number" min="0.0001" step="0.0001" value={quantity} disabled={busy} onChange={e=>setQuantity(e.target.value)}/></Field>
      <Field label="مبرر الصرف الطبيعي"><input style={inputStyle} value={materialReason} disabled={busy} onChange={e=>setMaterialReason(e.target.value)}/></Field>
      <Button disabled={busy||!material||!finite(extra,4)||extra<=0||!materialReason.trim()} onClick={()=>send("issue_production_rework_material",{target_operation:operation.id,target_requirement:material,extra_quantity:extra,issue_reason:materialReason.trim()},"تم صرف خامات الإصلاح وترحيل تكلفتها.",true)}>صرف خامات إضافية</Button>
    </div>}
    {editable&&!pending&&canOperate&&<div className="production-inline-action">
      <Field label="وحدات صالحة بعد الإصلاح"><input style={inputStyle} type="number" min="0" step="0.0001" max={units} value={recovered} disabled={busy} onChange={e=>setRecovered(e.target.value)}/></Field>
      <Field label="وحدات غير قابلة للإصلاح"><input style={inputStyle} type="number" min="0" step="0.0001" max={units} value={discarded} disabled={busy} onChange={e=>setDiscarded(e.target.value)}/></Field>
      <Field label="زمن الإصلاح الفعلي بالدقائق"><input style={inputStyle} type="number" min="0" step="0.01" value={minutes} disabled={busy} onChange={e=>setMinutes(e.target.value)}/></Field>
      <Field label="وصف الإصلاح الطبيعي ونتيجة الفحص"><textarea style={inputStyle} value={reason} disabled={busy} onChange={e=>setReason(e.target.value)}/></Field>
      <Button disabled={busy||!validResult} onClick={()=>send("submit_production_rework",{target_operation:operation.id,recovered_quantity:rec,discarded_quantity:scrap,actual_rework_minutes:duration,rework_reason:reason.trim()},"تم إرسال النتيجة لمراجعة الجودة، ولم تتغير الكميات بعد.",true)}>إرسال نتيجة الإصلاح للجودة</Button>
    </div>}
    {editable&&pending&&<><Notice>نتيجة بانتظار الاعتماد: {pending.event_data?.recovered_quantity} صالحة، {pending.event_data?.discarded_quantity} غير قابلة للإصلاح، {pending.event_data?.actual_minutes} دقيقة.</Notice>{canReview&&<div className="production-inline-action"><Field label="مبرر قرار الجودة"><input style={inputStyle} value={reviewReason} disabled={busy} onChange={e=>setReviewReason(e.target.value)}/></Field><Button disabled={busy||!reviewReason.trim()} onClick={()=>send("review_production_rework",{target_submission:pending.id,approve:true,review_reason:reviewReason.trim()},"تم اعتماد نتيجة الإصلاح وتحديث الكميات.")}>اعتماد إصلاح الجودة</Button><Button tone="danger" disabled={busy||!reviewReason.trim()} onClick={()=>send("review_production_rework",{target_submission:pending.id,approve:false,review_reason:reviewReason.trim()},"تم رفض النتيجة، والوحدات ما زالت بانتظار الإصلاح.")}>رفض نتيجة الإصلاح</Button></div>}</>}
    {history.map(e=><div key={e.id} className="production-material-row"><strong>{reworkEventLabels[e.event_type]}</strong><span>{e.event_type==="rework_material_issued"?`الكمية: ${e.event_data?.quantity}`:`صالحة: ${e.event_data?.recovered_quantity??"—"} · غير قابلة للإصلاح: ${e.event_data?.discarded_quantity??"—"}`}</span><small>{e.reason}</small></div>)}
  </section>
}

function ProductionDailyLabor({orderId,sources,actualAmount,estimatedAmount,status,canLink,refreshKey,onRefresh}){
  const [options,setOptions]=useState([]);
  const [selectedShift,setSelectedShift]=useState("");
  const [hours,setHours]=useState("");
  const [unlinkShift,setUnlinkShift]=useState("");
  const [reason,setReason]=useState("");
  const [busy,setBusy]=useState(false);
  const [error,setError]=useState("");
  const [notice,setNotice]=useState("");
  const editable=canLink&&["released","in_progress"].includes(status);
  const selected=options.find(row=>row.shift_id===selectedShift);
  const h=Number(hours), validHours=Boolean(selected&&Number.isFinite(h)&&h>0&&h<=Number(selected.remaining_hours)&&Math.abs(h*100-Math.round(h*100))<0.000001);
  const allocationPreview=validHours?(h===Number(selected.remaining_hours)?Number(selected.remaining_amount):Math.min(Math.floor(Number(selected.amount)*h/Number(selected.total_hours)*100+1e-8)/100,Number(selected.remaining_amount))):0;
  useEffect(()=>{
    if(!editable){setOptions([]);return}
    let active=true;
    supabase.rpc("get_production_daily_labor_options",{target_order:orderId}).then(({data,error})=>{
      if(active){setOptions(error?[]:data||[]);if(error)setError(friendlyError(error))}
    }).catch(()=>{if(active)setError("تعذر تحميل استحقاقات العمالة اليومية.")});
    return()=>{active=false};
  },[orderId,editable,refreshKey]);
  async function apply(unlink=false){
    if(busy||(!unlink&&(!validHours||allocationPreview<=0)))return;
    setBusy(true);setError("");setNotice("");
    try{
      const {error}=await supabase.rpc(unlink?"unlink_production_daily_labor":"link_production_daily_labor",unlink?{target_order:orderId,target_shift:unlinkShift,reason:reason.trim()}:{target_order:orderId,target_shift:selectedShift,allocation_hours:h});
      if(error){setError(friendlyError(error));return}
      setSelectedShift("");setHours("");setUnlinkShift("");setReason("");
      setNotice(unlink?"تم فك الربط مع حفظ السبب.":"تم ربط الاستحقاق. لم يتم إنشاء قيد جديد حتى إتمام أمر الإنتاج.");
      await onRefresh();
    }catch{setError("تعذر التحقق من العملية. حدّث بيانات الأمر قبل المحاولة مرة أخرى.")}finally{setBusy(false)}
  }
  return <section className="production-detail-section" style={{margin:"12px 0"}}>
    <h3>العمالة اليومية الفعلية</h3>
    <HelpText>وزّع إجمالي استحقاق الشفت المعتمد والمرحل على أوامر المخزون حسب ساعات العمل الفعلية. تُحسب الحصة بنسبة الساعات من إجمالي الأجر، ويستوعب آخر تخصيص فرق التقريب. يعاد تصنيف المصروف عند إتمام الأمر، والدفع لا يضيف تكلفة جديدة.</HelpText>
    <div className="production-detail-summary"><span>تقدير العمالة <strong>{money(estimatedAmount||0)}</strong></span><span>العمالة الفعلية المرتبطة <strong>{actualAmount==null?"غير مرتبطة":money(actualAmount)}</strong></span></div>
    {actualAmount==null&&<HelpText>إذا لم يتم ربط استحقاق فعلي، يحتفظ الأمر بطريقة تحميل العمالة التقديرية الحالية.</HelpText>}
    {error&&<div role="alert"><Notice type="error">{error}</Notice></div>}{notice&&<div role="status"><Notice>{notice}</Notice></div>}
    {(sources||[]).map(row=><div key={row.shift_id} className="production-material-row"><strong>{row.worker_name} · {dateText(row.work_date)}</strong><span>{row.journal} — {money(row.amount)}{row.hours!=null?` · ${row.hours} من ${row.shift_hours} ساعة`:""}</span>{editable&&<Button disabled={busy} tone="ghost" onClick={()=>{setUnlinkShift(row.shift_id);setReason("");setError("")}}>فك الربط</Button>}</div>)}
    {editable&&unlinkShift&&<div className="production-inline-action"><Field label="سبب فك الربط"><input style={inputStyle} value={reason} onChange={e=>setReason(e.target.value)}/></Field><Button disabled={busy||!reason.trim()} tone="danger" onClick={()=>apply(true)}>تأكيد فك الربط</Button><Button tone="ghost" disabled={busy} onClick={()=>setUnlinkShift("")}>رجوع</Button></div>}
    {editable&&<div className="production-inline-action"><Field label="استحقاق عمالة يومية معتمد"><select style={inputStyle} value={selectedShift} onChange={e=>{setSelectedShift(e.target.value);setHours("");setError("")}}><option value="">اختر الشفت</option>{options.map(row=><option key={row.shift_id} value={row.shift_id}>{row.worker_name} · {dateText(row.work_date)} · {row.remaining_hours}/{row.total_hours} ساعة متبقية · {money(row.remaining_amount)} · {row.journal_number}</option>)}</select></Field>{selected&&<><Field label="ساعات العمل الفعلية لهذا الأمر"><input type="number" min="0.01" max={selected.remaining_hours} step="0.01" style={inputStyle} value={hours} disabled={busy} onChange={e=>setHours(e.target.value)}/></Field><HelpText>المتاح: {selected.remaining_hours} ساعة · {money(selected.remaining_amount)}. تكلفة التحميل المتوقعة: {validHours?money(allocationPreview):"—"}</HelpText>{hours&&!validHours&&<Notice type="error">أدخل عدد ساعات موجبًا لا يتجاوز المتاح، بمنزلتين عشريتين.</Notice>}</>}<Button disabled={busy||!validHours||allocationPreview<=0} onClick={()=>apply(false)}>ربط تكلفة العمالة</Button></div>}
    {editable&&!options.length&&<HelpText>لا توجد استحقاقات مؤهلة لها ساعات متاحة. اعتمد شفت عمالة يومية بدون مشروع، بتاريخ ضمن مدة الأمر وفي الشهر الحالي.</HelpText>}
  </section>
}

function ProductionOverhead({orderId,sources,actualAmount,estimatedAmount,status,canLink,refreshKey,onRefresh}){
  const [options,setOptions]=useState([]),[sourceId,setSourceId]=useState(""),[basis,setBasis]=useState("machine_hours"),[totalHours,setTotalHours]=useState(""),[hours,setHours]=useState(""),[note,setNote]=useState("");
  const [unlinkId,setUnlinkId]=useState(""),[reason,setReason]=useState(""),[busy,setBusy]=useState(false),[error,setError]=useState("");
  const editable=canLink&&["released","in_progress"].includes(status);
  const source=options.find(row=>row.expense_id===sourceId);
  useEffect(()=>{
    if(!editable){setOptions([]);return}
    let active=true;
    supabase.rpc("get_production_overhead_options",{target_order:orderId}).then(({data,error})=>{
      if(active){setOptions(error?[]:data||[]);if(error)setError(friendlyError(error))}
    }).catch(()=>{if(active)setError("تعذر تحميل مصادر التكاليف الصناعية.")});
    return()=>{active=false};
  },[orderId,editable,refreshKey]);
  function choose(id){
    const row=options.find(x=>x.expense_id===id);
    setSourceId(id);setBasis(row?.basis||"machine_hours");setTotalHours(row?.total_hours==null?"":String(row.total_hours));setHours("");setNote(row?.basis_note||"");setError("");
  }
  const remainingHours=Number(source?.remaining_hours??totalHours);
  const total=Number(totalHours),used=Number(hours);
  const amount=source&&total>0&&used>0&&used<=remainingHours&&used<=total?(used===remainingHours?Number(source.remaining_amount):Math.floor((Number(source.original_amount)*used/total+1e-10)*100)/100):null;
  async function apply(unlink=false){
    setError("");
    if(!unlink&&(!source||!Number.isFinite(total)||!Number.isFinite(used)||total<=0||used<=0||used>total||used>remainingHours||!note.trim()||amount==null||amount<=0))return setError("اختر مصدرًا واكتب إجمالي ساعات الاستخدام وساعات الأمر الصحيحة ومرجع التوزيع. لا تتجاوز الساعات المتبقية.");
    setBusy(true);
    try{
      const {error}=await supabase.rpc(unlink?"unlink_production_overhead":"link_production_overhead",unlink?{target_order:orderId,target_expense:unlinkId,reason:reason.trim()}:{target_order:orderId,target_expense:sourceId,allocation_basis:basis,pool_hours:total,order_hours:used,approval_note:note.trim()});
      if(error){setError(friendlyError(error));return}
      choose("");setUnlinkId("");setReason("");await onRefresh();
    }catch{setError("تعذر التحقق من العملية. حدّث الأمر قبل إعادة المحاولة.")}finally{setBusy(false)}
  }
  return <section className="production-detail-section" style={{margin:"12px 0"}}>
    <h3>التكاليف الصناعية المتغيرة الفعلية</h3>
    <HelpText>مصادر من حساب 6.15 فقط: مصروفات تصنيع متغيرة مرحلة بدون مشروع في شهر الإتمام. اعتمد إجمالي ساعات الاستخدام الموثقة للمصروف وساعات هذا الأمر. لا تشمل الإهلاك أو الإيجار أو المصروفات الثابتة. لا تُحمّل التقديرات مرة أخرى عند ربط مصروف فعلي.</HelpText>
    <div className="production-detail-summary"><span>تقدير التكاليف غير المباشرة <strong>{money(estimatedAmount||0)}</strong></span><span>المربوط فعليًا <strong>{actualAmount==null?"غير مرتبط":money(actualAmount)}</strong></span></div>
    {(sources||[]).map(row=><div key={row.expense_id} className="production-material-row"><strong>{row.journal} · {row.notes||"تكاليف صناعية متغيرة"}</strong><span>{money(row.amount)} · {row.hours} / {row.total_hours} ساعة {row.basis==="machine_hours"?"ماكينات":"عمالة"}</span><small>{row.basis_note}</small>{editable&&<Button tone="ghost" disabled={busy} onClick={()=>{setUnlinkId(row.expense_id);setReason("");setError("")}}>فك الربط</Button>}</div>)}
    {editable&&unlinkId&&<div className="production-inline-action"><Field label="سبب فك الربط"><input style={inputStyle} value={reason} onChange={e=>setReason(e.target.value)}/></Field><Button tone="danger" disabled={busy||!reason.trim()} onClick={()=>apply(true)}>تأكيد فك الربط</Button><Button tone="ghost" disabled={busy} onClick={()=>setUnlinkId("")}>رجوع</Button></div>}
    {editable&&<><div className="production-inline-action"><Field label="المصروف الصناعي المرحل"><select style={inputStyle} value={sourceId} onChange={e=>choose(e.target.value)}><option value="">اختر المصروف</option>{options.map(row=><option key={row.expense_id} value={row.expense_id}>{row.journal_number} · {row.notes||dateText(row.expense_date)} · متاح {money(row.remaining_amount)}</option>)}</select></Field></div>
      {source&&<><div className="production-detail-summary"><span>قيمة المصدر <strong>{money(source.original_amount)}</strong></span><span>المبلغ المتاح <strong>{money(source.remaining_amount)}</strong></span>{source.total_hours!=null&&<span>الساعات المتبقية <strong>{source.remaining_hours}</strong></span>}</div>
      <div className="production-inline-action"><Field label="أساس التوزيع"><select style={inputStyle} value={basis} disabled={source.total_hours!=null} onChange={e=>setBasis(e.target.value)}><option value="machine_hours">ساعات الماكينات</option><option value="labor_hours">ساعات العمالة</option></select></Field><Field label="إجمالي ساعات الاستخدام للمصروف"><input type="number" min="0.0001" step="0.0001" style={inputStyle} value={totalHours} readOnly={source.total_hours!=null} onChange={e=>setTotalHours(e.target.value)}/></Field><Field label="ساعات هذا الأمر"><input type="number" min="0.0001" step="0.0001" style={inputStyle} value={hours} onChange={e=>setHours(e.target.value)}/></Field><Field label="مرجع / مبرر أساس التوزيع"><input style={inputStyle} value={note} readOnly={source.total_hours!=null} onChange={e=>setNote(e.target.value)}/></Field></div>
      <div className="production-inline-action"><span>حصة الأمر المتوقعة: <strong>{amount==null?"—":money(amount)}</strong></span><Button disabled={busy||amount==null||amount<=0||!note.trim()} onClick={()=>apply(false)}>اعتماد وربط حصة التكلفة</Button></div></>}
      {!options.length&&<HelpText>لا توجد مصروفات مؤهلة متبقية. سجل مصروفًا صناعيًا متغيرًا في حساب 6.15 دون مشروع، في الشهر الحالي.</HelpText>}</>}
    {error&&<div role="alert"><Notice type="error">{error}</Notice></div>}
  </section>
}

function ProductionCostSheet({orderId,refreshKey,canApproveLoss,canLinkLabor,onRefresh}){
  const [state,setState]=useState({orderId:null,loading:true,data:null,error:""});
  const [policy,setPolicy]=useState("");
  const [savingPolicy,setSavingPolicy]=useState(false);
  const [policyError,setPolicyError]=useState("");
  useEffect(()=>{
    let active=true;
    setState({orderId,loading:true,data:null,error:""});
    supabase.rpc("get_production_cost_sheet",{target_order:orderId}).then(({data,error})=>{
      if(active){setState({orderId,loading:false,data:error?null:data,error:error?friendlyError(error):""});setPolicy(data?.normal_loss_policy==null?"":String(data.normal_loss_policy))}
    }).catch(()=>{if(active)setState({orderId,loading:false,data:null,error:"تعذر تحميل بطاقة التكلفة."})});
    return ()=>{active=false};
  },[orderId,refreshKey]);
  if(state.orderId!==orderId||state.loading)return <Notice>جاري تحميل بطاقة التكلفة...</Notice>;
  if(state.error)return <Notice type="error">{state.error}</Notice>;
  const d=state.data;if(!d)return null;
  const fmt=value=>value===null||value===undefined?"—":money(value);
  const delta=(value,baseline)=>value==null||baseline==null?null:Number(value)-Number(baseline);
  const policyApproved=d.normal_loss_policy!==null&&d.normal_loss_policy!==undefined;
  const policyUnchanged=policyApproved&&policy.trim()!==""&&Number(policy)===Number(d.normal_loss_policy);
  const loss=d.loss_details;
  const fullCost=d.loaded_total==null?null:Number(d.loaded_total)+Number(loss?.abnormal_cost??0);
  const planUnit=d.planned?.quantity>0?Number(d.planned.total)/Number(d.planned.quantity):null;
  const rows=[
    ["الخامات المباشرة",d.planned?.materials,d.material_actual,delta(d.material_actual,d.planned?.materials)],
    ["العمالة المحملة",d.planned?.labor,d.gl?.labor_absorbed??(d.status==="completed"&&Number(d.labor_estimated_current)===0?0:null),d.actual_labor_linked==null?null:delta(d.actual_labor_linked,d.planned?.labor)],
    ["التكاليف غير المباشرة المحملة",d.planned?.overhead,d.gl?.overhead_absorbed??(d.status==="completed"&&Number(d.overhead_estimated_current)===0?0:null),d.actual_overhead_linked==null?null:delta(d.actual_overhead_linked,d.planned?.overhead)],
    ["خسائر الهالك غير الطبيعي",null,loss?.abnormal_cost,null],
    ["إجمالي تكلفة الإنتاج",d.planned?.total,fullCost,d.loaded_variance],
    ["المحمل على المنتج التام",null,d.loaded_total,null]
  ];
  return <section className="production-detail-section">
    <h3>بطاقة تكلفة أمر الإنتاج</h3>
    <HelpText>{d.baseline_source==="release_audit"?"التقديرات محفوظة من سجل إصدار الأمر.":d.baseline_source==="provisional"?"تقديرات أولية قبل إصدار الأمر.":"لا توجد تقديرات تاريخية موثقة لهذا الأمر."} العمالة اليومية والتكاليف الصناعية المتغيرة المرتبطة من القيود الفعلية؛ البنود غير المرتبطة تحتفظ بالتقديرات الحالية.</HelpText>
    {!d.project_mode&&<div style={{margin:"8px 0"}}>
      <strong>سياسة هالك المنتج التام (مستقلة عن هالك الخامات)</strong>
      <div role="status" style={{margin:"8px 0",fontWeight:700,color:policyApproved?"var(--color-success, #15803d)":"var(--color-text)"}}>{policyApproved?`تم اعتماد نسبة الهالك ${Number(d.normal_loss_policy)}% بنجاح.${["draft","planned"].includes(d.status)?" يمكنك الآن إصدار الأمر بعد تخطيطه.":""}`:"لم يتم اعتماد النسبة بعد."}</div>
      {canApproveLoss&&["draft","planned"].includes(d.status)?<div className="production-inline-action">
        <label>النسبة الطبيعية المسموح بها % <input type="number" min="0" max="99.9999" step="0.0001" style={inputStyle} value={policy} onChange={e=>setPolicy(e.target.value)}/></label>
        <Button disabled={savingPolicy||policy.trim()===""||policyUnchanged} onClick={async()=>{
          const n=Number(policy);if(!Number.isFinite(n)||n<0||n>=100){setPolicyError("أدخل نسبة صحيحة من صفر إلى أقل من 100.");return}
          setSavingPolicy(true);setPolicyError("");
          try{const {error}=await supabase.rpc("set_production_normal_loss_policy",{target_order:orderId,normal_pct:n});if(error)setPolicyError(friendlyError(error));else await onRefresh()}catch{setPolicyError("تعذر حفظ السياسة.")}finally{setSavingPolicy(false)}
        }}>{savingPolicy?"جاري الاعتماد...":policyUnchanged?"معتمدة بالفعل":policyApproved?"تعديل واعتماد النسبة":"اعتماد نسبة الهالك"}</Button>
      </div>:null}
      {policyError&&<Notice type="error">{policyError}</Notice>}
      <HelpText>اعتمد النسبة قبل إصدار الأمر؛ لا يمكن تغييرها بعد الإصدار. عند وجود وحدات مرفوضة دون سياسة معتمدة لا يمكن إتمام أمر المخزون. يتم تقريب السماح إلى أسفل للوحدات الصحيحة.</HelpText>
    </div>}
    {d.project_mode&&<HelpText>معالجة الهالك الجديدة لا تشمل أوامر المشروعات بعد.</HelpText>}
    {!d.project_mode&&<ProductionDailyLabor orderId={orderId} sources={d.labor_sources} actualAmount={d.labor_sources?.length?Number(d.actual_labor_linked||0)-Number(d.monthly_labor_linked||0):null} estimatedAmount={d.labor_estimated_current} status={d.status} canLink={canLinkLabor} refreshKey={refreshKey} onRefresh={onRefresh}/> }
    {!d.project_mode&&canLinkLabor&&<PayrollPeriodCost orderId={orderId} canSubmit={["released","in_progress"].includes(d.status)} onRefresh={onRefresh}/>}
    {!d.project_mode&&<ProductionOverhead orderId={orderId} sources={d.overhead_sources} actualAmount={d.actual_overhead_linked} estimatedAmount={d.overhead_estimated_current} status={d.status} canLink={canLinkLabor} refreshKey={refreshKey} onRefresh={onRefresh}/>}
    <div style={{overflowX:"auto"}}><table style={{width:"100%",textAlign:"start",fontSize:13}}><thead><tr><th>العنصر</th><th>المخطط</th><th>الفعلي / المحمل</th><th>الفرق</th></tr></thead><tbody>{rows.map(([name,plan,actual,variance])=><tr key={name}><td style={{padding:"8px 4px"}}>{name}</td><td>{fmt(plan)}</td><td>{fmt(actual)}</td><td>{fmt(variance)}</td></tr>)}</tbody></table></div>
    <div className="production-detail-summary">
      <span>الكمية المقبولة <strong>{d.output_quantity}</strong></span>
      <span>تكلفة الوحدة من الاستلام <strong>{fmt(d.output_unit_cost)}</strong></span>
      <span>تكلفة الوحدة المخططة <strong>{fmt(planUnit)}</strong></span>
      <span>انحراف تكلفة الوحدة <strong>{fmt(delta(d.output_unit_cost,planUnit))}</strong></span>
      {d.status==="completed"&&<span>انحراف الكمية <strong>{d.planned?Number(d.output_quantity)-Number(d.planned.quantity):"—"}</strong></span>}
      {loss&&<><span>هالك طبيعي <strong>{loss.normal_quantity}</strong></span><span>هالك غير طبيعي <strong>{loss.abnormal_quantity}</strong></span><span>مصروف الهالك من الأستاذ <strong>{fmt(d.gl?.abnormal_loss??(Number(loss.abnormal_cost)===0?0:null))}</strong></span></>}
      <span>رصيد WIP من القيود <strong>{fmt(d.gl?.net_wip)}</strong></span>
      <span>قيمة المنتج التام بالأستاذ <strong>{fmt(d.gl?.fg)}</strong></span>
    </div>
    {d.status==="completed"&&!loss&&<HelpText>لم تطبق سياسة فصل الهالك الجديدة على هذا الأمر.</HelpText>}
    {d.status!=="completed"&&<HelpText>تكلفة الخامات حتى الآن؛ الانحراف الإجمالي لا يُحسب قبل الإتمام.</HelpText>}
    {d.status==="completed"&&(!d.gl?.journal_count||d.gl?.fg==null)&&<Notice>لا يوجد ترحيل مكتمل مرتبط بهذا الأمر في السجل المتاح.</Notice>}
    <details><summary>مصادر التكلفة والقيود ({d.gl?.journal_count??0})</summary>
      {(d.material_issues||[]).map((m,i)=><div key={"issue"+i}>{m.movement} — {m.item} — {m.quantity} × {fmt(m.unit_cost)} = {fmt(m.value)}</div>)}
      {(d.receipts||[]).map((m,i)=><div key={"receipt"+i}>استلام: {m.movement} — {m.quantity} — {fmt(m.value)}</div>)}
      {(d.gl?.journals||[]).map((j,i)=><div key={"gl"+i}>{j.number}</div>)}
    </details>
  </section>;
}

function Progress({label,value}){
  return <div className="production-progress"><span>{label}</span><strong>{value}%</strong><div><i style={{width:`${value}%`}}/></div></div>;
}

export function ProductionWorkspace({data,profileRole,canViewFinancials=true}){
  const[workspace,setWorkspace]=useState(emptyWorkspace);
  const[inventory,setInventory]=useState({warehouses:[]});
  const[form,setForm]=useState({product:"",project:"",warehouse:"",qty:"",waste:"0",date:new Date().toISOString().slice(0,10)});
  const[creating,setCreating]=useState(false);
  const[selectedId,setSelectedId]=useState("");
  const[issueQty,setIssueQty]=useState({});
  const[assignments,setAssignments]=useState({});
  const[finishing,setFinishing]=useState(null);
  const[finishForm,setFinishForm]=useState(finishBlank);
  const[finishError,setFinishError]=useState("");
  const[search,setSearch]=useState("");
  const[error,setError]=useState("");
  const[ok,setOk]=useState("");
  const[busy,setBusy]=useState("");
  const[loading,setLoading]=useState(true);
  const[cancelAction,setCancelAction]=useState(null);
  const[operationAction,setOperationAction]=useState(null);

  async function load(){
    setLoading(true);setError("");
    const[p,i]=await Promise.all([supabase.rpc("get_production_workspace"),supabase.rpc("get_inventory_workspace")]);
    if(p.error)setError(friendlyError(p.error));else setWorkspace({...emptyWorkspace,...(p.data||{})});
    if(!i.error)setInventory(i.data||{warehouses:[]});
    setLoading(false);
  }
  useEffect(()=>{void load()},[]);

  async function call(key,name,args,success,onError=setError){
    setBusy(key);setError("");setOk("");
    let response;
    try{response=await supabase.rpc(name,args)}catch{onError("تعذر الاتصال أثناء العملية. حدّث البيانات للتحقق من النتيجة قبل إعادة المحاولة.");setBusy("");return false}
    const{data:result,error:callError}=response;
    if(callError){onError(friendlyError(callError));setBusy("");return false}
    setOk(success);await load();setBusy("");return result||true;
  }

  async function create(){
    if(!form.product)return setError("اختر المنتج.");
    const quantity=Number(form.qty);
    const waste=Number(form.waste);
    if(!Number.isFinite(quantity)||quantity<=0)return setError("أدخل كمية إنتاج رقمية أكبر من صفر.");
    if(!Number.isFinite(waste))return setError("أدخل نسبة هالك رقمية صحيحة.");
    if(waste<0)return setError("نسبة الهالك لا يمكن أن تكون سالبة.");
    const result=await call("create","create_production_order_secure",{
      target_product:form.product,target_quantity:quantity,
      target_waste_percentage:waste,target_project:form.project||null,
      target_warehouse:form.warehouse||null,target_order_date:form.date,target_note:null
    },"تم إنشاء أمر الإنتاج كمسودة مع متطلبات خاماته وخطوة تشغيله.");
    if(result){setCreating(false);setForm(current=>({...current,product:"",project:"",warehouse:"",qty:"",waste:"0"}))}
  }

  async function issueMaterial(requirement){
    const remaining=Math.max(0,Number(requirement.required_quantity)-Number(requirement.issued_quantity));
    const quantity=Number(issueQty[requirement.id]??remaining);
    if(!Number.isFinite(quantity)||quantity<=0)return setError("أدخل كمية صرف أكبر من صفر.");
    if(quantity>remaining)return setError(`الكمية المدخلة أكبر من المتبقي (${remaining} ${requirement.inventory_item_unit||""}).`);
    const result=await call(requirement.id,"issue_production_material",{
      target_requirement:requirement.id,issue_quantity:quantity,
      issue_description:`صرف دفعة خامات ${requirement.inventory_item_name||""}`.trim()
    },"تم صرف الدفعة وتحديث المصروف والمتبقي مع حفظ حركتها.");
    if(result)setIssueQty(current=>({...current,[requirement.id]:""}));
  }

  async function assignOperation(operation){
    const employeeId=assignments[operation.id]??operation.assigned_employee_id??"";
    if(!employeeId)return setError("اختر الموظف المسؤول عن خطوة التشغيل.");
    await call(operation.id,"assign_production_operation",{
      target_operation:operation.id,target_employee:employeeId
    },"تم إسناد خطوة التشغيل وتسجيل الحدث.");
  }

  async function readyOperation(operation){
    await call(operation.id,"update_production_operation_status",{
      target_operation:operation.id,target_status:"ready",actual_minutes:null,operation_note:null
    },"الخطوة جاهزة للبدء.");
  }

  async function operationEvent(operation,event,reason=null){
    return await call(operation.id,"record_production_operation_event",{
      target_operation:operation.id,target_event:event,event_reason:reason,
      good_quantity:null,bad_quantity:null,rework_qty:null
    },{
      start:"بدأ تنفيذ الخطوة.",pause:"تم إيقاف الخطوة مؤقتًا وتسجيل السبب.",
      resume:"تم استئناف الخطوة."
    }[event]);
  }

  async function pauseOperation(operation){
    setError("");setOk("");setOperationAction({type:"pause",operation,reason:""});
  }

  function openFinish(operation,order){
    setError("");setOk("");setFinishError("");setFinishing(operation);
    setFinishForm({accepted:String(order.qty||""),rejected:"0",rework:"0",reason:""});
  }

  async function finishOperation(){
    const accepted=Number(finishForm.accepted),rejected=Number(finishForm.rejected),rework=Number(finishForm.rework);
    setFinishError("");
    if([finishForm.accepted,finishForm.rejected,finishForm.rework].some(value=>String(value).trim()==="")||[accepted,rejected,rework].some(value=>!Number.isFinite(value)||value<0))return setFinishError("أدخل كميات صحيحة غير سالبة.");
    if(selected&&Math.abs(accepted+rejected-Number(selected.qty))>0.0000001)return setFinishError("مجموع الكمية المقبولة والمرفوضة يجب أن يساوي كمية أمر الإنتاج.");
    if(rework>rejected)return setFinishError("كمية إعادة التشغيل لا يمكن أن تتجاوز الكمية المرفوضة.");
    if(rework>0&&!selected?.project_id&&opsFor(selected.id).some(op=>op.sequence_no>finishing.sequence_no&&op.status!=="skipped"))return setFinishError("إعادة التشغيل متاحة حاليًا في الخطوة النهائية لأمر المخزون فقط.");
    if((rejected>0||rework>0)&&!finishForm.reason.trim())return setFinishError("سبب الرفض أو إعادة التشغيل مطلوب. اكتب السبب في الخانة أدناه.");
    const result=await call(finishing.id,"record_production_operation_event",{
      target_operation:finishing.id,target_event:"complete",
      event_reason:finishForm.reason.trim()||null,good_quantity:accepted,
      bad_quantity:rejected,rework_qty:rework
    },"اكتملت الخطوة وأُرسلت لمراجعة الجودة.",setFinishError);
    if(result){setFinishing(null);setFinishForm(finishBlank);setFinishError("")}
  }

  async function reviewQuality(operation,approve){
    if(!approve){
      setError("");setOk("");setOperationAction({type:"quality",operation,reason:""});
      return;
    }
    await call(operation.id,"review_production_operation_quality",{
      target_operation:operation.id,approve,review_reason:null
    },"تم اعتماد جودة خطوة التشغيل.");
  }

  async function skipOperation(operation){
    setError("");setOk("");setOperationAction({type:"skip",operation,reason:""});
  }

  async function confirmOperationAction(){
    if(!operationAction?.reason.trim())return;
    const{type,operation,reason}=operationAction;
    let result;
    if(type==="pause")result=await operationEvent(operation,"pause",reason.trim());
    else if(type==="quality")result=await call(operation.id,"review_production_operation_quality",{target_operation:operation.id,approve:false,review_reason:reason.trim()},"تم رفض الجودة مع حفظ السبب.");
    else result=await call(operation.id,"update_production_operation_status",{target_operation:operation.id,target_status:"skipped",actual_minutes:null,operation_note:reason.trim()},"تم تجاوز الخطوة بقرار إداري موثق.");
    if(result!==false)setOperationAction(null);
  }

  async function confirmCancelOrder(){
    const{order,reason}=cancelAction;
    setCancelAction(current=>({...current,busy:true,error:""}));setError("");setOk("");
    const result=await runCriticalMutation({scope:"production:cancel",mutate:()=>supabase.rpc("cancel_production_order",{target_order:order.id,reason:reason.trim()}),verify:async()=>{
      const verification=await supabase.rpc("get_production_workspace");
      if(verification.error)return verification;
      return (verification.data?.orders||[]).some(row=>row.id===order.id&&row.status==="cancelled");
    },refetch:load});
    if(result.error)return setCancelAction(current=>({...current,busy:false,error:result.mutationSaved?"وصل أمر الإلغاء للخادم، لكن تعذر التحقق. حدّث الشاشة قبل إعادة المحاولة.":friendlyError(result.error)}));
    setCancelAction(null);setSelectedId("");setOk(result.refreshError?"تم إلغاء الأمر وعكس الحركات، لكن تعذر تحديث الشاشة. حدّث الصفحة دون إعادة الإلغاء.":"تم إلغاء الأمر وعكس الحركات المؤهلة مع حفظ التاريخ.");
  }

  const reqFor=id=>workspace.requirements.filter(row=>row.production_order_id===id);
  const opsFor=id=>workspace.operations.filter(row=>row.production_order_id===id);
  const eventsFor=id=>workspace.events.filter(row=>row.operation_id===id);
  const metrics=order=>{
    const requirements=reqFor(order.id),operations=opsFor(order.id);
    const required=requirements.reduce((sum,row)=>sum+Number(row.required_quantity||0),0);
    const issued=requirements.reduce((sum,row)=>sum+Number(row.issued_quantity||0),0);
    const completed=operations.filter(row=>["completed","skipped"].includes(row.status)).length;
    const qualityPending=operations.filter(row=>row.status==="completed"&&row.quality_status!=="approved").length;
    return{
      requirements,operations,materialProgress:ratio(issued,required),
      operationProgress:ratio(completed,operations.length),
      materialsComplete:requirements.length>0&&requirements.every(row=>Number(row.issued_quantity)>=Number(row.required_quantity)),
      operationsComplete:operations.every(row=>["completed","skipped"].includes(row.status)),
      qualityComplete:operations.filter(row=>row.status==="completed").every(row=>row.quality_status==="approved"),
      reworkComplete:Boolean(order.project_id)||operations.every(row=>Number(row.rework_quantity||0)===0),
      qualityPending
    };
  };
  const nextAction=(order,m)=>{
    if(order.status==="draft")return"تخطيط الأمر";
    if(order.status==="planned")return"إصدار الأمر";
    if(!m.materialsComplete)return"استكمال صرف الخامات";
    if(!m.operationsComplete)return"استكمال خطوات التشغيل";
    if(!m.qualityComplete)return"مراجعة الجودة";
    if(!m.reworkComplete)return"استكمال إعادة التشغيل";
    if(order.status==="in_progress")return"إكمال أمر الإنتاج";
    return"مراجعة السجل";
  };
  const matches=order=>`${orderReference(order)} ${order.product_name||""} ${order.project_name||""} ${STATUS[order.status]||order.status}`.toLowerCase().includes(search.trim().toLowerCase());
  const activeOrders=useMemo(()=>workspace.orders.filter(order=>ACTIVE_ORDER.has(order.status)&&matches(order)),[workspace.orders,search]);
  const historicalOrders=useMemo(()=>workspace.orders.filter(order=>!ACTIVE_ORDER.has(order.status)&&matches(order)),[workspace.orders,search]);
  const selected=workspace.orders.find(order=>order.id===selectedId)||null;
  const selectedMetrics=selected?metrics(selected):null;
  const runningOperations=workspace.operations.filter(operation=>operation.status==="in_progress"&&!operation.paused_at).length;
  const pendingQuality=workspace.operations.filter(operation=>operation.quality_status==="awaiting_review").length;
  const shortageOrders=workspace.orders.filter(order=>ACTIVE_ORDER.has(order.status)&&!metrics(order).materialsComplete).length;

  const orderCard=order=>{
    const m=metrics(order);
    return <article className="production-order-card" key={order.id}>
      <div className="production-order-identity">
        <strong>{order.product_name||"منتج غير مسمى"}</strong>
        <small>{orderReference(order)} · {order.project_name||"بدون مشروع"}</small>
      </div>
      <StatusBadge label={STATUS[order.status]||order.status} tone={order.status==="cancelled"?"danger":order.status==="completed"?"success":"info"}/>
      <div className="production-card-progress">
        <Progress label="الخامات" value={m.materialProgress}/>
        <Progress label="التشغيل" value={m.operationProgress}/>
      </div>
      <div className="production-next"><span>الخطوة التالية</span><strong>{nextAction(order,m)}</strong></div>
      <Button tone="ghost" onClick={()=>setSelectedId(order.id)}>فتح التفاصيل</Button>
    </article>;
  };

  return <div className="production-workspace">
    <PageHeader eyebrow="المصنع والتنفيذ" title="أوامر الإنتاج" description="تابع أمرًا واحدًا من التخطيط إلى صرف الخامات والتنفيذ والجودة والإكمال، مع إبقاء التاريخ على الطلب."/>
    <PrimaryActionBar primaryAction={workspace.capabilities.create?<Button onClick={()=>setCreating(value=>!value)}>+ أمر إنتاج جديد</Button>:null}>
      <span>الأوامر النشطة أولًا، والمكتملة والملغاة محفوظة في السجل.</span>
    </PrimaryActionBar>

    {!selectedId&&!finishing&&!creating&&!operationAction&&!cancelAction&&error&&<Notice type="error">{error}</Notice>}{!selectedId&&!finishing&&ok&&<Notice>{ok}</Notice>}
    <KpiGrid>
      <KpiCard label="أوامر نشطة" value={activeOrders.length}/>
      <KpiCard label="عمليات تعمل الآن" value={runningOperations}/>
      <KpiCard label="أوامر تحتاج خامات" value={shortageOrders}/>
      <KpiCard label="بانتظار الجودة" value={pendingQuality}/>
    </KpiGrid>

    {creating&&workspace.capabilities.create&&<section className="production-create">
      <h3>مسودة أمر إنتاج جديد</h3>
      {error&&<div role="alert"><Notice type="error">{error}</Notice></div>}
      <HelpText title="قبل الإنشاء">اربط المنتج بتركيبة خامات نشطة واختر المخزن. الإنشاء لا يصرف مخزونًا حتى إصدار الأمر وتسجيل كل دفعة.</HelpText>
      <div className="production-form-grid">
        <Field label="المنتج"><select style={inputStyle} value={form.product} onChange={event=>setForm({...form,product:event.target.value})}><option value="">اختر</option>{(data.products||[]).filter(row=>!row.archived_at).map(row=><option key={row.id} value={row.id}>{row.name}</option>)}</select></Field>
        <Field label="المشروع"><select style={inputStyle} value={form.project} onChange={event=>setForm({...form,project:event.target.value})}><option value="">اختر</option>{(data.projects||[]).filter(row=>row.lifecycle==="active").map(row=><option key={row.id} value={row.id}>{row.project_code} · {row.project_name}</option>)}</select></Field>
        <Field label="المخزن"><select style={inputStyle} value={form.warehouse} onChange={event=>setForm({...form,warehouse:event.target.value})}><option value="">اختر</option>{(inventory.warehouses||[]).map(row=><option key={row.id} value={row.id}>{row.name}</option>)}</select></Field>
        <Field label="الكمية"><input type="number" min="0" style={inputStyle} value={form.qty} onChange={event=>setForm({...form,qty:event.target.value})}/></Field>
        <Field label="الهالك %"><input type="number" min="0" style={inputStyle} value={form.waste} onChange={event=>setForm({...form,waste:event.target.value})}/></Field>
        <Field label="التاريخ"><input type="date" style={inputStyle} value={form.date} onChange={event=>setForm({...form,date:event.target.value})}/></Field>
        <Button disabled={busy==="create"} onClick={create}>حفظ المسودة</Button>
      </div>
    </section>}

    <SearchFilterBar value={search} onChange={event=>setSearch(event.target.value)} placeholder="ابحث برقم الأمر أو المنتج أو المشروع أو الحالة"/>
    {loading?<Notice>جاري تحميل أوامر الإنتاج...</Notice>:<>
      <section>
        <h3>الأوامر النشطة ({activeOrders.length})</h3>
        <div className="production-order-list">{activeOrders.map(orderCard)}{!activeOrders.length&&<Notice>لا توجد أوامر إنتاج نشطة مطابقة.</Notice>}</div>
      </section>
      <ArchiveSection title="سجل الأوامر المكتملة والملغاة" count={historicalOrders.length}>
        <div className="production-order-list">{historicalOrders.map(orderCard)}</div>
      </ArchiveSection>
    </>}

    <DetailsDrawer open={Boolean(selected)&&!finishing} title={selected?`${selected.product_name||"أمر إنتاج"} · ${orderReference(selected)}`:""} description={selected?`${selected.project_name||"بدون مشروع"} · ${STATUS[selected.status]||selected.status}`:""} onClose={()=>{setSelectedId("");setFinishing(null)}} className="production-details-drawer">
      {selected&&selectedMetrics&&<>
        {!operationAction&&!cancelAction&&(error||ok)&&<div role={error?"alert":"status"} style={{position:"sticky",top:0,zIndex:2,background:"var(--color-surface)"}}><Notice type={error?"error":"info"}>{error||ok}</Notice></div>}
        <div className="production-detail-summary">
          <Progress label="تقدم الخامات" value={selectedMetrics.materialProgress}/>
          <Progress label="تقدم التشغيل" value={selectedMetrics.operationProgress}/>
          <span>الكمية <strong>{selected.qty}</strong></span>
          <span>التاريخ <strong>{dateText(selected.order_date)}</strong></span>
        </div>
        {canViewFinancials&&workspace.capabilities.view_financials&&<ProductionCostSheet key={selected.id} orderId={selected.id} refreshKey={workspace} canApproveLoss={["owner","manager"].includes(profileRole)&&workspace.capabilities.release} canLinkLabor={["owner","manager"].includes(profileRole)&&workspace.capabilities.complete} onRefresh={load}/>}
        <div className="production-order-actions">
          {workspace.capabilities.plan&&["draft","planned"].includes(selected.status)&&<Button disabled={Boolean(busy)} onClick={()=>call(selected.id,"plan_production_order",{target_order:selected.id,start_date:new Date().toISOString().slice(0,10),end_date:null},"تم تخطيط الأمر.")}>تخطيط</Button>}
          {workspace.capabilities.release&&selected.status==="planned"&&<Button disabled={Boolean(busy)} onClick={()=>call(selected.id,"release_production_order",{target_order:selected.id},"تم إصدار الأمر للتنفيذ.")}>إصدار</Button>}
          {workspace.capabilities.complete&&selected.status==="in_progress"&&<Button disabled={Boolean(busy)||!selectedMetrics.materialsComplete||!selectedMetrics.operationsComplete||!selectedMetrics.qualityComplete||!selectedMetrics.reworkComplete} onClick={()=>call(selected.id,"complete_production_order",{target_order:selected.id},"تم إكمال أمر الإنتاج.")}>إكمال الأمر</Button>}
          {workspace.capabilities.cancel&&!["completed","cancelled"].includes(selected.status)&&<Button tone="danger" disabled={Boolean(busy)} onClick={()=>setCancelAction({order:selected,reason:"",busy:false,error:""})}>إلغاء وعكس</Button>}
        </div>
        {selected.status==="in_progress"&&(!selectedMetrics.materialsComplete||!selectedMetrics.operationsComplete||!selectedMetrics.qualityComplete||!selectedMetrics.reworkComplete)&&<Notice type="error">لا يمكن إكمال الأمر الآن: {!selectedMetrics.materialsComplete?"استكمل صرف كل الخامات. ":""}{!selectedMetrics.operationsComplete?"استكمل خطوات التشغيل. ":""}{!selectedMetrics.qualityComplete?"اعتمد مراجعات الجودة المعلقة. ":""}{!selectedMetrics.reworkComplete?"استكمل الإصلاح واعتمد نتيجته.":""}</Notice>}

        <section className="production-detail-section">
          <h3>الخامات المطلوبة</h3>
          {selectedMetrics.requirements.map(requirement=>{
            const required=Number(requirement.required_quantity||0),issued=Number(requirement.issued_quantity||0),remaining=Math.max(0,required-issued);
            return <div className="production-material-row" key={requirement.id}>
              <div><strong>{requirement.inventory_item_name}</strong><small>{requirement.warehouse_name}</small></div>
              <div className="production-quantity-triplet"><span>المطلوب <strong>{required}</strong></span><span>المصروف <strong>{issued}</strong></span><span>المتبقي <strong>{remaining}</strong></span></div>
              {workspace.capabilities.issue&&["released","in_progress"].includes(selected.status)&&remaining>0&&<div className="production-inline-action">
                <Field label={`صرف الآن (${requirement.inventory_item_unit||"وحدة"})`}><input type="number" min="0.0001" max={remaining} step="any" style={inputStyle} value={issueQty[requirement.id]??""} placeholder={String(remaining)} onChange={event=>setIssueQty(current=>({...current,[requirement.id]:event.target.value}))}/></Field>
                <Button disabled={busy===requirement.id} onClick={()=>issueMaterial(requirement)}>تسجيل الدفعة</Button>
              </div>}
            </div>;
          })}
          {!selectedMetrics.requirements.length&&<Notice type="error">لا توجد متطلبات خامات. راجع تركيبة المنتج قبل الإصدار.</Notice>}
        </section>

        <section className="production-detail-section">
          <h3>خطوات التشغيل والجودة</h3>
          {selectedMetrics.operations.map(operation=>{
            const assigned=assignments[operation.id]??operation.assigned_employee_id??"";
            const paused=Boolean(operation.paused_at);
            return <article className="production-operation" key={operation.id}>
              <div className="production-operation-heading">
                <div><strong>{operation.sequence_no}. {operation.name}</strong><small>{operation.assigned_employee_name||"لم يُسند لموظف"}</small></div>
                <span><StatusBadge label={STATUS[operation.status]||operation.status}/><StatusBadge label={QUALITY[operation.quality_status]||operation.quality_status}/></span>
              </div>
              {workspace.capabilities.assign&&!["completed","skipped"].includes(operation.status)&&<div className="production-inline-action">
                <Field label="الموظف المسؤول"><select style={inputStyle} value={assigned} onChange={event=>setAssignments({...assignments,[operation.id]:event.target.value})}><option value="">اختر</option>{workspace.employees.map(employee=><option key={employee.id} value={employee.id}>{employee.full_name}{employee.job_title?` · ${employee.job_title}`:""}</option>)}</select></Field>
                <Button tone="ghost" disabled={busy===operation.id||!assigned} onClick={()=>assignOperation(operation)}>حفظ الإسناد</Button>
              </div>}
              <div className="production-operation-actions">
                {workspace.capabilities.operate&&operation.status==="pending"&&<Button disabled={busy===operation.id} onClick={()=>readyOperation(operation)}>تجهيز</Button>}
                {workspace.capabilities.operate&&operation.status==="ready"&&<Button disabled={busy===operation.id||!operation.assigned_employee_id} onClick={()=>operationEvent(operation,"start")}>بدء</Button>}
                {workspace.capabilities.operate&&operation.status==="in_progress"&&!paused&&<><Button tone="ghost" disabled={busy===operation.id} onClick={()=>pauseOperation(operation)}>إيقاف مؤقت</Button><Button disabled={busy===operation.id} onClick={()=>openFinish(operation,selected)}>إنهاء وتسجيل الكميات</Button></>}
                {workspace.capabilities.operate&&operation.status==="in_progress"&&paused&&<Button disabled={busy===operation.id} onClick={()=>operationEvent(operation,"resume")}>استئناف</Button>}
                {workspace.capabilities.assign&&!["completed","skipped"].includes(operation.status)&&<Button tone="danger" disabled={busy===operation.id} onClick={()=>skipOperation(operation)}>تجاوز بسبب</Button>}
                {workspace.capabilities.quality&&operation.status==="completed"&&operation.quality_status==="awaiting_review"&&<><Button disabled={busy===operation.id} onClick={()=>reviewQuality(operation,true)}>اعتماد الجودة</Button><Button tone="danger" disabled={busy===operation.id} onClick={()=>reviewQuality(operation,false)}>رفض الجودة</Button></>}
              </div>
              {!selected.project_id&&!selectedMetrics.operations.some(op=>op.sequence_no>operation.sequence_no&&op.status!=="skipped")&&<ProductionRework key={operation.id} order={selected} operation={operation} requirements={selectedMetrics.requirements} events={eventsFor(operation.id)} canOperate={workspace.capabilities.operate} canReview={workspace.capabilities.quality&&workspace.capabilities.complete} canIssue={workspace.capabilities.quality&&workspace.capabilities.issue} onRefresh={load}/>}
              <details className="production-timeline"><summary>السجل ({eventsFor(operation.id).length})</summary>{eventsFor(operation.id).map(event=><div key={event.id}><strong>{reworkEventLabels[event.event_type]||event.event_type}</strong><span>{dateText(event.occurred_at)}{event.reason?` · ${event.reason}`:""}</span></div>)}</details>
            </article>;
          })}
        </section>
      </>}
    </DetailsDrawer>

    <ConfirmDialog open={Boolean(cancelAction)} title={cancelAction?`إلغاء ${orderReference(cancelAction.order)}`:"إلغاء أمر الإنتاج"} description="ستُعكس حركات صرف المخزون المؤهلة دون حذف التاريخ. العملية محمية من التطبيق المكرر." confirmLabel="إلغاء وعكس الحركات" danger reasonRequired reason={cancelAction?.reason||""} busy={cancelAction?.busy} error={cancelAction?.error} onReasonChange={reason=>setCancelAction(current=>({...current,reason,error:""}))} onConfirm={confirmCancelOrder} onCancel={()=>setCancelAction(null)}/>
    <ConfirmDialog open={Boolean(operationAction)} title={operationAction?.type==="pause"?"إيقاف خطوة التشغيل مؤقتًا":operationAction?.type==="quality"?"رفض مراجعة الجودة":"تجاوز خطوة التشغيل"} description={operationAction?.type==="pause"?"سيتوقف عداد تنفيذ الخطوة ويُحفظ السبب في سجلها.":operationAction?.type==="quality"?"اكتب ما يجب تصحيحه قبل إعادة المراجعة.":"سيبقى قرار التجاوز وسببه محفوظين في سجل التدقيق."} confirmLabel={operationAction?.type==="pause"?"إيقاف مؤقت":operationAction?.type==="quality"?"رفض الجودة":"تجاوز الخطوة"} danger reasonRequired reason={operationAction?.reason||""} busy={busy===operationAction?.operation.id} error={error} onReasonChange={reason=>{setError("");setOperationAction(current=>({...current,reason}))}} onConfirm={confirmOperationAction} onCancel={()=>{setOperationAction(null);setError("")}}/>

    <DetailsDrawer open={Boolean(finishing)} title="إنهاء خطوة التشغيل" description="راجع الكميات قبل الإرسال للجودة." onClose={()=>{setFinishing(null);setFinishError("")}} className="production-finish-drawer">
      {finishing&&<div className="production-finish-form">
        <Field label="الكمية المقبولة"><input type="number" min="0" style={inputStyle} value={finishForm.accepted} onChange={event=>setFinishForm({...finishForm,accepted:event.target.value})}/></Field>
        <Field label="الكمية المرفوضة"><input type="number" min="0" style={inputStyle} value={finishForm.rejected} onChange={event=>setFinishForm({...finishForm,rejected:event.target.value})}/></Field>
        <Field label="كمية إعادة التشغيل"><input type="number" min="0" style={inputStyle} value={finishForm.rework} onChange={event=>setFinishForm({...finishForm,rework:event.target.value})}/></Field>
        {finishError&&<div role="alert"><Notice type="error">{finishError}</Notice></div>}
        <Field label={Number(finishForm.rejected)>0||Number(finishForm.rework)>0?"سبب الرفض / إعادة التشغيل (مطلوب)":"سبب الرفض / إعادة التشغيل"}><textarea style={inputStyle} required={Number(finishForm.rejected)>0||Number(finishForm.rework)>0} aria-invalid={Boolean(finishError&&(Number(finishForm.rejected)>0||Number(finishForm.rework)>0)&&!finishForm.reason.trim())} value={finishForm.reason} onChange={event=>{setFinishError("");setFinishForm({...finishForm,reason:event.target.value})}}/></Field>
        <Button disabled={busy===finishing.id} onClick={finishOperation}>إكمال وإرسال للجودة</Button>
      </div>}
    </DetailsDrawer>
  </div>;
}
