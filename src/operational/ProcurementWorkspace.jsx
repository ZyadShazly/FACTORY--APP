import React,{useEffect,useMemo,useRef,useState}from"react";
import{supabase}from"../supabaseClient";
import{ProcurementPolicyPanel}from"./ProcurementPolicyPanel";
import{purchaseRequestName,purchaseOrderName,effectiveProcurementName}from"./procurementNames";
import{formatDocumentMoney,getCurrencySettings}from"../userExperience";
import{
  ArchiveSection,Button,DetailsDrawer,Field,FoundationEmptyState,HelpText,KpiCard,KpiGrid,
  Notice,PageHeader,Panel,PrimaryActionBar,ResponsiveTable,SearchFilterBar,StatusBadge,
  friendlyError,inputStyle
}from"./ui";

const LABEL={
  draft:"مسودة",submitted:"بانتظار الاعتماد",approved:"معتمد",rejected:"مرفوض",
  cancelled:"ملغي",converted:"تم التحويل",completed:"مكتمل",received:"عرض مستلم",
  selected:"مختار",partially_received:"استلام جزئي",fully_received:"مستلم بالكامل",
  invoiced:"مفوتر",closed:"مغلق",sent:"مرسل للمورد",confirmed:"مؤكد",matched:"مطابق"
};
const TONE={approved:"success",completed:"success",confirmed:"success",matched:"success",sent:"info",converted:"info",received:"info",selected:"info",submitted:"warning",draft:"neutral",partially_received:"warning",fully_received:"success",invoiced:"success",rejected:"danger",cancelled:"danger",closed:"neutral"};
const TABS=[
  ["requests","طلبات الشراء"],["quotes","عروض الموردين"],["orders","أوامر الشراء"],
  ["receipts","الاستلام"],["invoices","فواتير الموردين"]
];
const netProjectCostBase=(item,order)=>Math.round((Math.round(((Number(item.quantity)*Number(item.unit_price))-Number(item.discount_amount||0)+Number.EPSILON)*100)/100*Number(order?.exchange_rate||1)+Number.EPSILON)*100)/100;
const REQUEST_ACTIVE=new Set(["draft","submitted","approved"]);
const ORDER_ACTIVE=new Set(["draft","approved","sent","partially_received","fully_received"]);
const emptyWorkspace={requests:[],request_items:[],request_history:[],quotes:[],quote_items:[],orders:[],order_items:[],order_audit:[],receipts:[],receipt_items:[],invoices:[],invoice_lines:[],capabilities:{}};
const cardStyle={border:"1px solid var(--color-border)",borderRadius:12,padding:12,display:"flex",justifyContent:"space-between",gap:12,flexWrap:"wrap",alignItems:"center",background:"var(--color-surface)"};
const actionsStyle={display:"flex",gap:8,flexWrap:"wrap",alignItems:"center"};
const formStyle={display:"flex",gap:10,flexWrap:"wrap",alignItems:"end"};
const newRequestLine=()=>({key:globalThis.crypto.randomUUID(),budget_item_id:"",material_id:"",description:"",quantity:"",unit:"قطعة",estimated_unit_cost:""});
const roundMoney=n=>Math.round((n+Number.EPSILON)*100)/100;
const validNumber=(value,min,max=1000000000)=>value!==""&&Number.isFinite(Number(value))&&Number(value)>=min&&Number(value)<=max;
const lineStyle={border:"1px solid var(--color-border)",borderRadius:10,padding:12,display:"grid",gap:8,margin:"10px 0"};

function Status({value}){return <StatusBadge label={LABEL[value]||value||"—"} tone={TONE[value]||"neutral"}/>}
function Empty({title="لا توجد سجلات نشطة",description="ستظهر السجلات هنا عند بدء هذه الخطوة."}){return <FoundationEmptyState title={title} description={description}/>}
function recordName(row,serialKey){return row?.display_name||row?.[serialKey]||"مستند مشتريات"}
function DocumentIdentity({row,serialKey}){return <span><strong>{recordName(row,serialKey)}</strong><br/><small>المرجع الداخلي: {row?.[serialKey]||"—"}</small></span>}

function ProcurementDocument({
  selection,workspace,projects,suppliers,canCorrectInvoice,onApproveRequest,onRejectRequest,onApproveOrder,onCorrectInvoice,onReconcileRestoredInvoice,
  onSendOrder,onRenameOrder,sendReference,setSendReference,orderName,setOrderName
}){
  if(!selection)return null;
  const{type,row}=selection;
  const order=type==="order"?row:workspace.orders.find(item=>item.id===(row.purchase_order_id||row.id));
  const projectId=row.project_id||order?.project_id;
  const supplierId=row.supplier_id||order?.supplier_id;
  const project=projects.find(item=>item.id===projectId);
  const supplier=suppliers.find(item=>item.id===supplierId);
  const documentCurrency=(row.currency||order?.currency||getCurrencySettings().currency_code).toUpperCase();
  const documentMoney=value=>formatDocumentMoney(value,documentCurrency);
  const config={
    request:{title:"طلب شراء",numberKey:"request_number",date:row.created_at},
    order:{title:"أمر شراء",numberKey:"order_number",date:row.order_date||row.created_at},
    receipt:{title:"إذن استلام",numberKey:"receipt_number",date:row.received_at||row.created_at},
    invoice:{title:"فاتورة مورد",numberKey:"invoice_number",date:row.invoice_date||row.created_at}
  }[type];
  let lines=[];
  if(type==="request")lines=workspace.request_items.filter(item=>item.purchase_request_id===row.id).map(item=>({...item,unit_price:item.estimated_unit_cost,tax_amount:0,line_total:item.estimated_total}));
  if(type==="order")lines=workspace.order_items.filter(item=>item.purchase_order_id===row.id);
  if(type==="receipt")lines=workspace.receipt_items.filter(item=>item.goods_receipt_id===row.id).map(item=>{const source=workspace.order_items.find(orderItem=>orderItem.id===item.purchase_order_item_id)||{};const received=Number(item.quantity_received||0),accepted=Number(item.accepted_quantity||0);return{...source,...item,description:source.description||"بند مستلم",quantity:accepted,rejected_quantity:Math.max(received-accepted,0),inspection_notes:item.notes||"—",unit_price:source.unit_price||0,tax_amount:source.tax_amount||0,line_total:accepted*Number(source.unit_price||0)}});
  if(type==="invoice")lines=workspace.invoice_lines.filter(item=>item.supplier_invoice_id===row.id);
  const subtotal=lines.reduce((sum,item)=>sum+(Number(item.quantity||0)*Number(item.unit_price||0)),0);
  const discount=lines.reduce((sum,item)=>sum+Number(item.discount_amount||0),0);
  const vat=lines.reduce((sum,item)=>sum+Number(item.tax_amount||0),0);
  const total=lines.reduce((sum,item)=>sum+Number(item.line_total??(Number(item.quantity||0)*Number(item.unit_price||0)-Number(item.discount_amount||0)+Number(item.tax_amount||0))),0);
  const timeline=type==="request"
    ?workspace.request_history.filter(item=>item.purchase_request_id===row.id)
    :type==="order"
      ?workspace.order_audit.filter(item=>item.record_id===row.id)
      :[];
  return <article className="procurement-print-document" dir="rtl" data-document-type={type}>
    <header className="procurement-document-header">
      <img src="/logo.png" alt="NEXTEP"/>
      <div><span>NextEP Factory ERP</span><h2>{config.title}</h2><strong>{recordName(row,config.numberKey)}</strong><small>{row[config.numberKey]}</small></div>
      <Status value={row.status}/>
    </header>
    <section className="procurement-document-meta">
      <div><small>المشروع</small><strong>{project?.project_name||project?.name||"بدون مشروع"}</strong></div>
      <div><small>المورد</small><strong>{supplier?.name||"غير مطلوب لهذا المستند"}</strong></div>
      <div><small>التاريخ</small><strong>{String(config.date||"").slice(0,10)||"—"}</strong></div>
      <div><small>رقم المستند</small><strong>{row[config.numberKey]||"—"}</strong></div>
      <div><small>عملة المستند</small><strong>{documentCurrency}</strong></div>
      {row.base_currency&&<div><small>العملة الأساسية / سعر الصرف</small><strong>{row.base_currency} · {Number(row.exchange_rate||0).toLocaleString("en-US")}</strong></div>}
    </section>
    {type==="receipt"?<ResponsiveTable headers={["الوصف","المقبول","المرفوض/التالف","ملاحظة الفحص","سعر الوحدة","قيمة المقبول"]}>
      {lines.map(item=><tr key={item.id}><td>{item.description}</td><td>{Number(item.quantity||0).toLocaleString("ar-EG")}</td><td>{Number(item.rejected_quantity||0).toLocaleString("ar-EG")}</td><td>{item.inspection_notes}</td><td>{documentMoney(item.unit_price)}</td><td>{documentMoney(item.line_total)}</td></tr>)}
    </ResponsiveTable>:<ResponsiveTable headers={["الوصف","الكمية","سعر الوحدة","الخصم","الضريبة","الإجمالي"]}>
      {lines.map(item=><tr key={item.id}><td>{item.description}</td><td>{Number(item.quantity||0).toLocaleString("ar-EG")}</td><td>{documentMoney(item.unit_price)}</td><td>{documentMoney(item.discount_amount)}</td><td>{documentMoney(item.tax_amount)}</td><td>{documentMoney(item.line_total)}</td></tr>)}
    </ResponsiveTable>}
    <section className="procurement-document-totals">
      <div><span>الإجمالي قبل الخصم والضريبة</span><strong>{documentMoney(row.subtotal??subtotal)}</strong></div>
      <div><span>الخصم</span><strong>{documentMoney(row.discount_amount??discount)}</strong></div>
      <div><span>ضريبة القيمة المضافة</span><strong>{documentMoney(row.tax_amount??vat)}</strong></div>
      <div className="is-total"><span>الإجمالي النهائي</span><strong>{documentMoney(row.total_amount??total)}</strong></div>
      {row.base_currency&&row.base_total_amount!=null&&row.base_currency!==documentCurrency&&<div><span>الإجمالي بالعملة الأساسية</span><strong>{formatDocumentMoney(row.base_total_amount,row.base_currency)}</strong></div>}
    </section>
    {type==="order"&&row.status==="draft"&&<HelpText title="لماذا الأمر مسودة؟">راجع البنود والأسعار والضريبة أولًا. الاعتماد متاح من هذه المعاينة فقط حتى لا يرسل أمر غير مراجع.</HelpText>}
    {timeline.length>0&&<section className="procurement-document-timeline" aria-label="سجل الحالة"><h3>سجل الحالة والتدقيق</h3>{timeline.map(entry=><div key={entry.id}><Status value={entry.to_status||(entry.new_data?.status)||row.status}/><span>{entry.action?LABEL[entry.action]||entry.action:"تغيير الحالة"}</span><small>{new Date(entry.changed_at||entry.created_at).toLocaleString("ar-EG")}</small>{entry.reason&&<p>السبب: {entry.reason}</p>}</div>)}</section>}
    <section className="procurement-document-signatures">
      <div><span>إعداد</span><b>الاسم / التوقيع</b></div><div><span>مراجعة</span><b>الاسم / التوقيع</b></div><div><span>اعتماد</span><b>الاسم / التوقيع</b></div>
    </section>
    <div className="procurement-preview-actions" data-print-hidden>
      <Button onClick={()=>window.print()}>طباعة / حفظ PDF</Button>
      {type==="request"&&row.status==="submitted"&&workspace.capabilities.reject_request&&<Button tone="danger" onClick={()=>onRejectRequest(row)}>رفض بسبب</Button>}{type==="request"&&row.status==="submitted"&&workspace.capabilities.approve_request&&<Button onClick={()=>onApproveRequest(row)}>اعتماد الطلب</Button>}
      {type==="order"&&row.status==="draft"&&workspace.capabilities.order&&<><Field label="اسم أمر الشراء"><input style={inputStyle} value={orderName} onChange={event=>setOrderName(event.target.value)}/></Field><Button tone="ghost" onClick={()=>onRenameOrder(row)}>حفظ الاسم</Button></>}{type==="order"&&row.status==="draft"&&workspace.capabilities.approve_order&&<Button onClick={()=>onApproveOrder(row)}>اعتماد بعد المعاينة</Button>}
      {type==="order"&&row.status==="approved"&&workspace.capabilities.send_order&&<><Field label="مرجع الإرسال للمورد"><input style={inputStyle} value={sendReference} onChange={event=>setSendReference(event.target.value)} placeholder="بريد / واتساب / مرجع خارجي"/></Field><Button onClick={()=>onSendOrder(row)}>إرسال بعد المعاينة</Button></>}
      {type==="invoice"&&canCorrectInvoice&&row.status==="approved"&&row.id!=="ee34b7c4-9c4a-4621-8027-0ee4382d2a5c"&&<Button onClick={()=>onCorrectInvoice(row)}>تصحيح سعر الفاتورة وإعادة تقييم تكلفة المشاريع</Button>}
      {type==="invoice"&&canCorrectInvoice&&row.id==="ee34b7c4-9c4a-4621-8027-0ee4382d2a5c"&&row.status==="approved"&&<Button onClick={()=>onReconcileRestoredInvoice(row)}>تسوية تقييم الاستلام المستعاد - فاتورة 10</Button>}
    </div>
  </article>;
}

export function ProcurementWorkspace({data,onNavigate}){
  const[ws,setWs]=useState(emptyWorkspace),[inventory,setInventory]=useState({warehouses:[]});
  const[error,setError]=useState(""),[ok,setOk]=useState(""),[loading,setLoading]=useState(true);
  const[linkingRequired,setLinkingRequired]=useState(false);
  const[approvalPolicy,setApprovalPolicy]=useState(null),[stageBusy,setStageBusy]=useState(false);
  const stageFlight=useRef(false);
  const[tab,setTab]=useState("requests"),[search,setSearch]=useState(""),[creating,setCreating]=useState(false);
  const[selected,setSelected]=useState(null),[rejecting,setRejecting]=useState(null),[rejectReason,setRejectReason]=useState("");
  const[overrideRequest,setOverrideRequest]=useState(null),[overrideReason,setOverrideReason]=useState("");
  const[request,setRequest]=useState({display_name:"",project_id:"",justification:""});
  const[requestLines,setRequestLines]=useState(()=>[newRequestLine()]);
  const[requestBusy,setRequestBusy]=useState(false),[quoteBusy,setQuoteBusy]=useState(false);
  const requestFlight=useRef(false),quoteFlight=useRef(false),budgetFetch=useRef(0);
  const[budgetItems,setBudgetItems]=useState([]),[budgetLoading,setBudgetLoading]=useState(false);
  const currencyCode=getCurrencySettings().currency_code;
  const[quote,setQuote]=useState({request_id:"",supplier_id:"",currency:currencyCode,base_currency:currencyCode,exchange_rate:"1",rate_date:new Date().toISOString().slice(0,10)});
  const[quoteLines,setQuoteLines]=useState({});
  const selectedQuoteItems=ws.request_items.filter(item=>item.purchase_request_id===quote.request_id).sort((a,b)=>Number(a.sequence)-Number(b.sequence));
  const quoteLineTotal=item=>{const line=quoteLines[item.id]||{},net=Number(item.quantity)*Number(line.unit_price||0);return roundMoney(net+roundMoney(net*Number(line.tax_rate||0)/100))};
  const requestTotal=requestLines.reduce((sum,l)=>sum+roundMoney(Number(l.quantity||0)*Number(l.estimated_unit_cost||0)),0);
  const[draftOrder,setDraftOrder]=useState({quote_id:"",display_name:""});
  const[receipt,setReceipt]=useState({order_id:"",warehouse_id:"",delivery_ref:""});
  const[receiptLines,setReceiptLines]=useState({});
  const[invoice,setInvoice]=useState({order_id:"",invoice_number:"",invoice_date:new Date().toISOString().slice(0,10)});
  const[invoiceAllocations,setInvoiceAllocations]=useState({});
  const[invoiceError,setInvoiceError]=useState(""),[invoiceBusy,setInvoiceBusy]=useState(false);
  const[sendReference,setSendReference]=useState(""),[orderName,setOrderName]=useState("");

  const projects=(data.projects||[]).filter(row=>row.lifecycle==="active"),suppliers=data.suppliers||[],activeSuppliers=suppliers.filter(row=>!row.archived_at),materials=data.materials||[];
  const requestProject=projects.find(row=>row.id===request.project_id);
  const requestAutoName=purchaseRequestName({projectName:requestProject?.project_name||requestProject?.name,items:requestLines});
  const selectedOrderQuote=ws.quotes.find(row=>row.id===draftOrder.quote_id);
  // Supplier quotes expose base_total_amount, not total_amount. Combined approval requires FX=1.
  const selectedOrderQuoteTotal=selectedOrderQuote?.base_total_amount;
  const selectedOrderRequest=ws.requests.find(row=>row.id===selectedOrderQuote?.purchase_request_id);
  const selectedOrderProject=projects.find(row=>row.id===selectedOrderRequest?.project_id);
  const selectedOrderSupplier=suppliers.find(row=>row.id===selectedOrderQuote?.supplier_id);
  const orderAutoName=purchaseOrderName({requestName:selectedOrderRequest?.display_name,projectName:selectedOrderProject?.project_name||selectedOrderProject?.name,supplierName:selectedOrderSupplier?.name,items:ws.request_items.filter(row=>row.purchase_request_id===selectedOrderRequest?.id)});
  async function load({preserveFeedback=false}={}){
    setLoading(true);
    if(!preserveFeedback)setError("");
    const[p,i]=await Promise.all([supabase.rpc("get_procurement_workspace_v2",{target_project:null}),supabase.rpc("get_inventory_workspace")]);
    if(p.error)setError(friendlyError(p.error));else setWs({...emptyWorkspace,...(p.data||{})});
    if(!i.error)setInventory(i.data||{warehouses:[]});
    setLoading(false);
    return !p.error;
  }
  useEffect(()=>{void load()},[]);
  async function call(name,args,msg,{keepSelection=false,onError=setError}={}){
    setError("");setOk("");setLinkingRequired(false);
    let response;try{response=await supabase.rpc(name,args)}catch{onError("تعذر الاتصال أثناء العملية. حدّث حالة المستند للتحقق قبل إعادة المحاولة.");return false} const{data:result,error:callError}=response;
    if(callError){
      const raw=String(callError.message||callError);
      setLinkingRequired(raw.includes("Receipt material is not linked to an active inventory item")||raw.includes("يجب ربط المادة"));
      onError(friendlyError(callError));return false
    }
    setOk(msg);if(!keepSelection)setSelected(null);setRejecting(null);setRejectReason("");
    await load({preserveFeedback:true});
    return result||true;
  }
  async function chooseRequestProject(projectId){
    const token=++budgetFetch.current;
    setRequest(current=>({...current,project_id:projectId}));
    setRequestLines(current=>current.map(l=>({...l,budget_item_id:""})));
    setBudgetItems([]);setError("");setBudgetLoading(Boolean(projectId));
    if(!projectId)return;
    try{const{data:items,error:budgetError}=await supabase.rpc("get_procurement_budget_items",{target_project:projectId});
    if(token!==budgetFetch.current)return;
    if(budgetError){setError(friendlyError(budgetError));return;}
    setBudgetItems(Array.isArray(items)?items:[]);
    }catch{if(token===budgetFetch.current)setError("تعذر تحميل بنود الميزانية.");}
    finally{if(token===budgetFetch.current)setBudgetLoading(false);}
  }
  function updateRequestLine(key,patch){setRequestLines(current=>current.map(l=>l.key===key?{...l,...patch}:l))}
  function chooseQuoteRequest(id){
    setQuote(current=>({...current,request_id:id}));
    const lines={};
    for(const item of ws.request_items.filter(x=>x.purchase_request_id===id))lines[item.id]={unit_price:"",tax_rate:"0"};
    setQuoteLines(lines);
  }
  function updateQuoteLine(id,patch){setQuoteLines(current=>({...current,[id]:{...current[id],...patch}}))}
  async function approveRequest(row){
    if(!ws.capabilities.approve_request)return setError("صلاحية اعتماد طلب الشراء غير متاحة.");
    setError("");setOk("");
    const{data:result,error:approveError}=await supabase.rpc("decide_purchase_request",{target_id:row.id,approve:true,reason:null});
    if(approveError){
      const raw=String(approveError.message||approveError);
      if(raw.includes("Owner override reason is required")){
        setOverrideRequest(row);setOverrideReason("");
        setError("الطلب خارج حدود بند الميزانية المعتمد أو غير مربوط به. بصفتك Owner يمكنك اعتماد تجاوز استثنائي بعد كتابة السبب.");
        return false;
      }
      if(raw.includes("Purchase request exceeds the approved project budget")){
        setError("الطلب خارج حدود الميزانية المعتمدة ويتطلب تجاوز Owner موثقًا.");
        return false;
      }
      setError(friendlyError(approveError));return false;
    }
    setOk("تم اعتماد الطلب بعد مراجعة التفاصيل.");setSelected(null);await load({preserveFeedback:true});return result||true;
  }
  async function confirmBudgetOverride(){
    if(!overrideRequest||!overrideReason.trim())return setError("سبب التجاوز الاستثنائي مطلوب.");
    const saved=await call("owner_override_purchase_request_budget",{target_id:overrideRequest.id,override_reason:overrideReason.trim()},"تم اعتماد الطلب بتجاوز Owner مسجل في سجل التدقيق.");
    if(saved){setOverrideRequest(null);setOverrideReason("");}
  }
  async function saveRequest(){
    if(!ws.capabilities.request)return setError("صلاحية إنشاء طلب الشراء غير متاحة.");
    if(requestFlight.current)return;
    if(budgetLoading)return setError("انتظر تحميل بنود الميزانية.");
    const invalid=requestLines.findIndex(l=>!l.description.trim()||!l.unit.trim()||!validNumber(l.quantity,0.0001)||(l.estimated_unit_cost!==""&&!validNumber(l.estimated_unit_cost,0))||(request.project_id&&!l.budget_item_id));
    if(invalid>=0)return setError("راجع الصنف "+(invalid+1)+": الوصف والوحدة والكمية والتكلفة وبند الميزانية عند ربط مشروع.");
    if(!requestLines.length)return setError("أضف صنفًا واحدًا على الأقل.");
    requestFlight.current=true;setRequestBusy(true);
    try{
      const saved=await call("save_purchase_request_v2",{payload:{display_name:effectiveProcurementName(request.display_name,requestAutoName),project_id:request.project_id||null,required_date:null,priority:"normal",justification:request.justification,items:requestLines.map((l,index)=>({material_id:l.material_id||null,description:l.description.trim(),quantity:Number(l.quantity),unit:l.unit.trim(),estimated_unit_cost:Number(l.estimated_unit_cost||0),budget_item_id:l.budget_item_id==="__unbudgeted__"?null:l.budget_item_id||null,sequence:index+1}))}},"تم حفظ طلب الشراء بجميع الأصناف كمسودة.");
      if(saved){setCreating(false);setRequest({display_name:"",project_id:"",justification:""});setRequestLines([newRequestLine()]);setBudgetItems([]);}
    }finally{requestFlight.current=false;setRequestBusy(false);}
  }
  async function saveQuote(){
    if(quoteFlight.current)return;
    const items=selectedQuoteItems;
    if(!quote.request_id||!quote.supplier_id||!items.length)return setError("اختر طلبًا معتمدًا وموردًا.");
    const currency=quote.currency.trim().toUpperCase(),baseCurrency=quote.base_currency.trim().toUpperCase(),rate=Number(quote.exchange_rate);
    if(!/^[A-Z]{3}$/.test(currency)||!/^[A-Z]{3}$/.test(baseCurrency))return setError("أدخل كود عملة صحيحًا من 3 أحرف.");
    if(!Number.isFinite(rate)||rate<=0)return setError("سعر الصرف يجب أن يكون رقمًا موجبًا.");
    if(currency===baseCurrency&&rate!==1)return setError("سعر الصرف يجب أن يساوي 1 عندما تتطابق عملة المستند والعملة الأساسية.");
    if(currency!==baseCurrency&&!quote.rate_date)return setError("تاريخ سعر الصرف مطلوب للعملة الأجنبية.");
    const invalid=items.find(item=>{const line=quoteLines[item.id]||{};return line.unit_price==null||!validNumber(line.unit_price,0.0001)||line.tax_rate==null||!validNumber(line.tax_rate,0,100)});
    if(invalid)return setError("أدخل سعرًا موجبًا وضريبة صحيحة للصنف: "+invalid.description);
    quoteFlight.current=true;setQuoteBusy(true);
    try{
      const saved=await call("save_supplier_quote",{payload:{purchase_request_id:quote.request_id,supplier_id:quote.supplier_id,supplier_reference:null,quote_date:new Date().toISOString().slice(0,10),currency,base_currency:baseCurrency,exchange_rate:rate,rate_date:quote.rate_date,payment_terms:null,delivery_days:null,items:items.map(item=>{const quantity=Number(item.quantity),unitPrice=Number(quoteLines[item.id].unit_price),taxRate=Number(quoteLines[item.id].tax_rate);return{purchase_request_item_id:item.id,quantity,unit_price:unitPrice,discount_amount:0,tax_amount:roundMoney(quantity*unitPrice*taxRate/100)}})}},"تم تسجيل عرض المورد بجميع الأصناف.");
      if(saved){setQuote(current=>({...current,request_id:"",supplier_id:""}));setQuoteLines({});}
    }finally{quoteFlight.current=false;setQuoteBusy(false);}
  }
  async function createDraftOrder(combined=false){
    if(!draftOrder.quote_id)return setError("اختر عرض المورد.");
    if(stageFlight.current)return;
    if(combined&&!canCombineOrder)return setError("لا يمكن دمج اعتماد هذا الأمر وفق السياسة الحالية.");
    stageFlight.current=true;setStageBusy(true);
    try{
      const saved=combined?await call("create_and_approve_purchase_order",{target_quote:draftOrder.quote_id,order_display_name:effectiveProcurementName(draftOrder.display_name,orderAutoName),expected_policy_version:approvalPolicy.version_no},"تم إنشاء واعتماد أمر الشراء وفق السياسة."):await call("create_purchase_order_draft_from_quote",{target_quote:draftOrder.quote_id,order_display_name:effectiveProcurementName(draftOrder.display_name,orderAutoName)},"تم إنشاء أمر الشراء كمسودة للمراجعة.");
      if(saved){setDraftOrder({quote_id:"",display_name:""});setTab("orders")}
    }finally{stageFlight.current=false;setStageBusy(false)}
  }
  async function receiveOrder(){
    if(!receipt.order_id||!receipt.warehouse_id)return setError("اختر أمر الشراء والمخزن المستلم.");
    const items=ws.order_items.filter(item=>item.purchase_order_id===receipt.order_id&&Number(item.received_quantity)<Number(item.quantity));
    if(!items.length)return setError("لا توجد كميات متبقية للاستلام.");
    const lines=[];
    for(const item of items){
      const remaining=Number(item.quantity)-Number(item.received_quantity),values=receiptLines[item.id]||{};
      const accepted=Number(values.accepted||0),rejected=Number(values.rejected||0);
      if(!Number.isFinite(accepted)||!Number.isFinite(rejected)||accepted<0||rejected<0)return setError("كميات الاستلام يجب أن تكون أرقامًا غير سالبة.");
      if(accepted>remaining)return setError(`الكمية المقبولة لبند ${item.description} تتجاوز المتبقي (${remaining}).`);
      if(accepted+rejected<=0)continue;
      lines.push({purchase_order_item_id:item.id,quantity_received:accepted+rejected,accepted_quantity:accepted,condition:rejected>0?(accepted>0?"partially_rejected":"rejected"):"accepted",notes:values.notes?.trim()||null});
    }
    if(!lines.length)return setError("أدخل كمية مستلمة في بند واحد على الأقل.");
    const hasAccepted=lines.some(line=>line.accepted_quantity>0);
    const saved=await call("confirm_goods_receipt_to_inventory",{payload:{purchase_order_id:receipt.order_id,supplier_delivery_reference:receipt.delivery_ref,notes:null,items:lines},target_warehouse:receipt.warehouse_id,target_location:null},hasAccepted?"تم تأكيد الاستلام وترحيل الكميات المقبولة للمخزون.":"تم تسجيل الشحنة المرفوضة دون إضافة رصيد للمخزون.");
    if(saved){setReceipt(current=>({...current,order_id:"",delivery_ref:""}));setReceiptLines({})}
  }
  function chooseInvoiceOrder(orderId){
    setInvoiceError("");setInvoice(current=>({...current,order_id:orderId}));
    const next={};
    ws.order_items.filter(item=>item.purchase_order_id===orderId).forEach(item=>{next[item.id]=[{project_id:"",allocated_amount:""}]});
    setInvoiceAllocations(next);
  }
  function updateInvoiceAllocation(itemId,index,key,value){
    setInvoiceAllocations(current=>({...current,[itemId]:(current[itemId]||[]).map((row,i)=>i===index?{...row,[key]:value}:row)}));
  }
  async function approveInvoice(){
    if(invoiceBusy)return;setInvoiceError("");setError("");setOk("");
    const order=ws.orders.find(item=>item.id===invoice.order_id),items=ws.order_items.filter(item=>item.purchase_order_id===invoice.order_id);
    if(!order||!invoice.invoice_number.trim()||!items.length)return setInvoiceError("اختر أمر شراء مستلمًا وأدخل رقم الفاتورة.");
    const duplicate=ws.invoices.find(row=>row.supplier_id===order.supplier_id&&String(row.invoice_number||"").trim().toLowerCase()===invoice.invoice_number.trim().toLowerCase()&&!["cancelled","reversed","rejected"].includes(row.status));
    if(duplicate)return setInvoiceError("رقم الفاتورة "+invoice.invoice_number.trim()+" مسجل بالفعل لنفس المورد"+(duplicate.invoice_date?" بتاريخ "+String(duplicate.invoice_date).slice(0,10):"")+". راجع الفاتورة السابقة وأدخل رقم المستند الصحيح.");
    if(ws.invoices.some(row=>row.purchase_order_id===order.id&&["approved","paid"].includes(row.status)))return setInvoiceError("أمر الشراء مرتبط بالفعل بفاتورة معتمدة. راجع الفاتورة الموجودة.");
    const hasAllocations=!order.project_id&&items.some(item=>(invoiceAllocations[item.id]||[]).some(row=>row.project_id||row.allocated_amount));
    if(hasAllocations){
      for(const item of items){
        const rows=invoiceAllocations[item.id]||[];
        const lineBase=netProjectCostBase(item,order);
        if(lineBase===0&&!rows.some(row=>row.project_id||row.allocated_amount))continue;
        if(!rows.length||rows.some(row=>!row.project_id||Number(row.allocated_amount)<=0))return setInvoiceError("أكمل توزيع صافي كل بند فاتورة على مشروع أو أكثر.");
        if(new Set(rows.map(row=>row.project_id)).size!==rows.length)return setInvoiceError("لا تكرر المشروع في توزيع نفس البند.");
        const total=Math.round((rows.reduce((sum,row)=>sum+Number(row.allocated_amount||0),0)+Number.EPSILON)*100)/100;
        if(total!==lineBase)return setInvoiceError("مجموع توزيع صافي البند قبل الضريبة "+item.description+" لازم يساوي "+lineBase+" بعملة الأساس.");
      }
    }
    setInvoiceBusy(true);
    try{
    const saved=await call("approve_supplier_invoice",{payload:{invoice_number:invoice.invoice_number.trim(),purchase_order_id:invoice.order_id,invoice_date:invoice.invoice_date,due_date:null,notes:null,items:items.map(item=>({purchase_order_item_id:item.id,goods_receipt_item_id:null,description:item.description,quantity:Number(item.quantity),unit_price:Number(item.unit_price),discount_amount:Number(item.discount_amount||0),tax_amount:Number(item.tax_amount||0),budget_item_id:item.budget_item_id||null,milestone_id:item.milestone_id||null}))}},"تم اعتماد فاتورة المورد وتسجيل التكلفة الفعلية مرة واحدة.",{onError:setInvoiceError});
    if(saved&&hasAllocations){
      const allocations=items.map(item=>({purchase_order_item_id:item.id,allocations:(invoiceAllocations[item.id]||[]).filter(row=>row.project_id||row.allocated_amount).map(row=>({project_id:row.project_id,allocated_amount:Number(row.allocated_amount)}))}));
      const {error}=await supabase.rpc("save_purchase_invoice_project_allocations",{target_invoice_id:saved.id,target_allocations:allocations});
      if(error){setInvoiceError("تم اعتماد فاتورة المورد، لكن تعذر إرسال توزيع التكلفة للمشروعات: "+friendlyError(error)+" — لا تعِد اعتماد الفاتورة.");return;}
      setOk("تم اعتماد الفاتورة وتوزيع تكلفة كل بند على المشروعات المختارة.");
      await load({preserveFeedback:true});
    }
    if(saved){setInvoice(current=>({...current,order_id:"",invoice_number:""}));setInvoiceAllocations({});}
    }catch{setInvoiceError("تعذر التحقق من نتيجة الاعتماد أو التوزيع. حدّث قائمة الفواتير قبل إعادة المحاولة.")}finally{setInvoiceBusy(false)}
  }
  async function correctInvoice(row){
    if(approvalPolicy?.can_configure!==true)return setError("تصحيح الفاتورة متاح للمالك فقط.");
    const configuredDatabaseUrl=String(import.meta.env.VITE_SUPABASE_URL||"");
    const isApprovedDatabase=
      configuredDatabaseUrl.includes("qxucepnpluwygltfcnsz")||
      configuredDatabaseUrl.includes("cyjtbbkurmqyohbdmhbq");
    if(!isApprovedDatabase){
      return setError("تصحيح سعر الفاتورة متاح فقط على قواعد NexEP المعتمدة (STAGING / PROD). لم يتم إجراء أي تعديل على قاعدة غير معتمدة.");
    }
    const currentLine=ws.invoice_lines.find(item=>item.supplier_invoice_id===row.id);
    const currentPrice=Number(currentLine?.unit_price??0);
    const suggestedPrice=row.id==="5214102e-c9b3-4aee-9571-5ef53890e144"?572.196:currentPrice;
    const rawPrice=window.prompt("اكتب سعر الوحدة الجديد بالجنيه المصري:",String(suggestedPrice));
    if(rawPrice===null)return;
    const replacementPrice=Number(rawPrice);
    if(!Number.isFinite(replacementPrice)||replacementPrice<0)return setError("أدخل سعر وحدة صحيحًا.");
    if(replacementPrice<=currentPrice)return setError("سعر التصحيح لازم يكون أعلى من السعر الحالي في مسار التسوية الحالي.");
    const confirmed=window.confirm(
      "سيتم تحديث سعر الفاتورة وأمر الشراء إلى "+replacementPrice+" جنيه، وإضافة فرق التكلفة للمشروعات وتحديث القيود المحاسبية مع سجل مراجعة. لن يتم عكس إذن الاستلام أو حركات الصرف، ولن تتغير أي كميات. هل تريد المتابعة؟"
    );
    if(!confirmed)return;
    await call(
      "correct_supplier_invoice_unit_price",
      {
        target_invoice:row.id,
        replacement_unit_price:replacementPrice,
        reason:"تصحيح سعر فاتورة المورد رقم "+row.invoice_number,
        request_id:globalThis.crypto.randomUUID()
      },
      "تم تصحيح سعر الفاتورة وتحديث رصيد المورد وتكلفة المشروعات دون عكس حركات المخزون."
    );
  }
  async function reconcileRestoredInvoice(row){
    if(approvalPolicy?.can_configure!==true)return setError("تسوية التقييم متاحة للمالك فقط.");
    const configuredDatabaseUrl=String(import.meta.env.VITE_SUPABASE_URL||"");
    const isApprovedDatabase=
      configuredDatabaseUrl.includes("qxucepnpluwygltfcnsz")||
      configuredDatabaseUrl.includes("cyjtbbkurmqyohbdmhbq");
    if(!isApprovedDatabase){
      return setError("تسوية الاستلام المستعاد متاحة فقط على قواعد NexEP المعتمدة (STAGING / PROD). لم يتم إجراء أي تعديل على قاعدة غير معتمدة.");
    }
    if(row.id!=="ee34b7c4-9c4a-4621-8027-0ee4382d2a5c")return setError("هذا الإجراء مخصص لفاتورة المورد رقم 10 المحددة فقط.");
    const confirmed=window.confirm(
      "سيتم مطابقة قيمة الاستلام المستعاد مع فاتورة المورد رقم 10 (11,964.12 جنيه)، واستعادة تكلفة الـ37 لوح المستخدمة فعليًا في مشروع الأعلمين، ثم توزيع فرق 904.12 جنيه على تكلفة المشاريع وتحديث القيود المرحلة الموجودة. لن تتغير أي كميات، ولن يتم إنشاء قيود يومية جديدة. هل تريد المتابعة؟"
    );
    if(!confirmed)return;
    await call(
      "reconcile_restored_supplier_invoice_valuation",
      {
        target_invoice:row.id,
        reason:"تسوية تقييم الاستلام المستعاد لفاتورة المورد رقم 10 بعد تأكيد استخدام الـ37 لوح في مشروع الأعلمين",
        request_id:globalThis.crypto.randomUUID()
      },
      "تمت تسوية تقييم استلام فاتورة 10 وتكلفة المشاريع مع الحفاظ على الكميات ودون إنشاء قيود يومية مكررة."
    );
  }
  function projectName(id){const project=projects.find(item=>item.id===id);return project?.project_name||project?.name||"بدون مشروع"}
  function supplierName(id){return suppliers.find(item=>item.id===id)?.name||"—"}
  function openDocument(type,row){setSelected({type,row});setSendReference(row.supplier_send_reference||"");setOrderName(row.display_name||"")}
  function matches(row,serialKey){const value=`${row.display_name||""} ${row[serialKey]||""} ${LABEL[row.status]||row.status||""}`.toLowerCase();return value.includes(search.trim().toLowerCase())}
  const activeRequests=useMemo(()=>ws.requests.filter(row=>REQUEST_ACTIVE.has(row.status)&&matches(row,"request_number")),[ws.requests,search]);
  const previousRequests=useMemo(()=>ws.requests.filter(row=>!REQUEST_ACTIVE.has(row.status)&&matches(row,"request_number")),[ws.requests,search]);
  const activeOrders=useMemo(()=>ws.orders.filter(row=>ORDER_ACTIVE.has(row.status)&&matches(row,"order_number")),[ws.orders,search]);
  const previousOrders=useMemo(()=>ws.orders.filter(row=>!ORDER_ACTIVE.has(row.status)&&matches(row,"order_number")),[ws.orders,search]);
  const approvedRequests=ws.requests.filter(row=>row.status==="approved");
  const receivedQuotes=ws.quotes.filter(row=>row.status==="received");
  const receivableOrders=ws.orders.filter(row=>["approved","sent","partially_received"].includes(row.status));
  const invoiceableOrders=ws.orders.filter(row=>row.status==="fully_received");
  const selectedReceiptItems=ws.order_items.filter(item=>item.purchase_order_id===receipt.order_id&&Number(item.received_quantity)<Number(item.quantity));

  function chooseReceiptOrder(orderId){
    setReceipt(current=>({...current,order_id:orderId}));
    const lines={};
    ws.order_items.filter(item=>item.purchase_order_id===orderId&&Number(item.received_quantity)<Number(item.quantity)).forEach(item=>{lines[item.id]={accepted:String(Number(item.quantity)-Number(item.received_quantity)),rejected:"0",notes:""}});
    setReceiptLines(lines);
  }
  function updateReceiptLine(itemId,key,value){setReceiptLines(current=>({...current,[itemId]:{...(current[itemId]||{}),[key]:value}}))}

  function requestEstimate(row){const items=ws.request_items.filter(i=>i.purchase_request_id===row.id);return {amount:items.reduce((sum,i)=>sum+Number(i.estimated_total??Number(i.quantity)*Number(i.estimated_unit_cost)),0),priced:items.length>0&&items.every(i=>Number(i.estimated_unit_cost)>0)}}
  function canCombineRequest(row){const estimate=requestEstimate(row);return Boolean(approvalPolicy?.can_merge_request&&row.status==="draft"&&!row.project_id&&estimate.priced&&estimate.amount>0&&estimate.amount<=Number(approvalPolicy.request_merge_limit))}
  const canCombineOrder=Boolean(approvalPolicy?.can_merge_order&&selectedOrderQuote&&selectedOrderRequest?.status==="approved"&&!selectedOrderRequest.project_id&&selectedOrderQuote.currency===approvalPolicy.currency&&selectedOrderQuote.base_currency===approvalPolicy.currency&&Number(selectedOrderQuote.exchange_rate)===1&&Number.isFinite(Number(selectedOrderQuoteTotal))&&Number(selectedOrderQuoteTotal)>0&&Number(selectedOrderQuoteTotal)<=Number(approvalPolicy.order_merge_limit));
  async function combineRequest(row){if(stageFlight.current||!canCombineRequest(row))return;stageFlight.current=true;setStageBusy(true);try{await call("submit_and_approve_purchase_request",{target_request:row.id,expected_policy_version:approvalPolicy.version_no},"تم إرسال واعتماد الطلب وفق السياسة.")}finally{stageFlight.current=false;setStageBusy(false)}}
  const requestCard=row=><div key={row.id} className="procurement-record" style={cardStyle}><DocumentIdentity row={row} serialKey="request_number"/><span>{projectName(row.project_id)}</span><Status value={row.status}/><span style={actionsStyle}><Button tone="ghost" onClick={()=>openDocument("request",row)}>معاينة التفاصيل</Button>{row.status==="draft"&&<>{ws.capabilities.submit_request&&<Button disabled={stageBusy} onClick={()=>call("submit_purchase_request",{target_id:row.id},"تم إرسال الطلب للاعتماد.")}>إرسال للاعتماد</Button>}{canCombineRequest(row)&&<Button disabled={stageBusy} onClick={()=>combineRequest(row)}>إرسال واعتماد · {formatDocumentMoney(requestEstimate(row).amount,approvalPolicy.currency)}</Button>}</>}</span></div>;
  const orderCard=row=><div key={row.id} className="procurement-record" style={cardStyle}><DocumentIdentity row={row} serialKey="order_number"/><span>{supplierName(row.supplier_id)} · {formatDocumentMoney(row.total_amount,row.currency)}</span><Status value={row.status}/><Button onClick={()=>openDocument("order",row)}>معاينة المستند</Button></div>;

  return <div className="procurement-workspace">
    <PageHeader eyebrow="المشتريات والتوريد" title="دورة المشتريات" description="كل مستند له خطوة واضحة: اطلب، راجع، اعتمد، أرسل، استلم، ثم سجّل الفاتورة."/>
    <ProcurementPolicyPanel data={data} projects={projects} activeSuppliers={activeSuppliers} materials={materials} onPolicyChanged={setApprovalPolicy} onCreated={async()=>{setTab("orders");await load({preserveFeedback:true})}}/>
    <KpiGrid>
      <KpiCard label="طلبات تنتظر الاعتماد" value={ws.requests.filter(row=>row.status==="submitted").length} tone="warning"/>
      <KpiCard label="أوامر شراء مسودة" value={ws.orders.filter(row=>row.status==="draft").length}/>
      <KpiCard label="أوامر قيد الاستلام" value={receivableOrders.length} tone="info"/>
      <KpiCard label="فواتير معتمدة" value={ws.invoices.filter(row=>row.status==="approved").length} tone="success"/>
    </KpiGrid>
    <PrimaryActionBar primaryAction={ws.capabilities.request?<Button onClick={()=>{setTab("requests");setCreating(true)}}>+ طلب شراء جديد</Button>:null}>
      <nav className="procurement-tabs" aria-label="مراحل دورة المشتريات">{TABS.map(([id,label])=><button type="button" key={id} className={tab===id?"is-active":""} onClick={()=>setTab(id)}>{label}</button>)}</nav>
    </PrimaryActionBar>
    {!selected&&!rejecting&&!overrideRequest&&error&&<Notice type="error"><span>{error}</span>{linkingRequired&&onNavigate&&<span className="procurement-error-action"><Button tone="ghost" onClick={()=>onNavigate("inventory")}>فتح ربط المواد في المخزون</Button></span>}</Notice>}{ok&&<Notice>{ok}</Notice>}
    {loading?<Notice>جاري تحميل دورة المشتريات...</Notice>:<>
      <SearchFilterBar value={search} onChange={event=>setSearch(event.target.value)} placeholder="ابحث بالاسم أو الرقم الداخلي أو الحالة"/>
      {tab==="requests"&&<>
        {creating&&ws.capabilities.request&&<Panel title="طلب شراء جديد" actions={<Button tone="ghost" disabled={requestBusy} onClick={()=>setCreating(false)}>إغلاق</Button>}>
          <div className="procurement-form" style={formStyle}>
          <Field label="اسم الطلب (تلقائي، قابل للتعديل)"><input maxLength={200} disabled={requestBusy} style={inputStyle} value={request.display_name} onChange={event=>setRequest({...request,display_name:event.target.value})} placeholder={requestAutoName}/><small>الاسم المستخدم: {effectiveProcurementName(request.display_name,requestAutoName)}</small></Field>
          <Field label="المشروع"><select disabled={requestBusy} style={inputStyle} value={request.project_id} onChange={event=>void chooseRequestProject(event.target.value)}><option value="">بدون مشروع</option>{projects.map(project=><option key={project.id} value={project.id}>{project.project_name||project.name}</option>)}</select></Field>
          <Field label="مبرر الطلب"><input disabled={requestBusy} style={inputStyle} value={request.justification} onChange={event=>setRequest({...request,justification:event.target.value})} placeholder="سبب الشراء أو الحاجة التشغيلية"/></Field>
          </div>
          {requestLines.map((line,index)=><div key={line.key} className="procurement-edit-line" style={lineStyle}><div className="procurement-actions" style={actionsStyle}><strong>الصنف {index+1}</strong>{requestLines.length>1&&<Button disabled={requestBusy} tone="ghost" onClick={()=>setRequestLines(old=>old.filter(l=>l.key!==line.key))}>حذف الصنف</Button>}</div><div className="procurement-form" style={formStyle}>
           <Field label="المادة"><select disabled={requestBusy} style={inputStyle} value={line.material_id} onChange={event=>{const m=materials.find(x=>x.id===event.target.value);updateRequestLine(line.key,{material_id:event.target.value,...(m?{description:m.name,unit:m.unit||"قطعة",budget_item_id:""}:{})})}}><option value="">اختر / وصف يدوي</option>{materials.filter(m=>m.active!==false).map(material=><option key={material.id} value={material.id}>{material.name} · {material.unit}</option>)}</select></Field>
           <Field label="الوصف"><input disabled={requestBusy} style={inputStyle} value={line.description} onChange={event=>updateRequestLine(line.key,{description:event.target.value})}/></Field>
           <Field label="الوحدة"><input disabled={requestBusy} readOnly={Boolean(line.material_id)} style={inputStyle} value={line.unit} onChange={event=>updateRequestLine(line.key,{unit:event.target.value})}/></Field>
           <Field label="الكمية"><input disabled={requestBusy} type="number" min="0.0001" step="0.0001" style={inputStyle} value={line.quantity} onChange={event=>updateRequestLine(line.key,{quantity:event.target.value})}/></Field>
           <Field label="تكلفة الوحدة التقديرية"><input disabled={requestBusy} type="number" min="0" step="0.0001" style={inputStyle} value={line.estimated_unit_cost} onChange={event=>updateRequestLine(line.key,{estimated_unit_cost:event.target.value})}/></Field>
           {request.project_id&&<Field label="بند الميزانية"><select style={inputStyle} value={line.budget_item_id} disabled={budgetLoading||requestBusy} onChange={event=>updateRequestLine(line.key,{budget_item_id:event.target.value})}><option value="">{budgetLoading?"جاري تحميل بنود الميزانية...":"اختر بند الميزانية المعتمد"}</option>{budgetItems.map(item=><option key={item.id} value={item.id}>{item.description}{item.category?" · "+item.category:""}</option>)}<option value="__unbudgeted__">خارج الميزانية — يتطلب تجاوز Owner</option></select></Field>}
           <strong>التكلفة التقديرية: {formatDocumentMoney(roundMoney(Number(line.quantity||0)*Number(line.estimated_unit_cost||0)),currencyCode)}</strong>
          </div></div>)}
          <div className="procurement-actions" style={actionsStyle}><Button tone="ghost" disabled={requestBusy||requestLines.length>=50} onClick={()=>setRequestLines(old=>[...old,newRequestLine()])}>+ إضافة صنف</Button><strong>إجمالي {requestLines.length} أصناف: {formatDocumentMoney(requestTotal,currencyCode)}</strong><Button disabled={requestBusy||budgetLoading} onClick={saveRequest}>{requestBusy?"جاري الحفظ…":"حفظ المسودة"}</Button></div>
          {requestLines.some(l=>l.budget_item_id==="__unbudgeted__")&&<HelpText title="طلب خارج الميزانية">يمكن حفظ المسودة وإرسالها للمراجعة، لكن الاعتماد سيتطلب تجاوز Owner بسبب موثق.</HelpText>}
        </Panel>}
        <Panel title={`الطلبات النشطة (${activeRequests.length})`}><div className="procurement-record-list">{activeRequests.map(requestCard)}{!activeRequests.length&&<Empty title="لا توجد طلبات شراء نشطة"/>}</div></Panel>
        <ArchiveSection title="طلبات الشراء السابقة" count={previousRequests.length} helpText="الطلبات المحولة والمكتملة والمرفوضة محفوظة هنا ولا تُحذف عند التحويل."><div className="procurement-record-list">{previousRequests.map(requestCard)}{!previousRequests.length&&<Empty title="لا يوجد سجل سابق"/>}</div></ArchiveSection>
      </>}
      {tab==="quotes"&&<>
        {ws.capabilities.quote&&<Panel title="تسجيل عرض مورد"><div className="procurement-form" style={formStyle}>
          <Field label="الطلب المعتمد"><select style={inputStyle} value={quote.request_id} disabled={quoteBusy} onChange={event=>chooseQuoteRequest(event.target.value)}><option value="">اختر</option>{approvedRequests.map(row=><option key={row.id} value={row.id}>{recordName(row,"request_number")} · {row.request_number}</option>)}</select></Field>
          <Field label="المورد"><select style={inputStyle} value={quote.supplier_id} onChange={event=>setQuote({...quote,supplier_id:event.target.value})}><option value="">اختر</option>{activeSuppliers.map(row=><option key={row.id} value={row.id}>{row.name}</option>)}</select></Field>
          <Field label="عملة المستند"><input maxLength="3" style={inputStyle} value={quote.currency} onChange={event=>setQuote({...quote,currency:event.target.value.toUpperCase(),exchange_rate:event.target.value.toUpperCase()===quote.base_currency?"1":quote.exchange_rate})}/></Field>
          <Field label="العملة الأساسية"><input readOnly style={inputStyle} value={quote.base_currency}/></Field>
          <Field label="سعر الصرف"><input type="number" min="0.000001" step="any" style={inputStyle} value={quote.exchange_rate} onChange={event=>setQuote({...quote,exchange_rate:event.target.value})}/></Field>
          <Field label="تاريخ سعر الصرف"><input type="date" style={inputStyle} value={quote.rate_date} onChange={event=>setQuote({...quote,rate_date:event.target.value})}/></Field>
        </div>
        {selectedQuoteItems.map((item,index)=><div key={item.id} className="procurement-edit-line" style={lineStyle}><strong>{index+1}. {item.description} · {item.quantity} {item.unit}</strong><div className="procurement-form" style={formStyle}><Field label="سعر الوحدة"><input disabled={quoteBusy} type="number" min="0.0001" step="0.0001" style={inputStyle} value={quoteLines[item.id]?.unit_price??""} onChange={event=>updateQuoteLine(item.id,{unit_price:event.target.value})}/></Field><Field label="الضريبة %"><input disabled={quoteBusy} type="number" min="0" max="100" step="0.0001" style={inputStyle} value={quoteLines[item.id]?.tax_rate??"0"} onChange={event=>updateQuoteLine(item.id,{tax_rate:event.target.value})}/></Field><strong>الإجمالي: {formatDocumentMoney(quoteLineTotal(item),quote.currency||currencyCode)}</strong></div></div>)}
        <div className="procurement-actions" style={actionsStyle}><strong>إجمالي العرض: {formatDocumentMoney(selectedQuoteItems.reduce((sum,item)=>sum+quoteLineTotal(item),0),quote.currency||currencyCode)}</strong><Button disabled={quoteBusy||!selectedQuoteItems.length} onClick={saveQuote}>{quoteBusy?"جاري الحفظ…":"حفظ العرض"}</Button></div></Panel>}
        {ws.capabilities.order&&<Panel title="إنشاء أمر شراء"><HelpText title="الخطوة التالية">أنشئ مسودة للمراجعة، أو راجع تفاصيل العرض أدناه واختر إنشاء واعتماد إذا سمحت السياسة.</HelpText><div className="procurement-form" style={formStyle}>
          <Field label="عرض المورد"><select style={inputStyle} value={draftOrder.quote_id} onChange={event=>setDraftOrder({quote_id:event.target.value,display_name:""})}><option value="">اختر</option>{receivedQuotes.map(row=><option key={row.id} value={row.id}>{row.quote_number} · {supplierName(row.supplier_id)}</option>)}</select></Field>
          <Field label="اسم أمر الشراء (تلقائي، قابل للتعديل)"><input maxLength={200} style={inputStyle} value={draftOrder.display_name} onChange={event=>setDraftOrder({...draftOrder,display_name:event.target.value})} placeholder={draftOrder.quote_id?orderAutoName:"اختر عرض المورد أولًا"}/>{draftOrder.quote_id&&<small>الاسم المستخدم: {effectiveProcurementName(draftOrder.display_name,orderAutoName)}</small>}</Field>
          <Button disabled={stageBusy} onClick={()=>createDraftOrder(false)}>إنشاء المسودة</Button>
        </div>{selectedOrderQuote&&<div className="procurement-edit-line" style={lineStyle}><strong>{supplierName(selectedOrderQuote.supplier_id)} · {formatDocumentMoney(selectedOrderQuoteTotal,selectedOrderQuote.currency)}</strong>{ws.quote_items.filter(i=>i.supplier_quote_id===selectedOrderQuote.id).map(i=>{const reqItem=ws.request_items.find(r=>r.id===i.purchase_request_item_id);return <div key={i.id} style={{display:"grid",gap:4,minWidth:0}}><strong>{reqItem?.description||"بند"}</strong><span>الكمية: {i.quantity} · سعر الوحدة: {formatDocumentMoney(i.unit_price,selectedOrderQuote.currency)} · الخصم: {formatDocumentMoney(i.discount_amount||0,selectedOrderQuote.currency)} · الضريبة: {formatDocumentMoney(i.tax_amount||0,selectedOrderQuote.currency)}</span><small>الإجمالي: {formatDocumentMoney(i.line_total??(Number(i.quantity)*Number(i.unit_price)-Number(i.discount_amount||0)+Number(i.tax_amount||0)),selectedOrderQuote.currency)}</small></div>})}{canCombineOrder&&<Button disabled={stageBusy} onClick={()=>createDraftOrder(true)}>إنشاء واعتماد أمر الشراء</Button>}</div>}</Panel>}
        <Panel title="عروض الموردين"><div className="procurement-record-list">{ws.quotes.map(row=><div key={row.id} className="procurement-record" style={cardStyle}><DocumentIdentity row={row} serialKey="quote_number"/><span>{supplierName(row.supplier_id)}</span><Status value={row.status}/></div>)}{!ws.quotes.length&&<Empty title="لا توجد عروض موردين"/>}</div></Panel>
      </>}
      {tab==="orders"&&<>
        <Panel title={`أوامر الشراء النشطة (${activeOrders.length})`}><div className="procurement-record-list">{activeOrders.map(orderCard)}{!activeOrders.length&&<Empty title="لا توجد أوامر شراء نشطة"/>}</div></Panel>
        <ArchiveSection title="أوامر الشراء السابقة" count={previousOrders.length}><div className="procurement-record-list">{previousOrders.map(orderCard)}{!previousOrders.length&&<Empty title="لا يوجد سجل أوامر سابق"/>}</div></ArchiveSection>
      </>}
      {tab==="receipts"&&<>
        {ws.capabilities.receive&&<Panel title="استلام أمر شراء وترحيله للمخزون"><div className="procurement-form" style={formStyle}>
          <Field label="أمر الشراء"><select style={inputStyle} value={receipt.order_id} onChange={event=>chooseReceiptOrder(event.target.value)}><option value="">اختر</option>{receivableOrders.map(row=><option key={row.id} value={row.id}>{recordName(row,"order_number")} · {row.order_number}</option>)}</select></Field>
          <Field label="المخزن"><select style={inputStyle} value={receipt.warehouse_id} onChange={event=>setReceipt({...receipt,warehouse_id:event.target.value})}><option value="">اختر</option>{inventory.warehouses.map(row=><option key={row.id} value={row.id}>{row.name}</option>)}</select></Field>
          <Field label="مرجع التسليم"><input style={inputStyle} value={receipt.delivery_ref} onChange={event=>setReceipt({...receipt,delivery_ref:event.target.value})}/></Field>
        </div>
        {selectedReceiptItems.length>0&&<div className="procurement-receipt-lines">
          <HelpText title="كميات الشحنة الفعلية">عدّل المقبول عند الاستلام الجزئي، وسجّل التالف أو المرفوض منفصلًا. يُرحّل المقبول فقط إلى المخزون.</HelpText>
          <div className="procurement-receipt-grid">{selectedReceiptItems.map(item=>{
            const remaining=Number(item.quantity)-Number(item.received_quantity),line=receiptLines[item.id]||{};
            return <div key={item.id} className="procurement-receipt-card">
              <div className="procurement-receipt-heading"><strong>{item.description}</strong><small>المتبقي: {remaining} {item.unit}</small></div>
              <div className="procurement-receipt-quantities">
                <Field label="الكمية المقبولة"><input aria-label={`الكمية المقبولة ${item.description}`} type="number" min="0" max={remaining} step="any" style={inputStyle} value={line.accepted??""} onChange={event=>updateReceiptLine(item.id,"accepted",event.target.value)}/></Field>
                <Field label="الكمية المرفوضة / التالفة"><input aria-label={`الكمية المرفوضة ${item.description}`} type="number" min="0" step="any" style={inputStyle} value={line.rejected??"0"} onChange={event=>updateReceiptLine(item.id,"rejected",event.target.value)}/></Field>
              </div>
              <Field label="ملاحظة الفحص"><input aria-label={`ملاحظة فحص ${item.description}`} style={inputStyle} value={line.notes??""} onChange={event=>updateReceiptLine(item.id,"notes",event.target.value)}/></Field>
            </div>
          })}</div>
        </div>}
        <div className="procurement-actions procurement-receipt-submit" style={actionsStyle}><Button disabled={!receipt.order_id||!receipt.warehouse_id||!selectedReceiptItems.length} onClick={receiveOrder}>استلام وترحيل</Button></div></Panel>}

        <Panel title="إيصالات الاستلام"><div className="procurement-record-list">{ws.receipts.map(row=><div key={row.id} className="procurement-record" style={cardStyle}><DocumentIdentity row={row} serialKey="receipt_number"/><Status value={row.status}/><Button onClick={()=>openDocument("receipt",row)}>معاينة وطباعة</Button></div>)}{!ws.receipts.length&&<Empty title="لا توجد إيصالات استلام"/>}</div></Panel>
      </>}
      {tab==="invoices"&&<>
        {ws.capabilities.invoice&&<Panel title="مراجعة واعتماد فاتورة المورد"><HelpText title="شرط المطابقة">تُعتمد الفاتورة بعد اكتمال استلام كل بنود الأمر. يمنع الخادم فوترة كمية غير مستلمة أو تكرار فاتورة المورد.</HelpText><div className="procurement-form" style={formStyle}>
          <Field label="أمر الشراء المستلم بالكامل"><select style={inputStyle} value={invoice.order_id} onChange={event=>chooseInvoiceOrder(event.target.value)}><option value="">اختر</option>{invoiceableOrders.map(row=><option key={row.id} value={row.id}>{recordName(row,"order_number")} · {row.order_number}</option>)}</select></Field>
          <Field label="رقم الفاتورة"><input style={inputStyle} value={invoice.invoice_number} aria-describedby={invoiceError?"supplier-invoice-feedback":undefined} onChange={event=>{setInvoiceError("");setInvoice({...invoice,invoice_number:event.target.value})}}/></Field>
          <Field label="تاريخ الفاتورة"><input type="date" style={inputStyle} value={invoice.invoice_date} onChange={event=>setInvoice({...invoice,invoice_date:event.target.value})}/></Field>
          <Button disabled={invoiceBusy} onClick={approveInvoice}>{invoiceBusy?"جاري الاعتماد...":"اعتماد الفاتورة"}</Button>
          {invoiceError&&<div id="supplier-invoice-feedback" role="alert" style={{gridColumn:"1/-1",flexBasis:"100%"}}><Notice type="error">{invoiceError}</Notice></div>}
        </div>
        {invoice.order_id&&ws.orders.find(row=>row.id===invoice.order_id)?.project_id==null&&<div style={{marginTop:14,padding:12,border:"1px solid var(--border)",borderRadius:10}}>
          <HelpText title="توزيع تكلفة المشتريات العامة (اختياري)">لو أمر الشراء عام، وزّع قيمة كل بند بعملة الأساس على مشروع أو أكثر. لازم مجموع توزيع كل بند يساوي صافي البند بعد الخصم وقبل ضريبة المدخلات. لا يتم إنشاء قيد أستاذ إضافي؛ تُرسل حصص المشروعات لمسار اعتماد التكلفة الفعلية.</HelpText>
          {ws.order_items.filter(item=>item.purchase_order_id===invoice.order_id).map(item=><div key={item.id} style={{padding:"10px 0",borderBottom:"1px solid var(--border)"}}>
            <div style={{fontWeight:700,marginBottom:6}}>{item.description} · صافي التكلفة المطلوب توزيعه: {netProjectCostBase(item,ws.orders.find(row=>row.id===invoice.order_id)).toFixed(2)} {ws.orders.find(row=>row.id===invoice.order_id)?.base_currency||""}</div>
            {(invoiceAllocations[item.id]||[{project_id:"",allocated_amount:""}]).map((row,index)=><div key={index} className="procurement-form" style={{display:"flex",gap:8,flexWrap:"wrap",marginBottom:6}}>
              <Field label="المشروع"><select style={inputStyle} value={row.project_id} onChange={event=>updateInvoiceAllocation(item.id,index,"project_id",event.target.value)}><option value="">اختر مشروعًا</option>{projects.map(project=><option key={project.id} value={project.id}>{project.project_code} · {project.project_name}</option>)}</select></Field>
              <Field label="المبلغ بعملة الأساس"><input style={inputStyle} type="number" min="0" step="0.01" value={row.allocated_amount} onChange={event=>updateInvoiceAllocation(item.id,index,"allocated_amount",event.target.value)}/></Field>
              <Button tone="ghost" onClick={()=>setInvoiceAllocations(current=>({...current,[item.id]:(current[item.id]||[]).filter((_,i)=>i!==index)}))} disabled={(invoiceAllocations[item.id]||[]).length<=1}>حذف</Button>
            </div>)}
            <Button tone="ghost" onClick={()=>setInvoiceAllocations(current=>({...current,[item.id]:[...(current[item.id]||[]),{project_id:"",allocated_amount:""}]}))}>إضافة مشروع للبند</Button>
          </div>)}
        </div>}
        </Panel>}
        <Panel title="فواتير الموردين"><div className="procurement-record-list">{ws.invoices.map(row=><div key={row.id} className="procurement-record" style={cardStyle}><DocumentIdentity row={row} serialKey="invoice_number"/><span>{supplierName(row.supplier_id)} · {formatDocumentMoney(row.total_amount,row.currency)}</span><Status value={row.status}/><Button onClick={()=>openDocument("invoice",row)}>معاينة وطباعة</Button>{approvalPolicy?.can_configure===true&&row.id==="ee34b7c4-9c4a-4621-8027-0ee4382d2a5c"&&row.status==="approved"&&<Button onClick={()=>reconcileRestoredInvoice(row)}>تسوية تقييم الاستلام المستعاد</Button>}</div>)}{!ws.invoices.length&&<Empty title="لا توجد فواتير موردين"/>}</div></Panel>
      </>}
    </>}
    <DetailsDrawer open={Boolean(selected)} title={selected?`${{request:"معاينة طلب الشراء",order:"معاينة أمر الشراء",receipt:"معاينة إذن الاستلام",invoice:"معاينة فاتورة المورد"}[selected.type]}`:""} description="المعاينة هي نفس محتوى الطباعة." onClose={()=>setSelected(null)} className="procurement-preview-drawer">
      {!rejecting&&!overrideRequest&&error&&<div role="alert" style={{position:"sticky",top:0,zIndex:2}}><Notice type="error">{error}</Notice></div>}
      <ProcurementDocument
        selection={selected} workspace={ws} projects={projects} suppliers={suppliers} canCorrectInvoice={approvalPolicy?.can_configure===true}
        sendReference={sendReference} setSendReference={setSendReference}
        orderName={orderName} setOrderName={setOrderName}
        onApproveRequest={approveRequest}
        onRejectRequest={row=>{if(ws.capabilities.reject_request)setRejecting(row)}}
        onApproveOrder={row=>call("approve_purchase_order",{target_order:row.id},"تم اعتماد أمر الشراء بعد المعاينة.")}
        onCorrectInvoice={correctInvoice}
        onReconcileRestoredInvoice={reconcileRestoredInvoice}
        onSendOrder={row=>call("mark_purchase_order_sent",{target_order:row.id,send_reference:sendReference||null},"تم تسجيل إرسال أمر الشراء للمورد.")}
        onRenameOrder={async row=>{if(!orderName.trim())return setError("اسم أمر الشراء مطلوب.");const saved=await call("set_purchase_order_display_name",{target_id:row.id,new_display_name:orderName.trim()},"تم تحديث اسم أمر الشراء.",{keepSelection:true});if(saved!==true)setSelected({type:"order",row:saved})}}
      />
    </DetailsDrawer>
    {rejecting&&ws.capabilities.reject_request&&<div className="procurement-rejection-layer" role="dialog" aria-modal="true" aria-label="رفض طلب الشراء"><div><h3>رفض طلب الشراء</h3>{error&&<div role="alert"><Notice type="error">{error}</Notice></div>}<Field label="سبب الرفض"><textarea style={{...inputStyle,width:"100%",minHeight:110}} value={rejectReason} onChange={event=>setRejectReason(event.target.value)} placeholder="اكتب سببًا واضحًا ليعرف مقدم الطلب المطلوب تعديله"/></Field><span style={actionsStyle}><Button tone="ghost" onClick={()=>{setRejecting(null);setRejectReason("")}}>رجوع</Button><Button tone="danger" onClick={()=>{if(!rejectReason.trim())return setError("سبب الرفض مطلوب.");void call("decide_purchase_request",{target_id:rejecting.id,approve:false,reason:rejectReason.trim()},"تم رفض الطلب مع تسجيل السبب.")}}>تأكيد الرفض</Button></span></div></div>}
    {overrideRequest&&<div className="procurement-rejection-layer" role="dialog" aria-modal="true" aria-label="تجاوز Owner لميزانية طلب الشراء"><div><h3>تجاوز استثنائي للميزانية</h3><p>هذا الطلب يتجاوز حدود الميزانية المعتمدة أو يحتوي بندًا خارجها. التجاوز متاح للـOwner فقط وسيُسجل بالكامل في Audit Log.</p><Field label="سبب التجاوز الإلزامي"><textarea style={{...inputStyle,width:"100%",minHeight:110}} value={overrideReason} onChange={event=>setOverrideReason(event.target.value)} placeholder="اكتب لماذا يجب اعتماد الطلب رغم تجاوز الميزانية"/></Field><span style={actionsStyle}><Button tone="ghost" onClick={()=>{setOverrideRequest(null);setOverrideReason("")}}>رجوع</Button><Button tone="danger" onClick={confirmBudgetOverride}>اعتماد بتجاوز Owner</Button></span></div></div>}
  </div>;
}
