import React, { useCallback, useEffect, useMemo, useState } from "react";
import { supabase } from "../supabaseClient";
import { accountMatchesLookup, compactAccountCode } from "./accountCodes";

const STATUS_LABELS={draft:"مسودة",posted:"مرحّل",reversed:"معكوس"};
const ORIGIN_LABELS={manual:"يدوي",opening:"افتتاحي",system:"تلقائي",reversal:"عكسي"};

const SOURCE_NAMES={customers:"العملاء",suppliers:"الموردون",expenses:"المصروفات",daily_labor:"العمالة اليومية",employee_cash_custody:"عهد الموظفين",fixed_assets:"الأصول الثابتة",inventory:"المخزون",payroll:"الرواتب",procurement:"المشتريات",production:"الإنتاج",projects:"المشروعات",salary_advances:"سلف الرواتب",sales:"المبيعات"};
const EVENT_NAMES={expense_posted:"مصروف معتمد",customer_receipt_classified:"سند قبض",supplier_payment_classified:"سند دفع",supplier_invoice_approved:"فاتورة مورد",goods_receipt_inventory_posted:"إذن استلام",payroll_accrual_posted:"استحقاق راتب",payroll_payment_posted:"سداد راتب",monthly_depreciation_posted:"إهلاك",project_revenue_recognized:"إثبات إيراد مشروع",project_wip_accumulated:"تكلفة مشروع تحت التنفيذ",production_material_issue_posted:"صرف خامات",production_completion_posted:"إتمام إنتاج",production_labor_overhead_absorbed:"تحميل تكلفة إنتاج",customer_advance_allocated:"تخصيص دفعة عميل",supplier_advance_allocated:"تخصيص دفعة مورد"};
const sourceKey=row=>row.entry_origin==="reversal"?"reversal":row.source_module||row.entry_origin||"manual";
const sourceName=row=>sourceKey(row)==="reversal"?"قيد عكسي":EVENT_NAMES[row.source_event]||SOURCE_NAMES[row.source_module]||ORIGIN_LABELS[row.entry_origin]||"عملية محاسبية";
const cleanReference=value=>{const s=String(value||"");return /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/i.test(s)?"":s};
const docNumber=row=>cleanReference(row.source_document_number||row.document_number||row.reference||row.source_record_id);
const normalizeSearch=value=>String(value??"").toLowerCase().normalize("NFKC").replace(/[أإآ]/g,"ا").replace(/[\u064b-\u065f]/g,"").replace(/[٠-٩]/g,s=>String(s.charCodeAt(0)-1632)).replace(/[۰-۹]/g,s=>String(s.charCodeAt(0)-1776));
const xmlEsc=value=>String(value??"").replace(/[\u0000-\u0008\u000b\u000c\u000e-\u001f]/g,"").replace(/&/g,"&amp;").replace(/</g,"&lt;").replace(/>/g,"&gt;").replace(/"/g,"&quot;").replace(/'/g,"&apos;");
function journalRows(rows,accountMap){
 return rows.flatMap(row=>(row.lines?.length?row.lines:[{}]).map(line=>{const account=accountMap.get(line.account_id)||{};return [row.entry_number,row.entry_date,row.description,STATUS_LABELS[row.status]||row.status,sourceName(row),docNumber(row),cleanReference(row.reference),account.account_code||line.account_code||"",account.name_ar||line.account_name||"",line.description||"",amount(line.debit),amount(line.credit),cleanReference(line.reference),line.project_name||row.project_name||""]}));
}
const EXPORT_HEADERS=["رقم القيد","التاريخ","بيان القيد","الحالة","المصدر","رقم المستند / المرجع","المرجع","كود الحساب","اسم الحساب","بيان السطر","مدين","دائن","مرجع السطر","المشروع"];
// Small standards-compliant uncompressed ZIP, used to write native XLSX without dependencies.
function buildJournalXlsx(rows){
 const enc=new TextEncoder(), bytes=s=>enc.encode(s), ns="http://schemas.openxmlformats.org/spreadsheetml/2006/main";
 const sheetRows=[EXPORT_HEADERS,...rows].map((cols,i)=>'<row r="'+(i+1)+'">'+cols.map((value,j)=>{const cell=String.fromCharCode(65+j)+(i+1);return typeof value==="number"&&Number.isFinite(value)?'<c r="'+cell+'" s="1"><v>'+value+'</v></c>':'<c r="'+cell+'" t="inlineStr"><is><t xml:space="preserve">'+xmlEsc(value)+'</t></is></c>'}).join("")+'</row>').join("");
 const parts={
 "[Content_Types].xml":'<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/><Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/></Types>',
 "_rels/.rels":'<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>',
 "xl/workbook.xml":'<workbook xmlns="'+ns+'" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="القيود" sheetId="1" r:id="rId1"/></sheets></workbook>',
 "xl/_rels/workbook.xml.rels":'<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/></Relationships>',
 "xl/styles.xml":'<styleSheet xmlns="'+ns+'"><fonts count="1"><font><sz val="11"/><name val="Arial"/></font></fonts><fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills><borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs><cellXfs count="2"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/><xf numFmtId="4" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/></cellXfs><cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles></styleSheet>',
 "xl/worksheets/sheet1.xml":'<worksheet xmlns="'+ns+'"><sheetViews><sheetView workbookViewId="0" rightToLeft="1"><pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/></sheetView></sheetViews><cols><col min="1" max="2" width="19" customWidth="1"/><col min="3" max="10" width="28" customWidth="1"/><col min="11" max="14" width="18" customWidth="1"/></cols><sheetData>'+sheetRows+'</sheetData><autoFilter ref="A1:N'+(rows.length+1)+'"/></worksheet>'
 };
 const crc=data=>{let n=0xffffffff;for(const b of data){n^=b;for(let i=0;i<8;i++)n=(n>>>1)^((n&1)?0xedb88320:0)}return (n^0xffffffff)>>>0};
 const local=[],central=[];let offset=0,centralSize=0;
 function header(size){const b=new Uint8Array(size),v=new DataView(b.buffer);return {b,u16:(i,x)=>v.setUint16(i,x,true),u32:(i,x)=>v.setUint32(i,x,true)}}
 for(const [name,content] of Object.entries(parts)){const n=bytes(name),d=bytes('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'+content),sum=crc(d),a=header(30),b=header(46);a.u32(0,0x04034b50);a.u16(4,20);a.u16(12,33);a.u32(14,sum);a.u32(18,d.length);a.u32(22,d.length);a.u16(26,n.length);b.u32(0,0x02014b50);b.u16(4,20);b.u16(6,20);b.u16(14,33);b.u32(16,sum);b.u32(20,d.length);b.u32(24,d.length);b.u16(28,n.length);b.u32(42,offset);local.push(a.b,n,d);central.push(b.b,n);offset+=30+n.length+d.length;centralSize+=46+n.length}
 const end=header(22);end.u32(0,0x06054b50);end.u16(8,Object.keys(parts).length);end.u16(10,Object.keys(parts).length);end.u32(12,centralSize);end.u32(16,offset);
 return new Blob([...local,...central,end.b],{type:"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"});
}
function downloadJournals(rows,accountMap){const blob=buildJournalXlsx(journalRows(rows,accountMap));const url=URL.createObjectURL(blob);const a=document.createElement("a");a.href=url;a.download="NEXTEP-Journals-"+(rows.length===1?String(rows[0].entry_number).replace(/[^a-zA-Z0-9_-]/g,"_"):today())+".xlsx";document.body.appendChild(a);a.click();a.remove();setTimeout(()=>URL.revokeObjectURL(url),30000)}
function printJournal(row,accountMap){
 const lines=journalRows([row],accountMap);const logo=new URL("/logo.png",location.origin).href;
 const html='<html lang="ar" dir="rtl"><head><meta charset="utf-8"><title>'+xmlEsc(row.entry_number)+'</title><style>@page{size:A4;margin:14mm}body{font:14px Arial;color:#222;margin:0}header,footer{display:flex;align-items:center;justify-content:space-between;border-bottom:2px solid #333;padding:10px 0}header img{width:115px;height:45px;object-fit:contain}footer{border-top:1px solid #aaa;border-bottom:0;margin-top:22px;font-size:11px}footer img{width:70px}table{border-collapse:collapse;width:100%;margin:16px 0}th,td{border:1px solid #aaa;padding:7px;text-align:right;overflow-wrap:anywhere}th{background:#eee}thead{display:table-header-group}tr{break-inside:avoid}td.num{text-align:left;white-space:nowrap}</style></head><body><header><img src="'+logo+'" alt="NEXTEP"><h2>قيد يومية</h2><b>NEXTEP Factory ERP</b></header><p><b>'+xmlEsc(row.entry_number)+'</b> | '+xmlEsc(row.entry_date)+' | '+xmlEsc(STATUS_LABELS[row.status])+'</p><p>البيان: '+xmlEsc(row.description)+'</p><p>المصدر: '+xmlEsc(sourceName(row))+' '+xmlEsc(docNumber(row))+'</p><table><thead><tr><th>الحساب</th><th>بيان السطر</th><th>مدين</th><th>دائن</th></tr></thead><tbody>'+lines.map(l=>'<tr><td>'+xmlEsc(l[7]+" · "+l[8])+'</td><td>'+xmlEsc(l[9])+'</td><td class="num">'+money(l[10])+'</td><td class="num">'+money(l[11])+'</td></tr>').join("")+'<tr><th colspan="2">الإجمالي</th><th>'+money(row.total_debit)+'</th><th>'+money(row.total_credit)+'</th></tr></tbody></table><footer><img src="'+logo+'" alt="NEXTEP"><span>'+xmlEsc(new Date().toLocaleString("ar-EG"))+'</span><span>NEXTEP Factory ERP</span></footer></body></html>';
 const frame=document.createElement("iframe");Object.assign(frame.style,{position:"fixed",left:"-10000px",top:"0",width:"794px",height:"1123px",border:"0"});frame.onload=()=>{const w=frame.contentWindow;w.addEventListener("afterprint",()=>frame.remove(),{once:true});w.focus();w.print()};frame.srcdoc=html;document.body.appendChild(frame);
}


function today(){return new Date().toISOString().slice(0,10)}
function amount(value){const n=Number(value||0);return Number.isFinite(n)?n:0}
function money(value){return new Intl.NumberFormat("ar-SA",{minimumFractionDigits:2,maximumFractionDigits:2}).format(amount(value))}
function blankLine(){return{account_id:"",debit:"",credit:"",description:""}}
function blankEditor(){return{mode:"create",id:"",entry_origin:"manual",entry_date:today(),reference:"",description:"",lines:[blankLine(),blankLine()],edit_reason:"",legacy_account_ids:[]}}

function editorFromJournal(row,mode){
  return{
    mode,id:row.id,entry_origin:row.entry_origin,entry_date:row.entry_date||today(),
    reference:row.reference||"",description:row.description||"",
    lines:(row.lines||[]).map((line)=>({
      account_id:line.account_id||"",debit:String(line.debit||""),credit:String(line.credit||""),
      description:line.description||"",
    })),
    edit_reason:"",
    legacy_account_ids:[...new Set((row.lines||[]).map((line)=>line.account_id).filter(Boolean))],
  };
}

function JournalAccountPicker({accounts,value,legacyAccountIds=[],onSelect,index}){
  const[query,setQuery]=useState("");
  const selected=accounts.find((account)=>account.id===value);
  const normalized=query.trim();
  const results=useMemo(()=>{
    if(!normalized)return[];
    return accounts
      .filter((account)=>Boolean(account.is_active&&account.is_posting)||legacyAccountIds.includes(account.id))
      .filter((account)=>accountMatchesLookup(account,normalized))
      .sort((a,b)=>String(a.account_code).localeCompare(String(b.account_code),"en",{numeric:true}))
      .slice(0,8);
  },[accounts,legacyAccountIds,normalized]);

  const choose=(account)=>{
    onSelect(account.id);
    setQuery("");
  };

  return <div className="journal-account-picker">
    {selected&&<div className="journal-account-selected">
      <span><b>{compactAccountCode(selected.account_code)}</b> · {selected.name_ar}</span>
      <button type="button" onClick={()=>onSelect("")} aria-label={"إلغاء حساب السطر "+(index+1)}>×</button>
    </div>}
    <input
      aria-label={"بحث حساب السطر "+(index+1)}
      value={query}
      onChange={(e)=>setQuery(e.target.value)}
      placeholder={selected?"ابحث لتغيير الحساب...":"ابحث بالكود أو اسم الحساب..."}
      autoComplete="off"
    />
    {normalized&&<div className="journal-account-results" role="listbox" aria-label={"نتائج حساب السطر "+(index+1)}>
      {results.map((account)=><button
        type="button"
        role="option"
        key={account.id}
        aria-selected={account.id===value}
        onClick={()=>choose(account)}
      >
        <b>{compactAccountCode(account.account_code)}</b>
        <span>{account.name_ar}</span>
        <small>{account.name_en||"—"}</small>
      </button>)}
      {!results.length&&<div className="journal-account-empty">لا توجد حسابات مطابقة.</div>}
      {results.length===8&&<div className="journal-account-empty">ضيّق البحث بكتابة جزء أكبر من الكود أو الاسم.</div>}
    </div>}
  </div>;
}

function JournalEditor({editor,accounts,busy,onChange,onClose,onSave}){
  const totals=useMemo(()=>editor.lines.reduce((acc,line)=>({
    debit:acc.debit+amount(line.debit),credit:acc.credit+amount(line.credit),
  }),{debit:0,credit:0}),[editor.lines]);
  const patchLine=(index,patch)=>onChange({lines:editor.lines.map((line,i)=>i===index?{...line,...patch}:line)});
  const removeLine=(index)=>onChange({lines:editor.lines.filter((_,i)=>i!==index)});
  const addLine=()=>onChange({lines:[...editor.lines,blankLine()]});
  const isPostedEdit=editor.mode==="posted-edit";

  return <div className="accounting-modal-layer" role="dialog" aria-modal="true" aria-label={isPostedEdit?"تعديل قيد مرحّل":"تحرير قيد"}>
    <div className="accounting-modal journal-modal">
      <div className="accounting-modal-head">
        <div><span>{isPostedEdit?"Owner / Master":"دفتر الأستاذ"}</span><h3>{editor.mode==="create"?"قيد جديد":isPostedEdit?"تعديل قيد مرحّل":"تعديل المسودة"}</h3></div>
        <button type="button" className="accounting-close" onClick={onClose}>×</button>
      </div>
      <div className="accounting-form-grid">
        <label>تاريخ القيد<input type="date" value={editor.entry_date} onChange={(e)=>onChange({entry_date:e.target.value})}/></label>
        <label>المرجع<input value={editor.reference} onChange={(e)=>onChange({reference:e.target.value})}/></label>
        {editor.mode==="create"&&<label>نوع القيد<select value={editor.entry_origin} onChange={(e)=>onChange({entry_origin:e.target.value})}><option value="manual">يدوي</option><option value="opening">افتتاحي — Owner فقط</option></select></label>}
        <label className="accounting-span-2">البيان<input value={editor.description} onChange={(e)=>onChange({description:e.target.value})}/></label>
      </div>

      <div className="journal-lines-editor">
        <div className="journal-lines-head"><strong>أطراف القيد</strong><button type="button" className="accounting-button ghost" onClick={addLine}>+ سطر</button></div>
        {editor.lines.map((line,index)=><div className="journal-line-row" key={index}>
          <JournalAccountPicker
            accounts={accounts}
            value={line.account_id}
            legacyAccountIds={editor.legacy_account_ids}
            onSelect={(accountId)=>patchLine(index,{account_id:accountId})}
            index={index}
          />
          <input aria-label={"مدين السطر "+(index+1)} type="number" min="0" step="0.01" placeholder="مدين" value={line.debit} onChange={(e)=>patchLine(index,{debit:e.target.value,credit:e.target.value?"":line.credit})}/>
          <input aria-label={"دائن السطر "+(index+1)} type="number" min="0" step="0.01" placeholder="دائن" value={line.credit} onChange={(e)=>patchLine(index,{credit:e.target.value,debit:e.target.value?"":line.debit})}/>
          <input aria-label={"بيان السطر "+(index+1)} placeholder="بيان السطر" value={line.description} onChange={(e)=>patchLine(index,{description:e.target.value})}/>
          <button type="button" className="journal-remove-line" onClick={()=>removeLine(index)} disabled={editor.lines.length<=2}>×</button>
        </div>)}
      </div>

      <div className="journal-balance-strip">
        <span>إجمالي المدين <b>{money(totals.debit)}</b></span>
        <span>إجمالي الدائن <b>{money(totals.credit)}</b></span>
        <span className={Math.abs(totals.debit-totals.credit)<0.005?"balanced":"unbalanced"}>الفرق <b>{money(Math.abs(totals.debit-totals.credit))}</b></span>
      </div>

      {isPostedEdit&&<label className="journal-edit-reason">سبب تعديل القيد المرحّل
        <textarea rows={3} value={editor.edit_reason} onChange={(e)=>onChange({edit_reason:e.target.value})} placeholder="سبب واضح وإلزامي للـAudit"/>
      </label>}

      <div className="accounting-modal-actions">
        <button type="button" className="accounting-button ghost" onClick={onClose}>رجوع</button>
        <button type="button" className="accounting-button primary" disabled={busy} onClick={onSave}>{busy?"جارِ الحفظ...":"حفظ"}</button>
      </div>
    </div>
  </div>;
}

export function JournalWorkspace({accounts,profile,permissions,onNavigate}){
  const [filters,setFilters]=useState({from:"",to:"",query:"",status:"",source:""});
  const [workspace,setWorkspace]=useState({settings:{},periods:[],journals:[],reversalJournals:[]});
  const [editor,setEditor]=useState(null);
  const [reverse,setReverse]=useState(null);
  const [expanded,setExpanded]=useState({});
  const [selected,setSelected]=useState({});
  const [page,setPage]=useState(0);
  const [settingsDraft,setSettingsDraft]=useState({activation_date:"",enabled:false});
  const [periodDraft,setPeriodDraft]=useState({start:"",end:""});
  const [periodAction,setPeriodAction]=useState(null);
  const [state,setState]=useState({loading:true,busy:false,error:"",success:""});

  const isOwner=profile?.role==="owner";
  const canCreate=Boolean(permissions?.accounting_journal_create);
  const canPost=Boolean(permissions?.accounting_journal_post);
  const canReverse=Boolean(permissions?.accounting_journal_reverse);
  const canMasterEdit=isOwner&&Boolean(permissions?.accounting_journal_edit_posted);

  const openSource=(row)=>{
    if(row.source_module==="sales"&&row.source_record_id&&onNavigate){
      onNavigate("sales",{sourceRecordId:row.source_record_id});
    }
  };
  const canOpenSource=(row)=>row.source_module==="sales"&&Boolean(row.source_record_id)&&Boolean(onNavigate);
  const accountMap=useMemo(()=>new Map(accounts.map(a=>[a.id,a])),[accounts]);
  const journals=useMemo(()=>[...new Map([...workspace.journals,...workspace.reversalJournals].map(row=>[row.id,row])).values()].sort((a,b)=>String(b.entry_date).localeCompare(String(a.entry_date))||String(b.entry_number).localeCompare(String(a.entry_number))),[workspace.journals,workspace.reversalJournals]);
  const sources=useMemo(()=>[...new Set(journals.map(sourceKey))],[journals]);
  const visibleJournals=useMemo(()=>{const q=normalizeSearch(filters.query).trim().split(/\s+/).filter(Boolean);return journals.filter(row=>{if(filters.status&&row.status!==filters.status)return false;if(filters.source&&sourceKey(row)!==filters.source)return false;const searchable=normalizeSearch([row.entry_number,row.description,cleanReference(row.reference),sourceName(row),docNumber(row),...(row.lines||[]).flatMap(l=>{const a=accountMap.get(l.account_id);return [a?.account_code,compactAccountCode(a?.account_code||""),a?.name_ar,l.description,cleanReference(l.reference)]})].join(" "));return q.every(term=>searchable.includes(term))})},[journals,filters.query,filters.status,filters.source,accountMap]);
  useEffect(()=>{setPage(0);setSelected({});setExpanded({})},[filters]);
  const pageSize=30, currentPage=Math.min(page,Math.max(0,Math.ceil(visibleJournals.length/pageSize)-1)),pageRows=visibleJournals.slice(currentPage*pageSize,(currentPage+1)*pageSize);
  const selectedRows=visibleJournals.filter(row=>selected[row.id]);
  const archiveIds=new Set(workspace.reversalJournals.map(row=>row.id));


  const load=useCallback(async()=>{
    setState((s)=>({...s,loading:true,error:""}));
    const result=await supabase.rpc("get_accounting_journal_workspace",{date_from:filters.from||null,date_to:filters.to||null});
    if(result.error){
      setState((s)=>({...s,loading:false,error:result.error.message||"تعذر تحميل القيود."}));
      return;
    }
    const data=result.data||{};
    setWorkspace({settings:data.settings||{},periods:Array.isArray(data.periods)?data.periods:[],journals:Array.isArray(data.journals)?data.journals:[],reversalJournals:Array.isArray(data.reversal_journals)?data.reversal_journals:[]});
    setSettingsDraft({activation_date:data.settings?.activation_date||"",enabled:Boolean(data.settings?.enabled)});
    setState((s)=>({...s,loading:false}));
  },[filters.from,filters.to]);

  useEffect(()=>{void load()},[load]);

  const patchEditor=(patch)=>setEditor((current)=>({...current,...patch}));

  const saveEditor=async()=>{
    if(!editor?.description?.trim()){
      setState((s)=>({...s,error:"بيان القيد مطلوب."}));return;
    }
    if(editor.lines.length<2||editor.lines.some((line)=>!line.account_id)){
      setState((s)=>({...s,error:"القيد يحتاج سطرين على الأقل وكل سطر يجب أن يحتوي حسابًا."}));return;
    }
    for(const line of editor.lines){
      const d=amount(line.debit),c=amount(line.credit);
      if(!((d>0&&c===0)||(c>0&&d===0))){
        setState((s)=>({...s,error:"كل سطر يجب أن يحتوي قيمة في المدين أو الدائن فقط."}));return;
      }
    }
    if(editor.mode==="posted-edit"&&!editor.edit_reason.trim()){
      setState((s)=>({...s,error:"سبب تعديل القيد المرحّل مطلوب."}));return;
    }

    const payload={
      entry_date:editor.entry_date,reference:editor.reference.trim()||null,
      description:editor.description.trim(),
      ...(editor.mode==="create"?{entry_origin:editor.entry_origin}:{}),
      lines:editor.lines.map((line)=>({
        account_id:line.account_id,debit:amount(line.debit),credit:amount(line.credit),
        description:line.description.trim()||null,
      })),
    };

    setState((s)=>({...s,busy:true,error:"",success:""}));
    let result;
    if(editor.mode==="create") result=await supabase.rpc("create_accounting_journal",{payload});
    else if(editor.mode==="draft-edit") result=await supabase.rpc("update_accounting_journal_draft",{target_id:editor.id,payload});
    else result=await supabase.rpc("owner_edit_posted_accounting_journal",{target_id:editor.id,payload,edit_reason:editor.edit_reason.trim()});

    if(result.error){setState((s)=>({...s,busy:false,error:result.error.message||"تعذر حفظ القيد."}));return}
    setEditor(null);
    await load();
    setState((s)=>({...s,busy:false,success:editor.mode==="posted-edit"?"تم تعديل القيد المرحّل وتحديث أرصدة دفتر الأستاذ.":"تم حفظ القيد."}));
  };

  const postJournal=async(row)=>{
    setState((s)=>({...s,busy:true,error:"",success:""}));
    const result=await supabase.rpc("post_accounting_journal",{target_id:row.id});
    if(result.error){setState((s)=>({...s,busy:false,error:result.error.message||"تعذر ترحيل القيد."}));return}
    await load();setState((s)=>({...s,busy:false,success:"تم ترحيل القيد إلى دفتر الأستاذ."}));
  };

  const reverseJournal=async()=>{
    if(!reverse?.reason?.trim()){setState((s)=>({...s,error:"سبب العكس مطلوب."}));return}
    setState((s)=>({...s,busy:true,error:"",success:""}));
    const result=await supabase.rpc("reverse_accounting_journal",{target_id:reverse.row.id,reversal_date:reverse.date||today(),reason:reverse.reason.trim()});
    if(result.error){setState((s)=>({...s,busy:false,error:result.error.message||"تعذر عكس القيد."}));return}
    setReverse(null);await load();setState((s)=>({...s,busy:false,success:"تم إنشاء قيد عكسي من آخر شكل فعلي للقيد."}));
  };

  const saveSettings=async()=>{
    if(!isOwner)return;
    setState((s)=>({...s,busy:true,error:"",success:""}));
    const result=await supabase.rpc("owner_configure_accounting",{target_activation_date:settingsDraft.activation_date||null,target_enabled:Boolean(settingsDraft.enabled)});
    if(result.error){setState((s)=>({...s,busy:false,error:result.error.message||"تعذر تحديث إعدادات المحاسبة."}));return}
    await load();setState((s)=>({...s,busy:false,success:"تم تحديث إعدادات المحاسبة."}));
  };

  const createPeriod=async()=>{
    if(!periodDraft.start||!periodDraft.end){setState((s)=>({...s,error:"تاريخ بداية ونهاية الفترة مطلوبان."}));return}
    setState((s)=>({...s,busy:true,error:"",success:""}));
    const result=await supabase.rpc("owner_create_accounting_period",{target_start:periodDraft.start,target_end:periodDraft.end});
    if(result.error){setState((s)=>({...s,busy:false,error:result.error.message||"تعذر إنشاء الفترة."}));return}
    setPeriodDraft({start:"",end:""});await load();setState((s)=>({...s,busy:false,success:"تم إنشاء الفترة المحاسبية."}));
  };

  const applyPeriodAction=async()=>{
    if(!periodAction?.reason?.trim()){setState((s)=>({...s,error:"سبب الإجراء مطلوب."}));return}
    const rpc=periodAction.mode==="lock"?"owner_lock_accounting_period":"owner_reopen_accounting_period";
    setState((s)=>({...s,busy:true,error:"",success:""}));
    const result=await supabase.rpc(rpc,{target_id:periodAction.row.id,reason:periodAction.reason.trim()});
    if(result.error){setState((s)=>({...s,busy:false,error:result.error.message||"تعذر تحديث الفترة."}));return}
    setPeriodAction(null);await load();setState((s)=>({...s,busy:false,success:periodAction.mode==="lock"?"تم قفل الفترة.":"تم إعادة فتح الفترة."}));
  };

  return <div className="journal-workspace">
    <div className="accounting-stage-note">
      <span>دفتر الأستاذ منفصل حاليًا عن العمليات التشغيلية: لا توجد قيود تلقائية من المبيعات أو المشتريات أو المخزون حتى مرحلة الربط.</span>
    </div>

    {isOwner&&<section className="accounting-panel">
      <div className="journal-section-title"><div><h3>إعداد التفعيل والفترات</h3><p>تفعيل الدفتر يسمح بترحيل القيود اليدوية فقط في هذه المرحلة.</p></div></div>
      <div className="journal-settings-grid">
        <label>تاريخ بدء المحاسبة<input type="date" value={settingsDraft.activation_date} onChange={(e)=>setSettingsDraft((s)=>({...s,activation_date:e.target.value}))}/></label>
        <label className="accounting-check"><input type="checkbox" checked={settingsDraft.enabled} onChange={(e)=>setSettingsDraft((s)=>({...s,enabled:e.target.checked}))}/><span>السماح بترحيل القيود</span></label>
        <button type="button" className="accounting-button primary" disabled={state.busy} onClick={saveSettings}>حفظ الإعدادات</button>
      </div>
      <div className="journal-period-create">
        <label>من<input type="date" value={periodDraft.start} onChange={(e)=>setPeriodDraft((s)=>({...s,start:e.target.value}))}/></label>
        <label>إلى<input type="date" value={periodDraft.end} onChange={(e)=>setPeriodDraft((s)=>({...s,end:e.target.value}))}/></label>
        <button type="button" className="accounting-button ghost" disabled={state.busy} onClick={createPeriod}>+ إنشاء فترة</button>
      </div>
      <div className="journal-period-list">{workspace.periods.map((period)=><div className="journal-period-row" key={period.id}>
        <span><b>{period.period_start}</b> → <b>{period.period_end}</b></span>
        <span className={"accounting-badge "+(period.status==="open"?"active":"disabled")}>{period.status==="open"?"مفتوحة":"مقفلة"}</span>
        <button type="button" className="accounting-button ghost" onClick={()=>setPeriodAction({mode:period.status==="open"?"lock":"reopen",row:period,reason:""})}>{period.status==="open"?"قفل":"إعادة فتح"}</button>
      </div>)}</div>
    </section>}

    <section className="accounting-panel">
      <div className="journal-toolbar">
        <div className="journal-filters"><label>بحث<input placeholder="رقم القيد أو البيان أو الحساب أو المرجع" value={filters.query} onChange={(e)=>setFilters((f)=>({...f,query:e.target.value}))}/></label><label>الحالة<select value={filters.status} onChange={(e)=>setFilters((f)=>({...f,status:e.target.value}))}><option value="">كل الحالات</option><option value="draft">مسودة</option><option value="posted">مرحّل</option><option value="reversed">معكوس</option></select></label><label>المصدر<select value={filters.source} onChange={e=>setFilters(f=>({...f,source:e.target.value}))}><option value="">كل المصادر</option>{sources.map(key=><option key={key} value={key}>{SOURCE_NAMES[key]||ORIGIN_LABELS[key]||"عملية محاسبية"}</option>)}</select></label><label>من<input type="date" value={filters.from} onChange={(e)=>setFilters((f)=>({...f,from:e.target.value}))}/></label><label>إلى<input type="date" value={filters.to} onChange={(e)=>setFilters((f)=>({...f,to:e.target.value}))}/></label><button type="button" className="accounting-button ghost" onClick={load} disabled={state.loading}>تحديث</button>
        </div>
        {canCreate&&<button type="button" className="accounting-button primary" onClick={()=>setEditor(blankEditor())}>+ قيد جديد</button>}
      </div>

      {state.error&&<div className="accounting-notice error">{state.error}</div>}
      {state.success&&<div className="accounting-notice success">{state.success}</div>}
      {!workspace.settings?.enabled&&<div className="accounting-notice">الترحيل متوقف حاليًا. يمكن حفظ مسودات، لكن لا يمكن ترحيلها قبل تفعيل المحاسبة وفتح فترة.</div>}

      <div style={{display:"flex",gap:8,flexWrap:"wrap",alignItems:"center",margin:"12px 0"}}>
        <strong>{visibleJournals.length} قيد</strong>
        <button type="button" className="accounting-button ghost" disabled={state.loading||!visibleJournals.length} onClick={()=>downloadJournals(visibleJournals,accountMap)}>Excel — النتائج</button>
        <button type="button" className="accounting-button ghost" disabled={state.loading||!selectedRows.length} onClick={()=>downloadJournals(selectedRows,accountMap)}>Excel — المحدد ({selectedRows.length})</button>
        <button type="button" className="accounting-button ghost" onClick={()=>setFilters({from:"",to:"",query:"",status:"",source:""})}>مسح الفلاتر</button>
      </div>
      {state.loading?<div className="accounting-empty">جارِ تحميل القيود...</div>:!visibleJournals.length?<div className="accounting-empty">لا توجد قيود مطابقة.</div>:<div className="accounting-report-table-wrap" style={{overflowX:"auto"}}>
        <table className="accounting-report-table" style={{width:"100%",minWidth:900}}>
          <thead><tr><th><input type="checkbox" aria-label="تحديد الصفحة" checked={pageRows.length>0&&pageRows.every(r=>selected[r.id])} onChange={e=>{const checked=e.target.checked;setSelected(prev=>({...prev,...Object.fromEntries(pageRows.map(r=>[r.id,checked]))}))}}/></th><th>رقم القيد</th><th>التاريخ</th><th>البيان</th><th>الحالة</th><th>مدين</th><th>دائن</th><th>المصدر</th><th>الإجراءات</th></tr></thead>
          <tbody>{pageRows.map(row=><React.Fragment key={row.id}>
            <tr style={row.entry_origin==="reversal"||row.status==="reversed"?{background:"#fff1ef"}:undefined}>
              <td><input type="checkbox" aria-label={"تحديد "+row.entry_number} checked={!!selected[row.id]} onChange={e=>setSelected(s=>({...s,[row.id]:e.target.checked}))}/></td>
              <td><b>{row.entry_number}</b></td><td style={{whiteSpace:"nowrap"}}>{row.entry_date}</td><td>{row.description}{row.master_overridden&&<small> · معدل</small>}</td>
              <td><span className={"accounting-badge "+(row.status==="posted"?"active":row.status==="reversed"?"disabled":"group")}>{STATUS_LABELS[row.status]||row.status}</span>{row.entry_origin==="reversal"&&<small> قيد عكسي</small>}</td>
              <td>{money(row.total_debit)}</td><td>{money(row.total_credit)}</td><td>{sourceName(row)}{docNumber(row)&&<small style={{display:"block"}}>{docNumber(row)}</small>}</td>
              <td><div style={{display:"flex",gap:4,flexWrap:"wrap"}}><button type="button" className="accounting-button ghost" aria-expanded={!!expanded[row.id]} onClick={()=>setExpanded(s=>({...s,[row.id]:!s[row.id]}))}>{expanded[row.id]?"إخفاء":"عرض الأطراف"}</button><button type="button" className="accounting-button ghost" onClick={()=>printJournal(row,accountMap)}>PDF</button><button type="button" className="accounting-button ghost" onClick={()=>downloadJournals([row],accountMap)}>Excel</button></div></td>
            </tr>
            {expanded[row.id]&&<tr><td colSpan={9}><div style={{padding:12,border:"1px solid #d4d4d4",borderRadius:8}}>
              <table className="accounting-report-table" style={{width:"100%"}}><thead><tr><th>الحساب</th><th>بيان السطر</th><th>مدين</th><th>دائن</th></tr></thead><tbody>{(row.lines||[]).map((line,index)=>{const account=accountMap.get(line.account_id);return <tr key={line.id||index}><td>{compactAccountCode(account?.account_code||line.account_code||"")} · {account?.name_ar||line.account_name||"حساب"}</td><td>{line.description||"—"}</td><td>{money(line.debit)}</td><td>{money(line.credit)}</td></tr>})}</tbody></table>
              <div className="accounting-row-actions">
                {canOpenSource(row)&&<button type="button" onClick={()=>openSource(row)}>فتح المستند الأصلي</button>}
                {!archiveIds.has(row.id)&&row.status==="draft"&&canCreate&&<button type="button" onClick={()=>setEditor(editorFromJournal(row,"draft-edit"))}>تعديل المسودة</button>}
                {!archiveIds.has(row.id)&&row.status==="draft"&&canPost&&<button type="button" onClick={()=>postJournal(row)} disabled={state.busy||!workspace.settings?.enabled}>ترحيل</button>}
                {!archiveIds.has(row.id)&&row.status==="posted"&&canMasterEdit&&<button type="button" onClick={()=>setEditor(editorFromJournal(row,"posted-edit"))}>تعديل Master</button>}
                {!archiveIds.has(row.id)&&row.status==="posted"&&canReverse&&row.entry_origin!=="system"&&row.entry_origin!=="reversal"&&<button type="button" onClick={()=>setReverse({row,date:today(),reason:""})}>عكس القيد</button>}
              </div>
            </div></td></tr>}
          </React.Fragment>)}</tbody>
        </table>
        <div style={{display:"flex",gap:12,justifyContent:"center",alignItems:"center",marginTop:12}}><button type="button" className="accounting-button ghost" disabled={currentPage===0} onClick={()=>setPage(currentPage-1)}>السابق</button><span>{currentPage+1} / {Math.ceil(visibleJournals.length/pageSize)}</span><button type="button" className="accounting-button ghost" disabled={(currentPage+1)*pageSize>=visibleJournals.length} onClick={()=>setPage(currentPage+1)}>التالي</button></div>
      </div>}

    </section>

    {editor&&<JournalEditor editor={editor} accounts={accounts} busy={state.busy} onChange={patchEditor} onClose={()=>setEditor(null)} onSave={saveEditor}/>}

    {reverse&&<div className="accounting-modal-layer" role="dialog" aria-modal="true" aria-label="عكس القيد">
      <div className="accounting-modal compact">
        <div className="accounting-modal-head"><div><span>{reverse.row.entry_number}</span><h3>عكس القيد</h3></div><button type="button" className="accounting-close" onClick={()=>setReverse(null)}>×</button></div>
        <div className="accounting-form-grid">
          <label>تاريخ العكس<input type="date" value={reverse.date} onChange={(e)=>setReverse((r)=>({...r,date:e.target.value}))}/></label>
          <label className="accounting-span-2">سبب العكس<textarea rows={4} value={reverse.reason} onChange={(e)=>setReverse((r)=>({...r,reason:e.target.value}))}/></label>
        </div>
        <div className="accounting-modal-actions"><button type="button" className="accounting-button ghost" onClick={()=>setReverse(null)}>رجوع</button><button type="button" className="accounting-button primary" disabled={state.busy} onClick={reverseJournal}>تأكيد العكس</button></div>
      </div>
    </div>}

    {periodAction&&<div className="accounting-modal-layer" role="dialog" aria-modal="true" aria-label="تحديث الفترة المحاسبية">
      <div className="accounting-modal compact">
        <div className="accounting-modal-head"><div><span>{periodAction.row.period_start} → {periodAction.row.period_end}</span><h3>{periodAction.mode==="lock"?"قفل الفترة":"إعادة فتح الفترة"}</h3></div><button type="button" className="accounting-close" onClick={()=>setPeriodAction(null)}>×</button></div>
        <label>السبب<textarea rows={4} value={periodAction.reason} onChange={(e)=>setPeriodAction((p)=>({...p,reason:e.target.value}))}/></label>
        <div className="accounting-modal-actions"><button type="button" className="accounting-button ghost" onClick={()=>setPeriodAction(null)}>رجوع</button><button type="button" className="accounting-button primary" disabled={state.busy} onClick={applyPeriodAction}>تأكيد</button></div>
      </div>
    </div>}
  </div>;
}
