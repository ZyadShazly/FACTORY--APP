// get_fixed_asset_foundation exposes asset accounts plus one designated expense.
// Fail closed if a future server exposes more than one expense without a mapping.
export function depreciationAccounts(accounts) {
  const eligible = accounts.filter(a => !a.contra && a.code?.startsWith("6."));
  return eligible.length === 1 ? eligible : [];
}
