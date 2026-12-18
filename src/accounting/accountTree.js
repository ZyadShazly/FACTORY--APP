import { accountMatchesLookup } from "./accountCodes.js";

export function buildVisibleRows(accounts, expanded, query, accountType) {
  const treeAccounts = accounts.flatMap((row) => {
    const partnerRows = (row.partner_subaccounts || []).map((partner, index) => ({
      ...partner,
      id: `partner:${row.id}:${partner.partner_id || "unassigned"}`,
      parent_id: row.id,
      account_code: "",
      account_type: row.account_type,
      normal_balance: row.normal_balance,
      is_active: !partner.is_archived,
      is_posting: false,
      is_partner_subaccount: true,
      child_count: 0,
      has_activity: Number(partner.debit || 0) !== 0 || Number(partner.credit || 0) !== 0,
      partner_sort: index,
    }));
    return [row, ...partnerRows];
  });
  const byId = new Map(treeAccounts.map((row) => [row.id, row]));
  const children = new Map();

  for (const row of treeAccounts) {
    const key = row.parent_id || "__root__";
    if (!children.has(key)) children.set(key, []);
    children.get(key).push(row);
  }

  for (const rows of children.values()) {
    rows.sort((a, b) => {
      if (Boolean(a.is_partner_subaccount) !== Boolean(b.is_partner_subaccount)) {
        return a.is_partner_subaccount ? 1 : -1;
      }
      if (a.is_partner_subaccount) return Number(a.partner_sort || 0) - Number(b.partner_sort || 0);
      return String(a.account_code).localeCompare(String(b.account_code), "en", { numeric: true });
    });
  }

  const normalized = query.trim().toLowerCase();
  const filtering = Boolean(normalized || accountType);
  const included = new Set();

  if (filtering) {
    for (const row of treeAccounts) {
      const matchesText = !normalized || accountMatchesLookup(row, normalized);
      const matchesType = !accountType || row.account_type === accountType;
      if (!matchesText || !matchesType) continue;
      // Searching a control account must retain its analytical children.
      const includeDescendants = (parent) => {
        for (const child of children.get(parent.id) || []) {
          if (!accountType || child.account_type === accountType) included.add(child.id);
          includeDescendants(child);
        }
      };
      if (normalized && !row.is_partner_subaccount) includeDescendants(row);
      let current = row;
      while (current) {
        included.add(current.id);
        current = current.parent_id ? byId.get(current.parent_id) : null;
      }
    }
  }

  const output = [];
  const visit = (row, level) => {
    if (filtering && !included.has(row.id)) return;
    output.push({ ...row, ui_level: level });
    const shouldOpen = filtering || expanded.has(row.id);
    if (!shouldOpen) return;
    for (const child of children.get(row.id) || []) visit(child, level + 1);
  };

  for (const root of children.get("__root__") || []) visit(root, 1);
  return output;
}

