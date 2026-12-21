# Spec 32: usage-based and tiered billing for subscriptions

The backlog item reads: "Usage-based and tiered billing for subscriptions (L)". The user left the decisions to Claude. They are recorded below, each with its reason.

## Today

- **Business subscriptions are flat.** `enterprise_subscriptions` (20260801000000) holds `quantity × unit_price = monthly`, with a check that keeps the three in step. The unit is free text, such as `per SIM/mo` or `per endpoint/mo`. Nothing records how much was used. SmartBuild's `SUB-7783` "IoT Connect 2 GB" (400 SIMs at 3.10, Aventa Telecom, no `partner_id`) bills the same whether the SIMs move 10 GB or 10 TB.
- **Monthly billing (spec 14).** `bill_account_subscriptions` (latest copy in 20261128100000, then spec 30's `v_days` change in 20261217100000) runs inside `run_invoicing`, the `invoices` job, on the 1st. For each account and currency it raises one invoice for last month:
  - its id is `INV-<digits>-<YYYYMM>-<currency>-S`, with one `subscription` line per subscription, net, and `covers_month` set;
  - it adds part-month lines for a subscription missed the month before;
  - it raises a supplementary `-S2` for a month that had no subscription invoice at all.
  `open_subscription_invoice` writes the header: the market's tax rate (or nil for reverse charge or exemption), the due date and the USD rate on the run date. `close_subscription_invoice` totals the lines, putting all of them into `recurring`. `subscription_billed_for` makes sure each subscription-month is billed once. A raised invoice is never changed. `mark_overdue_invoices` moves unpaid ones to `overdue`, and the Dunning screen chases them.
- **Invoice lines** (`enterprise_invoice_lines`) have `kind in ('subscription', 'oneoff', 'credit')`. `quantity` is an integer and `unit_price` is `numeric(10,2)`.
- **Shopper subscriptions.** The `subscriptions` table is renewed by `renew_subscriptions` and billed on the shopper's consumer bill. No shopper product is metered.
- **Products.** `products.model` is `oneoff` or `monthly`. The requisition and basket tables check that value. `product_prices` holds one price per product and currency. Nothing describes a price ladder. The commission plans have a `Tiered` model, but that is the seller's commission, not the buyer's price. The catalogue has telecom and IoT plans (`SKU-5001`/`5002` IoT Connect, `TP-IOT-SIM`) whose allowance lives only in the name ("500 MB", "2 GB").
- **The night.** `run_nightly` (latest copy in 20261214300000) runs twelve jobs: reminders first, and `tax-rules` before `invoices`. Specs 29, 30 and 31 do not change it.
- **Bills (spec 20).** `BillDocument` already has a `usage` section, "Usage and one-off charges". For an enterprise invoice, `billTemplateRepo.enterpriseFacts` puts `subscription` lines in `subs` and every other line in `usage`. `credits` is hard-coded to 0.
- **Tax and e-invoicing (spec 27).** Tax is one rate per invoice, applied to its net. Clearance submits the whole invoice, under the rules in force on its date.
- **Settlement (spec 15, 20261216100000).** The trigger `settle_subscription_line` calls `write_subscription_settlement_line` for each `subscription` line on a `-S`/`-S2` invoice that names a seller. The line is:
  - dated the first day of `covers_month`;
  - converted at the rate the invoice recorded;
  - charged commission from the product category's plan.
  A negative line raises an error, which is caught and recorded in `settlement_line_faults`. Refunds reduce a line while it is unsettled; once it is settled they become an `SL-RF-` line.
- **Pay on account (spec 30).** Invoices count towards exposure once raised. Pending, uninvoiced charges do not count.
- **Business units (spec 31).** Account members can read `enterprise_subscriptions` only for cost centres in their scope.
- **Reports (spec 28).** The `report_*` functions are SECURITY INVOKER and `report_totals` keeps a list of the reports it may total. The client registry is in `src/lib/reports/consoles.ts`.
- **Seller integrations.** Sellers have endpoints and event topics (`partner_endpoints`). Usage cannot be sent in today. Spec 24's `ingest_ticket_sla` is the precedent for an ingest RPC open to `service_role`.
- **Disputes.** A business disputes a whole invoice (`status = 'disputed'`). That opens a `disputes` case of kind `invoice`, and resolving the case puts the invoice back to open or overdue.

## Decisions

### 1. Scope: business subscriptions only

- **Metered billing applies to `enterprise_subscriptions`.** Shopper subscriptions are not changed.
  - *Reason:* every metered product today is sold to businesses, and the consumer bill is a different document with a different run.
- **Usage billing starts with December 2026 usage**, invoiced on 1 Jan 2027. Nothing is backfilled.
  - *Reason:* no usage is on file before now.

### 2. Price shapes: graduated tiers over an optional allowance

A metered subscription has one or more **meters**, such as "Data (GB)" or "Archive storage (GB)". Each meter is priced the same way:

- **Allowance:** `included_per_unit × subscription quantity + included_fixed`, pooled across the subscription. It defaults to 0.
- **Ladder:** graduated tiers over what is used beyond the allowance, `[{up_to, unit_price}, …]`. The last tier has `up_to = null`.
  - **Per-unit usage:** a ladder of one tier with no allowance.
  - **Tiered:** several tiers.
  - **Commitment plus overage:** the subscription's existing flat charge is the commitment, and it buys the allowance. Only use beyond the allowance is rated.
- **Graduated, not volume.**
  - *Reason:* with graduated tiers, one more unit can never lower the bill, and each tier's quantity and price can be printed and checked by hand. Volume pricing has a cliff at every boundary, and a buyer disputes cliffs.
- **Unit prices are `numeric` with no fixed scale**, for example 0.0045 per SMS. Each meter's month is rounded once, to 2 decimals.
  - *Reason:* rounding each tier separately drifts.
- **`products.model` is not changed.** A product is metered when it has rows in `product_meters`.
  - *Reason:* `model` is checked in requisitions and baskets, and a new value would ripple through checkout for no gain.
- **A usage-only subscription** keeps `unit_price = 0`, and its flat line is written at 0.00.
  - *Reason:* that line is what `subscription_billed_for` and the part-month logic use to know a month is billed. Leaving it out would let the `-S2` logic bill the month again.
  - The bill prints that line as "Included" rather than "0.00".

### 3. Where prices live: the offer on the product, the contract on the subscription

- **`product_meters`** is the offer: `product_id, meter, label, unit, currency, included_per_unit, included_fixed, tiers jsonb`. The seller writes it for their own listing, and the operator writes it for any listing (including Aventa's own), through `save_product_meter`.
- **`subscription_meters`** is the contract, and what billing reads:
  - columns: `subscription_id, meter, label, unit, included_per_unit, included_fixed, tiers, effective_from` (the first of a month), `partner_id` copied from the subscription, `set_by`, `set_at`;
  - each change is a new row from a month start, so re-rating an old month uses that month's ladder;
  - the currency is the subscription's currency (`coalesce(s.currency, account currency)`), the same as its flat line.
  - *Reason:* "what an account holds is priced in what it is billed" (20260802160000). A list-price change must not reprice a signed contract.
- **Attaching a meter:** `attach_subscription_meter(subscription, meter, overrides)`, operator only, copies the product's offer onto the subscription from a month start. That month is the current month or later, and may be overridden to a negotiated ladder. A trigger copies every offer onto a newly inserted subscription whose product has meters.
  - *Reason:* subscriptions are created by the operator and the seed today, not by checkout, so attaching is an operator act.
- **Validation (one function, `usage_ladder_problems(jsonb)`, used by both RPCs and by the client):**
  - the tiers ascend strictly, and only the last one is open;
  - prices are ≥ 0;
  - allowances are ≥ 0;
  - there is at least one tier.

### 4. Where usage comes from: `usage_records`, idempotent by external id

- **The table `usage_records`:**
  - columns: `id uuid, subscription_id, meter, occurred_on date, quantity numeric(18,6) ≥ 0, external_id text not null, source ('seller', 'operator', 'integration'), recorded_by, recorded_at, corrects uuid null, reason text, partner_id, account_id`;
  - `partner_id` and `account_id` are copied from the subscription by a trigger, for RLS.
  - Records are never updated or deleted. A guard refuses both, except for the operator purging a test record, which is audited.
- **Ingest: `record_usage(p_records jsonb)`.** It takes up to 1000 records per call.
  - **Who may call it:**
    - a seller, for subscriptions whose `partner_id` is theirs;
    - the operator, for any subscription;
    - `service_role`, for the seller integration's relay and for Aventa's own network feed.
  - **Each record gets its own result:** `accepted`, `duplicate` or `refused`, with the reason. A bad record never fails the batch.
  - Each call writes one row to `usage_ingest_log`: who called, when, and the counts, with up to 50 refusals.
  - *Reason:* integrations send in batches and retry, and a batch that half-fails with an exception is the one that gets sent twice.
- **Idempotency:** `external_id` is unique per subscription.
  - The same id with the same meter, date and quantity is `duplicate`, and nothing is written.
  - The same id with different content is `refused`: "This external id was already recorded with a different quantity. Send a correction."
  - *Reason:* a retry must be harmless, and a silent overwrite is a correction with no trail.
- **What is refused:**
  - an unknown subscription, or a meter the subscription has no row for in that month;
  - a date in the future, or before the subscription started;
  - a negative quantity;
  - a seller writing to another seller's subscription;
  - for sellers and `service_role`, a date before the previous month. The operator may record any month from December 2026.
  - *Reason:* this matches spec 14's one-month catch-up, and an older month is a finance decision.
- **Corrections:** a record with `corrects = <id>` and a required `reason` replaces the original's quantity. It does not add to it.
  - Only the head of a chain can be corrected (a unique index on `corrects`), and a correction may itself be corrected.
  - A quantity of 0 cancels the original.
  - The effective usage is every record that nobody has corrected.
  - *Reason:* integrations resend the true figure, not a delta, and a replacement chain shows who changed what.

### 5. Rating: a new `usage` job, just before `invoices`

- **The night gains a thirteenth job, `usage`**, after `tax-rules` and before `invoices`. It calls `rate_usage(p_as_of)`.
  - *Reason:* the month's usage has to be rated before the invoice that carries it is raised, and rating as its own job means a fault in it is logged on its own line. The other twelve jobs keep their order.
- **What `rate_usage` does:**
  - **Closing a month.** On or after the 1st, for every subscription meter in force last month on a subscription that was active or suspended during that month (cancelled ones too, if they have usage in it), it writes one `usage_charges` row for that month and meter, unless one already exists:
    - columns: `kind 'usage'`, `state 'pending'`;
    - figures: `quantity`, `included`, `billable`, `amount`, `breakdown jsonb` (per tier: quantity, price, amount), `currency`.
    - The row is written even at zero, so "rated" is a fact that can be checked.
  - **Re-rating.** For every month already rated, it compares the effective total now with the total the month was charged for.
    - While the month's charge is still `pending`, it is restated in place.
    - Once it is `invoiced`, an `adjustment` charge is written for the difference in amount: the re-rated month, at that month's ladder and allowance, less everything already charged for it. The difference can be positive or negative.
  - It is idempotent. It never touches an invoiced charge. It returns `{rated, restated, adjustments, skipped}`.
- **Late records** (for a month already invoiced) are handled the same way: the re-rate turns them into an adjustment on the next invoice.
  - *Reason:* one rule for corrections and late usage, and a raised invoice is never changed.
- **Running usage** for the current month is computed on read by `usage_to_date(subscription)` (stable, SECURITY INVOKER) and is never stored.
  - *Reason:* an estimate that is written down gets mistaken for a bill.

### 6. Invoicing: usage rides on the month's `-S` invoice

`bill_account_subscriptions` (latest copy, from 20261217100000) changes in four places only:

1. **The loop** also takes account-currencies that have `pending` usage charges, so the last month of a cancelled subscription is still billed.
2. **The skip rule.** An account-currency is skipped with the reason "Usage for <Mon YYYY> is not rated yet", and retried the next night, when a meter in force last month has no `usage` charge for it. The "already billed" skip counts pending charges too.
   - *Reason:* one invoice per month that carries everything, never a flat invoice now and its usage a month later.
3. **After the part-month lines,** every pending charge for the account-currency up to the billed month is added to the `-S` invoice, and its state becomes `invoiced`:
   - a usage charge or a positive adjustment becomes a line of the new kind `usage`;
   - a negative adjustment becomes a `credit` line with a negative amount;
   - each line carries `usage_charge_id` (new, unique) and `covers_month`;
   - `quantity` and `unit_price` are null, and the description says it all, for example "IoT Connect 2 GB — Data, Dec 2026: 912.4 GB used, 800 GB included, 112.4 GB at 0.80" or "Correction to Nov 2026 data usage: −14.2 GB".
   - `-S2` invoices carry flat lines only.
   - *Reason:* one place where usage meets an invoice.
4. **`close_subscription_invoice`** (copied) puts `subscription` lines in `recurring` and the rest in `oneoff`. An invoice with no usage reads exactly as before.
   - **The floor:** if credits would take an invoice's net below 0, only enough credit is applied to bring it to 0. The rest of the charge stays `pending`, split into what was applied and what remains, for the next invoice.
   - *Reason:* a negative invoice is a refund, which this spec does not do.

### 7. Currency and FX

- **Usage is priced and invoiced in the subscription's currency**, so rating needs no conversion.
- The invoice records its USD rate as today (`open_subscription_invoice`), and settlement converts each usage line at that rate, as it does flat lines.
- *Reason:* the buyer sees the currency they signed in, and the seller's statement agrees with the bill.
- **A missing rate** behaves as today: the invoice is skipped, and the pending charges wait for it.

### 8. Tax

- **Usage and credit lines are taxed with the invoice.** The rate is the one `open_subscription_invoice` chose (the market's, or nil with the printed reason for reverse charge or exemption), applied to the net that now includes them.
- **E-invoicing** clears the whole invoice as today. The usage lines are ordinary lines.
- *Reason:* one rate per invoice is how every subscription invoice works. The tax on a later correction follows the invoice it lands on (see the risks).

### 9. The seller's settlement line

- **`settle_subscription_line` and `write_subscription_settlement_line`** (latest copies, 20261216100000; spec 30 does not change them) also take `usage` lines.
  - One settlement line is written per usage invoice line, with id `SL-U-<line>`, `source 'subscription'`, and the date taken from `covers_month`.
  - It is converted at the invoice's rate and charged commission from the product's category plan.
  - Held when there is no rate, no terms or no plan, exactly as flat lines are.
  - *Reason:* a usage charge is the same sale as the flat charge, only measured.
- **A credit line from a usage adjustment** reduces the seller's line for the month it corrects, through spec 15's refund path:
  - while the original is unsettled, the amount is added to its `refunds`;
  - once it is settled, an `SL-RF-` line goes into the seller's open period;
  - each application is recorded in `settlement_refund_applied`.
  - *Reason:* it reuses the one tested way that money goes back to a buyer, and no negative settlement line is invented.
- **Aventa's own subscriptions** (no `partner_id`, such as `SUB-7783`) settle nothing, as today.
- **The ledger** posts through `post_settlement_line` (spec 30's latest copy), unchanged.

### 10. Disputes

- **A buyer disputes usage through the existing invoice dispute.** On a usage line, "Dispute this usage" calls the existing `disputeInvoice` with the note filled in: the meter, the month and the quantity.
  - That stops the chasing and opens the `invoice` case on the operator's desk.
  - *Reason:* one dispute desk (20260808310000), with its owner, clock and outcome. A second, line-level dispute record would need its own dunning rules.
- **Upholding it** means recording a correction, by the operator or the seller. The re-rate puts the credit on the next invoice, and the case is resolved with a link to the correction. Nothing on the disputed invoice changes.
- **Before an invoice is raised,** the buyer sees running usage and raw records (decision 11), so most questions can be asked while the month is still open.

### 11. What each side sees

Everything below is built from the shared design system only: `PageHeader`, `SectionCard`, `KpiCard`/`KpiRow`, `Table`/`Td`/`Id`, `Drawer`, `Tabs`, `StatusPill`, `RowActions`, `Callout`, `EmptyState`, `Modal`/`FormField`, `ConfirmDialog` and the `charts` `ColumnChart`. There are no one-off styles. Each screen degrades gracefully before the migration: no tables means no section and no error.

- **The business buyer:**
  - **Billing › "Usage this month"** (`SectionCard`): one row per metered subscription in scope (spec 31's RLS decides which). It shows the meter, used against included (a `KpiCard` with a progress figure), the estimated charge to date from `usage_to_date`, and "last record received".
    - The row's `Drawer` shows records by day (`ColumnChart`), and corrections with their reason.
  - **The invoice detail:** usage lines with their tier breakdown, credit lines as "Credits and adjustments", and "Dispute this usage".
  - **The bill PDF** fills spec 20's `usage` section from `usage` lines and `credits` from `credit` lines. The hard-coded 0 goes.
- **The seller:**
  - **New "Usage" screen**, with three tabs:
    - **Meters:** the offer on each of their listings, edited through `save_product_meter` with the ladder validated.
    - **Records:** what they sent, filtered by subscription, meter and month, with "Correct…" (a `Modal` with a required reason) and "Record usage" for a single record.
    - **Ingest log:** the batches, with their refusals.
  - **Renewals:** gains a "Metered" `StatusPill` on subscriptions with meters.
  - **Statement lines:** show usage lines as "Usage · <meter> · <month>".
- **The operator:**
  - **New "Usage" screen** in the Billing area, next to Dunning, with four tabs:
    - **Not yet rated or invoiced:** pending charges, skipped account-currencies with the reason, and charges older than one month.
    - **Subscriptions with meters:** attach or change a meter from a month start.
    - **Records and corrections:** any subscription, with "Record usage" on behalf of a seller or Aventa.
    - **Ingest log.**
  - The Scheduled jobs screen and `src/lib/jobLog.ts` summarise the new job as "{n} meters rated, {m} adjustments" or "Nothing to rate".
- **Reports (spec 28):** a new `report_usage(filters)`, SECURITY INVOKER, adds one entry to each of the operator's Finance set, the seller's set and the business set in `src/lib/reports/consoles.ts`.
  - Its rows are by month, account (company name), subscription, meter, seller and currency: quantity, included, billable, amount, and whether it was invoiced.
  - `report_totals` (latest copy, 20261216200000) gains only that name in its list.
- **Help articles:** `op-jobs` is updated to thirteen jobs, with "Usage, before Invoices". `op-usage`, `pt-usage` and a paragraph in the business billing article are added.

### 12. Personal data and access (spec 25)

- **No new personal data.** The new tables hold ids, company names, quantities and amounts. `recorded_by` holds the actor label from `requirement_actor()`. Nothing is added to `pii_columns`.
- **Any name a screen shows** (a buyer user who raised a dispute, a seller user who corrected a record) is read through `enterprise_users_protected` or `partner_users_protected`. No tagged column is read from a base table.
- **RLS on every new table:**
  - **Operator:** reads all.
  - **Seller:** reads `partner_id = current_partner_id()` (the copied column, so a seller never needs to read `enterprise_subscriptions`).
  - **Account members:** read rows whose subscription they can read, as `exists (select 1 from enterprise_subscriptions s where s.id = subscription_id)` under the caller's own RLS, so spec 31's unit scope applies unchanged.
  - **Writes:** none directly. Every write goes through the definer RPCs, which check the persona and ownership.
- **Grants:**
  - `record_usage`: `authenticated` and `service_role`;
  - `save_product_meter`, `attach_subscription_meter`, `usage_to_date`, `usage_ladder_problems`: `authenticated`;
  - `rate_usage` and the trigger functions: revoked from `public`, `anon` and `authenticated`.

### 13. Flat subscriptions stay exactly as they are

- **A subscription with no `subscription_meters` row** is billed by the same statements as before. Its lines are identical: same ids, descriptions, amounts, `covers_month`, header, tax and due date.
- **Invoice headers:** `oneoff` stays 0 on an invoice with no usage, so `recurring` and `total` are unchanged.
- **The new skip rule** only applies to an account-currency that has a meter.
- **The demo:** the migration attaches two meters, so only those two subscriptions change, and only from December 2026:
  - `SUB-7783` IoT Connect 2 GB: Data, 2 GB per SIM pooled, then 0.80/GB up to 500 GB and 0.50/GB beyond. This is Aventa's own, so it settles nothing.
  - `SUB-7784` ClearVault Mail Defence (PTR-1010): Archive storage, 10 GB per mailbox, then 0.05/GB. This exercises seller settlement.
  It seeds December usage records for both, so the screens have running usage. Nothing is rated until 1 Jan 2027.
- *Reason:* the user's own invoices on file must not move.

### Recorded by the controller (2026-12-22)

- **A stuck account is held for at most three nights.** If the same account's usage still cannot be rated on the third night, `invoices` raises its `-S` invoice with the flat charges only, and the unrated month goes on the next invoice as an adjustment once it rates. The fault stays open on the operator's Scheduled jobs screen and in `usage_charges` until it does. A flat bill is never held for more than three days by usage.
- **Late usage is said, not hidden.** A record that arrives after its month was rated is accepted, shown to the seller and buyer as "billed next month", and rated as an adjustment.
- **Thirteen nightly jobs.** The README's nightly table and memory change from twelve to thirteen in the same push as the merge.

## Not changing

- Shopper subscriptions, consumer bills, `renew_subscriptions`.
- `products.model`, `product_prices`, price books, checkout, requisitions and baskets.
- How a flat subscription is priced, renewed, suspended, part-month billed or `-S2` billed.
- `mark_overdue_invoices`, dunning, the dispute desk's tables and triggers, and how an invoice is paid.
- The tax engine, `clear_einvoice`, regimes.
- The settlement run, statements, commission plans (spec 23), `post_settlement_line`, and the GL mapping.
- `account_exposure` (spec 30). Pending usage is not counted until it is invoiced (see the risks).
- Usage alerts (for example "80% of allowance"), prepaid balances, volume pricing, account price-book overrides of a ladder, and CSV upload. These are later work if asked for.

## Migration (for the user to apply)

`20261219100000_usage_billing.sql`. It applies after specs 29, 30 and 31 (20261216300000, 20261217100000, 20261218100000). It is one transaction and idempotent, and it copies the latest version of every function it replaces.

**Contents:**

- **Tables:**
  - `product_meters`;
  - `subscription_meters`;
  - `usage_records`, with a unique `(subscription_id, external_id)`, a unique `corrects`, and the no-update/no-delete guard;
  - `usage_ingest_log`;
  - `usage_charges`, with a unique `(subscription_id, meter, covers_month)` where `kind = 'usage'`, and a `state` check `pending | invoiced`.
  Each has RLS and explicit grants as in decision 12.
- **Columns:**
  - `enterprise_invoice_lines.usage_charge_id` (unique, FK);
  - the `enterprise_invoice_lines.kind` check widened to add `usage`.
- **Functions, new:**
  - `usage_ladder_problems`, `rate_ladder` (graduated rating, immutable), `save_product_meter`, `attach_subscription_meter`, `record_usage`, `usage_to_date`, `rate_usage`, `report_usage`;
  - the copy-meters trigger on `enterprise_subscriptions`;
  - the stamp trigger on `usage_records`;
  - `settle_usage_credit`, which applies a credit line to its month's settlement line through spec 15's refund helper.
- **Functions, replaced** (latest copies, only the stated changes):
  - `bill_account_subscriptions` (20261217100000);
  - `close_subscription_invoice` (20261128100000);
  - `settle_subscription_line` and `write_subscription_settlement_line` (20261216100000);
  - `report_totals` (20261216200000);
  - `run_nightly` (20261214300000): the `usage` job before `invoices`, thirteen jobs.
- **Help articles:** `op-jobs` updated, and `op-usage` and `pt-usage` added.
- **Demo:** the two offers and meters, and December records (decision 13).

**Self-check, last, inside a savepoint rolled back with `ZZ999`.** Personas are set with `set_config(…, true)` inside the savepoint. Every case is built on its own `ZZ` account, subscriptions and products:

1. **Ladder:** `rate_ladder` on a graduated ladder over an allowance gives the hand-worked amount. The boundary unit is priced in the lower tier, and one more unit never lowers the amount. `usage_ladder_problems` names a descending ladder, a second open tier and a negative price.
2. **Idempotency:** a batch with a good record, the same record again, the same external id with another quantity, a future date and another seller's subscription returns `accepted, duplicate, refused, refused, refused`. Exactly one row is written, and one `usage_ingest_log` row.
3. **Corrections:** a correction replaces, not adds. A second correction of the same original is refused, and correcting the correction works. A seller cannot correct a record on another seller's subscription.
4. **Rating:** `rate_usage` on the 1st writes one `usage` charge per meter, including a zero one, with its breakdown. A second run writes nothing.
5. **Restating:** a correction before invoicing restates the pending charge in place, and writes no adjustment.
6. **Invoicing:** `bill_account_subscriptions` puts the flat line and the usage line on one `-S` invoice. `recurring` is the flat part, `oneoff` is the usage, and tax is on both. The charge becomes `invoiced` with `usage_charge_id` set.
7. **Not rated yet:** an account-currency with a meter but no charge for the month is skipped with "not rated yet", and no invoice is raised for it.
8. **Late usage and corrections after invoicing:** a late record writes a positive adjustment, which becomes a `usage` line on the next `-S`. A downward correction writes a credit line. A credit larger than the next invoice's net is applied only to 0, and the rest stays pending.
9. **Settlement:** the usage line writes `SL-U-<line>` at the invoice's rate. The credit line reduces it through the refund path while it is unsettled, and writes an `SL-RF-` once it is settled. No negative settlement line exists. No fault is recorded.
10. **Flat subscriptions unchanged:** for a `ZZ` account with only flat subscriptions, the invoice and lines raised now equal, field for field, those raised by the pre-migration body of `bill_account_subscriptions`. The migration captures that body by digest at the start, and the self-check compares the two runs inside nested savepoints.
11. **RLS:** a buyer outside the subscription's unit reads no records. A seller reads only their own. A buyer cannot call `rate_usage` or write any new table directly. `anon` can execute nothing new.
12. **The night:** the night's definition lists thirteen jobs with `'usage', 'invoices'` adjacent, and `'tax-rules'` before both.

**On live data, the self-check NOTICEs and skips, and never aborts.** These cases are reported in a NOTICE and the check goes on:

- a live subscription with `unit_price = 0` and no meter;
- a product whose unit text suggests metering (`per GB`, `per SMS`) but has no offer;
- an existing invoice line of kind `credit`;
- a seller with no settlement terms, for whom case 9 cannot be built (it is skipped and named);
- a market with no USD rate for the case's currency (it uses USD instead, or is skipped and named).

Only a defect in the migration's own objects raises.

**Init-plan rule:** no IF ever calls a writing function (`record_usage`, `rate_usage`, `bill_account_subscriptions`, `attach_subscription_meter`) together with scalar subqueries that read what it wrote. Each call is made on its own statement into a variable, and its effects are read in the next statement.

## Tests

- **Unit (`src/lib/usage.ts`):**
  - graduated rating, the same cases as the SQL `rate_ladder`, shared as fixtures so the client estimate and the database agree;
  - the ladder's problems;
  - allowance from quantity;
  - the line description and tier breakdown wording;
  - the floor on credits.
- **DOM:**
  - the buyer's "Usage this month" section and drawer, the usage and credit lines on the invoice detail, and "Dispute this usage" filling the note;
  - the seller's Usage screen (meters editor with validation, records, "Correct…" requiring a reason, the ingest log);
  - the operator's Usage screen (each tab, attaching a meter);
  - the bill's `usage` and `credits` sections;
  - the job log summary;
  - graceful degradation before the migration on every one.
- **Migration (text checks):**
  - each replaced function is the latest copy with only the stated changes;
  - `run_nightly` has thirteen jobs, with `usage` immediately before `invoices`;
  - grants and revokes as in decision 12;
  - no base-table read of a tagged column;
  - the init-plan rule;
  - the self-check is wrapped in a savepoint with `ZZ999`, and its only raises are its own.
  - `nightly.migration.test` is updated from twelve jobs to thirteen.
- **After apply (live, read only):**
  - `subscriptionBilling.integration`, `nightly.integration` and the settlement integration test are run again;
  - the November `-S` invoices raised on 1 Dec are unchanged;
  - `SUB-7783` and `SUB-7784` have meters and December records;
  - a buyer and a seller can call `record_usage` only as decision 4 allows.

## Order

- **Branch:** `usage-billing`. Implement it after specs 29, 30 and 31 are merged and their migrations applied, because it copies spec 30's `bill_account_subscriptions` and sits on spec 31's RLS.
- **Steps:**
  1. ladder and rating functions, with their unit tests;
  2. tables and `record_usage`;
  3. `rate_usage` and the night;
  4. invoicing;
  5. settlement;
  6. screens;
  7. report and help articles.
- The migration is for the user to apply.
- **On merge:** update the README ("What changed recently", and the nightly table now has thirteen jobs), `backlog.md` and memory ("thirteen nightly jobs: reminders first, tax-rules then usage before invoices").

### Risks to watch

- **A stuck account.** Under decision 6's skip rule, a persistent rating fault holds back that account's whole monthly invoice, flat part included. The job log and the operator's Usage tab show it. If it bites, the fallback is to invoice flat lines after N nights.
- **Usage that arrives after midnight on the 1st** lands as an adjustment a month later. Integrations need to send by the end of the month. A grace window would mean moving the invoice date, which this spec avoids.
- **Credit exposure** does not see pending usage, so a heavy user can run past their credit limit within the month before the invoice says so (spec 30).
- **Tax on corrections.** The tax on a correction follows the invoice it lands on. If a market's rate changes between the month corrected and the next invoice, the credit is taxed at the new rate. This is rare, and it is noted on the line.
- **Seller-reported usage is trusted.** The marketplace has no independent meter except for Aventa's own network feed. Disputes and the correction trail are the control.
- **The demo** gains two metered subscriptions, and SmartBuild's January invoice will be larger than its flat total. The credit tests that rely on SmartBuild being over its limit should still hold, but they need re-running.
