import React,{useCallback,useEffect,useMemo,useState}from"react";
import{RefreshCw}from"lucide-react";
import{supabase}from"../supabaseClient";

const TYPE_LABELS={asset:"أصول",liability:"التزامات",equity:"حقوق ملكية",revenue:"إيرادات",cost_of_sales:"تكلفة مبيعات",expense:"مصروفات"};

function today(){return new Date().toISOString().slice(0,10)}
function yearStart(){const d=new Date();return `${d.getFullYear()}-01-01`}
function num(v){const n=Number(v||0);return Number.isFinite(n)?n:0}
function money(v){return new Intl.NumberFormat("ar-SA",{minimumFractionDigits:2,maximumFractionDigits:2}).format(num(v))}
function sideLabel(value){return value==="debit"?"مدين":value==="credit"?"دائن":"—"}

const xmlEsc=value=>String(value??"").replace(/[\u0000-\u0008\u000b\u000c\u000e-\u001f]/g,"").replace(/&/g,"&amp;").replace(/</g,"&lt;").replace(/>/g,"&gt;").replace(/"/g,"&quot;").replace(/'/g,"&apos;");
function buildReportXlsx(rows,headers,metadata,summary,title){
 const enc=new TextEncoder(), bytes=s=>enc.encode(s), ns="http://schemas.openxmlformats.org/spreadsheetml/2006/main";
 const headerRow=metadata.length+summary.length+3;
 const allRows=[[title],...metadata,...summary,[],headers,...rows];
 const sheetRows=allRows.map((cols,i)=>'<row r="'+(i+1)+'">'+cols.map((value,j)=>{const cell=String.fromCharCode(65+j)+(i+1);return typeof value==="number"&&Number.isFinite(value)?'<c r="'+cell+'" s="1"><v>'+value+'</v></c>':'<c r="'+cell+'" t="inlineStr"><is><t xml:space="preserve">'+xmlEsc(value)+'</t></is></c>'}).join("")+'</row>').join("");
 const parts={
 "[Content_Types].xml":'<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/><Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/></Types>',
 "_rels/.rels":'<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>',
 "xl/workbook.xml":'<workbook xmlns="'+ns+'" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="التقرير" sheetId="1" r:id="rId1"/></sheets></workbook>',
 "xl/_rels/workbook.xml.rels":'<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/></Relationships>',
 "xl/styles.xml":'<styleSheet xmlns="'+ns+'"><fonts count="1"><font><sz val="11"/><name val="Arial"/></font></fonts><fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills><borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs><cellXfs count="2"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/><xf numFmtId="4" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/></cellXfs><cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles></styleSheet>',
 "xl/worksheets/sheet1.xml":'<worksheet xmlns="'+ns+'"><sheetViews><sheetView workbookViewId="0" rightToLeft="1"><pane ySplit="'+headerRow+'" topLeftCell="A'+(headerRow+1)+'" activePane="bottomLeft" state="frozen"/></sheetView></sheetViews><cols><col min="1" max="1" width="23" customWidth="1"/><col min="2" max="'+headers.length+'" width="24" customWidth="1"/></cols><sheetData>'+sheetRows+'</sheetData><autoFilter ref="A'+headerRow+':'+String.fromCharCode(64+headers.length)+(headerRow+rows.length)+'"/></worksheet>'
 };
 const crc=data=>{let n=0xffffffff;for(const b of data){n^=b;for(let i=0;i<8;i++)n=(n>>>1)^((n&1)?0xedb88320:0)}return (n^0xffffffff)>>>0};
 const local=[],central=[];let offset=0,centralSize=0;
 function header(size){const b=new Uint8Array(size),v=new DataView(b.buffer);return {b,u16:(i,x)=>v.setUint16(i,x,true),u32:(i,x)=>v.setUint32(i,x,true)}}
 for(const [name,content] of Object.entries(parts)){const n=bytes(name),d=bytes('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'+content),sum=crc(d),a=header(30),b=header(46);a.u32(0,0x04034b50);a.u16(4,20);a.u16(12,33);a.u32(14,sum);a.u32(18,d.length);a.u32(22,d.length);a.u16(26,n.length);b.u32(0,0x02014b50);b.u16(4,20);b.u16(6,20);b.u16(14,33);b.u32(16,sum);b.u32(20,d.length);b.u32(24,d.length);b.u16(28,n.length);b.u32(42,offset);local.push(a.b,n,d);central.push(b.b,n);offset+=30+n.length+d.length;centralSize+=46+n.length}
 const end=header(22);end.u32(0,0x06054b50);end.u16(8,Object.keys(parts).length);end.u16(10,Object.keys(parts).length);end.u32(12,centralSize);end.u32(16,offset);
 return new Blob([...local,...central,end.b],{type:"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"});
}
function downloadReport({title,slug,headers,rows,metadata,summary}){
  const blob=buildReportXlsx(rows,headers,metadata,summary,title);
  const url=URL.createObjectURL(blob);
  const anchor=document.createElement("a");
  anchor.href=url;anchor.download="NEXTEP-"+slug+"-"+today()+".xlsx";
  document.body.appendChild(anchor);anchor.click();anchor.remove();
  setTimeout(()=>URL.revokeObjectURL(url),30000);
}
function printReport({title,headers,rows,metadata,summary}){
  const renderPair=([label,value])=>'<tr><th>'+xmlEsc(label)+'</th><td>'+xmlEsc(typeof value==="number"?money(value):value)+'</td></tr>';
  const html='<html lang="ar" dir="rtl"><head><meta charset="utf-8"><title>'+xmlEsc(title)+'</title><style>@page{size:A4 landscape;margin:12mm}body{font:12px Arial;color:#222}h1{font-size:20px}table{border-collapse:collapse;width:100%;margin:12px 0}th,td{border:1px solid #bbb;padding:6px;text-align:right;overflow-wrap:anywhere}th{background:#eee}thead{display:table-header-group}tr{break-inside:avoid}</style></head><body><h1>NEXTEP ERP – '+xmlEsc(title)+'</h1><table>'+[...metadata,...summary].map(renderPair).join("")+'</table><table><thead><tr>'+headers.map(h=>'<th>'+xmlEsc(h)+'</th>').join("")+'</tr></thead><tbody>'+rows.map(row=>'<tr>'+row.map(v=>'<td>'+xmlEsc(typeof v==="number"?money(v):v)+'</td>').join("")+'</tr>').join("")+'</tbody></table></body></html>';
  const frame=document.createElement("iframe");
  Object.assign(frame.style,{position:"fixed",left:"-10000px",top:"0",width:"1123px",height:"794px",border:"0"});
  frame.onload=()=>{const w=frame.contentWindow;w.addEventListener("afterprint",()=>frame.remove(),{once:true});w.focus();w.print()};
  frame.srcdoc=html;document.body.appendChild(frame);
}
function ReportActions({report,state,scope,documentData,load}){
  const enabled=!!report&&!state.loading&&!state.error&&report._exportScope===scope;
  return <div className="accounting-report-actions" style={{display:"flex",gap:8,flexWrap:"wrap"}}>
    <button type="button" className="accounting-button ghost" disabled={!enabled} onClick={()=>downloadReport(documentData())}>تصدير Excel</button>
    <button type="button" className="accounting-button ghost" disabled={!enabled} onClick={()=>printReport(documentData())}>طباعة / حفظ PDF</button>
    <button type="button" className="accounting-button ghost" onClick={load} disabled={state.loading}><RefreshCw size={14}/>تحديث</button>
  </div>;
}
const periodMeta=(filters,projects=[])=>[["من",filters.from||"—"],["إلى",filters.to||"—"],["المشروع",filters.project_id?(projects.find(p=>p.id===filters.project_id)?.project_name||projects.find(p=>p.id===filters.project_id)?.name||filters.project_id):"كل المشاريع"]];
const accountLabel=(accounts,id)=>id?(accounts.find(a=>a.id===id)?accounts.find(a=>a.id===id).account_code+" · "+accounts.find(a=>a.id===id).name_ar:id):"كل الحسابات";
const groupType=r=>r.is_posting?"ترحيل":"تجميعي";

function Controls({children}){return <div className="accounting-report-controls">{children}</div>}
function Field({label,children}){return <label className="accounting-report-field"><span>{label}</span>{children}</label>}
function Empty({children}){return <div className="accounting-empty">{children}</div>}

function LedgerReport({accounts,projects,initialAccountId,onAccountConsumed}){
  const [filters,setFilters]=useState({account_id:initialAccountId||"",from:yearStart(),to:today(),project_id:""});
  const [report,setReport]=useState(null);
  const [state,setState]=useState({loading:false,error:""});

  useEffect(()=>{
    if(initialAccountId){
      setFilters((f)=>({...f,account_id:initialAccountId}));
      onAccountConsumed?.();
    }
  },[initialAccountId,onAccountConsumed]);

  const load=useCallback(async()=>{
    if(!filters.account_id){setReport(null);setState({loading:false,error:"اختر حسابًا أولًا."});return}
    setState({loading:true,error:""});
    const result=await supabase.rpc("get_accounting_account_ledger",{
      target_account:filters.account_id,
      date_from:filters.from||null,
      date_to:filters.to||null,
      target_project:filters.project_id||null,
    });
    if(result.error){setReport(null);setState({loading:false,error:result.error.message||"تعذر تحميل كشف الحساب."});return}
    setReport(result.data?{...result.data,_exportScope:JSON.stringify(filters)}:null);setState({loading:false,error:""});
  },[filters]);

  useEffect(()=>{if(filters.account_id)void load()},[filters.account_id,load]);

  const tx=report?.transactions||[];
  return <section className="accounting-panel">
    <div className="accounting-report-heading"><div><h3>كشف حساب</h3><p>الحركات الفعلية على الحساب مع الرصيد الافتتاحي والجاري والمصدر.</p></div><ReportActions report={report} state={state} scope={JSON.stringify(filters)} load={load} documentData={()=>({title:"كشف حساب",slug:"Account-Ledger",metadata:[...periodMeta(filters,projects),["الحساب",accountLabel(accounts,filters.account_id)]],summary:[["الرصيد الافتتاحي",num(report.opening_balance)],["طبيعة الافتتاحي",sideLabel(report.opening_side)],["إجمالي مدين",tx.reduce((n,r)=>n+num(r.debit),0)],["إجمالي دائن",tx.reduce((n,r)=>n+num(r.credit),0)],["الرصيد الختامي",num(report.closing_balance)],["طبيعة الختامي",report.closing_raw>0?"مدين":report.closing_raw<0?"دائن":"—"],["عدد الحركات",tx.length]],headers:["التاريخ","رقم القيد","البيان","المرجع","مدين","دائن","الرصيد الجاري","الطبيعة","المصدر","معرف المصدر"],rows:tx.map(r=>[r.entry_date,r.entry_number,r.line_description||r.journal_description||"",r.line_reference||r.journal_reference||"",num(r.debit),num(r.credit),num(r.running_balance),sideLabel(r.running_side),r.source_module||r.entry_origin||"",r.source_record_id||""])})}/></div>
    <Controls>
      <Field label="الحساب"><select value={filters.account_id} onChange={(e)=>setFilters((f)=>({...f,account_id:e.target.value}))}><option value="">اختر حسابًا</option>{accounts.map((a)=><option key={a.id} value={a.id}>{a.account_code} · {a.name_ar}{a.is_posting?"":" · تجميعي"}</option>)}</select></Field>
      <Field label="من"><input type="date" value={filters.from} onChange={(e)=>setFilters((f)=>({...f,from:e.target.value}))}/></Field>
      <Field label="إلى"><input type="date" value={filters.to} onChange={(e)=>setFilters((f)=>({...f,to:e.target.value}))}/></Field>
      <Field label="المشروع"><select value={filters.project_id} onChange={(e)=>setFilters((f)=>({...f,project_id:e.target.value}))}><option value="">كل المشاريع</option>{projects.map((p)=><option key={p.id} value={p.id}>{p.project_code||""} {p.project_name||p.name||""}</option>)}</select></Field>
    </Controls>

    {state.error&&<div className="accounting-notice error">{state.error}</div>}
    {state.loading?<Empty>جارِ تحميل كشف الحساب...</Empty>:report&&<>
      <div className="accounting-report-kpis">
        <div><span>الرصيد الافتتاحي</span><b>{money(report.opening_balance)}</b><small>{sideLabel(report.opening_side)}</small></div>
        <div><span>الرصيد الختامي</span><b>{money(report.closing_balance)}</b><small>{report.closing_raw>0?"مدين":report.closing_raw<0?"دائن":"—"}</small></div>
        <div><span>عدد الحركات</span><b>{tx.length}</b></div>
      </div>
      {tx.length===0?<Empty>لا توجد حركات على الحساب في الفترة المحددة.</Empty>:<div className="accounting-report-table-wrap"><table className="accounting-report-table">
        <thead><tr><th>التاريخ</th><th>القيد</th><th>البيان</th><th>المرجع</th><th>مدين</th><th>دائن</th><th>الرصيد الجاري</th><th>المصدر</th></tr></thead>
        <tbody>{tx.map((row)=><tr key={row.line_id}>
          <td>{row.entry_date}</td><td><b>{row.entry_number}</b>{row.master_overridden&&<small>Master Rev {row.revision_number}</small>}</td>
          <td>{row.line_description||row.journal_description||"—"}</td><td>{row.line_reference||row.journal_reference||"—"}</td>
          <td>{num(row.debit)?money(row.debit):"—"}</td><td>{num(row.credit)?money(row.credit):"—"}</td><td><b>{money(row.running_balance)}</b><small>{sideLabel(row.running_side)}</small></td>
          <td>{row.source_module?<><b>{row.source_module}</b><small>{row.source_record_id||"—"}</small></>:(row.entry_origin||"—")}</td>
        </tr>)}</tbody>
      </table></div>}
    </>}
  </section>;
}

function TrialBalanceReport({accounts,projects,onOpenLedger}){
  const [filters,setFilters]=useState({from:yearStart(),to:today(),account_id:"",account_type:"",project_id:""});
  const [report,setReport]=useState(null);
  const [state,setState]=useState({loading:true,error:""});

  const load=useCallback(async()=>{
    setState({loading:true,error:""});
    const result=await supabase.rpc("get_accounting_trial_balance",{
      date_from:filters.from||null,date_to:filters.to||null,
      target_account:filters.account_id||null,target_account_type:filters.account_type||null,
      target_project:filters.project_id||null,
    });
    if(result.error){setReport(null);setState({loading:false,error:result.error.message||"تعذر تحميل ميزان المراجعة."});return}
    setReport(result.data?{...result.data,_exportScope:JSON.stringify(filters)}:null);setState({loading:false,error:""});
  },[filters]);

  useEffect(()=>{void load()},[load]);

  const rows=report?.rows||[];
  const t=report?.totals||{};
  return <section className="accounting-panel">
    <div className="accounting-report-heading"><div><h3>ميزان المراجعة</h3><p>الأرصدة الافتتاحية وحركة الفترة والأرصدة الختامية مع تجميع الحسابات الفرعية.</p></div><ReportActions report={report} state={state} scope={JSON.stringify(filters)} load={load} documentData={()=>({title:"ميزان المراجعة",slug:"Trial-Balance",metadata:[...periodMeta(filters,projects),["الحساب",accountLabel(accounts,filters.account_id)],["النوع",TYPE_LABELS[filters.account_type]||"كل الأنواع"],["ملاحظة","صفوف الحسابات التجميعية للعرض فقط؛ لا تجمع مرة أخرى مع الأبناء."]],summary:[["حركة مدين",num(t.period_debit)],["حركة دائن",num(t.period_credit)],["اتزان الأستاذ",report.full_gl_balanced?"متزن":"يوجد فرق"]],headers:["كود الحساب","الحساب","نوع الصف","افتتاحي مدين","افتتاحي دائن","حركة مدين","حركة دائن","ختامي مدين","ختامي دائن"],rows:rows.map(r=>[r.account_code,r.name_ar,groupType(r),num(r.opening_debit),num(r.opening_credit),num(r.period_debit),num(r.period_credit),num(r.closing_debit),num(r.closing_credit)])})}/></div>
    <Controls>
      <Field label="من"><input type="date" value={filters.from} onChange={(e)=>setFilters((f)=>({...f,from:e.target.value}))}/></Field>
      <Field label="إلى"><input type="date" value={filters.to} onChange={(e)=>setFilters((f)=>({...f,to:e.target.value}))}/></Field>
      <Field label="الحساب"><select value={filters.account_id} onChange={(e)=>setFilters((f)=>({...f,account_id:e.target.value}))}><option value="">كل الحسابات</option>{accounts.map((a)=><option key={a.id} value={a.id}>{a.account_code} · {a.name_ar}</option>)}</select></Field>
      <Field label="النوع"><select value={filters.account_type} onChange={(e)=>setFilters((f)=>({...f,account_type:e.target.value}))}><option value="">كل الأنواع</option>{Object.entries(TYPE_LABELS).map(([k,v])=><option value={k} key={k}>{v}</option>)}</select></Field>
      <Field label="المشروع"><select value={filters.project_id} onChange={(e)=>setFilters((f)=>({...f,project_id:e.target.value}))}><option value="">كل المشاريع</option>{projects.map((p)=><option key={p.id} value={p.id}>{p.project_code||""} {p.project_name||p.name||""}</option>)}</select></Field>
    </Controls>
    {state.error&&<div className="accounting-notice error">{state.error}</div>}
    {state.loading?<Empty>جارِ تحميل ميزان المراجعة...</Empty>:<>
      <div className="accounting-report-balance-status">
        <span className={report?.full_gl_balanced?"ok":"bad"}>{report?.full_gl_balanced?"دفتر الأستاذ متزن":"يوجد فرق في دفتر الأستاذ"}</span>
        <span>حركة الفترة: مدين <b>{money(t.period_debit)}</b> · دائن <b>{money(t.period_credit)}</b></span>
      </div>
      {rows.length===0?<Empty>لا توجد أرصدة في النطاق المحدد.</Empty>:<div className="accounting-report-table-wrap"><table className="accounting-report-table trial">
        <thead><tr><th>الحساب</th><th>افتتاحي مدين</th><th>افتتاحي دائن</th><th>حركة مدين</th><th>حركة دائن</th><th>ختامي مدين</th><th>ختامي دائن</th></tr></thead>
        <tbody>{rows.map((row)=><tr key={row.id} className={row.is_posting?"":"group-row"}>
          <td><button type="button" className="accounting-report-account-link" style={{"--report-depth":Math.max(0,num(row.depth)-1)}} onClick={()=>onOpenLedger(row.id)}><b>{row.account_code}</b> · {row.name_ar}</button></td>
          <td>{money(row.opening_debit)}</td><td>{money(row.opening_credit)}</td><td>{money(row.period_debit)}</td><td>{money(row.period_credit)}</td><td>{money(row.closing_debit)}</td><td>{money(row.closing_credit)}</td>
        </tr>)}</tbody>
      </table></div>}
      <div className="accounting-report-note">إجماليات أعلى الجدول محسوبة من القيود المباشرة مرة واحدة؛ صفوف الحسابات التجميعية للعرض الهرمي فقط ولا تُجمع فوق الأبناء مرة ثانية.</div>
    </>}
  </section>;
}

function ProfitLossReport({projects,onOpenLedger}){
  const [filters,setFilters]=useState({from:yearStart(),to:today(),project_id:""});
  const [report,setReport]=useState(null);
  const [state,setState]=useState({loading:true,error:""});

  const load=useCallback(async()=>{
    setState({loading:true,error:""});
    const result=await supabase.rpc("get_accounting_profit_loss",{
      date_from:filters.from||null,
      date_to:filters.to||null,
      target_project:filters.project_id||null,
    });
    if(result.error){setReport(null);setState({loading:false,error:result.error.message||"تعذر تحميل قائمة الأرباح والخسائر."});return}
    setReport(result.data?{...result.data,_exportScope:JSON.stringify(filters)}:null);setState({loading:false,error:""});
  },[filters]);

  useEffect(()=>{void load()},[load]);

  const rows=report?.rows||[];
  const summary=report?.summary||{};
  const groups=useMemo(()=>({
    revenue:rows.filter((r)=>r.account_type==="revenue"),
    cost_of_sales:rows.filter((r)=>r.account_type==="cost_of_sales"),
    expense:rows.filter((r)=>r.account_type==="expense"),
    disposal_gain:rows.filter((r)=>r.account_type==="disposal_gain"),
  }),[rows]);

  const renderRows=(type)=>groups[type].map((row)=><div className={"balance-sheet-row "+(row.is_posting?"":"group")} key={row.id}>
    <button type="button" onClick={()=>onOpenLedger(row.id)} style={{"--report-depth":Math.max(0,num(row.depth)-1)}}><span><b>{row.account_code}</b> · {row.name_ar}</span><strong>{money(row.amount)}</strong></button>
  </div>);

  return <section className="accounting-panel">
    <div className="accounting-report-heading"><div><h3>قائمة الأرباح والخسائر</h3><p>مشتقة مباشرة من القيود المرحّلة خلال الفترة المحددة، مع إمكانية التصفية حسب المشروع.</p></div><ReportActions report={report} state={state} scope={JSON.stringify(filters)} load={load} documentData={()=>({title:"قائمة الأرباح والخسائر",slug:"Profit-Loss",metadata:[...periodMeta(filters,projects),["ملاحظة","صفوف الحسابات التجميعية للعرض فقط ولا تجمع مرة أخرى."]],summary:[["الإيرادات",num(summary.revenue)],["تكلفة المبيعات",num(summary.cost_of_sales)],["مجمل الربح",num(summary.gross_profit)],["المصروفات",num(summary.expenses)],["أرباح استبعاد الأصول",num(summary.disposal_gain)],["صافي الربح / الخسارة",num(summary.profit_loss)]],headers:["الكود","الحساب","التصنيف","نوع الصف","المبلغ"],rows:["revenue","cost_of_sales","expense","disposal_gain"].flatMap(type=>groups[type].map(r=>[r.account_code,r.name_ar,TYPE_LABELS[type]||"أرباح استبعاد الأصول",groupType(r),num(r.amount)]))})}/></div>
    <Controls>
      <Field label="من"><input type="date" value={filters.from} onChange={(e)=>setFilters((f)=>({...f,from:e.target.value}))}/></Field>
      <Field label="إلى"><input type="date" value={filters.to} onChange={(e)=>setFilters((f)=>({...f,to:e.target.value}))}/></Field>
      <Field label="المشروع"><select value={filters.project_id} onChange={(e)=>setFilters((f)=>({...f,project_id:e.target.value}))}><option value="">كل المشاريع</option>{projects.map((p)=><option key={p.id} value={p.id}>{p.project_code||""} {p.project_name||p.name||""}</option>)}</select></Field>
    </Controls>

    {state.error&&<div className="accounting-notice error">{state.error}</div>}
    {state.loading?<Empty>جارِ تحميل قائمة الأرباح والخسائر...</Empty>:report&&<>
      <div className="accounting-report-kpis">
        <div><span>الإيرادات</span><b>{money(summary.revenue)}</b></div>
        <div><span>تكلفة المبيعات</span><b>{money(summary.cost_of_sales)}</b></div>
        <div><span>مجمل الربح</span><b>{money(summary.gross_profit)}</b></div>
        <div><span>المصروفات</span><b>{money(summary.expenses)}</b></div>
        <div><span>أرباح استبعاد الأصول</span><b>{money(summary.disposal_gain)}</b></div>
        <div><span>صافي الربح / الخسارة</span><b>{money(summary.profit_loss)}</b></div>
      </div>

      <div className="balance-sheet-grid">
        <div className="balance-sheet-section"><h4>الإيرادات</h4>{groups.revenue.length?renderRows("revenue"):<Empty>لا توجد إيرادات في الفترة.</Empty>}<div className="balance-sheet-total"><span>إجمالي الإيرادات</span><b>{money(summary.revenue)}</b></div></div>
        <div className="balance-sheet-section"><h4>تكلفة المبيعات</h4>{groups.cost_of_sales.length?renderRows("cost_of_sales"):<Empty>لا توجد تكلفة مبيعات في الفترة.</Empty>}<div className="balance-sheet-total"><span>إجمالي تكلفة المبيعات</span><b>{money(summary.cost_of_sales)}</b></div></div>
        <div className="balance-sheet-section"><h4>المصروفات</h4>{groups.expense.length?renderRows("expense"):<Empty>لا توجد مصروفات في الفترة.</Empty>}<div className="balance-sheet-total"><span>إجمالي المصروفات</span><b>{money(summary.expenses)}</b></div></div>
      </div>

      {groups.disposal_gain.length>0&&<div className="balance-sheet-section"><h4>أرباح استبعاد الأصول (خارج الإيرادات)</h4>{renderRows("disposal_gain")}<div className="balance-sheet-total"><span>إجمالي الأرباح الأخرى من الاستبعاد</span><b>{money(summary.disposal_gain)}</b></div></div>}
      <div className="balance-sheet-equation ok">
        <span>الإيرادات <b>{money(summary.revenue)}</b></span>
        <span>−</span>
        <span>تكلفة المبيعات <b>{money(summary.cost_of_sales)}</b></span>
        <span>−</span>
        <span>المصروفات <b>{money(summary.expenses)}</b></span>
        <span>+</span><span>أرباح الاستبعاد <b>{money(summary.disposal_gain)}</b></span>
        <span>=</span>
        <span>صافي الربح / الخسارة <b>{money(summary.profit_loss)}</b></span>
      </div>
      <div className="accounting-report-note">مجمل الربح = الإيرادات − تكلفة المبيعات. صافي الربح / الخسارة = مجمل الربح − المصروفات + أرباح استبعاد الأصول. صفوف الحسابات التجميعية للعرض فقط ولا تُجمع مرة ثانية في الإجماليات.</div>
    </>}
  </section>;
}

function BalanceSheetReport({onOpenLedger}){
  const [date,setDate]=useState(today());
  const [report,setReport]=useState(null);
  const [state,setState]=useState({loading:true,error:""});

  const load=useCallback(async()=>{
    setState({loading:true,error:""});
    const result=await supabase.rpc("get_accounting_balance_sheet",{as_of_date:date||null});
    if(result.error){setReport(null);setState({loading:false,error:result.error.message||"تعذر تحميل قائمة المركز المالي."});return}
    setReport(result.data?{...result.data,_exportScope:JSON.stringify(date)}:null);setState({loading:false,error:""});
  },[date]);

  useEffect(()=>{void load()},[load]);

  const rows=report?.rows||[];
  const cyplId=report?.current_year_profit_loss_mapping?.account_id||"";
  const groups=useMemo(()=>({
    asset:rows.filter((r)=>r.account_type==="asset"),
    liability:rows.filter((r)=>r.account_type==="liability"),
    equity:rows.filter((r)=>r.account_type==="equity"&&r.id!==cyplId),
  }),[rows,cyplId]);
  const s=report?.summary||{};
  const pl=report?.profit_loss||{};

  const renderRows=(type)=>groups[type].map((row)=><div className={"balance-sheet-row "+(row.is_posting?"":"group")} key={row.id}>
    <button type="button" onClick={()=>onOpenLedger(row.id)} style={{"--report-depth":Math.max(0,num(row.depth)-1)}}><span><b>{row.account_code}</b> · {row.name_ar}</span><strong>{money(row.amount)}</strong></button>
  </div>);

  return <section className="accounting-panel">
    <div className="accounting-report-heading"><div><h3>الميزانية / قائمة المركز المالي</h3><p>مشتقة مباشرة من دفتر الأستاذ حتى التاريخ المحدد، بدون تخزين إجماليات منفصلة.</p></div><ReportActions report={report} state={state} scope={JSON.stringify(date)} load={load} documentData={()=>({title:"قائمة المركز المالي",slug:"Balance-Sheet",metadata:[["حتى تاريخ",date],["بداية السنة المالية",report.fiscal_start||"—"],["ملاحظة","صفوف الحسابات التجميعية للعرض فقط ولا تجمع مرة أخرى."]],summary:[["إجمالي الأصول",num(s.total_assets)],["إجمالي الالتزامات",num(s.total_liabilities)],["إجمالي حقوق الملكية",num(s.total_equity)],["ربح / خسارة الفترة الحالية",num(s.current_period_profit_loss)],["الالتزامات وحقوق الملكية",num(s.total_liabilities_and_equity)],["الفرق",num(s.difference)]],headers:["الكود","الحساب","التصنيف","نوع الصف","الرصيد"],rows:[...["asset","liability","equity"].flatMap(type=>groups[type].map(r=>[r.account_code,r.name_ar,TYPE_LABELS[type],groupType(r),num(r.amount)])),["","ربح / خسارة الفترة الحالية","حقوق ملكية","مشتق",num(s.current_period_profit_loss)]]})}/></div>
    <Controls><Field label="حتى تاريخ"><input type="date" value={date} onChange={(e)=>setDate(e.target.value)}/></Field></Controls>
    {state.error&&<div className="accounting-notice error">{state.error}</div>}
    {state.loading?<Empty>جارِ تحميل قائمة المركز المالي...</Empty>:report&&<>
      <div className="balance-sheet-grid">
        <div className="balance-sheet-section"><h4>الأصول</h4>{renderRows("asset")}<div className="balance-sheet-total"><span>إجمالي الأصول</span><b>{money(s.total_assets)}</b></div></div>
        <div className="balance-sheet-section"><h4>الالتزامات</h4>{renderRows("liability")}<div className="balance-sheet-total"><span>إجمالي الالتزامات</span><b>{money(s.total_liabilities)}</b></div></div>
        <div className="balance-sheet-section"><h4>حقوق الملكية</h4>{renderRows("equity")}<div className="balance-sheet-derived"><span>ربح / خسارة الفترة الحالية</span><b>{money(s.current_period_profit_loss)}</b></div><div className="balance-sheet-total"><span>إجمالي حقوق الملكية</span><b>{money(s.total_equity)}</b></div></div>
      </div>
      <div className="accounting-report-kpis">
        <div><span>الإيرادات</span><b>{money(pl.revenue)}</b></div>
        <div><span>تكلفة المبيعات</span><b>{money(pl.cost_of_sales)}</b></div>
        <div><span>المصروفات</span><b>{money(pl.expenses)}</b></div>
        <div><span>الربح / الخسارة</span><b>{money(pl.current_period_profit_loss)}</b></div>
      </div>
      <div className={"balance-sheet-equation "+(s.is_balanced?"ok":"bad")}>
        <span>الأصول <b>{money(s.total_assets)}</b></span><span>=</span><span>الالتزامات + حقوق الملكية <b>{money(s.total_liabilities_and_equity)}</b></span><span>الفرق <b>{money(s.difference)}</b></span>
      </div>
      <div className="accounting-report-note">بداية السنة المالية المستخدمة: {report.fiscal_start}. ربح/خسارة الفترة يُشتق من الإيرادات − تكلفة المبيعات − المصروفات ويظهر في حقوق الملكية مرة واحدة فقط.</div>
    </>}
  </section>;
}

export function AccountingReportsWorkspace({accounts=[],projects=[]}){
  const [reportTab,setReportTab]=useState("trial");
  const [ledgerAccount,setLedgerAccount]=useState("");

  const openLedger=(accountId)=>{setLedgerAccount(accountId);setReportTab("ledger")};

  return <div className="accounting-reports-workspace">
    <nav className="accounting-report-tabs" aria-label="التقارير المحاسبية">
      <button type="button" className={reportTab==="ledger"?"active":""} onClick={()=>setReportTab("ledger")}>كشف حساب</button>
      <button type="button" className={reportTab==="trial"?"active":""} onClick={()=>setReportTab("trial")}>ميزان المراجعة</button>
      <button type="button" className={reportTab==="balance"?"active":""} onClick={()=>setReportTab("balance")}>الميزانية</button>
      <button type="button" className={reportTab==="profitLoss"?"active":""} onClick={()=>setReportTab("profitLoss")}>الأرباح والخسائر</button>
    </nav>
    {reportTab==="ledger"&&<LedgerReport accounts={accounts} projects={projects} initialAccountId={ledgerAccount} onAccountConsumed={()=>setLedgerAccount("")}/>}
    {reportTab==="trial"&&<TrialBalanceReport accounts={accounts} projects={projects} onOpenLedger={openLedger}/>}
    {reportTab==="balance"&&<BalanceSheetReport onOpenLedger={openLedger}/>}
    {reportTab==="profitLoss"&&<ProfitLossReport projects={projects} onOpenLedger={openLedger}/>}
  </div>;
}
