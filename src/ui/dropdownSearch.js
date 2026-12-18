export function normalizeDropdownSearch(value){
  return String(value??"").normalize("NFKC").replace(/[\u064b-\u065f\u0670\u0640]/g,"").replace(/[أإآٱ]/g,"ا").replace(/ى/g,"ي").replace(/ة/g,"ه").replace(/[٠-٩]/g,c=>String(c.charCodeAt(0)-1632)).replace(/[۰-۹]/g,c=>String(c.charCodeAt(0)-1776)).toLowerCase().trim();
}
export function filterDropdownOptions(options,query){
  const words=normalizeDropdownSearch(query).split(/\s+/).filter(Boolean);
  return options.filter(o=>{const hay=normalizeDropdownSearch([o.label,o.searchText,o.code].filter(Boolean).join(" "));const code=normalizeDropdownSearch(o.code).replace(/\./g,"");return words.every(w=>hay.includes(w)||(code&&/^\d+$/.test(w)&&code.includes(w)));});
}
export function expenseAccountOptions(accounts=[]){
  return [...accounts].sort((a,b)=>String(a.account_code).localeCompare(String(b.account_code),"en",{numeric:true})).map(a=>({value:a.id,code:a.account_code,label:a.name_ar||a.name_en||a.account_code,searchText:a.name_en||""}));
}
