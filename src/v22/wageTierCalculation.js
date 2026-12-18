export const initialTiers=()=>[{from:"08:00",to:"17:00",from_day:0,to_day:0,break_minutes:60,rate:0}];
const time=/^([01][0-9]|2[0-3]):[0-5][0-9]$/;
const minutes=s=>Number(s.slice(0,2))*60+Number(s.slice(3));
export function calculateWageTiers(tiers){
 const invalid=error=>({error,totalHours:0,totalAmount:0,periods:[]});
 if(!Array.isArray(tiers)||tiers.length<1||tiers.length>24)return invalid("أضف من فترة إلى 24 فترة.");
 let first=0,prev=-1,total=0,cents=0;const periods=[];
 for(let i=0;i<tiers.length;i++){
 const p=tiers[i];if(!time.test(p.from)||!time.test(p.to)||!["0","1"].includes(String(p.from_day))||!["0","1"].includes(String(p.to_day))||!/^\d{1,4}$/.test(String(p.break_minutes))||!/^\d{1,9}(\.\d{1,2})?$/.test(String(p.rate)))return invalid("راجع توقيت وراحة وسعر الفترة "+(i+1));
 const f=minutes(p.from)+1440*Number(p.from_day),t=minutes(p.to)+1440*Number(p.to_day),rest=Number(p.break_minutes),rate=Number(p.rate);
 if(i===0){first=f;if(f>=1440)return invalid("يجب أن تبدأ أول فترة في يوم العمل.");}
 if(f<prev||t<=f||t-first>1440||rest>=t-f)return invalid("تداخل أو مدة أو راحة غير صالحة في الفترة "+(i+1));
 const worked=t-f-rest,rateCents=Math.round(rate*100),amountCents=Math.floor((worked*rateCents+30)/60);total+=worked;cents+=amountCents;prev=t;
 periods.push({...p,hours:worked/60,amount:amountCents/100});
 }
 return {error:"",totalHours:Math.round(total*100/60)/100,totalAmount:cents/100,periods};
}
