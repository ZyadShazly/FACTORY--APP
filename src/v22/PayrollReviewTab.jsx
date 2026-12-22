import React, { useMemo, useState } from "react";
import { BadgeCheck, Banknote, Eye, Pencil, Plus, Trash2 } from "lucide-react";
import { isAdministrativeRole } from "../identity";
import { supabase } from "../supabaseClient";
import { ArchiveSection, DetailsDrawer, HelpText, KpiCard, KpiGrid } from "../ui/foundation";
import { Button, ConfirmDialog, DataTable, EmptyState, ErrorState, Field, Input, money, number, PageTitle, Panel, PermissionGuard, Select, TextArea, Toast } from "./shared";
import { calculateNetSalary } from "./calculations";
import { SalaryAdvanceWorkspace } from "../operational/SalaryAdvanceWorkspace";
import { runCriticalMutation } from "./mutations";
import { userFacingError } from "../userExperience";

const STATUS = { draft: "مسودة", rejected: "مرفوض", approved: "معتمد", paid: "مدفوع" };
const initial = {
  employee_id: "", payroll_month: new Date().toISOString().slice(0, 7),
  overtime_hours: 0, overtime_rate: 0, overtime_details: [], deductions: 0, deduction_reason: "",
  bonuses: 0, bonus_reason: "", advances: 0, advance_reason: "", notes: "",
  command_id: "",
};
const n = number;

const DUPLICATE_PAYROLL = "يوجد مسير راتب محفوظ لهذا الموظف في الشهر المحدد. افتح المسير الموجود بدل إنشاء مسير آخر.";
function findExistingPayroll(rows, employeeId, month) {
  return (rows||[]).find(row=>row.employee_id===employeeId&&row.payroll_month?.slice(0,7)===month?.slice(0,7))||null;
}
function friendlyError(error, action = "تنفيذ العملية") {
  const code = String(error?.code || "").toUpperCase();
  const message = String(error?.message || (typeof error==="string"?error:"") || "").trim();
  const details = String(error?.details || error?.hint || "").trim();
  const text = [message, details].filter(Boolean).join(" ");
  if (/payroll_employee_id_payroll_month_key/i.test(text) || (code==="23505"&&action==="إنشاء المسير")) return DUPLICATE_PAYROLL;
  if (/^[\u0600-\u06FF]/.test(message) && !/^(تعذر تنفيذ العملية|تعذر إكمال العملية)/.test(message)) return message;
  if (/^[\u0600-\u06FF]/.test(details)) return details;
  if (text.includes("Deduction reason")) return "اكتب سبب الخصم.";
  if (text.includes("Salary advance recovery exceeds")) return "قيمة القسط تتجاوز رصيد سلف الرواتب المتاح للموظف؛ عدّل القسط أو سجل السلفة أولًا. العهد النقدية لا تدخل في هذا الرصيد.";
  if (text.includes("Salary advance recovery requires") || text.includes("Salary advance requires")) return "تأكد من تفعيل المحاسبة وفتح الفترة المحاسبية للسلفة.";
  if (text.includes("Select payroll cash") || text.includes("Cash/bank account") || text.includes("active posting Cash/Bank")) return "اختر حساب بنك أو خزينة نشطًا وقابلًا للترحيل.";
  if (text.includes("Payroll payment requires a posted accrual")) return "لا يمكن صرف الراتب دون قيد استحقاق مرحّل ومحاسبة مفعلة.";
  if (text.includes("Advance reason")) return "اكتب تفاصيل السلفة أو القسط.";
  if (text.includes("Bonus reason")) return "اكتب سبب المكافأة.";
  if (text.includes("Rejection reason")) return "سبب الرفض مطلوب.";
  if (text.includes("Attendance days")) return "أدخل أيام الحضور قبل الحفظ.";
  if (text.includes("Absence days")) return "أدخل أيام الغياب قبل الحفظ.";
  if (text.includes("Attendance source")) return "اكتب مصدر بيانات الحضور والغياب.";
  if (text.includes("Attendance and absence")) return "مجموع الحضور والغياب يجب أن يساوي أيام العمل المجدولة.";
  if (text.includes("Approved work calendar")) return "لا يوجد تقويم عمل معتمد يغطي هذا الموظف والشهر.";
  if (text.includes("review details are incomplete")) return "بيانات مراجعة الراتب غير مكتملة. راجع التنبيهات داخل التفاصيل.";
  if (text.includes("Only draft or rejected")) return "لا يمكن تعديل راتب معتمد أو مدفوع.";
  if (text.includes("Only approved payroll")) return "لا يمكن تسجيل الصرف إلا لمسير معتمد.";
  if (text.includes("اعتمد مسير الراتب أولًا") || text.includes("الراتب متعمدش")) return "لا يوجد مسير راتب محفوظ لهذا الموظف والشهر. أنشئ مسودة المسير واحفظها أولًا؛ لا يلزم اعتمادها لتحميل التكلفة التقديرية.";
  if (text.includes("قيد استحقاق الراتب غير متاح") || text.includes("قيد الراتب غير صالح")) return "لا يمكن اعتماد تحميل التكلفة لأن قيد استحقاق الراتب غير متاح أو غير مطابق. راجع اعتماد المسير ثم أعد المحاولة.";
  if (text.includes("الفترة تتجاوز المتاح")) return "الفترة أو المبلغ يتجاوز الراتب/الإضافي المتاح في هذا الشهر.";
  if (text.includes("الفترة متداخلة")) return "الفترة متداخلة مع تحميل راتب سابق لنفس الموظف. غيّر التواريخ أو فك التحميل السابق.";
  if (text.includes("permission")) return "ليست لديك صلاحية تنفيذ هذا الإجراء.";
  if(code==="23505") return "توجد حركة مماثلة مسجلة بالفعل. راجع المسير الحالي قبل إعادة المحاولة.";
  if(code==="23502") return "بيانات المسير غير مكتملة؛ حقل إلزامي غير مسجل.";
  if(code==="23503") return "الموظف أو الحساب أو المستند المرتبط بالمسير غير متاح.";
  if(code==="23514") return "الخادم رفض قيمة تخالف قواعد المسير. راجع الساعات والمبالغ وحالة المسير.";
  if(code==="22P02"||code==="22003") return "إحدى القيم المدخلة ليست رقمًا أو تاريخًا صالحًا.";
  if(code==="42501") return "ليست لديك صلاحية لتنفيذ هذا الإجراء.";
  if(code==="PGRST116") return "السجل المطلوب غير موجود أو تغيرت حالته. حدّث بيانات الرواتب.";
  if(code==="42702"||code==="42883"||code==="PGRST202") return `يوجد خلل تقني في إجراء ${action} على الخادم. لم يتم تأكيد النتيجة؛ أرسل مرجع الخطأ للدعم: ${code}.`;
  if(/failed to fetch|network|timeout/i.test(text)) return "تعذر الاتصال بالخادم؛ راجع حالة المسير قبل إعادة الإرسال.";
  const reference=/^[A-Z0-9]{5,12}$/.test(code)?` (مرجع الخطأ: ${code})`:"";
  const fallback=`تعذر ${action} بسبب خطأ غير مصنف من الخادم. راجع حالة المسير قبل إعادة المحاولة وأبلغ الدعم${reference}.`;
  const safe=userFacingError(error,fallback);
  return /تعذر (تنفيذ|إكمال) العملية|^\[object Object\]$/.test(safe)||!/[\u0600-\u06FF]/.test(safe)?fallback:safe;
}

function validate(values, includeAttendance = false) {
  const details=values.overtime_details||[];
  if(n(values.overtime_hours)>0&&!details.length) return 'اضغط «إضافة يوم إضافي» واكتب تاريخ العمل وعدد ساعات ذلك اليوم. إذا لم يوجد عمل إضافي، اختر «إلغاء الساعات القديمة».';
  if(details.some(d=>!d.date)) return "اختر تاريخ العمل لكل يوم إضافي.";
  if(details.some(d=>d.date.slice(0,7)!==values.payroll_month?.slice(0,7))) return "تاريخ العمل الإضافي يجب أن يكون داخل شهر المسير.";
  if(details.some(d=>!Number.isFinite(Number(d.hours))||n(d.hours)<=0||n(d.hours)>24||Math.abs(n(d.hours)*100-Math.round(n(d.hours)*100))>1e-7)) return "أدخل عدد ساعات أكبر من صفر وحتى 24 ساعة لكل يوم (منزلتان عشريتان كحد أقصى).";
  if(new Set(details.map(d=>d.date)).size!==details.length) return "لا تكرر تاريخ العمل الإضافي؛ اجمع ساعات اليوم في سطر واحد.";
  if(details.length&&Math.round(details.reduce((sum,d)=>sum+n(d.hours),0)*100)!==Math.round(n(values.overtime_hours)*100)) return "إجمالي ساعات الإضافي لا يطابق مجموع الساعات المسجلة لكل يوم.";
  if (n(values.deductions) > 0 && !values.deduction_reason?.trim()) return "اكتب سبب الخصم.";
  if (n(values.advances) > 0 && !values.advance_reason?.trim()) return "اكتب تفاصيل السلفة أو القسط.";
  if (n(values.bonuses) > 0 && !values.bonus_reason?.trim()) return "اكتب سبب المكافأة.";
  if (includeAttendance && (values.attended_days === null || values.attended_days === undefined || values.attended_days === "")) return "أدخل أيام الحضور.";
  if (includeAttendance && (values.absence_days === null || values.absence_days === undefined || values.absence_days === "")) return "أدخل أيام الغياب.";
  if (includeAttendance && !values.attendance_source?.trim()) return "اكتب مصدر بيانات الحضور والغياب.";
  return "";
}

function PayrollModalError({ error }) {
  const ref = React.useRef(null);
  React.useEffect(() => {
    if (error) {
      ref.current?.scrollIntoView({ block: "nearest" });
      ref.current?.focus({ preventScroll: true });
    }
  }, [error]);
  if (!error) return null;
  return <div ref={ref} role="alert" aria-live="assertive" tabIndex={-1} style={{marginTop:12}}><div className="v22-alert error">{error}</div></div>;
}

function Info({ label, value, source }) {
  return <div className="payroll-review-value"><small>{label}</small><strong className="table-sub">{value}</strong>{source && <span>المصدر: {source}</span>}</div>;
}

function PayrollTable({ rows, data, onOpen, onRemove, profile }) {
  if (!rows.length) return <EmptyState title="لا توجد مسيرات في هذا القسم"/>;
  return <DataTable headers={["الموظف", "الشهر", "الخصومات", "السلف", "الصافي", "الحالة", "الإجراء"]}>
    {rows.map((row) => <tr key={row.id}>
      <td>{data.employees.find((employee) => employee.id === row.employee_id)?.full_name || "موظف غير موجود"}</td>
      <td>{row.payroll_month?.slice(0, 7)}</td>
      <td>{money(row.deductions)}</td>
      <td>{money(row.advances)}</td>
      <td><strong>{money(row.net_salary)}</strong></td>
      <td><span className={`payroll-status ${row.status}`}>{STATUS[row.status]}</span></td>
      <td><div className="v22-actions">
        <Button variant="ghost" onClick={() => onOpen(row)}><Eye size={14}/> فتح التفاصيل</Button>
        {isAdministrativeRole(profile.role) && ["draft", "rejected"].includes(row.status) && <button type="button" aria-label="حذف المسودة" className="v22-icon-button danger" onClick={() => onRemove(row)}><Trash2 size={15}/></button>}
      </div></td>
    </tr>)}
  </DataTable>;
}

export function PayrollReviewTab({ data, profile, permissions, refresh }) {
  const [form, setForm] = useState(initial);
  const [advanceOpen, setAdvanceOpen] = useState(false);
  const [show, setShow] = useState(false);
  const [selected, setSelected] = useState(null);
  const [snapshot, setSnapshot] = useState(null);
  const [snapshotLoading, setSnapshotLoading] = useState(false);
  const [edit, setEdit] = useState(null);
  const [reject, setReject] = useState(null);
  const [reason, setReason] = useState("");
  const [pendingPaid, setPendingPaid] = useState(null);
  const [paymentAccount,setPaymentAccount]=useState("");
  const [paymentAccounts,setPaymentAccounts]=useState([]);
  const [paymentLoading,setPaymentLoading]=useState(false);
  const [paymentError,setPaymentError]=useState("");
  const [pendingDelete, setPendingDelete] = useState(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const [formError, setFormError] = useState("");
  const [deleteError, setDeleteError] = useState("");
  const [rejectError, setRejectError] = useState("");
  const [duplicatePayroll, setDuplicatePayroll] = useState(null);
  const [success, setSuccess] = useState("");
  const [month, setMonth] = useState(new Date().toISOString().slice(0, 7));
  const [status, setStatus] = useState("");

  const rows = useMemo(() => data.payroll.filter((row) =>
    (!month || row.payroll_month?.slice(0, 7) === month) && (!status || row.status === status)
  ), [data.payroll, month, status]);
  const activeRows = rows.filter((row) => ["draft", "rejected"].includes(row.status));
  const archivedRows = rows.filter((row) => ["approved", "paid"].includes(row.status));
  const employee = data.employees.find((row) => row.id === form.employee_id);
  const preview = employee ? calculateNetSalary({ ...employee, ...form }) : 0;
  const existingPayroll=findExistingPayroll(data.payroll,form.employee_id,form.payroll_month)
    || (duplicatePayroll?.employee_id===form.employee_id&&duplicatePayroll.payroll_month?.slice(0,7)===form.payroll_month?.slice(0,7)?duplicatePayroll:null);
  function updateCreateForm(next) {
    const changedIdentity=next.employee_id!==form.employee_id||next.payroll_month!==form.payroll_month;
    setForm(changedIdentity?{...next,command_id:""}:next);
    setFormError("");
    if(changedIdentity)setDuplicatePayroll(null);
  }
  const canEdit = permissions.payroll_edit || permissions.payroll_approve || isAdministrativeRole(profile.role);

  async function openDetails(row) {
    setSelected(row);
    setSnapshot(null);
    setSnapshotLoading(true);
    setError("");
    const result = await supabase.rpc("get_payroll_review_snapshot", { target_payroll_id: row.id });
    setSnapshotLoading(false);
    if (result.error || result.data?.ok === false) {
      setError(friendlyError(result.error || result.data?.error));
      return;
    }
    setSelected(result.data.payroll);
    setSnapshot(result.data);
  }

  async function create(event) {
    event.preventDefault();
    setFormError("");
    if(existingPayroll) return setFormError(DUPLICATE_PAYROLL);
    const validation = validate(form);
    if (validation) return setFormError(validation);
    if (!employee) return setFormError("اختر الموظف.");
    setBusy(true);
    const commandId = form.command_id || globalThis.crypto.randomUUID();
    if (!form.command_id) setForm((current) => ({ ...current, command_id: commandId }));
    const payload = {
      overtime_hours: n(form.overtime_hours), overtime_rate: n(form.overtime_rate), overtime_details: form.overtime_details||[],
      deductions: n(form.deductions), deduction_reason: form.deduction_reason.trim() || null,
      bonuses: permissions.payroll_bonus_manage ? n(form.bonuses) : 0,
      bonus_reason: permissions.payroll_bonus_manage ? form.bonus_reason.trim() || null : null,
      advances: n(form.advances), advance_reason: form.advance_reason.trim() || null,
      notes: form.notes.trim() || null,
    };
    const result = await runCriticalMutation({ scope: "payroll:create", mutate: () => supabase.rpc("create_payroll_draft", { target_employee: employee.id, target_month: `${form.payroll_month}-01`, payload, command_id: commandId }), verify: async () => {
      const verification = await supabase.from("payroll").select("id,status").eq("command_id", commandId).single();
      return verification.error ? verification : verification.data?.status === "draft";
    }, refetch: () => refresh("payroll") });
    if (result.error) {
      const msg=friendlyError(result.error,"إنشاء المسير");
      if(msg===DUPLICATE_PAYROLL) {
        try {
          const existing=await supabase.from("payroll").select("*").eq("employee_id",employee.id).eq("payroll_month",`${form.payroll_month}-01`).maybeSingle();
          if(!existing.error&&existing.data)setDuplicatePayroll(existing.data);
        } catch {}
      }
      setBusy(false);
      return setFormError(msg);
    }
    setBusy(false);
    setFormError("");setDuplicatePayroll(null);setShow(false);
    setForm(initial);
    setSuccess("تم إنشاء المسودة. افتح التفاصيل وسجل مراجعة الحضور قبل الاعتماد.");
  }

  async function save(event) {
    event.preventDefault();
    setFormError("");
    const validation = validate(edit, true);
    if (validation) return setFormError(validation);
    setBusy(true);
    const payload = {
      overtime_hours: n(edit.overtime_hours), overtime_rate: n(edit.overtime_rate), overtime_details: edit.overtime_details||[],
      deductions: n(edit.deductions), deduction_reason: edit.deduction_reason,
      bonuses: n(edit.bonuses), bonus_reason: edit.bonus_reason,
      advances: n(edit.advances), advance_reason: edit.advance_reason,
      attended_days: edit.attended_days, absence_days: edit.absence_days,
      attendance_source: edit.attendance_source, notes: edit.notes,
    };
    const result = await supabase.rpc("update_payroll_review", { target_payroll_id: edit.id, payload });
    if (!result.error) await refresh("payroll");
    setBusy(false);
    if (result.error || result.data?.ok === false) return setFormError(friendlyError(result.error || result.data?.error,"حفظ مراجعة المسير"));
    setFormError("");setEdit(null);
    await openDetails(result.data.payroll);
    setSuccess("تم حفظ المراجعة وتحديث أيام العمل من التقويم المعتمد دون تغيير معادلة الراتب.");
  }

  async function decide(row, approve, why = null) {
    setBusy(true);
    const report=approve?setError:setRejectError;
    report("");
    const result = await supabase.rpc("review_payroll", { target_payroll_id: row.id, approve, reason: why });
    if (!result.error) await refresh("payroll");
    setBusy(false);
    if (result.error || result.data?.ok === false) {
      report(friendlyError(result.error || result.data?.error,approve?"اعتماد المسير":"رفض المسير"));
      return false;
    }
    setSuccess(approve ? "تم اعتماد الراتب بعد اكتمال المراجعة." : "تم رفض الراتب وإعادته للتصحيح.");
    return true;
  }

  async function openPayment(row) {
    setPendingPaid(row);setSelected(null);setSnapshot(null);setPaymentAccount("");setPaymentAccounts([]);setPaymentError("");
    if(Number(row.net_salary||0)<=0)return;
    setPaymentLoading(true);
    try{const r=await supabase.rpc("get_payroll_payment_accounts");if(r.error)setPaymentError(friendlyError(r.error));else setPaymentAccounts(r.data||[]);}catch(e){setPaymentError(friendlyError(e));}finally{setPaymentLoading(false);}
  }
  async function paid(row) {
    setBusy(true);
    setError("");
    setPaymentError("");
    const result = await supabase.rpc("mark_payroll_paid_from_account", { target_payroll_id: row.id, cash_bank_account: paymentAccount||null });
    if (!result.error) await refresh("payroll");
    setBusy(false);
    if (result.error || result.data?.ok === false) setPaymentError(friendlyError(result.error || result.data?.error));
    else setSuccess("تم تسجيل صرف الراتب في المسار المحمي.");
    return result;
  }

  async function remove(row) {
    if (!["draft", "rejected"].includes(row.status)) return setError("لا يمكن حذف راتب معتمد أو مدفوع.");
    setDeleteError("");
    setPendingDelete(row);
  }

  async function confirmDelete() {
    setDeleteError("");
    setBusy(true);
    const result = await runCriticalMutation({ scope: "payroll:delete", mutate: () => supabase.rpc("delete_payroll_draft", { target_payroll: pendingDelete.id }), verify: async () => {
      const verification = await supabase.from("payroll").select("id").eq("id", pendingDelete.id).maybeSingle();
      return verification.error ? verification : verification.data === null;
    }, refetch: () => refresh("payroll") });
    setBusy(false);
    if (result.error) setDeleteError(friendlyError(result.error,"حذف المسودة"));
    else { setPendingDelete(null); setSuccess("تم حذف المسودة."); }
  }

  const totalNet = rows.reduce((sum, row) => sum + n(row.net_salary), 0);
  return <div>
    <PageTitle eyebrow="المحاسبة · مراجعة واعتماد" title="الرواتب" description="ابدأ بالمسيرات النشطة، وافتح تفاصيل الموظف لمراجعة مصدر كل رقم قبل الاعتماد." actions={<PermissionGuard allow={permissions.payroll_create}><Button onClick={() => {setFormError("");setDuplicatePayroll(null);setShow(true);}}><Plus size={16}/> إنشاء راتب</Button></PermissionGuard>}/>
    {["owner","manager","accountant"].includes(profile.role) && <><Button variant="ghost" onClick={()=>setAdvanceOpen(v=>!v)}>{advanceOpen?"إخفاء سلف الرواتب":"سلف الرواتب — صرف ومتابعة"}</Button>{advanceOpen&&<SalaryAdvanceWorkspace/>}</>}
    {/* Dialog failures stay with their owning action, never behind a closed dialog. */}
    <KpiGrid className="payroll-stats">
      <KpiCard label="تحتاج مراجعة" value={activeRows.length}/>
      <KpiCard label="معتمدة بانتظار الصرف" value={rows.filter((row) => row.status === "approved").length}/>
      <KpiCard label="تم صرفها" value={rows.filter((row) => row.status === "paid").length}/>
      <KpiCard label="إجمالي الصافي" value={money(totalNet)}/>
    </KpiGrid>
    <Panel>
      <div className="v22-filters">
        <Input aria-label="شهر الرواتب" type="month" value={month} onChange={(event) => setMonth(event.target.value)}/>
        <Select aria-label="حالة المسير" value={status} onChange={(event) => setStatus(event.target.value)}>
          <option value="">كل الحالات</option>
          {Object.entries(STATUS).map(([key, label]) => <option key={key} value={key}>{label}</option>)}
        </Select>
      </div>
      <h3>المسيرات النشطة</h3>
      <PayrollTable rows={activeRows} data={data} onOpen={openDetails} onRemove={remove} profile={profile}/>
    </Panel>
    <ArchiveSection title="المسيرات المعتمدة والمدفوعة" count={archivedRows.length} helpText="الأرشيف مطوي افتراضيًا لتبقى المراجعات الحالية في المقدمة.">
      <PayrollTable rows={archivedRows} data={data} onOpen={openDetails} onRemove={remove} profile={profile}/>
    </ArchiveSection>

    {show && <PayrollForm title="إنشاء مسودة راتب" values={form} setValues={updateCreateForm} data={data} permissions={permissions} busy={busy} error={formError} setError={setFormError} onSubmit={create} onClose={() => {if(!busy){setShow(false);setFormError("");setDuplicatePayroll(null);}}} preview={preview} existingPayroll={existingPayroll} onOpenExisting={()=>{setShow(false);setFormError("");setDuplicatePayroll(null);void openDetails(existingPayroll);}} choose/>}
    {edit && <PayrollForm title="مراجعة بيانات الموظف والمسير" values={edit} setValues={setEdit} data={data} permissions={permissions} busy={busy} error={formError} setError={setFormError} onSubmit={save} onClose={() => {if(!busy){setEdit(null);setFormError("");}}} preview={n(edit.base_salary) + n(edit.housing_allowance) + n(edit.transport_allowance) + n(edit.other_allowance) + n(edit.overtime_hours) * n(edit.overtime_rate) + n(edit.bonuses) - n(edit.deductions) - n(edit.advances)}/>}
    <PayrollDetails row={selected} snapshot={snapshot} loading={snapshotLoading} permissions={permissions} canEdit={canEdit} busy={busy}
      onEdit={() => { setError("");setFormError("");setEdit({ ...selected, attended_days: selected.attended_days ?? "", absence_days: selected.absence_days ?? "", attendance_source: selected.attendance_source || "", deduction_reason: selected.deduction_reason || "", advance_reason: selected.advance_reason || "", bonus_reason: selected.bonus_reason || "", notes: selected.notes || "" }); setSelected(null); setSnapshot(null); }}
      onApprove={async () => { if (await decide(selected, true)) { setSelected(null); setSnapshot(null); } }}
      onReject={() => { setError("");setRejectError("");setReject(selected); setReason(""); setSelected(null); setSnapshot(null); }}
      onPaid={() => openPayment(selected)}
      error={error}
      onClose={() => { setSelected(null); setSnapshot(null); setError(""); }}/>

    {reject && <div className="v22-modal-backdrop"><form className="v22-modal" onSubmit={async (event) => { event.preventDefault(); if (!reason.trim()) return setRejectError("سبب الرفض مطلوب."); if (await decide(reject, false, reason.trim())) { setReject(null); setReason(""); } }}>
      <h3>رفض مسودة الراتب</h3>
      <Field label="سبب الرفض"><TextArea value={reason} onChange={(event) => setReason(event.target.value)} placeholder="ما الذي يجب تصحيحه؟"/></Field>
      <PayrollModalError error={rejectError}/>
      <div className="v22-actions modal-actions"><Button type="button" variant="ghost" disabled={busy} onClick={() => {setReject(null);setRejectError("");}}>رجوع</Button><Button variant="danger" disabled={busy}>تأكيد الرفض</Button></div>
    </form></div>}
    <ConfirmDialog open={Boolean(pendingPaid)} title="تأكيد صرف الراتب" description={`سيتم تسجيل راتب ${data.employees.find((row) => row.id === pendingPaid?.employee_id)?.full_name || "الموظف"} بقيمة ${money(pendingPaid?.net_salary)} كمدفوع.`} confirmLabel="تسجيل الصرف" busy={busy||paymentLoading} error={paymentError} onCancel={() => !busy&&setPendingPaid(null)} onConfirm={async () => { if(Number(pendingPaid?.net_salary||0)>0&&!paymentAccount){setPaymentError("اختر حساب البنك أو الخزينة قبل تسجيل الصرف.");return;} const result = await paid(pendingPaid); if (!result.error && result.data?.ok !== false) setPendingPaid(null); }}>{Number(pendingPaid?.net_salary||0)>0&&<Field label="حساب الصرف (إجباري)"><Select value={paymentAccount} disabled={busy||paymentLoading} onChange={e=>{setPaymentAccount(e.target.value);setPaymentError("");}}><option value="">{paymentLoading?"جارِ تحميل الحسابات...":"اختر البنك أو الخزينة"}</option>{paymentAccounts.map(a=><option key={a.id} value={a.id}>{a.account_code} · {a.name_ar||a.name_en}</option>)}</Select></Field>}</ConfirmDialog>
    <ConfirmDialog open={Boolean(pendingDelete)} title="حذف مسودة الراتب" description="سيُحذف فقط إذا بقي المسير مسودة أو مرفوضًا ولم يُرحّل إلى التكلفة الفعلية. السجلات المعتمدة والمدفوعة لا تُحذف." confirmLabel="حذف المسودة" danger busy={busy} error={deleteError} onCancel={() => {if(!busy){setPendingDelete(null);setDeleteError("");}}} onConfirm={confirmDelete}/>
    <Toast message={success} onDismiss={() => setSuccess("")}/>
  </div>;
}

function PayrollForm({ title, values, setValues, data, permissions, busy, error, setError, onSubmit, onClose, preview, choose, existingPayroll, onOpenExisting }) {
  const legacyHours = React.useRef(!(values.overtime_details||[]).length ? n(values.overtime_hours) : 0).current;
  const [legacyConfirmed, setLegacyConfirmed] = useState(false);
  const details=values.overtime_details||[];
  const month=values.payroll_month?.slice(0,7)||"";
  const [year,monthNumber]=month.split("-").map(Number);
  const minDate=month ? month+"-01" : undefined;
  const maxDate=month ? month+"-"+String(new Date(Date.UTC(year,monthNumber,0)).getUTCDate()).padStart(2,"0") : undefined;
  const changedLegacy=legacyHours>0&&Math.round(n(values.overtime_hours)*100)!==Math.round(legacyHours*100);
  function updateDetails(next) {
    setLegacyConfirmed(false);
    setValues({...values,overtime_details:next,overtime_hours:Math.round(next.reduce((sum,row)=>sum+n(row.hours),0)*100)/100});
  }
  function submit(event) {
    if(changedLegacy&&!legacyConfirmed) {
      event.preventDefault();
      setError("إجمالي الساعات تغير عن المسجل سابقًا. أدخل بقية الأيام أو أكد تعديل الإجمالي الجديد داخل قسم الإضافي.");
      return;
    }
    onSubmit(event);
  }
  return <div className="v22-modal-backdrop"><form className="v22-modal" role="dialog" aria-modal="true" aria-label={title} onSubmit={submit} onInvalidCapture={event=>{
    const field=event.target;
    const label=field.getAttribute("aria-label")||field.labels?.[0]?.textContent?.trim()||"الحقل المطلوب";
    setError(label.includes("تاريخ العمل الإضافي")?"تاريخ العمل الإضافي يجب أن يكون داخل شهر المسير.":label.includes("ساعات العمل الإضافي")?"سجل ساعات صحيحة من 0.01 إلى 24 ساعة لكل يوم.":`راجع ${label} وأدخل قيمة صحيحة.`);
  }}>
    <h3>{title}</h3>
    {choose && <HelpText title="خطوة أولى">ينشئ النظام مسودة فقط. يجب فتح تفاصيلها لاحقًا وتسجيل الحضور والغياب ومصدرهما قبل الاعتماد.</HelpText>}
    <div className="v22-form-grid">
      {choose && <><Field label="الموظف"><Select required value={values.employee_id} onChange={(event) => setValues({ ...values, employee_id: event.target.value })}><option value="">اختر الموظف</option>{data.employees.filter((row) => row.status === "active").map((row) => <option key={row.id} value={row.id}>{row.full_name}</option>)}</Select></Field><Field label="الشهر"><Input required type="month" value={values.payroll_month} onChange={(event) => setValues({ ...values, payroll_month: event.target.value })}/></Field></>}
      {choose&&existingPayroll&&<div className="v22-field wide"><PayrollModalError error={DUPLICATE_PAYROLL}/><div className="v22-actions"><span>الحالة: {STATUS[existingPayroll.status]||"مسير محفوظ"}</span><Button type="button" disabled={busy} onClick={onOpenExisting}>فتح المسير الموجود</Button></div></div>}
      {!choose && <><Field label="أيام الحضور"><Input required type="number" min="0" step=".5" value={values.attended_days} onChange={(event) => setValues({ ...values, attended_days: event.target.value })}/></Field><Field label="أيام الغياب"><Input required type="number" min="0" step=".5" value={values.absence_days} onChange={(event) => setValues({ ...values, absence_days: event.target.value })}/></Field><Field label="مصدر الحضور والغياب" wide><TextArea required value={values.attendance_source} onChange={(event) => setValues({ ...values, attendance_source: event.target.value })} placeholder="مثال: كشف حضور موقع الرياض رقم 24، راجعه مدير الموقع"/></Field></>}
      <Field label="إجمالي الساعات الإضافية (تلقائي)"><Input type="number" readOnly value={values.overtime_hours}/></Field>
      <Field label="سعر الساعة الإضافية"><Input type="number" min="0" step="0.01" value={values.overtime_rate} onChange={(event) => setValues({ ...values, overtime_rate: event.target.value })}/></Field>
      <div className="v22-field wide"><span>أيام العمل الإضافي</span><div style={{display:"grid",gap:10,padding:12,border:"1px solid var(--color-border,#d1d5db)",borderRadius:8}}>
        <small>لو الموظف اشتغل ساعتين إضافي يوم 5 و3 ساعات يوم 8، سجل اليومين كلٌ في سطر. الإجمالي 5 ساعات تلقائيًا. لو لا يوجد إضافي، اترك القائمة فارغة.</small>
        {legacyHours>0&&<HelpText title={`إجمالي مسجل سابقًا: ${legacyHours} ساعة`} tone="warning">وزّع الساعات القديمة على تواريخها الفعلية؛ لا تخمّن التواريخ. يمكنك تعديل الإجمالي إذا كان الرقم القديم غير صحيح.</HelpText>}
        {details.map((row,i)=><div key={i} style={{display:"flex",gap:8,flexWrap:"wrap",alignItems:"end"}}>
          <div style={{flex:"1 1 130px"}}><label><small>تاريخ العمل الإضافي</small><Input aria-label={`تاريخ العمل الإضافي ${i+1}`} type="date" min={minDate} max={maxDate} value={row.date} onChange={e=>setValues({...values,overtime_details:details.map((x,j)=>j===i?{...x,date:e.target.value}:x)})}/></label></div>
          <div style={{flex:"1 1 95px"}}><label><small>عدد الساعات</small><Input aria-label={`ساعات العمل الإضافي ${i+1}`} type="number" min=".01" max="24" step=".01" placeholder="مثال: 2.5" value={row.hours} onChange={e=>updateDetails(details.map((x,j)=>j===i?{...x,hours:e.target.value}:x))}/></label></div>
          <Button type="button" variant="ghost" onClick={()=>updateDetails(details.filter((_,j)=>j!==i))}>حذف اليوم</Button>
        </div>)}
        <div className="v22-actions"><Button type="button" onClick={()=>setValues({...values,overtime_details:[...details,{date:"",hours:""}]})}><Plus size={15}/> إضافة يوم إضافي</Button>{!details.length&&n(values.overtime_hours)>0&&<Button type="button" variant="ghost" onClick={()=>{updateDetails([]);setLegacyConfirmed(true);}}>إلغاء الساعات القديمة</Button>}</div>
        <div className="payroll-preview"><span>قيمة العمل الإضافي</span><strong>{money(n(values.overtime_hours)*n(values.overtime_rate))}</strong></div>
        {changedLegacy&&<label style={{display:"flex",gap:8,alignItems:"center"}}><input type="checkbox" checked={legacyConfirmed} onChange={e=>setLegacyConfirmed(e.target.checked)}/> أؤكد تعديل الإجمالي من {legacyHours} إلى {n(values.overtime_hours)} ساعة.</label>}
      </div></div>
      <Field label="الخصومات"><Input type="number" min="0" step="0.01" value={values.deductions} onChange={(event) => setValues({ ...values, deductions: event.target.value })}/></Field>
      <Field label="سبب الخصم"><TextArea value={values.deduction_reason || ""} onChange={(event) => setValues({ ...values, deduction_reason: event.target.value })}/></Field>
      <PermissionGuard allow={permissions.payroll_bonus_manage}><Field label="المكافآت"><Input type="number" min="0" step="0.01" value={values.bonuses} onChange={(event) => setValues({ ...values, bonuses: event.target.value })}/></Field></PermissionGuard>
      <PermissionGuard allow={permissions.payroll_bonus_manage}><Field label="سبب المكافأة"><TextArea value={values.bonus_reason || ""} onChange={(event) => setValues({ ...values, bonus_reason: event.target.value })}/></Field></PermissionGuard>
      <Field label="قسط استرداد سلفة راتب"><Input type="number" min="0" step="0.01" value={values.advances} onChange={(event) => setValues({ ...values, advances: event.target.value })}/></Field>
      <Field label="تفاصيل السلفة"><TextArea value={values.advance_reason || ""} onChange={(event) => setValues({ ...values, advance_reason: event.target.value })}/></Field>
      <Field label="ملاحظات" wide><TextArea value={values.notes || ""} onChange={(event) => setValues({ ...values, notes: event.target.value })}/></Field>
    </div>
    <div className="payroll-preview"><span>صافي الراتب المتوقع — المعادلة الحالية</span><strong>{money(preview)}</strong></div>
    <PayrollModalError error={error}/>
    <div className="v22-actions modal-actions"><Button type="button" variant="ghost" disabled={busy} onClick={onClose}>إلغاء</Button><Button disabled={busy||Boolean(existingPayroll)}>{busy ? "جاري الحفظ..." : "حفظ المراجعة"}</Button></div>
  </form></div>;
}

function PayrollDetails({ row, snapshot, loading, permissions, canEdit, busy, error, onEdit, onApprove, onReject, onPaid, onClose }) {
  if (!row) return null;
  const sources = snapshot?.sources || {};
  const gross = n(row.base_salary) + n(row.housing_allowance) + n(row.transport_allowance) + n(row.other_allowance) + n(row.overtime_amount) + n(row.bonuses);
  const ready = Boolean(snapshot?.review_ready);
  const blockers = snapshot?.blockers || [];
  const footer = <div className="v22-actions">
    {canEdit && ["draft", "rejected"].includes(row.status) && <Button variant="ghost" onClick={onEdit}><Pencil size={14}/> تعديل المراجعة</Button>}
    <PermissionGuard allow={["draft", "rejected"].includes(row.status) && permissions.payroll_approve}><Button variant="danger" onClick={onReject}>رفض</Button></PermissionGuard>
    <PermissionGuard allow={["draft", "rejected"].includes(row.status) && permissions.payroll_approve}><Button disabled={busy || loading || !ready} onClick={onApprove}><BadgeCheck size={14}/> اعتماد بعد المراجعة</Button></PermissionGuard>
    <PermissionGuard allow={row.status === "approved" && permissions.payroll_mark_paid}><Button onClick={onPaid}><Banknote size={14}/> تسجيل الصرف</Button></PermissionGuard>
  </div>;
  return <DetailsDrawer open title={`تفاصيل راتب ${row.employee_name || "الموظف"}`} description={`${row.payroll_month?.slice(0, 7)} · ${STATUS[row.status]}`} onClose={onClose} footer={footer}>
    <PayrollModalError error={error}/>
    {loading && <HelpText title="تحميل المراجعة">جاري التحقق من مصادر الأرقام وجاهزية الاعتماد…</HelpText>}
    {!loading && blockers.length > 0 && <HelpText title="لا يمكن الاعتماد بعد" tone="warning"><ul>{blockers.map((blocker) => <li key={blocker}>{blocker}</li>)}</ul></HelpText>}
    {!loading && ready && <HelpText title="جاهز للاعتماد" tone="success">اكتملت أيام العمل والحضور والأسباب المطلوبة، وسيعيد الخادم التحقق عند الاعتماد.</HelpText>}
    <div className="v22-form-grid">
      <Info label="أيام العمل" value={row.scheduled_work_days ?? "غير مراجع"} source={sources.work_calendar || "تقويم العمل المعتمد"}/>
      <Info label="إجمالي دقائق العمل" value={row.scheduled_minutes ?? "غير مراجع"} source={sources.work_calendar || "تقويم العمل المعتمد"}/>
      <Info label="أيام الحضور" value={row.attended_days ?? "غير مسجل"} source={sources.attendance || "مصدر الحضور المطلوب"}/>
      <Info label="أيام الغياب" value={row.absence_days ?? "غير مسجل"} source={sources.attendance || "مصدر الحضور المطلوب"}/>
      <Info label="الراتب الأساسي" value={money(row.base_salary)} source={sources.salary_snapshot || "نسخة بيانات الموظف"}/>
      <Info label="بدل السكن" value={money(row.housing_allowance)} source={sources.salary_snapshot || "نسخة بيانات الموظف"}/>
      <Info label="بدل النقل" value={money(row.transport_allowance)} source={sources.salary_snapshot || "نسخة بيانات الموظف"}/>
      <Info label="بدلات أخرى" value={money(row.other_allowance)} source={sources.salary_snapshot || "نسخة بيانات الموظف"}/>
      {(row.overtime_details||[]).length>0&&<Info label="أيام الإضافي" value={row.overtime_details.map(d=>d.date+" · "+d.hours+" ساعة").join(" | ")}/>}
      <Info label="العمل الإضافي" value={`${n(row.overtime_hours)} ساعة × ${money(row.overtime_rate)} = ${money(row.overtime_amount)}`} source={sources.review_inputs || "إدخال المراجع"}/>
      <Info label="المكافآت" value={money(row.bonuses)} source={sources.review_inputs || "إدخال المراجع"}/>
      <Info label="إجمالي الراتب" value={money(gross)} source={sources.formula || "المعادلة الحالية"}/>
      <Info label="الخصومات" value={money(row.deductions)} source={sources.review_inputs || "إدخال المراجع"}/>
      <Info label="السلفة/القسط" value={money(row.advances)} source={sources.review_inputs || "إدخال المراجع"}/>
      <Info label="صافي الراتب" value={money(row.net_salary)} source={sources.formula || "المعادلة الحالية"}/>
    </div>
    <Panel><strong>الأسباب والتفاصيل</strong><p>سبب الخصم: {row.deduction_reason || (n(row.deductions) ? "غير مسجل" : "لا يوجد")}</p><p>تفاصيل السلفة: {row.advance_reason || (n(row.advances) ? "غير مسجلة" : "لا يوجد")}</p><p>سبب المكافأة: {row.bonus_reason || (n(row.bonuses) ? "غير مسجل" : "لا يوجد")}</p></Panel>
    {row.rejection_reason && <Panel><strong>سبب الرفض السابق</strong><p>{row.rejection_reason}</p></Panel>}
    {row.notes && <Panel><strong>ملاحظات</strong><p>{row.notes}</p></Panel>}
    <Panel><strong>سجل المراجعة غير القابل للإخفاء</strong><p>إنشاء المسودة: {row.created_at || "غير مسجل"} · بواسطة {row.created_by || "النظام"}</p><p>آخر مراجعة: {row.review_updated_at || "لم تراجع"} · بواسطة {row.review_updated_by || "—"}</p><p>مراجعة الحضور: {row.attendance_reviewed_at || "لم تراجع"} · بواسطة {row.attendance_reviewed_by || "—"}</p><p>الاعتماد: {row.approved_at || "لم يعتمد"} · الصرف: {row.paid_at || "لم يصرف"}</p></Panel>
  </DetailsDrawer>;
}

