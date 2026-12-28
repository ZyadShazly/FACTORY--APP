import React, { useEffect, useState } from "react";
import { supabase } from "../supabaseClient.js";
import "./platform.css";

const initialForm = {name:"",slug:"",country:"EG",currency:"EGP"};
async function command(action, payload={}) {
  const {data,error}=await supabase.rpc("nextep_platform_command",{p_action:action,p_payload:payload});
  if(error) throw error;
  return data;
}
export default function PlatformAdmin(){
  const [session,setSession]=useState(undefined);
  const [allowed,setAllowed]=useState(null);
  const [rows,setRows]=useState([]);
  const [email,setEmail]=useState("");
  const [password,setPassword]=useState("");
  const [form,setForm]=useState(initialForm);
  const [busy,setBusy]=useState(false);
  const [error,setError]=useState("");
  const [query,setQuery]=useState("");
  useEffect(()=>{
    let alive=true;
    supabase.auth.getSession().then(({data,error})=>{if(alive){setSession(data?.session??null);if(error)setError(error.message);}});
    const {data:{subscription}}=supabase.auth.onAuthStateChange((_event,next)=>{if(alive)setSession(next);});
    return ()=>{alive=false;subscription.unsubscribe();};
  },[]);
  useEffect(()=>{
    let alive=true;
    setAllowed(null);setRows([]);setError("");
    if(session?.user?.id) (async()=>{
      try {const access=await command("access");if(!alive)return;setAllowed(access.allowed);
        if(access.allowed){const data=await command("list");if(alive)setRows(data);}
      }catch(e){if(alive){setAllowed(false);setError(e.message||"تعذر التحقق من الصلاحية.");}}
    })();
    return ()=>{alive=false;};
  },[session?.user?.id]);
  async function login(event){
    event.preventDefault();setBusy(true);setError("");
    try{const {error}=await supabase.auth.signInWithPassword({email:email.trim(),password});if(error)throw error;setPassword("");}
    catch(e){setError(e.message||"تعذر تسجيل الدخول.");}finally{setBusy(false);}
  }
  async function mutate(action,payload){
    setBusy(true);setError("");
    try{await command(action,payload);if(action==="create")setForm(initialForm);setRows(await command("list"));}
    catch(e){setError(e.message||"تعذر تنفيذ العملية.");}finally{setBusy(false);}
  }
  async function logout(){setBusy(true);try{const {error}=await supabase.auth.signOut();if(error)throw error;}catch(e){setError(e.message);}finally{setBusy(false);}}
  const filtered=rows.filter(t=>[t.name,t.slug,t.id].some(v=>String(v).toLowerCase().includes(query.toLowerCase())));
  return <main className="platform-root" dir="rtl">
    <header className="platform-header"><div><strong>NEXTEP</strong><span>إدارة المؤسسات</span></div><a href="/">العودة إلى ERP</a></header>
    <section className="platform-content">
    {error&&<div className="platform-error" role="alert">{error}</div>}
    {session===undefined||session&&allowed===null?<p role="status">جاري التحقق من الحساب...</p>:!session?
    <form className="platform-panel platform-login" onSubmit={login}><h1>دخول إدارة المنصة</h1><label>البريد الإلكتروني<input type="email" autoComplete="username" value={email} onChange={e=>setEmail(e.target.value)} required/></label><label>كلمة المرور<input type="password" autoComplete="current-password" value={password} onChange={e=>setPassword(e.target.value)} required/></label><button disabled={busy}>تسجيل الدخول</button></form>:
    !allowed?<div className="platform-panel"><h1>غير مصرح بالدخول</h1><p>هذه اللوحة مخصصة لحسابات إدارة المنصة فقط.</p><button disabled={busy} onClick={logout}>تبديل الحساب</button></div>:
    <>
    <div className="platform-title"><div><h1>المؤسسات</h1><p>سجل المؤسسات — بيئة الاختبار UAT</p></div><button className="platform-secondary" disabled={busy} onClick={logout}>تسجيل الخروج</button></div>
    <div className="platform-notice">التسجيل فقط: تفعيل دخول المؤسسات إلى ERP غير متاح حتى اجتياز اختبارات عزل البيانات.</div>
    <div className="platform-stats">{[["إجمالي المؤسسات",rows.length],["مسودة",rows.filter(t=>t.status==="draft").length],["مؤرشفة",rows.filter(t=>t.status==="archived").length]].map(([label,value])=><div className="platform-panel" key={label}><span>{label}</span><strong>{value}</strong></div>)}</div>
    <form className="platform-panel platform-form" onSubmit={e=>{e.preventDefault();mutate("create",form);}}>
      <h2>إنشاء مؤسسة</h2><div className="platform-fields">
        <label>اسم المؤسسة<input required minLength={2} maxLength={150} value={form.name} onChange={e=>setForm({...form,name:e.target.value})}/></label>
        <label>رمز المؤسسة (Slug)<input required dir="ltr" pattern="[a-z0-9][a-z0-9\\-]{1,62}" minLength={2} maxLength={63} value={form.slug} onChange={e=>setForm({...form,slug:e.target.value.toLowerCase()})}/></label>
        <label>الدولة<select value={form.country} onChange={e=>setForm({...form,country:e.target.value})}><option value="EG">مصر</option><option value="SA">السعودية</option><option value="AE">الإمارات</option></select></label>
        <label>العملة<select value={form.currency} onChange={e=>setForm({...form,currency:e.target.value})}><option>EGP</option><option>SAR</option><option>AED</option><option>USD</option></select></label>
      </div><button disabled={busy}>إنشاء مسودة</button>
    </form>
    <div className="platform-panel"><div className="platform-table-heading"><h2>سجل المؤسسات</h2><input placeholder="بحث بالاسم أو Tenant ID" aria-label="بحث المؤسسات" value={query} onChange={e=>setQuery(e.target.value)}/></div><div className="platform-overflow"><table><thead><tr><th>المؤسسة</th><th>Tenant ID</th><th>الدولة / العملة</th><th>الحالة</th><th>إجراء</th></tr></thead><tbody>
    {filtered.map(t=><tr key={t.id}><td><b>{t.name}</b><small dir="ltr">{t.slug}</small></td><td><code dir="ltr">{t.id}</code></td><td>{t.country} / {t.currency}</td><td><span className="platform-pill">{t.status==="draft"?"مسودة":"مؤرشفة"}</span></td><td><button className="platform-secondary" disabled={busy} onClick={()=>mutate(t.status==="draft"?"archive":"restore",{id:t.id})}>{t.status==="draft"?"أرشفة":"استرجاع"}</button></td></tr>)}
    {!filtered.length&&<tr><td colSpan={5}>لا توجد مؤسسات مطابقة.</td></tr>}
    </tbody></table></div></div>
    </>
    }
    </section>
  </main>;
}
