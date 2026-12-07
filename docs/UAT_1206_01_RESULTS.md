# UAT-1206-01 — acceptance evidence and follow-up requirements
Date: 2026-12-06. Test environment only. This document does not authorize production deployment or database changes.

## Verified synthetic transaction results
All amounts in EGP. Manual UI execution followed by read-only database verification.
| Step | Result | Evidence |
| --- | --- | --- |
| Purchase receipt | 100 raw units at 100; inventory 10,000 | JE-2026-000039 |
| Supplier invoice approval | GRNI cleared; AP 10,000 | JE-2026-000040 |
| Supplier partial settlement | 4,000 paid; AP 6,000 | JE-2026-000041 |
| Protected supplier price correction | Rejected with stock remaining; invoice still 100/unit; no correction row | Verified DB |
| Production material issue | 40 units, 4,000; project actual cost 4,000 | JE-2026-000042 |
| Production completion | 20 accepted, quality approved, 200/unit; WIP cleared; one receipt | JE-2026-000043 |
| First sale | 10 x 350; revenue 3,500, COGS 2,000 | JE-2026-000044, 000045 |
| Customer settlement | 1,500 received; AR 2,000 | JE-2026-000046 |
| Mixed customer receipt | 5,000 received; 2,000 settlement + 3,000 advance; AR zero | JE-2026-000047 |
| Second sale | 5 x 350; revenue 1,750, COGS 1,000 | JE-2026-000048, 000049 |
| Customer advance allocation | 1,750 allocated to second sale; AR zero, advance 1,250; no cash movement | JE-2026-000050 |

## Snapshot after allocation
Raw inventory 60 x 100 = 6,000; finished inventory 5 x 200 = 1,000. Total test inventory 7,000. Supplier payable 6,000; customer receivable zero; customer advance liability 1,250. Test revenue 5,250; COGS 3,000; gross profit 2,250. Project actual cost 4,000, not duplicated by completion/sales. UAT cash ledger balance 1,135 including historical unrelated transactions. No unbalanced posted journals observed. Production completion created one receipt and one journal; no duplicate observed in tested sale/issue records. No claim of concurrency or retry testing from these observations.

## Owner decision: cash overdraft policy
The owner explicitly permits negative cash balances and disbursements exceeding the ledger balance. Keep the existing behavior; do not add insufficient-balance rejection, mandatory balance limits, or automatic funding entries. Report actual balances without hiding negative values. Previous negative UAT cash balance is not a release blocker solely because it is negative. This does not waive journal balance, authorization, audit, or other integrity requirements.

## Open development requirements
- **Cross-device and Apps UI regression testing (owner request, 2026-12-07; OPEN):** Verify the expense and cash custody form layout fixes on desktop, tablet, mobile browsers and any connected Apps that use the shared UAT interface. Cover issue, settlement and cash return, long employee/project/account names, RTL, narrow viewports, dropdown opening/search/keyboard selection, field alignment, notes, action buttons, and absence of horizontal overflow or overlap. Check other modules for unintended styling regressions and confirm transaction posting remains unchanged. Native Apps or separate builds must be tested separately if applicable; do not claim compatibility until verified. UAT only; no production deployment.
- **System-wide actionable error feedback (owner request, 2026-12-07; OPEN):** Replace routine generic failure messages with a clear Arabic explanation of the actual cause whenever known and the next corrective action. Cover financial and operational RPCs, validation, permissions, closed/missing periods, network/timeout failures, and refresh failures. Preserve useful server error codes and safe business-rule details; distinguish rejected operations from saved operations whose verification/refresh failed, explicitly advising against duplicate submission. For unknown failures, explain that the cause is not yet determined, provide a safe reference/correlation ID and appropriate retry/support guidance; do not invent a reason or expose credentials, sensitive data, raw SQL, stack traces or internal implementation details to ordinary users. Retain diagnostic detail in authorized logs. Acceptance: reproduce representative failures in each affected workspace, confirm specific actionable messages and unchanged data on rejection, verify saved-but-refresh-failed behavior and role-based visibility. Do not implement by weakening financial or security controls. UI acceptance (owner clarification): show a prominent, readable, dismissible error notification in the current viewport, above the active dialog/workspace layer, with adequate spacing, contrast, title, cause and action. Do not require closing the current form/dialog or scrolling to the page top to discover an error. Keep the dialog open, preserve entered values, and highlight the relevant field inline where applicable. Critical errors remain visible until dismissed or resolved; use accessible live announcements, responsive positioning and avoid covering key controls. Verify long forms, scrolled pages, modal dialogs and mobile layouts.
- Clear missing-accounting-period error, with instructions for authorized users to open the period.
- Populate purchase_requests.converted_at at conversion and verify lifecycle timestamp consistency.
- Simplify material catalog/inventory item linkage and prevent unintended duplicate item creation.
- Expand supplier invoice price correction beyond fully consumed raw stock, handling remaining stock, partly issued stock and downstream WIP/finished goods/COGS consistently. Preserve audit and reconciliation; decreases/credit notes need a defined workflow. Current protective restriction must remain until replacement passes tests.
- Add an explicit receipt/payment intent where appropriate (settlement vs advance vs mixed), preserving automatic allocation as a supported option. The current UI automatically settles outstanding customer AR before recording excess as an advance; a deliberate full advance while AR remains outstanding is not available from that screen.
- Deferred owner request: comprehensive SU administration with appropriate authorization, audit trail and financial integrity. Do not weaken existing controls.
- Continue the acceptance checklist in UAT_ENVIRONMENT_ACCEPTANCE.md. Upcoming tests: taxable sale and reversal, advance allocation reversal/reapplication, supplier advances, expenses, employee custody, payroll, assets, reporting and closing. Cases involving rejects, waste, extra labor/overhead, concurrency and retry remain unverified.
- No production changes, no destructive test reset before verified backup/restore, and retain the original production URL.

## Next test
Two finished units x 350, synthetic tax rate 14%, net revenue 700, output tax 98, AR 798, COGS 400, gross profit 300, remaining finished stock 3 x 200. No allocation or payment during this test. This rate is a test input, not tax compliance advice.
