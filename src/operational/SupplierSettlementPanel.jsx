import React,{useEffect,useRef,useState} from "react";
import {supabase} from "../supabaseClient";
import {Button,Field,Notice,Panel,ResponsiveTable,friendlyError,inputStyle} from "./ui";
const money=n=>Number(n||0).toLocaleString("en-US",{minimumFractionDigits:2,maximumFractionDigits:2});
const blank=()=>({mode:"settlement",source:"",target:"",amount:"",command:""});
const layout={display:"grid",gridTemplateColumns:"repeat(auto-fit,minmax(min(100%,200px),1fr))",gap:10,alignItems:"end"};
const bounded={...inputStyle,width:"100%",minWidth:0,maxWidth:"100%",boxSizing:"border-box"};
const kind=d=>d.event_kind==="procurement"?"مشتريات":d.event_kind==="maintenance"?"صيانة أصل":d.event_kind==="capex"?"تحسين رأسمالي":d.event_kind==="purchase"?"شراء أصل":"أصل ثابت";
export function SupplierSettlementPanel({partyId,onChanged,revision}){
 const [ws,setWs]=useState(null),[adv,setAdv]=useState(null),[form,setForm]=useState(blank),[error,setError]=useState(""),[ok,setOk]=useState(""),[busy,setBusy]=useState(false),[unlink,setUnlink]=useState(null),[reason,setReason]=useState("");
 const running=useRef(false),loadId=useRef(0);
 async function load(){const id=++loadId.current;const [s,a]=await Promise.all([supabase.rpc("get_fixed_asset_credit_settlement_workspace",{party_type:"supplier",target_party:partyId}),supabase.rpc("get_commercial_advance_workspace",{party_type:"supplier",target_party:partyId})]);if(id!==loadId.current)return;if(s.error||a.error)throw s.error||a.error;setWs(s.data);setAdv(a.data)}
 useEffect(()=>{setWs(null);setAdv(null);setForm(blank());setUnlink(null);setError("");setOk("");void load().catch(e=>setError(friendlyError(e)));return()=>{loadId.current++}},[partyId,revision]);
 const isAdvance=form.mode==="advance";
 const sources=isAdvance?(adv?.sources||[]).map(s=>({...s,available:s.available_amount})):(ws?.sources||[]);
 const source=sources.find(s=>s.id===form.source);
 const targets=isAdvance?(adv?.targets||[]).filter(t=>t.type==="material_purchase"||ws?.documents?.some(d=>d.id===t.id&&d.document_type==="purchase")).map(t=>({id:t.id,type:t.type,date:t.date,reference:t.label,remaining:t.remaining_amount})):(ws?.documents||[]).map(d=>({id:d.id,type:d.document_type,date:d.entry_date,reference:d.reference+" · "+kind(d),remaining:d.unallocated}));
 const eligible=targets.filter(t=>Number(t.remaining)>0&&(isAdvance||!source||source.date>=t.date));
 const target=eligible.find(t=>t.type+":"+t.id===form.target);
 const max=source&&target?Math.max(0,Math.min(Number(source.available),Number(target.remaining),isAdvance?Number(adv?.due||0):Infinity)):0;
 function change(patch){setForm(f=>({...f,...patch,command:""}));setError("");setOk("")}
 async function allocate(){const amount=Number(form.amount);if(running.current||!source||!target||!Number.isFinite(amount)||amount<=0||amount>max||Math.abs(amount*100-Math.round(amount*100))>0.000001)return;running.current=true;setBusy(true);setError("");setOk("");const command=form.command||globalThis.crypto.randomUUID();setForm(f=>({...f,command}));try{
 const r=isAdvance?await supabase.rpc("allocate_supplier_advance",{source_payment:source.id,target_type:target.type,target_id:target.id,allocation_amount:amount,command_id:command}):await supabase.rpc("link_fixed_asset_credit_settlement",{document_type:target.type,target_document:target.id,source_transaction:source.id,allocation_amount:amount,command_id:command});
 if(r.error)throw r.error;setForm(f=>({...blank(),mode:f.mode}));setOk(isAdvance?"تم تسوية السلفة دون حركة بنكية جديدة.":"تم تخصيص سند الدفع دون قيد إضافي.");await load();await onChanged?.();
 }catch(e){setError(friendlyError(e))}finally{running.current=false;setBusy(false)}}
 async function reverse(){if(running.current||!unlink||reason.replace(/\s/g,"").length<10)return;running.current=true;setBusy(true);setError("");setOk("");try{
 const r=unlink.mode==="advance"?await supabase.rpc("reverse_advance_allocation",{allocation_type:"supplier",target_id:unlink.id,reason:reason.trim()}):await supabase.rpc("unlink_fixed_asset_credit_settlement",{target_allocation:unlink.id,reason:reason.trim()});
 if(r.error)throw r.error;setUnlink(null);setReason("");setOk("تم إلغاء التخصيص مع حفظ السند الأصلي وسجل التدقيق.");await load();await onChanged?.();
 }catch(e){setError(friendlyError(e))}finally{running.current=false;setBusy(false)}}
 const history=[...(ws?.allocations||[]).map(a=>({id:a.id,mode:"settlement",reference:a.reference,source:a.supplier_payment_id,date:a.created_at,amount:a.amount,active:a.active,reason:a.unlink_reason})),...(adv?.allocations||[]).map(a=>({id:a.id,mode:"advance",reference:ws?.documents?.find(d=>d.id===a.target_id)?.reference||a.target_label,source:a.source_id,date:a.allocated_at,amount:a.amount,active:a.status==="allocated",reason:a.reversal_reason}))].sort((a,b)=>String(b.date).localeCompare(String(a.date)));
 return <Panel title="فواتير المورد وتخصيص الدفعات">
 <div style={{minWidth:0,maxWidth:"100%",overflowWrap:"anywhere"}}>
 {error&&<Notice type="error">{error}</Notice>}{ok&&<Notice>{ok}</Notice>}
 <Button tone="ghost" disabled={busy} onClick={()=>load().catch(e=>setError(friendlyError(e)))}>تحديث الفواتير والسندات</Button>
 {!ws||!adv?<p>جاري تحميل الفواتير والسندات...</p>:<>
 <p>إجمالي مستحق المورد: <strong>{money(ws.party_due)}</strong>. غير المخصص هو المتبقي للربط بمستندات، وليس بالضرورة الرصيد المستحق بعد التسويات العامة. لا تسجل سندًا جديدًا لمبلغ مدفوع بالفعل.</p>
 <div style={{display:"grid",gap:8,minWidth:0}}>{ws.documents.map(d=><div key={d.document_type+":"+d.id} style={{border:"1px solid var(--color-border)",borderRadius:10,padding:10,minWidth:0}}><strong>{d.reference} · {kind(d)}</strong><small style={{display:"block"}}>{d.entry_date}{d.asset_code&&d.asset_code!=="—"?" · "+d.asset_code:""}</small><div style={{display:"flex",flexWrap:"wrap",gap:12,marginTop:6}}><span>الإجمالي: {money(d.total)}</span><span>المخصص: {money(d.allocated)}</span><span>غير المخصص: <strong>{money(d.unallocated)}</strong></span></div></div>)}
 {!ws.documents.length&&<Notice>لا توجد فواتير مؤهلة للربط.</Notice>}</div>
 <div style={{marginTop:16,display:"grid",gap:10,minWidth:0}}>
 <Field label="نوع المبلغ"><select style={bounded} value={form.mode} disabled={busy} onChange={e=>change({...blank(),mode:e.target.value})}><option value="settlement">سداد عادي مرحّل</option><option value="advance">سلفة مورد متاحة</option></select></Field>
 <p style={{margin:0,color:"var(--color-text-muted)"}}>{isAdvance?"السلفة تُسوّى من حساب الدفعات المقدمة إلى ذمة المورد دون خصم البنك مجددًا.":"السداد العادي يُربط بالفاتورة دون قيد إضافي."}</p>
 <div style={layout}>
 <Field label="سند الدفع"><select style={bounded} disabled={busy} value={form.source} onChange={e=>change({source:e.target.value,target:"",amount:""})}><option value="">اختر السند</option>{sources.map(s=><option key={s.id} value={s.id}>{s.date} · {money(s.amount)} · متاح {money(s.available)} · {s.id.slice(0,8)}</option>)}</select></Field>
 <Field label="الفاتورة / المستند"><select style={bounded} disabled={busy||!source} value={form.target} onChange={e=>change({target:e.target.value,amount:""})}><option value="">اختر الفاتورة</option>{eligible.map(t=><option key={t.type+":"+t.id} value={t.type+":"+t.id}>{t.reference} · {money(t.remaining)}</option>)}</select></Field>
 <Field label={"مبلغ التخصيص"+(max?" — الحد "+money(max):"")}><input style={bounded} disabled={busy||max<=0} type="number" min="0.01" step="0.01" max={max||undefined} value={form.amount} onChange={e=>change({amount:e.target.value})}/></Field>
 <Button disabled={busy||max<=0||!(Number(form.amount)>0)||Number(form.amount)>max} onClick={allocate}>تخصيص الدفعة</Button>
 </div>
 {!sources.length&&<Notice>لا توجد مبالغ متاحة لهذا النوع من السندات.</Notice>}
 {source&&!eligible.length&&<Notice>لا توجد فواتير مؤهلة لهذا السند.</Notice>}
 {isAdvance&&<small>تخصيص السلف متاح لفواتير المشتريات وشراء الأصول والشراء المباشر؛ الصيانة والتحسينات مرتبطة بالسداد العادي حاليًا.</small>}
 </div>
 <details style={{marginTop:16}}><summary>سجل التخصيصات ({history.length})</summary><div style={{display:"grid",gap:8,marginTop:8}}>{history.map(a=><div key={a.mode+":"+a.id} style={{border:"1px solid var(--color-border)",borderRadius:9,padding:10}}><strong>{a.reference} · {money(a.amount)}</strong><small style={{display:"block"}}>{a.mode==="advance"?"سلفة":"سداد"} · {a.source?.slice(0,8)} · {a.active?"نشط":"ملغي / معكوس"}</small>{a.reason&&<p>{a.reason}</p>}{ws.can_unlink&&a.active&&<Button disabled={busy} tone="ghost" onClick={()=>{setUnlink(a);setReason("")}}>إلغاء التخصيص</Button>}</div>)}</div></details>
 {unlink&&<div style={{marginTop:12}}><Field label="سبب إلغاء التخصيص (10 أحرف على الأقل)"><textarea style={bounded} value={reason} onChange={e=>setReason(e.target.value)}/></Field><Button disabled={busy||reason.replace(/\s/g,"").length<10} onClick={reverse}>تأكيد الإلغاء</Button> <Button tone="ghost" disabled={busy} onClick={()=>setUnlink(null)}>رجوع</Button></div>}
 </>}
 </div></Panel>
}
