import React, { useCallback, useEffect, useMemo, useState } from "react";
import { AlertTriangle, CheckCircle2, Filter, RefreshCw, RotateCcw, Send, ShieldCheck, Wallet, XCircle } from "lucide-react";
import { supabase } from "../supabaseClient";
import { Button, ConfirmDialog, EmptyState, ErrorState, Field, Input, money, Panel, Select, StatCard, SuccessState, TextArea } from "./shared";
import "./projectActualCost.css";
import { summarizeProjectMaterials } from "./projectMaterialConsumption.js";
import {PayrollPeriodCost} from "../operational/PayrollPeriodCost";

const STATUS_LABELS = { draft:"مسودة", submitted:"مرسلة", approved:"معتمدة", rejected:"مرفوضة", reversed:"معكوسة" };
const CATEGORY_LABELS = { material:"مواد", labor:"عمالة", transport:"نقل", subcontract:"مقاول باطن", rental:"إيجار", asset_consumption:"استهلاك أصول", petty_cash:"مصروفات نثرية", employee_cash_custody:"عهدة نقدية", purchase_invoice:"فاتورة مشتريات", manual_adjustment:"تسوية يدوية", other:"أخرى" };
const SOURCE_LABELS = { approved_expense:"مصروف مشروع", payroll_period_allocation:"تحميل راتب حسب الفترة", purchase_invoice_line:"فاتورة مشتريات", purchase_invoice_allocation:"توزيع فاتورة مشتريات", approved_expense_allocation:"توزيع مصروف عام", warehouse_issue_line:"صرف مخزن", asset_consumption_line:"استهلاك أصل", factory_labor_allocation:"عمالة مصنع", employee_cash_custody_settlement_line:"تسوية عهدة موظف", petty_cash_settlement_line:"تسوية مصروفات نثرية", manual_adjustment:"تسوية يدوية", legacy_project_cost:"تكلفة قديمة" };
const REFERENCE_PREFIX_LABELS = {
  approved_expense: "مصروف مشروع",
  expense: "مصروف عام",
  payroll_period_allocation: "تحميل راتب حسب الفترة",
  purchase_invoice: "فاتورة مشتريات",
  warehouse_issue_line: "صرف مخزن",
  asset_consumption_line: "استهلاك أصل",
  daily_labor: "عمالة يومية",
};

function percent(value) { return value == null ? "—" : `${Number(value || 0).toFixed(1)}%`; }
function toneForRemaining(value) { return Number(value) < 0 ? "negative" : "positive"; }
function sourceReferenceLabel(reference) {
  const raw = String(reference || "").trim();
  if (!raw) return "";
  const prefix = raw.split(":", 1)[0];
  return REFERENCE_PREFIX_LABELS[prefix] || raw;
}

const quantityLabel = value => value == null ? "—" : Number(value).toLocaleString("en-US",{maximumFractionDigits:6});
const historicalUnitCost = value => value == null ? "—" : Number(value).toLocaleString("en-US",{minimumFractionDigits:2,maximumFractionDigits:4});

function MaterialMovementDetails({ detail }) {
  if (!detail) return <small>تفاصيل حركة المخزون غير متاحة</small>;
  const {movement:m,returns,issued,returned,net,approvedCost,mismatch} = detail;
  return <details className="material-movement-details">
    <summary>{m.item_name} · {quantityLabel(issued)} {m.unit} · {m.movement_number}</summary>
    <dl>
      <dt>المخزن</dt><dd>{m.warehouse_name}</dd>
      <dt>الكمية المصروفة</dt><dd>{quantityLabel(issued)} {m.unit}</dd>
      <dt>تكلفة الوحدة وقت الصرف</dt><dd>{historicalUnitCost(m.unit_cost)} ج.م</dd>
      <dt>قيمة الصرف الأصلية</dt><dd>{money(-Number(m.value_delta))}</dd>
      <dt>الكمية المرتجعة / المعكوسة</dt><dd>{quantityLabel(returned)} {m.unit}</dd>
      <dt>صافي الاستهلاك</dt><dd>{quantityLabel(net)} {m.unit}</dd>
      <dt>صافي تكلفة المشروع المعتمدة</dt><dd>{money(approvedCost)}</dd>
    </dl>
    {returns.map(r=><small key={r.id}>عكس صرف: {r.movement_number} · {quantityLabel(r.quantity_delta)} {m.unit} · {money(r.value_delta)} · {String(r.posted_at||"").slice(0,10)} {r.reason&&" — "+r.reason}</small>)}
    {mismatch&&<small className="actual-cost-material-warning">تحتاج مطابقة حالة قيد التكلفة مع حركة المخزون.</small>}
  </details>;
}

function MaterialConsumptionPanel({ movements, report }) {
  if (!Array.isArray(movements)) return <Panel><h3>استهلاك الخامات</h3><p>تفاصيل المخزون غير متاحة من الخادم الحالي.</p></Panel>;
  const {items,unmatchedCosts,unmatchedReturns}=report;
  const total=items.reduce((sum,item)=>sum+item.approvedCost,0);
  return <Panel>
    <div className="actual-cost-summary-head"><div><h3>ملخص استهلاك الخامات</h3><p>أذون الصرف المباشر للمشروع فقط. المرتجع هنا هو عكس الصرف المسجل فعليًا في المخزن.</p></div><strong>{money(total)}</strong></div>
    {!items.length ? <EmptyState title="لا توجد حركات صرف خامات مرتبطة بالمشروع"/> : <div className="actual-cost-table-wrap"><table className="actual-cost-table material-consumption-table"><thead><tr><th>الصنف</th><th>الوحدة</th><th>المصروف</th><th>المرتجع / المعكوس</th><th>صافي الكمية</th><th>صافي قيمة الحركات</th><th>صافي التكلفة المعتمدة</th></tr></thead><tbody>
      {items.map(item=><tr key={item.key}><td><strong>{item.item_name}</strong>{item.sku&&<small>{item.sku}</small>}{item.mismatch&&<small className="actual-cost-material-warning">تحتاج مراجعة</small>}</td><td>{item.unit||"—"}</td><td>{quantityLabel(item.issued)}</td><td>{quantityLabel(item.returned)}</td><td>{quantityLabel(item.net)}</td><td>{money(item.stockValue)}</td><td>{money(item.approvedCost)}</td></tr>)}
    </tbody><tfoot><tr><th colSpan={5}>الإجمالي (ج.م)</th><th>{money(items.reduce((sum,item)=>sum+item.stockValue,0))}</th><th>{money(total)}</th></tr></tfoot></table></div>}
    {(unmatchedCosts.length>0||unmatchedReturns.length>0)&&<p className="actual-cost-material-warning">تنبيه: توجد {unmatchedCosts.length} قيود صرف دون حركة مرتبطة و{unmatchedReturns.length} حركات عكس دون أصل مطابق. لا تشملها الإجماليات أعلاه.</p>}
    <p className="material-consumption-note">قيمة الحركات من سجل المخزون التاريخي؛ التكلفة المعتمدة تشمل قيود تعديل تكلفة الصرف المرتبطة والمعتمدة، وقد تختلف عنها بعد التسويات.</p>
  </Panel>;
}

export function ProjectActualCostTab({ project, profile }) {
  const [snapshot, setSnapshot] = useState(null);
  const [variance, setVariance] = useState(null);
  const [statusFilter, setStatusFilter] = useState("all");
  const [categoryFilter, setCategoryFilter] = useState("all");
  const [loading, setLoading] = useState(true);
  const [busyId, setBusyId] = useState("");
  const [error, setError] = useState("");
  const [success, setSuccess] = useState("");
  const [pendingAction, setPendingAction] = useState(null);
  const [actionReason, setActionReason] = useState("");

  const load = useCallback(async () => {
    setLoading(true); setError("");
    const [costResult, varianceResult] = await Promise.all([
      supabase.rpc("get_project_actual_cost_snapshot", { target_project: project.id }),
      supabase.rpc("get_project_cost_variance_snapshot_canonical", { target_project: project.id }),
    ]);
    if (costResult.error || varianceResult.error) {
      setError(costResult.error?.message || varianceResult.error?.message || "تعذر تحميل التكلفة الفعلية.");
    } else {
      setSnapshot(costResult.data || { entries:[], approved_total:0, submitted_total:0, by_category:{} });
      setVariance(varianceResult.data || null);
    }
    setLoading(false);
  }, [project.id]);

  useEffect(() => { load(); }, [load]);

  const entries = useMemo(() => {
    const rows = Array.isArray(snapshot?.entries) ? snapshot.entries : [];
    return rows.filter((row) => (statusFilter === "all" || row.status === statusFilter) && (categoryFilter === "all" || row.cost_category === categoryFilter));
  }, [snapshot, statusFilter, categoryFilter]);

  const materialReport = useMemo(() => summarizeProjectMaterials(snapshot?.material_movements,snapshot?.entries),[snapshot]);

  async function runAction(name, row, reason) {
    setBusyId(row.id); setError(""); setSuccess("");
    const args = name === "submit_project_actual_cost" || name === "approve_project_actual_cost"
      ? { target_id: row.id }
      : { target_id: row.id, reason };
    const result = await supabase.rpc(name, args);
    if (result.error) setError(result.error.message);
    else { setSuccess("تم تحديث حالة التكلفة بنجاح."); await load(); }
    setBusyId("");
  }

  function askAndRun(name, row, promptText) {
    setActionReason("");
    setPendingAction({ name, row, title: promptText });
  }
  async function confirmAction() {
    if (!pendingAction || !actionReason.trim()) return;
    await runAction(pendingAction.name, pendingAction.row, actionReason.trim());
    setPendingAction(null); setActionReason("");
  }

  if (loading) return <Panel className="actual-cost-loading"><RefreshCw className="spin" size={22}/> جارِ تحميل التكلفة الفعلية...</Panel>;
  if (!snapshot || !variance) return <Panel><ShieldCheck size={28}/><h3>التكلفة الفعلية غير متاحة</h3><ErrorState error={error || "لا تملك صلاحية عرض ماليات هذا المشروع."}/></Panel>;

  const canApprove = ["owner","manager"].includes(profile?.role);
  const isOwner = profile?.role === "owner";

  return <div className="actual-cost-workspace">
    <ErrorState error={error}/><SuccessState message={success}/>
    {["owner","manager","accountant"].includes(profile?.role)&&<PayrollPeriodCost projectId={project.id} onRefresh={load}/> }

    <div className="actual-cost-kpis">
      <StatCard label="الميزانية المعتمدة" value={money(variance.estimated_cost)}/>
      <StatCard label="التكلفة المعتمدة" value={money(variance.actual_cost)} tone={Number(variance.variance) > 0 ? "negative" : "normal"}/>
      <StatCard label="المتبقي" value={money(variance.remaining_budget)} tone={toneForRemaining(variance.remaining_budget)}/>
      <StatCard label="الانحراف" value={`${money(variance.variance)} · ${percent(variance.variance_percentage)}`} tone={Number(variance.variance) > 0 ? "negative" : "positive"}/>
      <StatCard label="الربح الإجمالي" value={money(variance.gross_profit)} tone={Number(variance.gross_profit) >= 0 ? "positive" : "negative"}/>
      <StatCard label="الهامش" value={percent(variance.gross_margin_percentage)} tone={Number(variance.gross_margin_percentage) >= 0 ? "positive" : "negative"}/>
      <StatCard label="التكلفة المتوقعة عند الإكمال" value={money(variance.forecast_final_cost)} tone={Number(variance.forecast_final_cost) > Number(variance.estimated_cost) ? "negative" : "normal"}/>
      <StatCard label="الربح المتوقع" value={money(variance.forecast_profit)} tone={Number(variance.forecast_profit) >= 0 ? "positive" : "negative"}/>
    </div>

    <Panel className="actual-cost-summary-card">
      <div className="actual-cost-summary-head"><div><h3>حالة التكلفة</h3><p>المعتمد فقط يدخل في تكلفة المشروع، أما المرسل فينتظر الاعتماد.</p></div><Button variant="ghost" onClick={load}><RefreshCw size={15}/> تحديث</Button></div>
      <div className="actual-cost-summary-row"><span><CheckCircle2 size={17}/> معتمد: <b>{money(snapshot.approved_total)}</b></span><span><AlertTriangle size={17}/> بانتظار الاعتماد: <b>{money(snapshot.submitted_total)}</b></span></div>
    </Panel>

    <MaterialConsumptionPanel movements={snapshot.material_movements} report={materialReport}/>

    <Panel>
      <div className="actual-cost-toolbar">
        <div><h3>قيود التكلفة الفعلية</h3><p>كل قيد مرتبط بمصدر فريد لمنع التكرار.</p></div>
        <div className="actual-cost-filters"><Filter size={16}/><Select value={statusFilter} onChange={(e)=>setStatusFilter(e.target.value)}><option value="all">كل الحالات</option>{Object.entries(STATUS_LABELS).map(([key,label])=><option key={key} value={key}>{label}</option>)}</Select><Select value={categoryFilter} onChange={(e)=>setCategoryFilter(e.target.value)}><option value="all">كل التصنيفات</option>{Object.entries(CATEGORY_LABELS).map(([key,label])=><option key={key} value={key}>{label}</option>)}</Select></div>
      </div>

      {entries.length === 0 ? <EmptyState title="لا توجد قيود مطابقة" description="ستظهر هنا التكاليف القادمة من المشتريات والمخزن والعمالة والعهد بعد اعتماد مصادرها."/> : <div className="actual-cost-table-wrap"><table className="actual-cost-table"><thead><tr><th>التاريخ</th><th>البيان</th><th>المصدر</th><th>التصنيف</th><th>القيمة</th><th>الحالة</th><th>الإجراءات</th></tr></thead><tbody>{entries.map((row)=><tr key={row.id}><td>{row.cost_date}</td><td><strong>{row.description}</strong>{row.source_reference_key && <small title={`المرجع الداخلي: ${row.source_reference_key}`}>{sourceReferenceLabel(row.source_reference_key)}</small>}{row.source_type === "warehouse_issue_line" && <MaterialMovementDetails detail={materialReport.details.get(row.id)}/>}</td><td>{SOURCE_LABELS[row.source_type] || row.source_type}</td><td>{CATEGORY_LABELS[row.cost_category] || row.cost_category}</td><td>{money(row.amount)}</td><td><span className={`actual-cost-status ${row.status}`}>{STATUS_LABELS[row.status] || row.status}</span>{row.rejection_reason && <small className="actual-cost-reason">{row.rejection_reason}</small>}{row.reversal_reason && <small className="actual-cost-reason">{row.reversal_reason}</small>}</td><td><div className="actual-cost-actions">{row.status === "draft" && <Button disabled={busyId===row.id} onClick={()=>runAction("submit_project_actual_cost",row)}><Send size={14}/> إرسال</Button>}{row.status === "submitted" && canApprove && <><Button disabled={busyId===row.id} onClick={()=>runAction("approve_project_actual_cost",row)}><CheckCircle2 size={14}/> اعتماد</Button><Button variant="danger" disabled={busyId===row.id} onClick={()=>askAndRun("reject_project_actual_cost",row,"اكتب سبب رفض التكلفة") }><XCircle size={14}/> رفض</Button></>}{row.status === "approved" && isOwner && <Button variant="danger" disabled={busyId===row.id} onClick={()=>askAndRun("reverse_project_actual_cost",row,"اكتب سبب عكس التكلفة المعتمدة") }><RotateCcw size={14}/> عكس</Button>}</div></td></tr>)}</tbody></table></div>}
    </Panel>

    <Panel>
      <h3>المقارنة حسب التصنيف</h3>
      <div className="actual-cost-category-grid">{(variance.categories || []).map((row)=><div key={row.cost_category} className={Number(row.variance)>0?"over":"healthy"}><span>{CATEGORY_LABELS[row.cost_category] || row.cost_category}</span><b>{money(row.actual)} / {money(row.budget)}</b><small>الفرق {money(row.variance)} · {percent(row.variance_percentage)}</small></div>)}</div>
    </Panel>

    <div className="actual-cost-contract-note"><Wallet size={18}/><span>العهدة النقدية وتسليم الأدوات لا يُسجلان كمصروف تلقائيًا؛ الذي يدخل التكلفة هو سطر التسوية أو الاستهلاك المعتمد فقط.</span></div>
    <ConfirmDialog open={Boolean(pendingAction)} title={pendingAction?.title||"تأكيد الإجراء"} description="سيبقى السبب والقرار محفوظين في سجل التدقيق." confirmLabel="تأكيد" danger busy={Boolean(busyId)} reasonRequired reason={actionReason} onReasonChange={setActionReason} onConfirm={confirmAction} onCancel={()=>{setPendingAction(null);setActionReason("")}}/>
  </div>;
}
