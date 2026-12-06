# UAT environment acceptance and release gates

This checklist applies only to the isolated UAT database and staging branch. Do not apply UAT-specific connection settings to production. Production changes require owner approval.

## Completed checks
- Separate staging Git branch and UAT deployment; connection guard restricts the UAT client to the intended test database.
- Additive purchase request timestamp columns and non-null profile permissions.
- Administrative hierarchy trigger and profile-scope policy; profile deletion through the protected RPC rather than direct table DELETE.
- Supplier invoice approval role guard and retry handling (exclude cancelled/reversed/rejected invoices).
- Missing/blank asset confirmation secret rejected by assignment and return preview/confirmation functions.
- Read-only inventory movement/balance, posted journal balance, and source-link checks performed against UAT.

## Before resetting UAT
- Verify UAT project identity and production exclusion again.
- Create an encrypted, off-repository backup of schema, data, auth, storage objects, and separately record Edge Function/configuration requirements. Verify restore in an isolated environment. Database dumps alone do not restore object bytes or all project configuration.
- Do not copy production business data into UAT.
- Inventory FK relationships, protected audit and journal records, and reference data before any cleanup.
- Preserve an independently verified administrative recovery path. No credentials in this public repository.
- Record the exact applied migration definitions and reconcile migration history with source control before release.

## Acceptance tests (not yet complete)
- Owner, manager, accountant and production roles: allowed and denied actions; protected profile operations and inactive accounts.
- Purchase request -> PO -> receipt -> invoice -> settlement; compare quantities, stock value, GRNI, accounts payable, and balanced journals.
- Retry and cancellation cases; no duplicate source journal or approval; no accidental reversal of consumed stock.
- Price correction and invoice reversal on synthetic records only. Do not copy or invoke production-record-specific reconciliation routines. A legacy reversal routine that writes a generated column must be redesigned before use.
- Customer receipts and advances, employee cash custody, expenses, inventory transfers/issues, project costing, payroll, reporting and close.
- Asset assignment/return with valid and invalid confirmation tokens.
- Security advisor findings reviewed individually; do not remove intended public bearer-link endpoints indiscriminately.
- Existing legacy UAT invoices must not be used as evidence of current end-to-end posting correctness. Verify a new synthetic purchase cycle.
- Stable UAT URL, Git integration, real browser sign-in, and database isolation verification.
- GitHub quality gate, Vercel build, and tested rollback/recovery before production promotion. Never merge the UAT-only backend guard into production without adapting configuration explicitly.

## Deferred product requirement
After the baseline acceptance criteria are met, design a protected Super User (SU) capability for comprehensive administration, with explicit authorization, audit logging, recovery controls, and safeguards against deleting or altering the protected account. Financial corrections must retain accounting integrity; no unrestricted destructive access or silent history changes. Test in UAT and obtain owner approval before production rollout.
