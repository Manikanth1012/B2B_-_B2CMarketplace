# Ledger gap: reverse-charge and tax-exempt invoices (a spec 30 follow-up)

On 2026-12-22 the user asked for the ledger gap on reverse-charge and tax-exempt invoices to be fixed (backlog: "Ledger gap: reverse-charge and tax-exempt invoices"). They left the decisions to Claude. They are recorded below, each with its reason.

## Today

- **Business orders carry tax whatever the account's tax position.** `place_requisition_order` (latest copy, 20261217100000) takes the market's `tax_rate` for every business account. The order's `total` is the approved amount, and `subtotal` and `tax` are split out of it at that rate. A reverse-charge or exempt account's order still says, for example, 18% and a tax amount.
- **Settlement writes that gross.** `settlement_write_items` (20261216100000) prices a business order's item at `round(price x quantity, 2)`. A business price is treated as tax-inclusive. The line's `tax` is `gross x r / (100 + r)` and is information only: spec 15's rule is that the seller remits the sales tax on their own goods, so it stays in what they are paid. Commission and the payment fee are charged on that gross. Seller payable (2010) moves by the net.
- **Pay on account (spec 30) posts it to the receivable.** `settlement_line_account` marks a line as on account when its order is `on_account` and was placed on or after `billing_floor()`. Its gross then posts Dr 1100 / Cr 2010 (`order.gross.account`), a refund posts Dr 2010 / Cr 1100 (`order.refund.account`), and when the invoice is paid, `collect_on_invoice_paid` reposts the line and `order.collected` posts Dr 1010 / Cr 1100 for gross less refunds.
- **The invoice bills without tax.** `bill_account_orders` writes each invoice line as `round(price x quantity / (1 + r/100), 2)`, which is net of the order's tax. If `enterprise_accounts.reverse_charge` (checked first) or `tax_exempt` is set, it then charges tax at 0 and prints "Reverse charge — …" or "Exempt — …" in the invoice's `note`. That note is the only record of why the rate is 0. `open_subscription_invoice` makes the same choice for subscription invoices.
- **Subscription lines are already right.** `write_subscription_settlement_line` grosses up at the invoice's own `tax_rate`, which is 0 on these invoices. Its lines are not on account in spec 30's sense either. Only order lines have the gap.
- **The gap.** For an order on a reverse-charge or exempt invoice, 1100 holds the gross including tax, but the buyer pays the invoice without it. `order.collected` then clears the full gross into 1010, so the bank account shows tax that never arrived. The seller has been credited (and possibly paid) tax they never collected and will not remit, plus commission and fee charged on that tax. Spec 30's self-check NOTICEs the size per currency ("1100 will differ from the invoice book by about …").
- **Statements.** A raised statement is never changed (spec 15, and the md5 checks in 20261217200000). A later correction reaches a seller as a line in their open period (the late-line rule; refunds after settlement already work this way as `SL-RF-` lines) or as a note on their latest statement (20261217200000, 1c). A statement that comes out below zero carries the shortfall forward (20261217200000, 1/1a).

## Decisions

### 1. The correct accounting

- **Under reverse charge, the buyer accounts for the tax and the seller collects none. Under exemption, no tax is due at all.** In both cases the money from the sale is the untaxed price, and that is all the marketplace collects on the seller's behalf.
  - *Reason:* this is what the invoice already says, and the invoice is what the buyer pays.
- **The seller is owed the untaxed price less commission and fees, both worked out on the untaxed price.** Spec 15's rule still holds: the seller remits whatever tax was collected, and here that is none. So the line's `tax` is 0, and seller payable still moves by exactly the line's net.
  - *Reason:* commission charged on tax nobody collected is a charge on money that never existed. Spec 15 charges commission on what was collected, and this keeps that rule.
- **The receivable is what the invoice charges.** For each seller line on the invoice, 1100 is debited by the untaxed gross and cleared by the same amount when the invoice is paid. 1010 then matches the bank.
  - *Reason:* this is the backlog's own ask: "post the receivable at what the invoice actually charges".

### 2. New lines are written untaxed from the start

- **A line's tax basis.** A new column `settlement_lines.tax_basis` holds one of `standard`, `reverse_charge` or `exempt`. It is not null, and it defaults to `standard`. A new column `enterprise_invoices.tax_basis` holds the same values. `bill_account_orders` and `open_subscription_invoice` stamp it from the same `if reverse_charge … elsif tax_exempt …` choice they already make. Nothing else in them changes.
  - *Reason:* the invoice note is prose. The ledger needs a value it can compare.
- **Which basis a line wants** comes from a new helper, `settlement_line_tax_basis(line)`. A line that is not on account (in `settlement_line_account`'s sense) wants `standard`. A line on account wants its order's invoice's `tax_basis` once the order is invoiced. Before that, it wants the account's flags as they stand (`account_tax_basis(account)`: reverse charge first, then exempt, the same order billing uses).
  - *Reason:* the invoice is the final word. Before the invoice exists, the account's flags are the best forecast, and they are what billing will read.
- **`settlement_write_items` prices an untaxed line the way the invoice does.** For an item on account whose basis is not `standard`, `orig` is `round(price x quantity / (1 + r/100), 2)`, where `r = coalesce(order.tax_rate, market.tax_rate, 0)`. That is the invoice line's own expression, so the two agree to the cent. The line's `tax` is 0 and its `tax_basis` is recorded. Commission, the fee and the net then follow from this gross through the existing code, unchanged. This is one expression and one column added to the latest copy.
  - *Reason:* writing the line right from the start is cleaner than writing it wrong and correcting it at invoice time. Most lines never need a second entry.
- **No correction is posted when an invoice is raised, except where the forecast was wrong.** After `bill_account_orders` sets `orders.invoice_id`, it re-taxes every line of those orders whose recorded basis differs from what the invoice says, with each line run through `settlement_try('retax', line)`. This happens only when an account's flag changed between delivery and the 1st.
  - *Reason:* it covers the one case where the forecast can be wrong. A fault is recorded rather than raised, so the invoice run never fails.
- **The order's own figures are not changed.** `place_requisition_order` still records the market's rate and the approved total.
  - *Reason:* the order is what the buyer approved against budget, and approvals, budgets and exposure read it. The invoice and the ledger are where tax is decided.

### 3. Re-taxing a line: `settlement_line_retax(line)`

This is one function, used both by the backfill and by the invoice path. It works by difference, so it is idempotent. A second call finds nothing to do and returns 0.

- **An unsettled line (`statement_id` is null).** The line is rewritten at its wanted basis:
  - `orig_gross` is recomputed as in §2, `gross` is recomputed at the line's own `fx_rate`, and `tax` and `tax_basis` are set to the wanted basis;
  - `commission` is recomputed at the line's own `commission_rate`;
  - the percentage part of `fees` is scaled by the new gross over the old: `fee_flat + round((fees - fee_flat) x new / old, 2)`, never more than gross less commission;
  - `refunds` is kept, and `net` is recomputed.

  The line is then reposted through `post_settlement_line`, by difference. If the invoice is already paid, `order.collected` follows the new gross. If the line's refunds exceed the new gross, the line is left as it is and a fault is recorded: "Refunds of X exceed the untaxed gross Y; the operator decides."
  - *Reason:* nothing has been paid to the seller yet, so the line can simply be corrected, the same way a refund before settlement is.
- **A settled line (`statement_id` is set).** The line and its statement are not touched. Instead, a correcting line `SL-TB-<line>-<n>` is written in the seller's open period, through `settlement_line_date` (the late-line rule; `late_from` keeps the date it would have had). It holds the difference between what the original and its earlier corrections carry and what the wanted basis gives:
  - `gross = -T` (the tax that was never collected);
  - `commission = -(commission on T)`;
  - `fees = -(the fee on T)`;
  - `tax = -(the original's tax)`;
  - `net = gross - commission - fees`;
  - `source = 'tax_basis'`, a new value in `settlement_lines_source_ck`;
  - `refund_of = the original line`, so the screens can link it.

  It posts through the existing charges by difference: `order.gross.account` reversed (Dr 2010 / Cr 1100), `order.commission` and `fee.perorder` reversed (Dr 4010 and Dr 4020 / Cr 2010), and `order.collected` reversed (Dr 1100 / Cr 1010) when the invoice is paid. Payable moves by the correction's net. Across the original and its correction, the receivable and collections equal the invoice. If the basis goes the other way (the line was written untaxed, but the invoice turned out standard), the correction is positive, and the same rules apply with every sign flipped.
  - *Reason:* a raised statement is never changed. A late line in the open period is how spec 15 already corrects a settled sale, so the seller sees it, the next run settles it, and a statement that goes below zero carries the shortfall forward (20261217200000). A note (`apply_settlement_adjustments`) was rejected because a note does not post against the line's ledger entry, so 1100 would stay overstated.
- **What changes so a correcting line can post:**
  - `settlement_line_account` and `collect_on_invoice_paid` accept source `tax_basis` as well as `order` and `refund`. The correcting line reads its order through `order_ref`, as a refund line does.
  - In `post_settlement_line` and `settlement_line_unbalanced`, the guard "commission and fees exceed the gross" reads, for a `tax_basis` line, as "commission and fees have the gross's sign and are no larger than it".
  - `apply_category_plan_rates` skips `tax_basis` lines. Their commission mirrors a line already settled at its own rate.
  - `settlement_try` gains the kind `retax`.

  All of these are copied from their latest definitions, and nothing else in them changes.
  - *Reason:* the smallest set of changes that lets the existing charges carry a signed correction. No new GL account is needed, and no new charge.

### 4. The backfill

- **Every line already written is checked.** Every line on account (`source = 'order'`, not held) whose `tax_basis` differs from `settlement_line_tax_basis` goes through `settlement_try('retax', line)`, oldest first. Existing lines are all `standard` (the column's default). Invoices are stamped first, from the prefix of their `note` ("Reverse charge —" or "Exempt —"); any other invoice is `standard`. Subscription lines take their invoice's basis as a label only, because their figures are already right.
  - *Reason:* by difference and through the same function as new work, so a re-run moves nothing and a partly applied run finishes cleanly.
- **Raised statements are never changed.** Settled lines get a correcting line, as in §3. The self-check compares md5 digests of statements and their lines before and after, as 20261217200000 does.
- **Reported.** The migration raises one NOTICE per seller and currency: lines re-taxed, corrections written, USD moved off 1100, and faults. It writes one audit log row (`AUD-LEDGERGAP-BACKFILL-…`), but only when something moved.

### 5. What the seller sees

- On **Statement lines** (`PartnerStatementLines.tsx`), an untaxed line shows Tax as "—" and, under the product, a small label from the shared design system: "Reverse charge — the buyer accounts for the tax" or "Exempt — no tax due". The CSV gains a `tax_basis` column.
- A correcting line reads "Tax correction for ORD-… (reverse charge)", links to the original line's statement, and shows its negative figures in the usual columns.
- The footnote gains one sentence: "On reverse-charge and exempt sales no tax was collected, so none is in the gross and there is none for you to remit."
  - *Reason:* the seller must report these sales as reverse-charge or exempt supplies on their own return, so they need to see which ones they are. Nothing new is invented on the screen.
- The operator's **Not yet settled** view lists retax faults with the other posting faults. The business buyer sees nothing new, because their invoice was already right.

### 6. Copies

- **Applies after spec 32 (20261219100000).** If spec 32 replaced `bill_account_orders` or `open_subscription_invoice`, those functions are copied from it. Otherwise they come from 20261217100000. `settlement_write_items`, `post_settlement_line`, `settlement_line_unbalanced`, `settlement_line_account`, `collect_on_invoice_paid`, `settlement_try` and `apply_category_plan_rates` are copied from whichever migration is newest when this is built.
- **Spec 33 (escrow, 20261221100000) copies whatever this replaces.** Its spec already says to copy the newest bodies. Its build must keep the untaxed pricing, the `tax_basis` source and the retax kind.

### Recorded by the controller (2026-12-22)

- **Recover tax a seller was paid but never collected.** A seller paid on a reverse-charge or exempt business order received tax the buyer never paid; the correcting line takes it back. That is right, not a penalty, and 20261217200000 carries any statement it pushes below zero forward rather than invoicing the seller.
- **Sellers are told.** The backfill sends each affected seller one notification (spec 26) naming the orders and the amount, and the correcting line's description says "Tax not collected: reverse charge" (or "exempt") with the original line linked.
- **The size is said before it moves.** The migration's first NOTICE gives the total to be corrected per seller and currency, so the user sees it on apply.

## Not changing

- Orders' `total`, `tax` and `tax_rate`; requisitions; budgets; `account_exposure`. Exposure stays on the cautious side by the tax until an order is invoiced.
- Invoices, their lines and their totals. The invoice was already right.
- Subscription settlement figures, refund lines, `apply_refund_to_settlement`.
- `run_settlements_core`, statements already raised, notes, the carry-forward rule, `gl_accounts` and `gl_mapping` (no new account or charge).
- The FX difference between the order-date rate (settlement) and the invoice-date rate (the invoice book). It is a separate matter that exists for every invoice, taxed or not.
- Lines on orders placed before the billing floor. They are never invoiced, so they stay on clearing as spec 15 posted them.

## Migration (for the user to apply)

`20261220100000_reverse_charge_and_exempt_in_the_ledger.sql`. It applies after 20261219100000 (spec 32), and therefore after 20261217100000 and 20261217200000. It is one transaction and idempotent, and its self-check comes last and is rolled back with ZZ999. In order, it:

0. snapshots statements and their lines (md5);
1. adds the columns (`tax_basis` on both tables, with a check on its three values) and the `tax_basis` source value;
2. adds the helpers (`account_tax_basis`, `settlement_line_tax_basis`, `settlement_line_retax`);
3. adds the copied functions from §6, with the changes from §2 and §3;
4. stamps the invoices and runs the backfill (§4).

**Self-check.** It never aborts on live data. A live condition that prevents a check raises a NOTICE that names it, and that check is skipped. It raises an error only when this migration's own work is wrong. Each check that writes runs in its own block, rolled back with ZZ999. Every writing call (`settlement_line_retax`, `bill_account_orders`, an invoice status update) is its own statement, and what it wrote is read in later statements, never in the same IF as subqueries that read its effects. The checks:

1. **The shape.** The columns, the constraint values and the `zz_collect_on_invoice_paid` trigger are present. Every invoice whose note starts "Reverse charge —" or "Exempt —" has the matching basis.
2. **Raised statements are unchanged.** The md5 digests match the snapshot.
3. **The round trip on an unsettled line on account.** The check picks one; with none, it NOTICEs and skips. It flips the account to reverse charge and re-taxes the line, then checks:
   - gross equals the untaxed `orig` converted at the line's own rate, and tax is 0;
   - payable moved by the net, the receivable moved by gross less refunds, and `settlement_line_unbalanced` is null;
   - a second call returns 0 and adds no postings;
   - flipped back and re-taxed again, the line's figures are exactly its originals.
4. **A settled line on account.** The check picks one; with none, it NOTICEs and skips. After a flip and a retax, it checks:
   - the original line is unchanged;
   - one `SL-TB-` line exists in the seller's open period;
   - the receivable across both lines equals the untaxed gross less refunds;
   - payable across both equals the original net plus the correction's net;
   - a second call writes nothing.

   Then the check pays the invoice, which needs an invoice and a status change that live triggers accept, else it NOTICEs and skips. After payment, 1100 across both lines is 0, and 1010 equals the untaxed gross less refunds.
5. **The invoice path.** If an account with reverse charge or exemption has a billable order, `bill_account_orders` runs for it. The check then confirms that the invoice's `tax_basis` is stamped and that its orders' lines carry it. Otherwise it NOTICEs and skips.
6. **The gap after the backfill,** per currency. For each invoice whose basis is not `standard`, the sum of its seller invoice lines is compared with the `orig_gross` of its orders' lines plus their corrections. The check NOTICEs any invoice that differs and names why: a held line, a line written before spec 15, or a retax fault. For paid invoices of this kind, 1100 should be 0, and the check NOTICEs any that is not. This replaces spec 30's estimate with a measured figure.
7. **Every line the backfill touched balances**, or has an open fault, which is NOTICEd rather than raised.

## Tests

- **Unit** (`src/lib/settlementLines.ts`, mirrored as spec 15's helpers are):
  - `untaxedGross(price, quantity, rate)` matches the invoice line's expression, rounding included;
  - `retaxedLine(...)` covers commission at the line's rate, the scaled percentage fee with the flat fee kept, and the fee cap;
  - `taxCorrection(...)` gives the signs and the net of a correcting line.
- **DOM** (`PartnerStatementLines`): the label on reverse-charge and exempt lines, Tax shown as "—", the correcting line's wording and link, the footnote sentence, and the CSV column.
- **Integration (database)**, in the pattern of the spec 30 suite:
  - a reverse-charge order on account delivered, invoiced and paid leaves 1100 at 0 and 1010 at the invoice amount;
  - the same for an exempt order;
  - a flag changed between delivery and the invoice is re-taxed at invoicing;
  - a settled line gets one correction in the open period, and a second run adds nothing;
  - a refund larger than the untaxed gross is a recorded fault, not an error;
  - a standard account is unchanged to the cent.

## Order

1. The unit helpers and their tests.
2. The migration, through the shape, the helpers and the copied functions, with self-check items 1 to 4 on a local database.
3. The backfill and self-check items 5 to 7. The NOTICEs are read on a copy of live data before the user applies it.
4. The seller screen and its DOM test.
5. Docs in the same push (README "What changed recently", backlog, memory), with the migration listed for the user to apply.

### Risks to watch

- **A seller already paid tax they never collected gets a negative line.** On a quiet month this can take a statement below zero. That case is carried forward by 20261217200000 and never invoiced to the seller, but the operator should expect it on the first run after the backfill. The backfill NOTICE names each seller and the amount.
- **The basis is forecast at delivery.** If accounts change their flags often, more lines are re-taxed at invoicing. The work stays correct, but it is noisier.

## Follow-ups (2026-12-31)

Migration `20261231500000_ledger_follow_ups.sql` (backlog: "apply_refund_to_settlement on an untaxed line" and "Ledger gap: deferred minors").

- **Refunds on an untaxed line (review I3).** "Not changing: `apply_refund_to_settlement`" above no longer holds.
  - Refunds are stated in the money the invoice billed. Every writer of a refund that reaches a line carried untaxed already states the untaxed amount: `decide_protection_dispute` refunds the protection's untaxed total, and an invoice-line refund (N2, later) is the invoice line's amount.
  - So on such a line the refund is applied as stated. It is capped at the untaxed gross (priced as the line was) less what other refunds applied.
  - Whatever the cap keeps back beyond a cent of rounding is a `refund_untaxed` fault for the operator. The receivable is then never credited past what the invoice billed.
  - An earlier build scaled refunds by 1/(1+r/100), which double-scaled the untaxed protection refunds. Fix round 1 removed that.
  - Standard lines are unchanged. `request_refund`'s invoice-line cap is the invoice line's amount, which is already untaxed on these invoices.
- **`settlement_try`** files every failure as a fault, as before, so a night's job is never rolled back. Only a self-check, through the transaction-local flag `settlement.strict`, makes it raise schema errors.
- **M3.** `bill_account_orders` tests orders with `order_is_billable_cols`, on columns only.
- **M4.** A settled line moving between reverse charge and exempt is not re-taxed at invoicing (nothing would change), and it keeps the label it was settled with.
- **M5.** The commission and category reports do not count a correction as a line.
- **M7.** The integration scenarios under "Tests" are in `src/lib/reverseChargeLedger.integration.test.ts`. They are read-only checks on live data.
- **M1 and M6** are kept, for the reasons in the backlog.
