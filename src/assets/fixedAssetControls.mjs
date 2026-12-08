export const validDecisionReason=value=>typeof value==="string"&&value.replace(/\s/g,"").length>=10&&value.trim().length<=2000;
export const validActualCost=value=>value!==null&&value!==undefined&&/^[0-9]+(\.[0-9]{1,2})?$/.test(String(value).trim())&&Number(value)<10000000000000000;
export function fixedAssetError(e){const s=String(e?.message||e);const pairs=[
["Allocation exceeds document","المبلغ يتجاوز المتاح للتخصيص أو تاريخ السند أسبق من الفاتورة."],
["Supplier invoice reference already","رقم فاتورة المورد مسجل بالفعل؛ لا تعِد إثباته."],
["Credit party, positive amount","اختر طرفًا نشطًا ومبلغًا موجبًا وتاريخ استحقاق صحيحًا."],
["Posted settlement for the same","اختر سند تسوية مرحلًا لنفس الطرف وغير مستخدم في عملية شراء مباشرة."],
["Decision reason requires","اكتب سببًا واضحًا لا يقل عن 10 أحرف أو أرقام دون احتساب المسافات."],
["Actual maintenance cost must be entered","أدخل تكلفة الصيانة الفعلية بنفسك، أو صفرًا إن لم توجد تكلفة."],
["Actual maintenance cost","أدخل تكلفة فعلية غير سالبة بمنزلتين عشريتين على الأكثر."],
["Cancelled depreciation command","هذا الاحتساب ملغى؛ أعد المعاينة ثم احفظ مسودة جديدة."],
["Existing pending or future estimate revision","يوجد تقدير معلق أو مستقبلي بالفعل؛ راجع سجل تغيير التقديرات أسفل الشاشة."],
["Cancel pending or future estimate before disposal","ألغِ التقدير المعلق أو المستقبلي من سجل تغيير التقديرات قبل استبعاد الأصل."],
["Existing depreciation run","يوجد احتساب محفوظ لهذا الشهر؛ افتحه أو ألغِه قبل إنشاء آخر."],
["Lifecycle request is stale","تغيرت بيانات العملية؛ ألغِ الطلب وأعد إعداده."],
["Active recognized asset","يجب اختيار أصل مرسمل نشط وغير مستبعد وتاريخ إثبات صالح."],
["Whole serialized asset","يجب أن يكون الأصل المسلسل متاحًا بالكامل، بلا عهد أو صيانة مفتوحة أو تكلفة صيانة معلقة."],
["Post depreciation through event month","رحّل إهلاك الأصل حتى نهاية شهر العملية أولًا."],
["Value events require an open calendar month end","اختر نهاية شهر محاسبي مفتوح لهذه العملية."],
["Cannot backdate a value event","لا يمكن إثبات العملية قبل فترة لاحقة مرحل إهلاكها."],
["Recoverable amount must be below carrying amount","القيمة القابلة للاسترداد يجب أن تقل عن القيمة الدفترية."],
["Maintenance order must be completed","اختر أمر صيانة مكتملًا ومؤجلًا ماليًا ومطابقًا للمبلغ والتاريخ."],
["Reference already recorded","المرجع مسجل محاسبيًا بالفعل؛ لا تعِد إثباته."],
["Requester cannot review","لا يجوز اعتماد طلبك بنفسك؛ يلزم مستخدم آخر."],
["Approved lifecycle event required","يجب اعتماد الطلب قبل الترحيل."],
["permission required","لا تملك الصلاحية اللازمة."],
["Resolve pending lifecycle","عالج الطلبات المعلقة وتكاليف الصيانة المؤجلة قبل إقفال الفترة."],
["Open accounting date required","التاريخ خارج فترة محاسبية مفتوحة."]
];const m=pairs.find(([k])=>s.includes(k));if(m)return m[1];if(e?.code==="23505")return "يوجد طلب أو مرجع مسجل بالفعل؛ راجع سجل العمليات.";return s}
