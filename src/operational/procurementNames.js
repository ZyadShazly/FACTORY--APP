const clean=value=>String(value??"").trim().replace(/\s+/g," ");
const fit=value=>Array.from(clean(value)).slice(0,200).join("");
function shortItems(items){
 const names=(items||[]).map(item=>clean(item?.description||item?.name)).filter(Boolean);
 if(!names.length)return "";
 const first=Array.from(names[0]).slice(0,80).join("");
 return names.length===1?first:first+" (عدد البنود: "+names.length+")";
}
export function purchaseRequestName({projectName,items}={}){
 return fit(["طلب شراء",clean(projectName)||"مخزون عام",shortItems(items)].filter(Boolean).join(" – "));
}
export function quickPurchaseName({projectName,supplierName,items}={}){
 return fit(["توريد خامات",clean(projectName),shortItems(items),clean(supplierName)].filter(Boolean).join(" – "));
}
export function purchaseOrderName({requestName,projectName,supplierName,items}={}){
 const inherited=clean(requestName);
 return inherited?fit(inherited):quickPurchaseName({projectName,supplierName,items});
}
export function effectiveProcurementName(manual,automatic){
 return fit(clean(manual)||automatic);
}
