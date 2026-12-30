import React,{useState} from "react";
import {supabase} from "../supabaseClient";
import {Button,Notice,money,friendlyError} from "./ui";

export function CountProjectReclassification({session,lines,items,postingReason,onPosted}){
 const [catalog,setCatalog]=useState(null),[choices,setChoices]=useState({}),[preview,setPreview]=useState(null);
 const [busy,setBusy]=useState(false),[error,setError]=useState(""),[confirmed,setConfirmed]=useState(false);
 const gains=lines.filter(l=>Number(l.variance_quantity)>0);
 const validCount=gains.length>0&&lines.every(l=>Number(l.variance_quantity)>=0);
 const itemById=id=>items.find(i=>i.id===id);
 const sourceMatches=(r,l)=>{const item=itemById(l.inventory_item_id);return !!item&&r.sku===item.sku};
 const sources=(catalog?.sources||[]).filter(r=>r.kind==="project"&&gains.some(l=>sourceMatches(r,l)));
 const selected=sources.filter(r=>choices[r.source_key]!==undefined&&choices[r.source_key]!=="").map(r=>({source_key:r.source_key,quantity:Number(choices[r.source_key]),max:Number(r.available_quantity),row:r}));
 const quantitiesMatch=gains.every(l=>Math.abs(selected.filter(s=>sourceMatches(s.row,l)).reduce((a,s)=>a+s.quantity,0)-Number(l.variance_quantity))<0.00001);
 const valid=validCount&&selected.length>0&&selected.length<=100&&quantitiesMatch&&selected.every(s=>Number.isFinite(s.quantity)&&s.quantity>0&&s.quantity<=s.max);
 const payload=()=>selected.map(({source_key,quantity})=>({source_key,quantity}));
 function reset(){setPreview(null);setConfirmed(false);setError("")}
 async function request(recalculate){
  setBusy(true);reset();
  try{
   const{data,error}=await supabase.rpc("preview_manufactured_fixed_asset",{selected_sources:recalculate?payload():[]});
   if(error)throw error;
   setCatalog(data);if(recalculate)setPreview(data);else setChoices({});
  }catch(e){setError(friendlyError(e))}finally{setBusy(false)}
 }
 function suggest(){
  reset();const next={};
  for(const line of gains){
   const qty=Number(line.variance_quantity);
   const eligible=sources.filter(r=>sourceMatches(r,line));
   const total=eligible.reduce((n,r)=>n+Number(r.available_quantity),0);
   if(!Number.isInteger(qty)||eligible.some(r=>!Number.isInteger(Number(r.available_quantity)))||total<qty){setError("اختر الكميات يدويًا؛ لا توجد كمية صحيحة كافية للتوزيع الآلي.");return}
   const parts=eligible.map(r=>{const share=qty*Number(r.available_quantity)/total;return {r,qty:Math.floor(share),fraction:share-Math.floor(share)}});
   let left=qty-parts.reduce((n,p)=>n+p.qty,0);
   parts.sort((a,b)=>b.fraction-a.fraction||a.r.source_key.localeCompare(b.r.source_key));
   for(const part of parts){if(left>0&&part.qty<Number(part.r.available_quantity)){part.qty++;left--}}
   if(left){setError("تعذر توزيع الكميات؛ اخترها يدويًا.");return}
   for(const part of parts){if(part.qty>0)next[part.r.source_key]=String(part.qty)}
  }
  setChoices(next);
 }
 async function post(){
  if(busy||!valid||!preview||!confirmed||!postingReason.trim())return;
  setBusy(true);setError("");
  try{
   const {data,error}=await supabase.rpc("post_inventory_count_project_reclassification",{target_session:session.id,selected_sources:payload(),expected_amount:Number(preview.project_amount),posting_reason:postingReason.trim(),verified:true});
   if(error)throw error;
   setPreview(null);setConfirmed(false);await onPosted(data);
  }catch(e){setError(friendlyError(e))}finally{setBusy(false)}
 }
 if(!validCount)return <p>افتح جلسة منفصلة لفروق الزيادة فقط. لا يمكن تسوية النقص بهذه الطريقة.</p>;
 return <div style={{display:"grid",gap:10,marginTop:12}}>
  <p>تسوية الجرد بإعادة تصنيف تكلفة خامات سبق تحميلها على المشاريع. لا تُنشأ مرتجعات أو قيود عكسية ولا يُمس البنك.</p>
  {error&&<div role="alert" style={{color:"#b42318"}}>{error}</div>}
  <div style={{display:"flex",gap:8,flexWrap:"wrap"}}><Button disabled={busy} onClick={()=>request(false)}>تحميل مصادر التكلفة</Button>{catalog&&<Button disabled={busy||!sources.length} onClick={suggest}>اقتراح توزيع حسب الكميات المتبقية</Button>}</div>
  {catalog&&<><div style={{overflowX:"auto"}}><table style={{width:"100%",textAlign:"start"}}><thead><tr><th>الصنف</th><th>المشروع / الإذن</th><th>المتاح</th><th>تكلفة الوحدة</th><th>كمية التسوية</th></tr></thead><tbody>{sources.map(r=><tr key={r.source_key}><td>{r.item_name}</td><td>{r.source_name} — {r.source_reference}</td><td>{r.available_quantity}</td><td>{money(Number(r.available_amount)/Number(r.available_quantity))}</td><td><input aria-label={"كمية تسوية "+r.item_name+" "+r.source_name} type="number" step="any" min="0" max={r.available_quantity} value={choices[r.source_key]??""} onChange={e=>{reset();setChoices(c=>({...c,[r.source_key]:e.target.value}))}} style={{width:100}}/></td></tr>)}</tbody></table></div>
  {gains.map(l=><div key={l.id}>{itemById(l.inventory_item_id)?.name||l.inventory_item_id}: فرق الجرد {l.variance_quantity} — المختار {selected.filter(s=>sourceMatches(s.row,l)).reduce((n,s)=>n+s.quantity,0)}</div>)}
  <Button disabled={busy||!valid} onClick={()=>request(true)}>معاينة قيمة التسوية</Button></>}
  {preview&&<><strong>قيمة زيادة المخزون وتخفيض تكلفة المشاريع: {money(preview.project_amount)}</strong>
  {preview.selected.map(r=><div key={r.source_key}>{r.source_name} — {r.item_name}: {r.selected_quantity} × {money(r.historical_unit_cost)} = {money(r.selected_amount)}</div>)}
  <label><input type="checkbox" checked={confirmed} onChange={e=>setConfirmed(e.target.checked)}/> أؤكد الجرد الفعلي ومصدر التكلفة والتوزيع، وأوثق أي تقدير في سبب الاعتماد.</label>
  <Button disabled={busy||!valid||!confirmed||!postingReason.trim()} onClick={post}>اعتماد تسوية الجرد وإعادة التصنيف</Button></>}
 </div>
}
