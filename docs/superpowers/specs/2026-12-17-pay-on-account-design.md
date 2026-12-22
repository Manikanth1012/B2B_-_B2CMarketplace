# Spec 30: pay on account (net terms and a credit line when buying)

The backlog item (2026-11-26) reads: "Net terms and credit line at checkout (M): expose the existing credit & collections limits as a payment option with an invoice due date." The user left the decisions to Claude. They are recorded below, each with its reason.

## Today

Most of the parts already exist. They are not joined up, and the buyer sees none of them when buying.

- **Where a business buys.** `Checkout.tsx` and `PaymentGateway.tsx` are mounted for the shopper persona only (`App.tsx`). A business buyer buys through the requisition panel (`RequisitionPanel.tsx`). Approval calls `place_requisition_order` (latest copy in 20261111200000), which writes the order.
- **How a business order is paid.** `place_requisition_order` writes `payment_method = 'On account — Net 30'`. That is a hard-coded string, whatever the account's terms are. 20261113500000 wrote `'On account — ' || terms` on the demo orders. 20260805090000 moved every shopper order onto the `payment_methods` catalogue and deliberately left business orders as free text, so "on account" is not a method the catalogue, the risk rules (spec 22's `payment_method` attribute lists `card, wallet, carrier_billing, emi`) or any screen can name.
- **The credit limit.** `enterprise_billing.credit_limit` is held in the account's currency (20260802280000). Every account buying on account has a limit (20260808510000), and each limit traces to a `credit_assessment` with a band (`low`, `medium`, `high`, `refused`).
- **Exposure.** `account_exposure(account)` (20260808500000) works out owed plus committed:
  - **owed:** invoices that are `open`, `overdue` or `disputed`;
  - **committed:** approved requisitions with no *paid* invoice carrying the same `po_ref`.

  The view `account_credit_position` (20260808520000) adds `headroom = limit − exposure` and `over_limit`. Two defects in `committed`:
  - an approved requisition whose order is already on an open invoice is counted twice, once as owed and once as committed;
  - spec 12's monthly invoice carries a `po_ref` only when every order on it shares one, so a requisition on a mixed invoice never stops counting, even after that invoice is paid.

  Neither function filters by currency.
- **The hold.** `guard_requisition_credit` (a BEFORE UPDATE trigger) sets `credit_hold` and `credit_note` when an approval would take exposure past the limit. `place_requisition_order` refuses a held requisition (20260808530000). `release_credit_hold` belongs to the operator, needs a reason, and places the waiting order. The guard ignores overdue invoices and a `refused` band.
- **Terms.** `enterprise_contract.terms` is free text ("Net 30"), and `stamp_contract_terms` copies it to `enterprise_accounts.terms` and `enterprise_billing.terms`. The due date is worked out by taking the first number out of that text, in three places:
  - `bill_account_orders` (20261113400000);
  - `bill_account_subscriptions` (latest copy in 20261128100000);
  - the spec 14 self-check.

  `OperatorContracts.tsx` already avoids parsing for the amendment form ("asked for rather than parsed"), but the number of days is still not stored anywhere.
- **Invoicing and overdue.** On the 1st of each month, `bill_account_orders` raises one invoice per account and currency for last month's delivered orders, due `issued + days`. `mark_overdue_invoices` (spec 14) moves `open` invoices past their due date to `overdue`. The buyer pays by setting `status = 'paid'` (`payInvoice` in `enterpriseRepo.ts`).
- **Settlement and ledger (spec 15, 20261216100000).** A business order settles to the seller on delivery, like any other order. `post_settlement_line` posts `order.gross` as Dr 1010 (bank, collections) and Cr 2010 (seller payable). For an order on account no cash has arrived: the debit belongs in 1100 (accounts receivable), which exists in `gl_accounts` but which nothing posts to. Paying an invoice posts nothing.
- **What the buyer sees.** The panel loads `account_credit_position` (`enterpriseRepo.ts`) but does not show the credit left, the terms or a due date. `EnterpriseApprovals.tsx` shows `wouldBreach` to the approver. `OperatorCredit.tsx` lists held requisitions and releases them.

## Decisions

### 1. Where "Pay on account" appears

- **In the requisition panel only.** It is the business buyer's checkout. Shopper Checkout and PaymentGateway do not change.
  - *Reason:* a business never reaches Checkout, and a gateway for business is a separate piece of work.
- **Shown as a fixed "Paying" section, not a picker.** On account is the only way a business pays today.
  - *Reason:* a picker with one option is noise. A second way to pay can turn the section into a picker later.

### 2. On account becomes a catalogue method

- **The catalogue row:** a `payment_methods` row `on_account`, labelled "On account", with a new kind `account` (the kind check is widened), `redirects = false`, `asks_for` "nothing; invoiced on your terms" and `typical` "no wait".
  - *Reason:* every order then names its method by id, the way shopper orders have since 20260805090000.
- **Not offered to shoppers:** no `payment_method_markets` rows for `on_account`, so `offersIn` never shows it to a shopper.
  - *Reason:* this reuses the existing market link as the gate, with no new audience column.
- **New orders:** `place_requisition_order` (latest copy, one value changed) writes `payment_method = 'on_account'`. The terms belong on the account and the invoice, not on the order.
- **Existing orders:** existing business orders whose `payment_method` starts with `On account` or is `Invoice` are rewritten to `on_account`. Any other value on a business order is named in a NOTICE and left alone.
  - *Reason:* one spelling for each thing.
- **Risk rules:** the `payment_method` attribute's help text and example values gain `on_account`, so the operator can write a rule on it in spec 22's editor. No rule is added.
  - *Reason:* scoring stays the operator's decision.

### 3. Available credit is limit minus open exposure, in the account's money

`account_exposure` is replaced, with the same signature and columns:

- **owed:** the total of `enterprise_invoices` that are `open`, `overdue` or `disputed`, in the account's currency.
- **committed:** the sum of two things, both in the account's currency:
  - (a) approved requisitions that are not on credit hold and have no order yet;
  - (b) orders on account (`payment_method = 'on_account'`) not yet invoiced (`invoice_id is null`) that are not `cancelled`, `failed`, `refunded` or `awaiting_payment`.
- *Reason:* each sum is counted once, at its current step: approved, then ordered, then invoiced. Exposure clears when the invoice is paid, whatever its `po_ref` says.
- **Held requisitions:** not counted.
  - *Reason:* a held requisition sends no goods. Counting it would let one held requisition hold the next one too.
- **Rows in another currency (revised in review):** they are counted, converted into the account's currency at the latest `fx_rates` rate on or before today. The guard converts the requisition's own amount the same way. When a needed rate is missing, the approval is held with the reason `no_rate`: never refused, and never added unconverted. The self-check NOTICEs other-currency rows and any it could not convert.
  - *Reason:* the "one currency per account" premise was overruled by 20260802470000/480000 (a business buys in any currency its market takes), so leaving those rows out would hide real trade from the limit.
- **Orders before the billing floor (2026-08-01):** they are not counted in committed exposure and are not treated as on account in the ledger; they stay on clearing (1010). One definition, `billing_floor()`, is read by `order_is_billable`, `account_exposure` and the ledger.
  - *Reason:* `order_is_billable` never invoices them, so they could never clear.
- **The view:** `account_credit_position` keeps its columns in order and adds three:
  - `overdue_count`, `oldest_overdue_due`;
  - `net_days` (decision 4);
  - `on_account` (`ok`, `hold`), with `on_account_reason` saying what a new approval would be held for (decision 5).

  It stays `security_invoker`, so a buyer reads their own row and the operator reads all rows.
- **Available credit** is `headroom` as it is today. A negative headroom is shown as "over by".

### 4. Days to pay are a number on the contract

- **The column:** `enterprise_contract.net_days integer not null`, between 0 and 120. It is filled once from the first number in `terms`, or 30 where there is none, and each account filled that way is named in a NOTICE.
  - *Reason:* the number is parsed once and then stored, instead of being parsed on every invoice.
- **Copies:** `stamp_contract_terms` also copies `net_days` to a new `enterprise_billing.net_days`.
- **Reading it:** `account_net_days(account)` returns the in-force contract's `net_days`, else the billing row's, else 30. `bill_account_orders` and `bill_account_subscriptions` (latest copies, only the `v_days` line changed) call it instead of the regex.
- **Amendments:** a `terms` amendment in `OperatorContracts.tsx` gains a required "Days to pay" number next to "The payment terms become". The wording and the number are saved together.
- **The due date is the invoice's.** An order on account goes on the next monthly invoice (spec 12, unchanged), due `issued + net_days`. Before that invoice exists, the panel and the order show an estimate: "Invoiced on the 1st of the month after delivery, due N days later: around ⟨1st of next month + N⟩ if it is delivered this month." Once the order is invoiced, it shows the invoice id and its `due`.
  - *Reason:* per-order invoices would undo spec 12's one invoice per month, and an estimate labelled as such is honest.

### 5. When buying on account is held

A hold, never a refusal. That follows 20260808500000: the buyer is a customer whose finance team should be told. The only refusal stays the existing "no contract in force" one (20260809100000).

`guard_requisition_credit` (replaced) holds an approval for the first of these that applies:

1. **`refused_band`:** the live `credit_assessment` band is `refused`.
2. **`overdue`:** the account has an `overdue` invoice. `disputed` does not count.
   - *Reason:* a disputed invoice is not a refusal to pay. Spec 14 keeps the two apart.
3. **`over_limit`:** exposure plus this requisition would pass the limit (today's rule, with the corrected exposure).

The reason goes into a new `enterprise_requisitions.credit_hold_reason` (one of the three values above), and the note into `credit_note` as today: what is owed, the overdue invoice and its due date, or the band.

- **When the guard runs:** the trigger also fires before insert, for a requisition inserted already `approved`.
  - *Reason:* the hold must not depend on which write path approved the requisition.
- **Releasing:** `release_credit_hold` is unchanged. The operator releases with a reason, and the order goes to the seller. A hold is not lifted by itself when the invoice is paid.
  - *Reason:* finance decides. An automatic release is later work if anyone asks for it.
- **Warning before raising:** the panel shows the hold before the buyer raises the requisition (decision 7), from `on_account` and `on_account_reason` and the existing `wouldBreach`. The guard is still what decides.

### 6. Settlement and the ledger

- **Settlement:** the seller is paid on fulfilment, as in spec 15. An order on account does not wait for the buyer's invoice to be paid.
  - *Reason:* the marketplace carries the buyer's credit risk, which is what the limit is for. The settlement run does not change.
- **The ledger: receivable, then collected.** Three `gl_mapping` charges are added:

  | Charge | Debit | Credit | Posted when |
  |---|---|---|---|
  | `order.gross.account` | 1100 Accounts receivable | 2010 Seller payable | the line is written (in place of `order.gross`) |
  | `order.refund.account` | 2010 | 1100 | a refund on an unpaid order on account (in place of `order.refund`) |
  | `order.collected` | 1010 Bank — collections | 1100 | the order's invoice is `paid`, for gross − refunds |

  - **`post_settlement_line`** and **`settlement_line_unbalanced`** (latest copies from 20261216100000) choose the account charges when the line's order is on account. `order.collected` is wanted only once the invoice is paid, and is 0 before. The existing "post only the difference" rule keeps every posting idempotent, and seller payable still moves by net.
  - **Invoice paid:** a new AFTER UPDATE trigger on `enterprise_invoices` (status becomes `paid`) reposts the lines of that invoice's orders. A fault is caught and recorded in `settlement_line_faults`, as spec 15 does, and never blocks the payment.
  - **Existing lines:** spec 15 lines already written for business orders are reposted the same way. That posts the reversal of `order.gross` and the new `order.gross.account`, and `order.collected` where the invoice is already paid. Postings in a closed period go to the first open one, per spec 15.
  - *Reason:* receivables show in 1100 the way the account plan says, and nothing new is invented.
- **Currency:** collection is posted at the line's own USD gross (the order-date rate), not at a rate on the payment date.
  - *Reason:* the receivable clears to zero line by line. Exchange gains and losses are not part of this spec.

### 7. What the business buyer sees

All of it is built from the shared design system: `SectionCard`, `KpiCard`, `Fact`, `Callout` and `StatusChip`. No one-off styles.

- **Requisition panel, a "Paying" section above Raise:**
  - "On account · Net N";
  - "Available credit X of Y", or "Over by X";
  - the estimated due date (decision 4).
  - A `Callout` (warning) when raising would be held, giving the reason in plain words:
    - "Your account has an overdue invoice (INV-…, due …). This will be held until finance releases it."
    - "This would take you past your credit limit by X."
    - "Your account's credit is under review."
  - Raise stays enabled, because a hold is not a refusal.
  - If the panel cannot read `account_credit_position`, the section says "Credit position unavailable" and raising works as today.
- **Approvals:** the existing "Held on credit" line names the reason.
- **Orders and invoices:**
  - the order detail shows "On account", then either the estimate or "Invoice INV-… due ⟨date⟩";
  - the invoice list already shows `due` and `overdue`, and does not change.

### 8. What the operator sees

- **Credit › Held:** gains a Reason column (`StatusChip`: Over limit, Overdue invoice, Credit refused). The note and the release are as today.
- **Credit › Who owes us:** gains Overdue (count and the oldest due date) and Terms (Net N) columns, from the view.
- **Contracts:** the "Days to pay" field on terms amendments (decision 4), with Net N on the contract facts.
- **Risk rules:** `on_account` is offered as a value for the payment method attribute.
- **Dunning, Settlement and Not yet settled:** no change. On-account lines settle like any others.

### 9. Personal data and access (spec 25)

- **No new personal data.** No new column is personal, and nothing new is tagged in `pii_columns`.
- **Where data is read from:** new reads of buyer names go through `orders_protected` and `enterprise_users_protected`. The view reads billing, invoices and requisitions, none of which carries tagged columns.
- **Functions:** new functions are `security definer` with `search_path = public`.
  - `account_net_days` and the new trigger functions are revoked from `anon` and `authenticated`.
  - `account_exposure` keeps its existing grant.
- **RLS:** unchanged on every table touched.

## Not changing

- Shopper Checkout, PaymentGateway and their rails.
- Paying a business order by card or wallet. That is later work, and the Paying section can become a picker then.
- One invoice per account and month (spec 12), dunning ladders, `mark_overdue_invoices`, how an invoice is paid or disputed.
- The settlement run, statements, commission (spec 23), withholding.
- Spec 22's scoring and the bands. No rule is added for `on_account`.
- The credit limits themselves, assessments, and `release_credit_hold`.
- The existing gap where a reverse-charge or exempt invoice totals less than the orders behind it, which carried tax. This spec does not settle it (see the risks below).

## Migration (for the user to apply)

`20261217100000_pay_on_account.sql`. It applies after 20261216100000, is one transaction and idempotent, and copies the latest version of every function it replaces.

**Contents:**

- `payment_methods`: the kind check widened, and the `on_account` row. The risk attribute's text updated.
- Columns:
  - `enterprise_contract.net_days`, filled as above;
  - `enterprise_billing.net_days`;
  - `enterprise_requisitions.credit_hold_reason`, with a check on its three values.
- Functions:
  - `account_net_days`, `account_exposure`, and the `account_credit_position` view with its new columns;
  - `guard_requisition_credit`, with its trigger now before insert or update;
  - `stamp_contract_terms`, `place_requisition_order`, `bill_account_orders`, `bill_account_subscriptions`;
  - `post_settlement_line`, `settlement_line_unbalanced`;
  - the invoice-paid trigger.
- The three `gl_mapping` charges.
- The backfill:
  - business orders' `payment_method` rewritten;
  - every spec 15 line of an order on account reposted;
  - counts and value per account reported in a NOTICE and in `operator_audit_log`.

**Self-check, last, inside a savepoint rolled back with `ZZ999`:**

1. `on_account` is in the catalogue and in no `payment_method_markets` row, and every business order names it.
2. An approval under the limit is not held, and its order is written with `payment_method = 'on_account'`.
3. An approval past the limit is held `over_limit`, with the corrected exposure in the note.
4. An account with an `overdue` invoice is held `overdue`, and one with only a `disputed` invoice is not.
5. A `refused` band is held `refused_band`.
6. A requisition inserted already approved is held the same way.
7. `place_requisition_order` refuses each held requisition, and `release_credit_hold` (persona set inside the savepoint) places it.
8. Exposure counts once at each step: approved, ordered, invoiced (`open`). It clears when the invoice is paid, including on an invoice with no `po_ref`. Held requisitions and other-currency rows are not counted.
9. `account_net_days` follows the contract. A rolled-back `net_days` change reaches billing, and a rolled-back `bill_account_orders` invoice is due `issued + net_days`.
10. A delivered order on account posts Dr 1100 / Cr 2010 and no 1010 posting. Paying its invoice posts Dr 1010 / Cr 1100 for gross − refunds, and a second payment trigger posts nothing.
11. Every reposted line balances (`settlement_line_unbalanced` returns null), and seller payable moves by net.
12. Statements and `run_settlements_core` are unchanged, compared by digest as spec 15's self-check does.

**On live data, the self-check NOTICEs and skips, and never aborts.** These cases are reported in a NOTICE and the check goes on:

- an account already over its limit, or already overdue;
- a contract whose terms have no number;
- a business order with an unexpected method;
- an exposure that moved when the definition changed (before and after, per account);
- a case it cannot build because no suitable account or product exists.

Only a defect in the migration's own objects raises.

**Init-plan rule:** no IF ever calls a writing function (`place_requisition_order`, `release_credit_hold`, `post_settlement_line`, `bill_account_orders`) together with scalar subqueries that read what it wrote. Each call is made on its own statement into a variable, and the result is read in the next statement.

## Tests

- **Unit (`credit.ts`, `contracts.ts`):**
  - the available-credit line: "X of Y" and "over by";
  - the hold reason wording for each of the three reasons;
  - the estimated due date (month ends, Net 0, Net 45 across a year end);
  - the "Days to pay" check on the amendment form.
- **DOM:**
  - the Paying section in the requisition panel: clear, would-hold for each reason, and position unavailable;
  - the Reason column in Approvals and Credit › Held;
  - the Overdue and Terms columns;
  - the amendment's days field;
  - the order detail before and after invoicing.
  - Each screen also degrades gracefully before the migration: no new columns means no section and no error.
- **Migration (text checks):**
  - each replaced function is the latest copy, with only the stated changes;
  - the regex is gone from both billing functions;
  - no `payment_method_markets` row for `on_account`;
  - the init-plan rule;
  - the self-check is wrapped in a savepoint with `ZZ999`, and its only raises are its own.
- **After apply (live, read only):**
  - run `credit.integration` and `nightly.integration` again;
  - expect SmartBuild (ENT-2007) to stay over its limit or be held for overdue. Its 20260808520000 assertion relies on an account being over, so the new exposure figure should be checked against it.

## Order

- **Branch:** `pay-on-account`. Implement it after spec 15's migration (20261216100000) is applied, because it replaces `post_settlement_line` and `settlement_line_unbalanced` from that file.
- **Steps:** catalogue and terms first, then exposure and the hold, then the ledger, then the screens.
- The migration is for the user to apply.
- **On merge:** update the README ("What changed recently"; the nightly jobs do not change), `backlog.md` and memory.

### Risks to watch

- **Exposure figures move.** The corrected `account_exposure` changes every account's figure. The double count is removed, and so is the requisition that never cleared. The figure can go down (an account looks less exposed) or, for orders that were never matched before, up. The self-check reports before and after per account, and the user should look at that before trusting the holds.
- **Invoice totals and the receivable.** An invoice on reverse charge or exemption totals less than the gross of the orders behind it, so the receivable is cleared at the line's gross while the buyer pays less. The ledger stays balanced, but 1100 will then disagree with the invoice book by that tax. This needs its own small follow-up.
