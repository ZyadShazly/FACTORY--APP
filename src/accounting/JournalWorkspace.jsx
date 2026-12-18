import React, { useCallback, useEffect, useMemo, useState } from "react";
import { supabase } from "../supabaseClient";
import { accountMatchesLookup, compactAccountCode } from "./accountCodes";
import { downloadJournalImportTemplate, exportJournalRegister, parseJournalImportCsv, printJournal } from "./accountingExports";

const STATUS_LABELS={draft:"مسودة",posted:"مرحّل",reversed:"معكوس"};
const ORIGIN_LABELS={manual:"يدوي",opening:"افتتاحي",system:"تلقائي",reversal:"عكسي"};

function today(){return new Date().toISOString().slice(0,10)}
function amount(value){const n=Number(value||0);return Number.isFinite(n)?n:0}
function money(value){return new Intl.NumberFormat("ar-SA",{minimumFractionDigits:2,maximumFractionDigits:2}).format(amount(value))}
function blankLine(){return{account_id:"",debit:"",credit:"",description:"",partner_type:"",partner_id:""}}
function blankEditor(){return{mode:"create",id:"",entry_origin:"manual",entry_date:today(),reference:"",description:"",lines:[blankLine(),blankLine()],edit_reason:"",legacy_account_ids:[]}}

function editorFromJournal(row,mode){
  return{
    mode,id:row.id,entry_origin:row.entry_origin,entry_date:row.entry_date||today(),
    reference:row.reference||"",description:row.description||"",
    lines:(row.lines||[]).map((line)=>({
      account_id:line.account_id||"",debit:String(line.debit||""),credit:String(line.credit||""),
      description:line.description||"",partner_type:line.partner_type||"",partner_id:line.partner_id||"",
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

function JournalEditor({editor,accounts,customers=[],busy,onChange,onClose,onSave}){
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
          <select aria-label="العميل المرتبط بالسطر" value={line.partner_id||""} onChange={(e)=>patchLine(index,{partner_type:e.target.value?"customer":"",partner_id:e.target.value})}><option value="">بدون عميل</option>{customers.map((customer)=><option key={customer.id} value={customer.id}>{customer.name}</option>)}</select>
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
  const [filters,setFilters]=useState({from:"",to:""});
  const [workspace,setWorkspace]=useState({settings:{},periods:[],journals:[],reversalJournals:[]});
  const [customers,setCustomers]=useState([]);
  const [editor,setEditor]=useState(null);
  const [reverse,setReverse]=useState(null);
  const [reversalArchiveOpen,setReversalArchiveOpen]=useState(false);
  const [settingsDraft,setSettingsDraft]=useState({activation_date:"",enabled:false});
  const [periodDraft,setPeriodDraft]=useState({start:"",end:""});
  const [periodAction,setPeriodAction]=useState(null);
  const [importPreview,setImportPreview]=useState(null);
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


  const load=useCallback(async()=>{
    setState((s)=>({...s,loading:true,error:""}));
    const result=await supabase.rpc("get_accounting_journal_workspace",{date_from:filters.from||null,date_to:filters.to||null});
    if(result.error){
      setState((s)=>({...s,loading:false,error:result.error.message||"تعذر تحميل القيود."}));
      return;
    }
    const data=result.data||{};
    setWorkspace({settings:data.settings||{},periods:Array.isArray(data.periods)?data.periods:[],journals:Array.isArray(data.journals)?data.journals:[],reversalJournals:Array.isArray(data.reversal_journals)?data.reversal_journals:[]});
    const customerResult=await supabase.from("customers").select("id,name").is("archived_at",null).order("name");
    if(!customerResult.error)setCustomers(customerResult.data||[]);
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
        partner_type:line.partner_id?"customer":null,
        partner_id:line.partner_id||null,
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

  const readImportFile=async(event)=>{
    const file=event.target.files?.[0];
    event.target.value="";
    if(!file)return;
    try{
      const text=await file.text();
      const entries=parseJournalImportCsv(text);
      const lineCount=entries.reduce((sum,entry)=>sum+(entry.lines||[]).length,0);
      setImportPreview({fileName:file.name,entries,lineCount});
      setState((current)=>({...current,error:"",success:""}));
    }catch(error){
      setImportPreview(null);
      setState((current)=>({...current,error:error?.message||"تعذر قراءة ملف الاستيراد.",success:""}));
    }
  };

  const confirmImport=async()=>{
    if(!importPreview?.entries?.length)return;
    setState((current)=>({...current,busy:true,error:"",success:""}));
    const result=await supabase.rpc("import_accounting_journal_drafts",{import_entries:importPreview.entries});
    if(result.error){
      setState((current)=>({...current,busy:false,error:result.error.message||"تعذر استيراد القيود.",success:""}));
      return;
    }
    const count=Array.isArray(result.data)?result.data.length:importPreview.entries.length;
    setImportPreview(null);
    await load();
    setState((current)=>({...current,busy:false,success:`تم استيراد ${count} قيد كمسودات للمراجعة قبل الترحيل.`}));
  };

  const handlePrint=(row)=>{
    const opened=printJournal(row,accounts);
    if(!opened)setState((current)=>({...current,error:"المتصفح منع نافذة الطباعة. اسمح بالنوافذ المنبثقة ثم حاول مرة أخرى."}));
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
        <div className="journal-filters">
          <label>من<input type="date" value={filters.from} onChange={(e)=>setFilters((f)=>({...f,from:e.target.value}))}/></label>
          <label>إلى<input type="date" value={filters.to} onChange={(e)=>setFilters((f)=>({...f,to:e.target.value}))}/></label>
          <button type="button" className="accounting-button ghost" onClick={load} disabled={state.loading}>تحديث</button>
        </div>
        <div className="journal-toolbar-actions">
          <button type="button" className="accounting-button ghost" onClick={()=>exportJournalRegister(workspace.journals,accounts,filters)} disabled={state.loading||!workspace.journals.length}>تصدير Excel</button>
          {canCreate&&<button type="button" className="accounting-button ghost" onClick={downloadJournalImportTemplate}>قالب الاستيراد</button>}
          {canCreate&&<label className="accounting-button ghost journal-file-button">استيراد قيود<input type="file" accept=".csv,text/csv" onChange={readImportFile}/></label>}
          {canCreate&&<button type="button" className="accounting-button primary" onClick={()=>setEditor(blankEditor())}>+ قيد جديد</button>}
        </div>
      </div>

      {state.error&&<div className="accounting-notice error">{state.error}</div>}
      {state.success&&<div className="accounting-notice success">{state.success}</div>}
      {!workspace.settings?.enabled&&<div className="accounting-notice">الترحيل متوقف حاليًا. يمكن حفظ مسودات، لكن لا يمكن ترحيلها قبل تفعيل المحاسبة وفتح فترة.</div>}

      {state.loading?<div className="accounting-empty">جارِ تحميل القيود...</div>:workspace.journals.length===0?<div className="accounting-empty">لا توجد قيود في الفترة المحددة.</div>:<div className="journal-list">
        {workspace.journals.map((row)=><article className="journal-card" key={row.id}>
          <div className="journal-card-head">
            <div><strong>{row.entry_number}</strong><span>{row.entry_date} · {ORIGIN_LABELS[row.entry_origin]||row.entry_origin}</span></div>
            <span className={"accounting-badge "+(row.status==="posted"?"active":row.status==="reversed"?"disabled":"group")}>{STATUS_LABELS[row.status]||row.status}</span>
          </div>
          <p>{row.description}</p>
          <div className="journal-card-totals"><span>مدين <b>{money(row.total_debit)}</b></span><span>دائن <b>{money(row.total_credit)}</b></span>{row.master_overridden&&<span className="accounting-badge group">تعديل Master · Rev {row.revision_number}</span>}</div>
          <details><summary>عرض الأطراف والمصدر</summary>
            <div className="journal-lines-view">{(row.lines||[]).map((line)=><div key={line.id||line.line_number}>
              <span>{compactAccountCode(accounts.find((a)=>a.id===line.account_id)?.account_code)||"—"} · {accounts.find((a)=>a.id===line.account_id)?.name_ar||"حساب"}</span>
              <span>{amount(line.debit)>0?"مدين "+money(line.debit):"دائن "+money(line.credit)}</span>
            </div>)}</div>
            {(row.source_module||row.source_record_id)&&<div className="journal-source">
              <span>المصدر: {row.source_module||"—"} · {row.source_record_id||"—"}</span>
              {canOpenSource(row)&&<button type="button" className="accounting-button ghost" onClick={()=>openSource(row)}>فتح الحركة الأصلية</button>}
            </div>}
          </details>
          <div className="accounting-row-actions">
            <button type="button" onClick={()=>handlePrint(row)}>طباعة / PDF</button>
            {row.status==="draft"&&canCreate&&<button type="button" onClick={()=>setEditor(editorFromJournal(row,"draft-edit"))}>تعديل المسودة</button>}
            {row.status==="draft"&&canPost&&<button type="button" onClick={()=>postJournal(row)} disabled={state.busy||!workspace.settings?.enabled}>ترحيل</button>}
            {row.status==="posted"&&canMasterEdit&&<button type="button" onClick={()=>setEditor(editorFromJournal(row,"posted-edit"))}>تعديل Master</button>}
            {row.status==="posted"&&canReverse&&row.entry_origin!=="system"&&row.entry_origin!=="reversal"&&<button type="button" onClick={()=>setReverse({row,date:today(),reason:""})}>عكس القيد</button>}
          </div>
        </article>)}
      </div>}

      {workspace.reversalJournals.length>0&&<section className="accounting-panel journal-reversal-archive">
        <button
          type="button"
          className="journal-section-title journal-reversal-toggle"
          onClick={()=>setReversalArchiveOpen((open)=>!open)}
          aria-expanded={reversalArchiveOpen}
          aria-controls="su-reversal-archive-content"
        >
          <span className="journal-reversal-toggle-copy">
            <span className="journal-reversal-chevron" aria-hidden="true">{reversalArchiveOpen?"▾":"▸"}</span>
            <span><h3>أرشيف قيود العكس — SU فقط</h3><p>سجل منفصل للعرض والمراجعة. القيود محفوظة ولا تدخل ضمن قائمة القيود العادية.</p></span>
          </span>
          <span className="accounting-badge group">{workspace.reversalJournals.length} قيد</span>
        </button>
        {reversalArchiveOpen&&<div className="journal-list" id="su-reversal-archive-content">
          {workspace.reversalJournals.map((row)=><article className="journal-card" key={row.id}>
            <div className="journal-card-head">
              <div><strong>{row.entry_number}</strong><span>{row.entry_date} · قيد عكسي</span></div>
              <span className={"accounting-badge "+(row.status==="posted"?"active":"disabled")}>{STATUS_LABELS[row.status]||row.status}</span>
            </div>
            <p>{row.description}</p>
            <div className="journal-card-totals"><span>مدين <b>{money(row.total_debit)}</b></span><span>دائن <b>{money(row.total_credit)}</b></span></div>
            <details><summary>عرض أطراف قيد العكس</summary>
              <div className="journal-lines-view">{(row.lines||[]).map((line)=><div key={line.id||line.line_number}>
                <span>{compactAccountCode(accounts.find((a)=>a.id===line.account_id)?.account_code)||"—"} · {accounts.find((a)=>a.id===line.account_id)?.name_ar||"حساب"}</span>
                <span>{amount(line.debit)>0?"مدين "+money(line.debit):"دائن "+money(line.credit)}</span>
              </div>)}</div>
            </details>
          </article>)}
        </div>}
      </section>}
    </section>

    {editor&&<JournalEditor editor={editor} accounts={accounts} customers={customers} busy={state.busy} onChange={patchEditor} onClose={()=>setEditor(null)} onSave={saveEditor}/>}

    {importPreview&&<div className="accounting-modal-layer" role="dialog" aria-modal="true" aria-label="استيراد القيود">
      <div className="accounting-modal compact">
        <div className="accounting-modal-head"><div><span>{importPreview.fileName}</span><h3>مراجعة استيراد القيود</h3></div><button type="button" className="accounting-close" onClick={()=>setImportPreview(null)}>×</button></div>
        <div className="accounting-import-summary">
          <div><span>عدد القيود</span><b>{importPreview.entries.length}</b></div>
          <div><span>عدد السطور</span><b>{importPreview.lineCount}</b></div>
        </div>
        <div className="accounting-notice">الاستيراد ينشئ <b>مسودات فقط</b>. لن يتم ترحيل أي قيد تلقائيًا. لو أي قيد أو حساب أو ميزان غير صحيح، يتم رفض الدفعة كاملة بدون استيراد جزئي.</div>
        <details className="accounting-import-help"><summary>أعمدة الملف المطلوبة</summary><p>entry_key · entry_date · reference · description · entry_origin · account_code · debit · credit · line_description</p><p>استخدم نفس entry_key لكل سطور القيد الواحد. كود الحساب يقبل الشكل المختصر بدون نقاط أو الشكل الداخلي بالنقاط.</p></details>
        <div className="accounting-modal-actions">
          <button type="button" className="accounting-button ghost" onClick={()=>setImportPreview(null)}>إلغاء</button>
          <button type="button" className="accounting-button ghost" onClick={downloadJournalImportTemplate}>تحميل القالب</button>
          <button type="button" className="accounting-button primary" disabled={state.busy} onClick={confirmImport}>{state.busy?"جارِ الاستيراد...":"استيراد كمسودات"}</button>
        </div>
      </div>
    </div>}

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
