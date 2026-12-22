# Spec 35: channel and reseller sales, with reseller commissions

On 2026-12-22 the user asked for "Channel and reseller sales with reseller commissions (L)" and left the decisions to Claude. They are recorded below, each with a one-line reason.

The work comes in two phases. Phase 1 is buildable on its own and is what migration `20261223100000` covers. Phase 2 is listed at the end of Decisions so that nothing in phase 1 blocks it.

## Today

Several pieces exist, but none of them pays anyone for bringing a sale.

- **Beacon Reseller Co (PTR-1009).** A live seller in Kenya and the UAE, suspended in India. Its approved category is `partner`, and its plan is `CP-RESELL-T2` ("Reseller — tier 2", model "Wholesale discount off list", 14% rising to 17% from USD 120,000). In settlement this plan is the marketplace's take on Beacon's own listings: SKU-7004/7009 (packs sold to other partners) and SKU-7010/7011 (IoT connectivity sold to consumers, which Beacon renews). `partners.type` is the free text 'Reseller'. Nothing records Beacon as a reseller of anyone else's goods.
- **Wholesale (buy-resell, off-platform).** `partner_purchase` is a standing order for a product on the partner shelf (`audiences` includes `partner`). `partner_charge` is one month of it, netted against the partner's settlement up to what the period owes, through `partner_charge_recovery`. `partner_wholesale_accruing` projects it (20260810100000, 20260810170000). Beacon holds PP-1009-01, a 500-line pack at USD 3,900 a month, "the lines we resell under our own brand". The end customer is Beacon's, invoiced by Beacon, and invisible to the marketplace.
- **Renewals.** `renewal_vendor(product)` says who renews a subscription. `report_renewal`, `vendor_renewal_book` and `vendor_reported_charges` (20260810240000, 20260810260000, 20261113300000) let a vendor such as Beacon report renewals it took itself. The marketplace never collects that money, so no settlement line exists for it.
- **Partner tiers.** `partner_tiers` (Bronze, Silver, Gold, Platinum) are awarded, not computed. They carry `rate_relief`, which is shown on screens and applied nowhere in settlement.
- **Commission (spec 23).** Plans live in `commission_plans` (base rate plus a `tiers` ladder). `partner_category_plans` holds one accepted plan per seller and category, with propose, accept and withdraw. `commission_plan_on` and `commission_rate_on` price a line at the seller's trailing twelve-month gross. Every plan is a rate the marketplace takes from a seller. None is a rate the marketplace pays out.
- **Settlement lines (spec 15, 20261216100000).** A delivered or activated part writes one `settlement_lines` row per item, with `source` set to 'order', 'subscription' or 'refund'. Each line holds gross in USD, tax, commission, fees, refunds and net, where `net = gross - commission - fees - refunds` and every figure is at least 0. `post_settlement_line` posts it through `gl_mapping`. Its latest copy is in 20261217100000 (spec 30), which posts on-account orders to 1100. Late lines move into the open period, a refund after settlement writes a refund line, and faults go to `settlement_line_faults`. The marketplace's own items (`products.partner_id is null`) write no line.
- **The run (persona-fixes, 20261217200000, not on main yet).** Each seller's periods are settled in their own subtransaction. A statement below zero carries the shortfall forward through `settlement_payout_leg`, never paying below zero and recovering the debt from later periods.
- **Orders** carry no channel. Spec 22's risk signal `channel` is marked unavailable for that reason.
- **Onboarding (spec 21).** Requirement sets are per audience ('seller', 'business', 'shopper') and market, versioned and published by the operator. Seller progress is tracked in `onboarding_gates` and evidence in `onboarding_documents` (keyed by gate). The gates are read in 14 migrations and four modules to decide a seller's lifecycle.
- **Personal data (spec 25).** Buyer names, emails and addresses on `orders`, and names, emails and phones on `enterprise_users` and `consumer_profile`, are tagged. They are read through `<table>_protected` views. Adding a column to a tagged table must call `pii_build_view('<table>')`. A business's company name (`enterprise_accounts.name`) is not tagged.
- **Other specs it meets.** Spec 30 pay on account: the seller is settled on delivery whether or not the invoice is paid. Spec 31 business units: a business is a tree, but invoices, credit and preferences stay account-wide. Spec 33 escrow (migration 20261221100000): its spec is not written yet, so this spec states a rule that holds whatever escrow decides (decision 5.4). Spec 28 reports: one framework, with a report list in `report_totals`.

What is missing is a reseller in the referral sense: someone who brings a customer to the marketplace, where the sale is then made, fulfilled and paid as usual, and who is paid a commission for it.

## Decisions

### 1. The two models

- **Phase 1 is referral (agency) only.** The reseller brings the customer. The original seller (or Aventa, for its own products) still sells, fulfils and is paid exactly as today. The reseller earns a commission on attributed sales.
  - *Reason:* this is the part that does not exist at all, and it changes no one's price, stock or fulfilment.
- **Buy-resell off the platform stays as wholesale, unchanged.** A reseller that buys in bulk and sells under its own brand to its own customers uses `partner_purchase`, as Beacon does today. The reseller programme screen shows its wholesale charges beside its commission, as one money picture, read from the existing tables.
  - *Reason:* the marketplace is not party to the resale, so there is nothing to attribute or settle beyond what wholesale already does.
- **Buy-resell on the platform (a reseller listing someone else's product at its own price) is phase 2.** It is defined in section 10.
  - *Reason:* a reseller selling on the platform is the seller of record, and that already works (Beacon sells SKU-7011). The missing piece is a per-unit wholesale cost owed to the upstream seller, which needs a new charge kind and a second settlement line. That is a phase of its own.
- **One reseller per order. No splits, no tiers of resellers.**
  - *Reason:* one name per sale keeps disputes, clawbacks and statements simple, and nobody has asked for sub-resellers.
- **The customer pays the same price.** Attribution never changes a price, discount, price book or approval.
  - *Reason:* a commission paid by the marketplace must not reach the buyer as a different total, or two buyers would pay differently for the same thing.

### 2. Becoming a reseller (a role on a partner)

- **New table `partner_roles`.** Columns: partner_id, role (check `role in ('reseller')`), state (`applied`, `active`, `suspended`, `ended`), requirement_version_id, applied_at and applied_by, approved_at and approved_by, suspended_at and suspended_reason, ended_at and end_reason, seeded. There is one row per partner and role.
  - *Reason:* a role has a lifecycle and evidence. `partners.type` is a free-text description and cannot carry either. A partner can be a seller and a reseller at once, as Beacon is.
- **Who may apply.** Any live partner (`partners.status = 'live'`, KYB and bank already cleared as a seller). A company that only wants to resell first onboards as a partner. The existing 'Reseller' type in Apply to sell already leads there. It then applies for the role.
  - *Reason:* KYB, bank, tax and settlement terms are what pay a reseller, and they exist only on a partner. Asking for them twice would duplicate spec 21.
- **The requirements come from spec 21.** The `audience` check on `onboarding_requirement_sets` and `onboarding_requirement_templates` is widened to include 'reseller'. The migration seeds a published `default` reseller set, version 1, with three steps:
  1. **Reseller agreement** (applicant). Document: the signed reseller agreement (required). The step also needs an accepted all-categories reseller plan (section 4).
  2. **Customer data undertaking** (applicant). Document: the reseller's undertaking that it receives company names and sale figures only, and will not contact shoppers outside the marketplace (required).
  3. **Programme review** (marketplace, decided by Partner management). The desk checks how the reseller will promote the marketplace and its brand use. No document.

  Markets may publish their own reseller sets, as for sellers.
  - *Reason:* the operator already manages requirements per market there. A reseller agreement is a regulated document in some markets (for example, agency rules), so it belongs in the same versioned place.
- **Progress is tracked apart from the seller's gates.** New tables `partner_role_steps` and `partner_role_documents` hold the steps copied from the stamped version when the role is applied for. They record status (pending, submitted, cleared, waived) and who decided and when. Files go in the existing evidence bucket under a `roles/` prefix. Dual control and waivers follow the step's flags, as gates do.
  - *Reason:* `onboarding_gates` decides a seller's lifecycle in 14 migrations and four modules. Reseller rows in it would make every one of them filter or misreport.
- **Activation.** `activate_partner_role(role_id)` is operator only. It refuses until every step is cleared or waived and an all-categories reseller plan is accepted. It then sets the role to `active`.
- **Suspend and end.** `suspend_partner_role` and `end_partner_role` are operator only and need a reason. A suspended or ended reseller attracts no new attribution. Lines already earned stay payable, and clawbacks still apply.
  - *Reason:* stopping new business is the sanction. Withholding money already earned would be a dispute in itself.

### 3. Attribution

There are three ways a sale is attributed in phase 1, and one is deferred.

- **(a) Referral link or code.** `reseller_links` columns: id, reseller_id, code (unique, `^[A-Z0-9-]{4,20}$`), label, target (`home`, `category` or `product`) and target_id, created_at and created_by, retired_at.
  - The URL is `/?ref=CODE` (or a link straight to the category or product with `ref`). The storefront keeps the code in the browser until the visitor signs in, wrapped in try/catch so a blocked storage only loses the referral.
  - On sign-in, the app calls `record_referral(code)`, which writes `reseller_referrals`. Columns: id, link_id, reseller_id, customer_kind ('business' or 'shopper'), customer_ref (account id, or shopper user id), first_seen_at, expires_at (`first_seen_at` plus 30 days), state (`open`, `converted`, `expired`, `conflict`, `ignored`), and converted_order.
  - *Reason:* the referral is recorded on the server against a signed-in customer, so it survives devices. An anonymous visitor never writes anything.
- **(b) Assigned customer.** `reseller_customers` columns: id, reseller_id, customer_kind, customer_ref, basis (`link`, `operator`), starts_on, ends_on, ended_reason, created_by.
  - A partial unique index allows **one active assignment per customer**.
  - The operator can assign a business account directly (`assign_reseller_customer`), for a customer the reseller brought offline. The note is required and audited.
  - *Reason:* B2B resellers mostly bring companies, not clicks.
- **(c) The first attributed order converts a link into an assignment** for 12 months from that order.
- **(d) Deferred to phase 2: the reseller places the order for its customer** (assisted ordering through quotes). See section 10.
  - *Reason:* the reseller would have to act inside the customer's account. That needs its own permissions design, and spec 6 quotes are the natural route.

**Precedence, applied when an order or a business subscription is inserted:**

1. An active assignment for the customer (business: `orders.account_id`; shopper: `orders.user_id`) to an active reseller.
2. Otherwise, the customer's **first** open referral that has not expired, to an active reseller.
3. Otherwise, the order is direct.

- *Reason:* the reseller who first brought a customer keeps them, so resending links to someone else's customer earns nothing.

**How long attribution lasts.**

- **A referral** lasts 30 days from first sight.
- **An assignment** lasts 12 months, and every attributed order moves `ends_on` to that order's date plus 12 months.
- **An inactive customer** lapses back to direct after 12 months with no attributed order.
- Expiry is a date compared on read, so no nightly job is needed. The count stays at twelve.
- *Reason:* a relationship the reseller keeps alive keeps paying. One it abandons frees the customer.

**Conflicts.**

- A second reseller's code, used by a customer who already has an open referral or an assignment, is recorded with state `conflict` against the current holder. It attributes nothing.
- The losing reseller sees the conflict on its Customers tab and may raise a dispute (section 7).
- *Reason:* the conflict is on record, so a dispute has evidence. Silently dropping it would leave the second reseller unable to argue.

**Rules that always apply.**

- **No commission on the reseller's own items.** An item whose seller is the reseller earns nothing.
  - *Reason:* the reseller is already paid as the seller.
- **Units.** For a business, attribution is per account, whatever unit (spec 31) the buyer sits in.
  - *Reason:* units are internal structure, and invoices and credit are per account.
- **What is stamped on the order.** A BEFORE INSERT trigger, `stamp_order_channel`, sets new columns `orders.channel` ('direct' or 'reseller', default 'direct'), `orders.reseller_id`, `orders.reseller_basis` ('assigned' or 'link') and `orders.reseller_link_id`. Business subscriptions get the same columns on `enterprise_subscriptions`. One function, `order_reseller_for(account, user, on)`, is read by both. The migration calls `pii_build_view('orders')` after adding the columns, and none of them is personal data.
- **No backfill.** Attribution starts with orders placed after the migration.
  - *Reason:* paying commission on past sales would move money nobody agreed to, on periods already settled.
- **Spec 22.** The `channel` risk signal becomes available, with examples 'direct, reseller', so the operator can write a rule on reseller orders. No rule is added. The implementation checks that scoring reads the stamped row (or calls `order_reseller_for` where it scores before insert).

### 4. Reseller commission plans (reusing spec 23)

- **Same table, new kind.** `commission_plans` gains `kind` ('take' or 'payout', default 'take') and `recurring_months` (null for 'take', 1 to 36 for 'payout', default 12).
  - The Commission plans screen gains a Kind filter.
  - `save_commission_plan` (latest copy) accepts both fields, and versioning, retiring, the 0–100 rate check and the ascending ladder rule apply unchanged. `fees`, `cycle` and `hold` stay required text: a payout plan says "None", "With your settlement" and "Refunds within 180 days are clawed back".
  - *Reason:* one ladder, one editor and one versioning rule. `commission_rate_on` reads a payout ladder exactly as it reads a take ladder.
- **Agreements live in a separate table.** `reseller_category_plans` has the same shape as `partner_category_plans` (proposed, accepted, superseded or withdrawn, effective_from, ended_at, accepted on behalf with a note, seeded), except that `category_id` may be null, meaning all categories. It has its own `propose_reseller_plan`, `withdraw_reseller_plan`, `accept_reseller_plan` and `reseller_plan_on(reseller, category, on)`. The lookup is the category's accepted row, else the all-categories row, else none.
  - *Reason:* `partner_category_plans` is read 75 times in spec 23's migration, and a role column there would put every seller's settlement at risk. A parallel table leaves seller pricing untouched.
- **Guard triggers keep the two apart.** A trigger on `partner_category_plans` refuses a 'payout' plan, and one on `reseller_category_plans` refuses a 'take' plan.
  - *Reason:* this adds triggers only, with no change to spec 23's functions.
- **Tiers.**
  - **What counts.** A reseller's step on the ladder uses its trailing twelve-month attributed sale value: the sum of `sale_value` on its commission lines (section 5), less what was clawed back, across all categories.
  - **When it is set.** The rate is fixed when the line is written, with no nightly repricing.
  - **What the screen shows.** A reseller sees the next step and how far away it is.
  - *Reason:* a rate the reseller saw on a line should not change under it. Tier progress applies to the next sale.
- **Partner tiers stay separate.** `partner_tiers` (Gold and the others) are not used for reseller commission.
  - *Reason:* they are awarded, apply to no rate today, and two ladders on one sale would be impossible to explain.
- **Seed plans.** The rates are kept below the matching take rates, so the cap (section 5) rarely bites:

  | Plan | Category | Ladder | Recurring months |
  |---|---|---|---|
  | CP-CHAN-STD "Channel — standard" | all | 4% from 0, 5% from 100,000, 6% from 300,000 | 12 |
  | CP-CHAN-DEVICE "Channel — devices" | device | 2% from 0, 3% from 250,000 | 12 |
  | CP-CHAN-SAAS "Channel — subscriptions" | security | 6% from 0, 8% from 100,000 | 12 |

  `CP-RESELL-T2` and `CP-RESELL-T3` are not touched. They remain the take on those partners' own listings. Their name is misleading, but renaming them is out of scope.

### 5. Commission, who pays it, recurring commission, clawback

**5.1 Who pays.**

- **The marketplace pays, out of its own commission.** For a third-party item, the payment comes out of the marketplace's commission on that line. For Aventa's own items, it comes out of the marketplace's revenue. The seller's settlement line, rate, fees and net are exactly what they would be without a reseller.
  - *Reason:* the seller agreed its plan under spec 23, and a channel is the marketplace's acquisition cost. Taking it from the seller would need a new agreement for every sale.
- **The cap.** On a third-party item, the reseller's commission is capped at the marketplace's commission on the seller's line, and the line records `capped`. Aventa's own items have no cap beyond the plan.
  - *Reason:* the marketplace never pays out more than it earned on the sale.

**5.2 The arithmetic.** For each attributed item, on the day its sale becomes payable:

- **Sale value.** The base is the sale value in USD without tax:
  - for a third-party item, the seller line's `gross - tax`;
  - for Aventa's own item, the same conversion spec 15 uses (order-date rate, latest on or before; tax from the order's `tax_rate`).
  - *Reason:* tax is nobody's revenue, so no commission is paid on it.
- **Rate.** `commission_rate_on(reseller_plan_on(reseller, category, sale_date), trailing_value)`, to two decimals.
- **Amount.** `round(sale_value × rate / 100, 2)`, then the cap. No line is written when the amount is zero, or when no plan applies.
- **The line.** One `settlement_lines` row for the reseller, `source = 'reseller_commission'`, id `SL-RC-<item>`:
  - gross is the amount;
  - commission and fees are 0;
  - refunds start at 0;
  - net is gross less refunds;
  - category and product are those of the item, and `order_ref` is the order's.

  The `source` check is widened to include 'reseller_commission'. The line is dated by `settlement_line_date(reseller, sale_date)`, so the late-line rule of spec 15 applies as it is.
  - *Reason:* the line satisfies the table's existing `net = gross - commission - fees - refunds` check, and the run, which pays by `partner_id`, settles it unchanged.
- **The sidecar.** `reseller_commission_lines` keeps what a reseller and an auditor need: line_id, reseller_id, order_item_id or invoice_line_id, earned_on_line (the seller line, null for Aventa's own items), sale_value, rate, plan_id, capped, month_no (subscriptions), basis and link. Unique on order_item_id and on invoice_line_id.
  - *Reason:* `settlement_lines.order_item_id` is already unique to the seller's line, so the reseller's line cannot reuse it.

**5.3 Keeping seller figures clean.**

- **Volume.** The seller's trailing volume excludes `source = 'reseller_commission'`. The latest copies of `settlement_write_items` and `apply_category_plan_rates` filter it out of their trailing sums. The implementation lists every other `sum(gross)` over `settlement_lines` (reports, tier screens) and filters or splits it.
  - *Reason:* Beacon is both seller and reseller, and its commission must not lift its own seller tier.

**5.4 When a reseller line is written.**

- **Never before the sale is payable.** A reseller line is written only once the line it is earned on is written and not held:
  - **Third-party items.** These follow the seller line. A trigger on `settlement_lines` fires when a seller line is inserted or released unheld, and calls `write_reseller_commission(line)`.
  - **Aventa's own items.** These are written at delivery or activation, by a trigger after spec 15's (`zzz_reseller_on_delivery`), unless escrow (spec 33) holds them, in which case they are written on release.
  - **No USD rate.** No line is written. A fault `reseller:<item>` is recorded, and `retry_settlement_holds` (latest copy) retries open reseller faults.
  - *Reason:* one rule covers risk holds, missing rates, terms and escrow, whatever spec 33 decides. There are no held reseller lines to release separately.

**5.5 Recurring commission on subscriptions.**

- **When a month earns.** Each billed month of an attributed business subscription earns a line, when spec 14 raises its invoice line. This happens from the seller's subscription line for third-party subscriptions, or from the invoice line for Aventa's own. The line id is `SL-RC-S-<invoice line>`.
- **How many months.** Up to the plan's `recurring_months`, counted from the subscription's first billed month. The plan is the one agreed on the subscription's start date.
- **Attribution.** It follows the subscription's stamped reseller, not the customer's current assignment.
  - *Reason:* the reseller who brought the subscription earns its months, and a later reassignment does not take them away.
- **Usage charges (spec 32)** on a subscription invoice count as that month's value.
- **Shopper subscriptions renewed by a vendor** (`report_renewal`) earn nothing after the first sale.
  - *Reason:* the marketplace never collects that money, so there is no line to fund a commission from.

**5.6 Clawback on refunds.**

- **What triggers it.** An approved, partial or refunded refund on an attributed item claws back the same proportion of its commission: `round(amount × refunded / item gross, 2)`. The clawback is never more than what is left.
  - If the reseller line is unsettled, its `refunds` rise.
  - If it is settled, a clawback line `SL-RC-RF-<refund>` is written in the reseller's open period (gross 0, refunds the amount, `refund_of` the original), as spec 15 does for sellers.
- **Applied once.** Each refund is kept in the sidecar, so it is applied only once.
- **Window.** Only refunds approved within **180 days** of the sale are clawed back. After that, the marketplace bears them.
  - *Reason:* a reseller cannot be chased forever, and the window is the hold stated on the plan.
- **Other cases.**
  - **Bad debt.** An on-account invoice that is written off (spec 30) is not clawed back.
    - *Reason:* the seller is not clawed back either, and the marketplace holds the credit risk.
  - **A statement below zero.** A reseller whose period holds only clawbacks gets a negative statement. It is carried forward by `settlement_payout_leg` (persona-fixes) and recovered from later earnings.
    - *Reason:* this is the run's existing rule. It is why this spec waits for persona-fixes.

### 6. Settlement, statements and the ledger

- **Through the existing run.** Reseller lines are the reseller's own lines. They go through `run_settlements_core` unchanged, on the reseller's own settlement terms, cycle, payout currency, withholding and minimum payout.
- **A seller who is also a reseller** (Beacon) gets one statement holding both kinds of line.
- **Layout.** The statement table and layout do not change. The seller and reseller screens split the figures by `source`: "Sales" and "Channel commission".
  - *Reason:* one payee, one statement and one payout. Only the reading of it is new.
- **The ledger.**
  - **New account:** `5040 Reseller commission` (Expense).
  - **New charges:**
    - `reseller.commission`: Dr 5040, Cr 2010.
    - `reseller.clawback`: Dr 2010, Cr 5040.

    Each has a `why` that says the marketplace pays the reseller and the seller's figures are untouched.
  - **The posting functions.** `post_settlement_line` and `settlement_line_unbalanced` (latest copies at build time: 20261217100000 today, spec 33 if it replaces them) post a `reseller_commission` line's gross and refunds through these two charges. They refuse a reseller line with any commission or fees.
  - **The payable.** The 2010 movement of every line still equals its net, so `settle.approved` and `settle.paid` work as they do now.
  - *Reason:* 4010 commission revenue stays the true take, and the cost of the channel is a visible expense, never netted silently.
- **Withholding** is computed on the statement net, as today, in phase 1. A separate rate for commission income (for example India's TDS on commission) is phase 2 and is listed under open risks.

### 7. Attribution disputes

- **Table.** `reseller_attribution_disputes` columns: id, claimant (reseller), holder (reseller or null), customer_kind and customer_ref, order_refs (optional), reason, evidence note, state (`open`, `upheld`, `rejected`), raised_at and raised_by, decided_at and decided_by, decision_note.
- **Raising.** `raise_attribution_dispute` is reseller only. It may be raised within 60 days of the conflict or of the named orders. There is one open dispute per customer.
- **Deciding.** `decide_attribution_dispute(id, outcome, note)` is operator only and audited. If upheld:
  - the holder's assignment ends and the claimant's starts on the decision date;
  - for each named order, the holder's commission is clawed back (refunds, or a clawback line if settled) and the claimant gets a new line `SL-RC-D-<dispute>-<item>` in its open period.

  If rejected, nothing changes.
  - *Reason:* moving money as a clawback plus a new line reuses one mechanism, and it never rewrites a posted line under a different payee.
- **Sellers do not take part.** Sellers are not parties to disputes.
  - *Reason:* their figures never change.

### 8. Screens (shared design system only)

All screens are built from `PageHeader`, `Tabs`, `SectionCard`, `Table`/`Td`, `RowActions`, `Drawer`, `ConfirmDialog`, `Callout`, `StatusBadge`, `Fact`, `KpiCard`, `FilterBar`, `FormField`, `Btn` and the tokens. There are no one-off styles. Each screen degrades gracefully before the migration ("Couldn't load", never demo figures).

- **Reseller (partner console › Trade › Reseller programme, `pt-reseller`).** It is shown to every live partner.
  - **Not enrolled:** a card to join, which leads to the application steps.
  - **Enrolled:** five tabs.
    - **Overview.** KpiCards for earned this period, payable on the next statement, clawed back and attributed sale value over 12 months. Tier progress on the plan ladder. Wholesale charges this period, from the existing tables, linked to Wholesale.
    - **Customers.** Assigned customers with basis, since and ends on, plus conflicts, each with "Raise dispute". A business is shown by company name. A shopper is shown as "Shopper" with a code made per reseller from a hash of the user and reseller, never an id, name or email. Read through definer functions `reseller_my_customers()` and `reseller_my_sales()`, which read no tagged column.
    - **Sales.** Attributed sales with order ref, date, customer label, product, category, sale value, rate, commission, clawed back and state (not yet payable, on statement, paid).
    - **Links.** Create, copy and retire, with referrals and conversions per link.
    - **Disputes.** The reseller's disputes and their state.
  - *Reason:* the reseller needs to see what it earns and why, and nothing about a shopper beyond the fact of a sale.
- **Operator (Partners › Reseller programme tab).**
  - **Resellers.** Each reseller's role state, plan, customers, 12-month sale value and payable. Row actions: Open, Suspend, End.
  - **Applications.** Role steps with the same decision drawer pattern as gates.
  - **Customers.** All assignments, with Assign and End (each with a note).
  - **Disputes.** The queue, with a decision drawer showing both resellers, the referral and conflict history, and the orders.

  The Commission plans tab gains the Kind filter and the Recurring months field. A partner's "Commission by category" panel gains a "Reseller commission" table when the partner holds the role.
- **Seller (Orders, Statement lines).** Orders gain a Channel column and a Channel filter, using a `StatusBadge` such as "Reseller · Beacon Reseller Co". A Callout says: "Sales through a reseller cost you nothing; the marketplace pays the reseller."
  - *Reason:* the seller should know which sales came through a channel, and that its net is unchanged.
- **Business console (Company).** A `Fact` reads "Your reseller: Beacon Reseller Co, since …", with "Ask to end", which opens a support ticket to the desk.
  - *Reason:* the customer can see the relationship and get out of it.
- **Shopper.** No screen. The privacy notice gains one sentence: a reseller who referred you sees that you bought, but not who you are.
- **Report (spec 28).** `report_channel_sales` is guarded by persona: the operator sees every reseller and a reseller sees its own. It has the columns of the Sales tab and is added to `report_totals`.
- **Help.** One partner article and one operator article, at the next free KB numbers.

### 9. Data access

- **Who reads what.**
  - **The reseller.** Reads its own `partner_roles`, `reseller_category_plans` and `reseller_links`. Reads customers, referrals and sales only through definer functions that return labels. It has no select on `reseller_referrals`, `reseller_customers` or `reseller_commission_lines`, because `customer_ref` holds shopper user ids.
  - **The business.** Reads its own active assignment.
  - **The operator.** Reads everything.
  - **Anonymous visitors.** Read nothing.
- **Writes.** All writes go through definer RPCs that check persona and ownership. A missing row and another reseller's row get the same answer.
- **Spec 25.** No new column is personal data. `orders_protected` is rebuilt with `pii_build_view('orders')`. No function reads a tagged column from a base table.

### 10. Phase 2 (not in this migration)

- **Assisted orders.** A reseller raises a quote (spec 6) for its assigned business customer, and the customer accepts it in its own console. The order is attributed with basis 'placed'.
- **On-platform buy-resell.** A reseller lists an upstream product at its own price as a resale listing. It is paid as seller of record on its own take plan. The upstream seller is paid a per-unit wholesale price through a new line source, and the wholesale cost is netted from the reseller.
- **Other phase 2 work:**
  - A referral code captured on a business application (spec 21 form).
  - Notifications for assignments, conflicts and dispute decisions (spec 26 placeholders).
  - Withholding by line source.
  - A combined onboarding path for companies that only resell.
  - Shopper subscription months where the marketplace collects.

### Recorded by the controller (2026-12-22)

- **The self-check raises on its own defects.** The house rule is NOTICE-and-skip only where live data does not allow a step. An assertion about this migration's own behaviour (commission capped at the marketplace's commission, clawback proportional, the seller's net unchanged, reseller lines out of seller volume, the ledger balanced) raises and stops the migration. "SELF-CHECK FAILED" notices are not used.
- **Escrow (spec 33) is now written.** Commission on a protected sale is written when the seller's line is released, not at delivery, and a full refund under protection writes no commission; the build copies spec 33's latest `settlement_write_items` and `post_settlement_line`.
- **Seller volume excludes reseller lines** everywhere a trailing volume is summed (settlement_write_items, apply_category_plan_rates, reports, tier screens). This is part of phase 1, not a follow-up.

## Not changing

- **Seller money.** Seller settlement lines, rates, fees, nets, plans, agreements and the spec 23 functions (only two guard triggers are added).
- **The run.** `run_settlements_core`, `settle_to_date`, statement figures and layout, holdback, reserve, withholding rules and payout currency.
- **Buy-resell and renewals.** Wholesale purchases, charges and their netting. Vendor-reported renewals.
- **Prices.** Prices, price books, discounts, approvals, credit and exposure, invoices to buyers.
- **Tiers and structure.** Partner tiers and their awarding. Business units.
- **Seller onboarding.** Seller onboarding gates and documents.
- **Past orders.** Nothing is attributed retroactively.

## Migration (for the user to apply)

`20261223100000_channel_reseller_sales.sql` applies after spec 34 (`20261222100000`), and after persona-fixes (`20261217200000`) and spec 33 (`20261221100000`) are applied. It is one transaction, idempotent, with the self-check last.

- **Structure:**
  - `partner_roles`, `partner_role_steps`, `partner_role_documents`;
  - `commission_plans.kind` and `recurring_months`;
  - `reseller_category_plans`, `reseller_links`, `reseller_referrals`, `reseller_customers`, `reseller_commission_lines`, `reseller_attribution_disputes`;
  - the new columns on `orders` and `enterprise_subscriptions`, then `pii_build_view('orders')`;
  - the `settlement_lines.source` check widened;
  - account 5040 and the two charges with their mappings;
  - RLS on every new table, and no insert, update or delete grants to anon or authenticated.
- **Functions:**
  - the role functions;
  - the reseller plan functions;
  - `record_referral`, `order_reseller_for`, `assign_reseller_customer`, `end_reseller_customer`;
  - `write_reseller_commission`, `apply_refund_to_reseller`;
  - the dispute functions;
  - the reseller read functions;
  - `report_channel_sales`.
- **Latest copies replaced, and nothing else in them changed:**
  - `post_settlement_line`, `settlement_line_unbalanced`;
  - `settlement_write_items` and `apply_category_plan_rates` (the trailing-volume filter only);
  - `retry_settlement_holds`, `save_commission_plan`, `report_totals`.

  Each is copied from the latest migration on main at build time, and the header names its source.
- **Triggers:**
  - `stamp_order_channel` (orders and business subscriptions, before insert);
  - the reseller line triggers on `settlement_lines`, delivery and invoice lines;
  - the clawback trigger on refunds;
  - the two plan-kind guards.
- **Seed:**
  - the reseller audience `default` requirement set, version 1, published;
  - the three CP-CHAN plans;
  - Beacon Reseller Co enrolled (`partner_roles` active, seeded) on CP-CHAN-STD for all categories, accepted on its behalf with the note "Carried over from the reseller agreement on file (demo)";
  - two links, BEACON-KE and BEACON-IOT.

  No customers are assigned and no orders are attributed. The demo data pass may add some.
- **Risk:** the `channel` signal is marked available.
- **NOTICEs:** the resellers enrolled and their plans, and any partner whose `type` is 'Reseller' but who holds no role (for the operator to invite).

**Self-check, rolled back (ZZ999).** It builds its own ZZ-prefixed fixtures:

- a ZZ business account;
- a ZZ shopper;
- a ZZ reseller with settlement terms;
- a third-party product with an agreed take plan;
- an Aventa product;
- a USD rate.

Where live data cannot supply a fixture (no live partner with terms, no rate for the currency, persona-fixes not applied), it raises a NOTICE naming the item and skips it. Live rows are never changed. It never aborts the migration: each item's failure is reported as `SPEC 35 SELF-CHECK FAILED: <item>: <detail>`, and a closing NOTICE gives the counts passed, skipped and failed. The migration is not verified until the failed count is 0. Writing calls are made in their own statements, into variables, and are never in the same IF as scalar subqueries that read their effects.

1. **Nothing existing moves.** Statements, statement lines, seller lines and spec 23 agreements have the same md5 before and after the migration.
2. **The seller's line is unchanged.** A delivered ZZ order with a reseller writes a seller line identical to the same order without one.
3. **Precedence.**
   - An assignment beats a link.
   - The first open link beats a later one, which is recorded as `conflict`.
   - A referral 31 days old attributes nothing.
   - A suspended reseller attributes nothing.
   - The reseller's own item earns nothing.
4. **Conversion.** A link's first order creates a 12-month assignment, and a later order moves `ends_on`.
5. **Rates.** The category plan is used before the all-categories plan, the tier is read at trailing value, and commission is on sale value without tax, to two decimals.
6. **The cap.** A third-party line is capped at the seller line's commission and marked `capped`. An Aventa item is not capped.
7. **Ledger.** A reseller line posts Dr 5040 and Cr 2010 for its net, and `settlement_line_unbalanced` returns null.
8. **Clawback.**
   - An unsettled line's `refunds` rise in proportion.
   - A settled line gets a clawback line in the open period with `refund_of`.
   - Applying the same refund again changes nothing.
   - A refund 181 days after the sale claws back nothing.
9. **Recurring commission.** Billed months 1 to `recurring_months` each write a line, and the next month writes none.
10. **Late lines.** A sale dated in a settled period lands in the open period with `late_from`.
11. **The run.**
    - `run_settlements_core` for the ZZ reseller pays its line.
    - A period with only a clawback carries the shortfall (skipped with a NOTICE if `settlement_payout_leg` is absent).
12. **Seller volume.** Beacon's seller trailing volume is unchanged by a ZZ reseller line for Beacon.
13. **Disputes.**
    - An upheld dispute claws back from the holder, writes the claimant's line and moves the assignment.
    - A rejected dispute changes nothing.
14. **Permissions.**
    - Only the operator assigns, ends, activates, suspends, proposes and decides.
    - Only the reseller accepts a plan, or the operator on its behalf with a note.
    - A reseller reads no other reseller's links, customers or sales.
    - The reseller functions return no uuid and no tagged column.
    - A business reads only its own assignment.
    - A shopper and anonymous are refused.
15. **Activation.** It is refused until every step is cleared or waived and an all-categories plan is accepted.
16. **Spec 25.** `orders_protected` has the new columns, and the base table still refuses the API.
17. **Spec 22.** The `channel` signal is available, and a direct order is stamped 'direct'.
18. **Clean-up.** No ZZ rows are left behind.

## Tests

- **Unit:**
  - attribution precedence and expiry (`resellerAttribution.ts`);
  - commission arithmetic: sale value, rate at tier, cap, rounding, clawback proportion, recurring month count, the 180-day window;
  - the per-reseller shopper label;
  - the statement split by source.
- **DOM:**
  - the reseller programme (not enrolled; enrolled with each tab), Links create and retire, Raise dispute;
  - the operator programme tab with Assign, End, the dispute decision drawer and the Kind filter on plans;
  - the seller Channel column and filter;
  - the business "Your reseller" fact;
  - graceful degradation before the migration on every new screen.
- **Migration text checks:**
  - each replaced function matches its latest source except the stated change;
  - `pii_build_view('orders')` is called;
  - no new function reads `buyer_name`, `buyer_email`, `shipping_address` or `enterprise_users` contact columns from base tables;
  - the init-plan rule holds in the self-check;
  - the self-check raises no exception other than ZZ999.
- **Integration, after applying:**
  - a ZZ link order end to end: delivery, reseller line, run, statement split;
  - a refund clawback;
  - the existing settlement, commission, credit and requisitionOrder suites, rerun.

## Order

- **Branch:** `channel-reseller-sales`.
- **Queue position:** it is queued after spec 34 (TM Forum APIs), as the backlog says.
- **Dependencies:**
  - **persona-fixes:** this spec relies on its shortfall carry for clawback-only periods.
  - **spec 33:** its migration (20261221100000) is likely to replace `post_settlement_line`, and the copy taken must be the latest.
- **Build order:**
  1. The data model, functions and migration with the self-check.
  2. The reseller and operator screens.
  3. The seller and business touches, the report and the help articles.
- **After merge:** the user applies `20261223100000`. Phase 2 gets its own spec revision and migration once phase 1 is applied and verified.
