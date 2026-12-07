import React,{useEffect,useId,useMemo,useRef,useState}from"react";
import{expenseAccountOptions,filterDropdownOptions}from"./dropdownSearch.js";
export{expenseAccountOptions};
export function SearchableDropdown({options=[],value="",onChange,label="اختيار",placeholder="ابحث...",disabled=false}){
 const id=useId(),root=useRef(null),input=useRef(null);
 const[open,setOpen]=useState(false),[query,setQuery]=useState(""),[active,setActive]=useState(0);
 const selected=options.find(o=>o.value===value);
 const filtered=useMemo(()=>filterDropdownOptions(options,query),[options,query]);
 const display=selected?[selected.code,selected.label].filter(Boolean).join(" · "):"";
 const show=()=>{if(disabled)return;setQuery("");setActive(0);setOpen(true)};
 const close=()=>{setOpen(false);setQuery("");setActive(0)};
 const choose=o=>{if(!o)return;onChange(o.value);close();input.current?.focus()};
 useEffect(()=>{if(!open)return;const outside=e=>{if(!root.current?.contains(e.target))close()};document.addEventListener("pointerdown",outside);return()=>document.removeEventListener("pointerdown",outside)},[open]);
 useEffect(()=>{if(open)document.getElementById(id+"-option-"+active)?.scrollIntoView({block:"nearest"})},[open,active,id]);
 useEffect(()=>{if(disabled)close()},[disabled]);
 function keyDown(e){
  if(e.key==="ArrowDown"||e.key==="ArrowUp"){e.preventDefault();if(!open){show();return}setActive(i=>Math.max(0,Math.min(filtered.length-1,i+(e.key==="ArrowDown"?1:-1))))}
  else if(e.key==="Enter"&&open){e.preventDefault();choose(filtered[active])}
  else if(e.key==="Escape"&&open){e.preventDefault();close()}
  else if(e.key==="Tab")close();
 }
 const border="1px solid var(--color-border,#64748b)",surface="var(--color-surface,#fff)",fg="var(--color-text,#111827)";
 return <div ref={root} style={{position:"relative",minWidth:190,width:"100%"}} onBlur={e=>{if(!e.currentTarget.contains(e.relatedTarget))close()}}>
  <div style={{display:"flex",border,borderRadius:8,background:surface}}>
   <input ref={input} role="combobox" aria-label={label} aria-autocomplete="list" aria-expanded={open} aria-controls={id+"-list"} aria-activedescendant={open&&filtered[active]?id+"-option-"+active:undefined} autoComplete="off" disabled={disabled} placeholder={placeholder} value={open?query:display} onFocus={()=>{if(!open)show()}} onClick={()=>{if(!open)show()}} onChange={e=>{setOpen(true);setQuery(e.target.value);setActive(0);if(value)onChange("")}} onKeyDown={keyDown} style={{minWidth:0,width:"100%",padding:"10px 9px",border:0,background:"transparent",color:fg,borderRadius:8,font:"inherit"}}/>
   <button type="button" disabled={disabled} aria-label={open?"إغلاق القائمة":"فتح القائمة"} aria-expanded={open} onMouseDown={e=>e.preventDefault()} onClick={()=>{if(open)close();else{input.current?.focus();show()}}} style={{border:0,background:"transparent",color:fg,padding:"0 12px",cursor:"pointer"}}>{open?"▴":"▾"}</button>
  </div>
  {open&&!disabled&&<div id={id+"-list"} role="listbox" aria-label={label} style={{position:"absolute",zIndex:50,top:"100%",insetInline:0,maxHeight:240,overflowY:"auto",background:surface,border,borderRadius:8,boxShadow:"0 8px 20px #0002"}}>
    {!filtered.length&&<div style={{padding:10,color:"var(--color-text-muted,#64748b)"}}>لا توجد نتائج مطابقة</div>}
    {filtered.map((o,i)=><div key={o.value} id={id+"-option-"+i} role="option" aria-selected={o.value===value} onMouseDown={e=>e.preventDefault()} onMouseEnter={()=>setActive(i)} onClick={()=>choose(o)} style={{padding:"10px",cursor:"pointer",color:fg,background:i===active?"var(--color-surface-muted,#e2e8f0)":surface,display:"flex",gap:8,alignItems:"center"}}>{o.code&&<span dir="ltr" style={{fontVariantNumeric:"tabular-nums",color:"var(--color-text-muted,#64748b)"}}>{o.code}</span>}<span>{o.label}</span></div>)}
  </div>}
 </div>
}
