// Read-only project material reporting from posted stock movements and approved cost rows.
const numeric = value => Number(value ?? 0);
const cents = value => Math.round(numeric(value) * 100);
export function summarizeProjectMaterials(movements, entries) {
  const rows = Array.isArray(movements) ? movements.filter(m => ['project_issue','project_issue_reversal'].includes(m.movement_type)) : [];
  const costs = Array.isArray(entries) ? entries : [];
  const byId = new Map(costs.map(c => [c.id,c]));
  const bySource = new Map(costs.filter(c => c.source_type === 'warehouse_issue_line').map(c => [c.source_id,c]));
  const returnsByIssue = new Map();
  for (const m of rows.filter(m=>m.movement_type==='project_issue_reversal')) {
    const list = returnsByIssue.get(m.reversed_movement_id) || [];
    list.push(m); returnsByIssue.set(m.reversed_movement_id,list);
  }
  const adjustments = new Map();
  for (const c of costs.filter(c=>c.source_type==='manual_adjustment' && c.status==='approved')) {
    const id=c.metadata?.inventory_issue_movement_id;
    if(id) adjustments.set(id,(adjustments.get(id)||0)+cents(c.amount));
  }
  const groups = new Map(), details = new Map(), matched = new Set(), issueIds = new Set();
  for (const m of rows.filter(m=>m.movement_type==='project_issue')) {
    issueIds.add(m.id);
    const cost = byId.get(m.actual_cost_entry_id) || bySource.get(m.id);
    const returns = returnsByIssue.get(m.id)||[];
    const issued = -numeric(m.quantity_delta);
    const returned = returns.reduce((a,r)=>a+numeric(r.quantity_delta),0);
    const issueValue = -cents(m.value_delta);
    const returnValue = returns.reduce((a,r)=>a+cents(r.value_delta),0);
    const approved = (cost?.status==='approved'?cents(cost.amount):0)+(adjustments.get(m.id)||0);
    const mismatch = !cost || (returned >= issued && approved !== 0) || (returned < issued && cost.status !== 'approved');
    const key = JSON.stringify([m.inventory_item_id,m.unit]);
    const g = groups.get(key)||{key,item_name:m.item_name,sku:m.sku,unit:m.unit,issued:0,returned:0,net:0,stockValue:0,approvedCost:0,mismatch:false};
    g.issued+=issued; g.returned+=returned; g.net+=issued-returned; g.stockValue+=issueValue-returnValue; g.approvedCost+=approved; g.mismatch ||= mismatch;
    groups.set(key,g);
    if(cost) {matched.add(cost.id); details.set(cost.id,{movement:m,returns,issued,returned,net:issued-returned,approvedCost:approved/100,mismatch});}
  }
  // Never silently present incomplete historical data as a fully reconciled report.
  const unmatchedCosts = costs.filter(c=>c.source_type==='warehouse_issue_line'&&!matched.has(c.id));
  const unmatchedReturns = rows.filter(m=>m.movement_type==='project_issue_reversal'&&!issueIds.has(m.reversed_movement_id));
  return {items:[...groups.values()].map(g=>({...g,stockValue:g.stockValue/100,approvedCost:g.approvedCost/100})).sort((a,b)=>String(a.item_name).localeCompare(String(b.item_name),'ar')),details,unmatchedCosts,unmatchedReturns};
}
