# Spec 33: escrow-style order protection

On 2026-12-22 the user asked for "Escrow-style order protection" for shoppers and business buyers, and left the decisions to Claude. The intent:

- the marketplace holds the buyer's money until the buyer confirms delivery as described, or until a window passes;
- a dispute raised in that window freezes the seller's payout until the operator decides;
- the seller knows the buyer has paid.

The decisions are recorded below, each with its reason.

## Today

- **Settlement lines (spec 15, 20261216100000).** A line per order item is written when its part is delivered or activated (`settlement_write_items`, through the triggers `zz_settle_delivered_part` on `order_part.state` and `zz_settle_delivered_order` on `orders.status`). Checkout and requisition orders carry no parts, so most orders are written through the order trigger. Nothing is written for an order that is `awaiting_payment`, `cancelled` or `held` for risk review. A held order's delivered parts are written when it is released.
- **Held lines (spec 15).** When there is no USD rate, no settlement terms or no commission plan, `settlement_write_items` writes the line *held*:
  - `held_reason` says why;
  - the figures are 0;
  - `partner_id` is null and `held_for` names the seller.

  The settlement run, the accrual view and the repricing all read by `partner_id`, so none of them sees a held line. A held line has no postings. When the cause goes away it is *recomputed in place* by the same function: priced at its own date, moved into the open period if that period is already settled (`late_from`), posted, and any refund decided in the meantime applied. `drop_dead_held_lines` removes held lines whose part failed or was refunded, or whose order was cancelled. The seller reads their own held lines (`partner_read_own_held_lines`) on Statement lines. The operator sees them on Settlement › Not yet settled (`NotYetSettled.tsx`).
- **The ledger.** `post_settlement_line` posts Dr clearing 1010 for the gross, and Cr seller payable 2010 for the net, plus commission 4010 and fees 4020. 2010 is described in `gl_accounts` as "Gross collected on a seller's behalf. Not ours." Nothing posts when a payment is captured. Money paid but not yet delivered is off the ledger today, and it reaches 1010/2010 at delivery.
- **Pay on account (spec 30, 20261217100000).** A business order says `payment_method = 'on_account'`. Its line posts Dr 1100 (receivable) rather than 1010, and Dr 1010 / Cr 1100 once its invoice is paid (`order.collected`). The charge is chosen from the order's state at posting time (`settlement_line_account`), so a line posted late still posts the right charges. `bill_account_orders` invoices an account's delivered orders on the 1st of the month after delivery, whatever their settlement lines say.
- **The settlement run (persona-fixes, 20261217200000, being merged).** `run_settlements_core` settles each seller's closed periods oldest first, each in its own subtransaction. The payout is computed by `settlement_payout_leg`, and a shortfall is carried forward rather than refused. It still selects lines by `partner_id`, `statement_id is null` and `occurred_on` in the period. The seller-level `hold_days` holdback stays as it was.
- **Refunds (20260731190000).** `refunds` is one row per product on an order. It records the reason (`not-received`, `faulty`, `not-activated` and four others), a decider (`seller`, `marketplace` or `auto`) and an SLA, and it escalates on a clock. A refund on an unsettled line adds to its `refunds`. On a settled line it writes an `SL-RF-` line (spec 15).
- **Disputes (20260808310000).** `disputes` holds four kinds: `order`, `invoice`, `statement` and `note`. Each case has an owner, a due date, an `outcome` (`refunded`, `redelivered`, `partial`, `upheld_seller`, `withdrawn`) and a resolution.
  - There is at most one open case per `(kind, subject_ref)`.
  - The `order` kind must carry `order_ref`. `open_dispute` writes `order_ref` null, so it cannot open an order case.
  - The seller reads `partner_disputes`, a view over `kind = 'order'`. An account reads its own cases. The operator closes a case on the Disputes desk by updating the row (`disputesRepo.closeDispute`), and `release_source_on_resolution` clears the flag at the source.
  - Today an order case holds nothing back: its `amount` is information only.
- **Order parts.** The kinds are `shipped`, `instant`, `esim`, `provisioned` and `activation`. Only `shipped` parts have `delivered_on`. The other kinds go to `active`.
- **Risk holds (specs 13 and 22).** An order scored for review becomes `held`, and nothing settles until it is released.
- **Payments.** A shopper's order sits at `awaiting_payment` until the gateway decides (`payment_attempts`, `PaymentGateway.tsx`). After that it is paid. There is no cash on delivery.
- **The night.** Spec 32 (20261219100000) makes `run_nightly` thirteen jobs: … `tax-rules`, `usage`, `invoices`, `risk`, `settlements`. `src/lib/jobLog.ts` lists the jobs.
- **Notifications (spec 26).** `notification_events`, rules and templates, and `notification_placeholders` with `notification_fill`. `run_reminders` writes `notification_log` (in-app delivered, other kinds as its rule says).
- **Personal data (spec 25).** `orders.buyer_name`, `buyer_email` and `shipping_address` are tagged and are read through `orders_protected` (`piiSource('orders')`). Actor names are stored as text from `enquiry_actor_name()`.

## Decisions

### 1. Which orders are protected

- **Every order with a third-party seller, in every market where protection is on.** There is no amount threshold.
  - *Reason:* a badge that appears on some orders and not others is a promise nobody can rely on. Small claims are already cheap to decide (refund policy auto-approves under a threshold).
- **The operator switches it on or off per market.** It is on for every market at migration.
  - *Reason:* the market is where consumer law and payment practice differ. It is also the level at which the operator already sets tax, onboarding and payment methods.
- **It is not per category, and the seller cannot opt in or out.**
  - *Reason:* a buyer cannot see a seller's settings. Protection is the marketplace's promise, so it is the marketplace's switch.
- **No fee.**
  - *Reason:* a fee needs a new charge in `gl_mapping` and in every commission plan, and it would make protection a pricing decision. It is part of the commission for now (see the risks).
- **Not protected:**
  - the marketplace's own items, because there is no seller payout to hold, and the refund policy already covers them;
  - free items;
  - seller subscription charges and usage charges (spec 14, spec 32), because they are not deliveries.
- **From the first delivery after the migration.** Nothing is backfilled.
  - *Reason:* a buyer who was never told cannot use a window retroactively. A seller expecting payment next cycle should not find it held without notice.

### 2. One protection per order, part and seller

- **`order_protection` holds one row per order, part (null for a part-less order) and seller.** It is opened when that scope is delivered or activated.
  - *Reason:* `settlement_write_items` already works per order, part and seller. A part-less checkout order with two sellers needs two windows, so that a dispute about one seller's goods does not freeze the other's.
- **Columns:**
  - `id` (`PRT-…`), `order_id`, `order_ref`, `part_id`, `partner_id`, `account_id`, `market`, `currency`;
  - `kind`: `shipped` or `activated` (see section 3);
  - `funding`: `prepaid` or `on_account`;
  - `amount`: the original gross of its items, in the order's currency, for display;
  - `fulfilled_on`, `protected_until`;
  - `state`: `protected`, `disputed`, `released`, `refunded` or `closed`;
  - `dispute_id`;
  - `released_on`, `released_how`: `confirmed`, `window`, `decision` or `withdrawn`;
  - `decided_by` (actor text), `note`, `created_at`, `updated_at`.
- **Constraints:**
  - unique on `(order_id, coalesce(part_id, ''), partner_id)`;
  - a check that `released_on` and `released_how` are set exactly when the state is `released`.
- **No personal data is held on the row.** Names come from `orders_protected` when a screen needs them.

### 3. The window

- **`order_protection_terms`, one row per market:**
  - `on` (boolean);
  - `shipped_days`: default 7, 0 to 30;
  - `activated_days`: default 2, 0 to 14;
  - `decide_days`: how long the operator has to decide a dispute, default 5;
  - `updated_by` and `updated_at`.

  It is seeded for every market. It is written only by `save_protection_terms` (operator, audited in `operator_audit_log`).
  - *Reason:* the operator owns it per market, and this is the same pattern as `refund_policy` and spec 21's regional requirements.
- **The window runs from the day the scope is delivered (shipped) or goes active (instant, eSIM, provisioned, activation), to the end of `protected_until = fulfilled_on + days`.**
  - A part-less order counts as `shipped` if any of its items ships, and `activated` otherwise.
  - *Reason:* a parcel needs time to open and check. A digital or activated service either works or it does not, and it may be consumed, so a short "it works" window fits it. It matches the consumed-entitlement rule in `refund_windows`.
- **0 days, or the market switched off, means no protection.** The line is written at delivery exactly as today.
- **A change to the terms applies to deliveries from then on.** A window already running keeps its date.
  - *Reason:* the buyer was told a date.

### 4. What is held, and how: spec 15's held line

- **A protected scope's lines are written as spec 15 held lines.** `settlement_write_items` gains one more hold, checked per seller after the existing three:
  1. no settlement terms;
  2. no USD rate;
  3. no commission plan;
  4. a live protection on this order, part and seller.

  The fourth reads `protection_hold_reason(order, part, seller)`. That is a read-only function, and its text is "Held under buyer protection until 5 Jan 2027." or "Disputed by the buyer on 3 Jan 2027 (DSP-2231). Held until the marketplace decides."
  - *Reason:* a held line is already kept out of the run, the accrual view, the repricing and the trailing commission volume, without touching any of them. Release is already "write it again". The late-period rule, the posting and the refunds decided in the meantime all come for free.
- **New column `settlement_lines.protection_id`.** It is set on a line held by a live protection, and cleared when the protection ends. A structural hold (rate, terms, plan) still wins the `held_reason` text, but the line keeps `protection_id` while the protection is live.
  - *Reason:* screens and checks need to tell "held under protection" from "held because something is missing" without parsing text.
- **Release = end the protection, then write again.** `release_order_protection(id, how)`:
  1. sets the state and dates in one statement;
  2. then, in a separate statement, calls `settlement_try('part' | 'order', ref)`, so a fault is recorded in `settlement_line_faults` and never fails the buyer's confirm.

  The line is priced at its delivery date. If the seller's period for that date is already settled, it moves into the open period with `late_from`, as spec 15 does.
- **The settlement run is not changed.**

### 5. The ledger: no new account

- **Nothing posts while a scope is protected. Everything posts at release, exactly as spec 15 and spec 30 post at delivery today.**
  - *Reasons:*
    - the ledger already recognises a sale only when supply is complete, and under protection supply is complete when it is accepted;
    - commission is then booked when it is earned;
    - a held line has no postings, so a refund in full in the window needs no reversal.
- **No escrow liability account is added.**
  - *Reason:* the buyer's money is already off the ledger between capture and delivery, because nothing posts a capture. Protection only lengthens that period.
  - When it is posted, 2010 ("collected on a seller's behalf") is the escrow liability.
  - If a later spec posts cash at capture, it will need a customer-deposits account for paid-but-not-released money. 2050 (wallet) is not that account. This is recorded in the risks.
- **On account:** the same rule applies. At release, `post_settlement_line` chooses `order.gross.account`, plus `order.collected` if the invoice is already paid, from the order's state, so a late release still posts the right charges.

### 6. Pay on account

- **Protection covers orders on account too, with the same hold on the seller's side.**
  - *Reason:* the marketplace pays the seller before it collects from the business. Holding the payout until acceptance is the protection a business buyer has: its supplier is not paid on a disputed delivery.
  - *Reason:* one rule for sellers ("paid on acceptance or after the window") is easier to explain than two.
- **The business's invoice is not changed.** The order is still billed on the 1st by `bill_account_orders`. A refund decided in a dispute is a refund on an order on account: spec 30 posts it (`order.refund.account`) and it reaches the buyer the way such refunds do today.
  - *Reason:* changing what an invoice carries is spec 30's and spec 12's territory, and an M-sized change should not reopen it.
- **The copy differs:**
  - for a shopper (prepaid): "Your payment is held by the marketplace until 5 Jan";
  - for an order on account: "The seller is paid once you confirm, or on 5 Jan".
- **Business confirmation:** any active account member who can raise requisitions can confirm or report a problem on the account's orders.
  - *Reason:* receiving goods is a team job. This is the same group that may write reorder lists (spec 29).

### 7. The buyer confirms: "Received as described"

- **The button.** While a protection is `protected`, the buyer's order (and each part on it) shows "Protected until 5 Jan 2027" and a **Received as described** button ("Working as described" for activated scopes).
  - The button asks for confirmation in a `ConfirmDialog` that names the seller and says the seller will then be paid.
  - It calls `confirm_order_protection(id)`, which checks the caller is the shopper on the order, or a member of its account as in section 6, then releases with `confirmed`.
  - Confirming twice is a no-op. Confirming after the window, after a dispute, or on someone else's order is refused (42501, with the same message for "not yours" and "not found").
  - *Reason:* "Received as described" is the buyer's acceptance, and it should be a deliberate act.
- **The window passing.** The nightly `protection` job (section 10) releases every `protected` row whose `protected_until` is before the run date, with `window`.
- **The order's other states.** If the part fails or is refunded, or the order is cancelled, while it is protected, the protection becomes `closed`. Spec 15's `drop_dead_held_lines` removes its held lines as it does today. The night's job also sweeps any it missed.
- **A risk-held order** can be released from protection. Its lines are still not written until the risk hold is lifted (spec 15, unchanged).

### 8. Disputes in the window

- **Report a problem.** While `protected`, the order shows **Report a problem** next to the confirm button.
  - The reasons offered are `not-received` and `faulty` (not as described) for shipped scopes, and `not-activated` and `faulty` for activated ones.
  - The buyer must write a line of detail (the same six-word rule as the refund form), and may attach evidence through the existing attachment picker.
  - It calls `raise_protection_dispute(id, reason, detail)`.
  - *Reason:* these are the "as described" reasons. Changed-mind, duplicate, cancelled and unauthorised keep the existing refund route, which the seller decides.
- **What raising one does:**
  - It writes a `disputes` row:
    - `kind 'order'`, with `order_ref` set;
    - `subject_ref` = the protection id, so one open case per protection;
    - `partner_id`, plus `account_id` for a business;
    - new column `protection_id`;
    - `amount` = the protection's amount and `currency`;
    - `owner 'marketplace'`, `status 'awaiting_marketplace'`, `due_on = today + decide_days`;
    - `claimant`: the account's company name for a business, `enquiry_actor_name()` for a shopper.

    The row is inserted directly, not through `open_dispute`, which cannot write an order case.
  - The protection becomes `disputed`.
  - The lines are re-written (`settlement_try`) so their `held_reason` says "Disputed…".
  - The nightly job skips the protection, so the seller's payout for that scope is frozen until the operator decides.
  - *Reason:* reusing the dispute desk's record gives the case an owner, a clock, `dispute.sla` and the seller's own view (`partner_disputes`) without a new table.
- **Limits.** One dispute per protection. None after the window, after confirming, or on a closed protection.
  - After the window, the buyer uses the ordinary refund route. A refund decided then reaches the line as spec 15 already handles it (an unsettled line's `refunds`, or an `SL-RF-` line).
- **The seller's side.** The seller sees the case on their disputes screen (`PartnerSupport`) and can answer through "Contact the marketplace" (`partner_messages`, with `ref` = the case id). The seller does not decide.
  - *Reason:* the user asked for the operator to decide, and a seller deciding on their own frozen payout is a conflict.
- **The buyer can withdraw** a dispute (`withdraw_protection_dispute`). The case closes as `withdrawn` and the protection is released (`withdrawn`).
  - *Reason:* withdrawing means the buyer is satisfied, so it is acceptance.

### 9. The operator decides

- **`decide_protection_dispute(id, outcome, refunds jsonb, note)`** is operator only, and the note is required. It runs inside a session flag, `protection.deciding`.
- **The outcomes:**

  | Outcome | Dispute | Protection | Lines and money |
  |---|---|---|---|
  | Release to the seller (`upheld_seller`) | resolved | `released` (`decision`) | written and posted |
  | Refund in full (`refunded`) | resolved | `refunded` | one `refunds` row per item, `state 'refunded'`, `decider 'marketplace'`; held lines dropped, nothing posted, no commission |
  | Refund in part (`partial`) | resolved | `released` (`decision`) | `refunds` rows for the amounts given per item (`partial`, or `refunded` for a whole item); lines written with those refunds applied (spec 15) |
  | Send again (`redelivered`) | resolved | `protected` again, `protected_until = today + window days` | still held |

  - *Reason for no commission on a full refund:* a full refund means nothing was sold. Today a refund after delivery keeps commission, and that rule is unchanged for partial refunds.
  - *Reason for "send again":* the seller fixes it, and the buyer gets a fresh window.
- **Refund rows.** Each `refunds` row names the item, the seller, the account or user, and `customer` (the same text as the claimant). It carries `decided_by` (operator actor text) and the note.
  - The money goes back to the instrument that paid, the way an approved refund does today.
  - A refund on an order on account follows spec 30.
- **Closing the case elsewhere is refused.** `guard_dispute` (latest copy) refuses closing a case that has a `protection_id` unless the flag is set: "Decide it on Buyer protection, so the money moves with the decision."
  - The Disputes desk's Close button opens the same decision dialog for these cases.
  - *Reason:* a case closed without the money moving is exactly the disagreement the desk exists to prevent.
- **The order of statements.** Writing the dispute, the refunds and the state is done in its own statements, and the `settlement_try` call in another. The self-check reads the effects in a separate IF.

### 10. The nightly job: `protection`, after `risk`, before `settlements`

- **`run_nightly` (latest copy in 20261219100000) gains a fourteenth job, `protection`.** It calls `release_due_protections(p_as_of)`:
  - it releases `protected` rows whose `protected_until < p_as_of` (`window`);
  - it closes rows whose scope failed, was refunded or was cancelled;
  - it sends `protection.ending` for rows ending tomorrow;
  - it returns `{released, closed, reminded, faults}`.
- **Placement.** It runs after `risk` and before `settlements`.
  - *Reason:* lines released tonight are then in tonight's settlement run, if their period closes. Running after `risk` means an order the risk job holds tonight is not written tonight.
  - The other thirteen jobs keep their order. `jobLog.ts` gains the summary ("3 protections released, 1 closed").
- **If `run_nightly` is not spec 32's thirteen-job copy when the migration runs,** the migration says so in a NOTICE and leaves the night as it is. The buyer's confirm and the operator's decision still work. The job is added by re-running once spec 32 is applied.

### 11. Screens (shared design system only)

All of these use `StatusBadge`, `Btn`, `ConfirmDialog`, `Dialog`, `Drawer`, `Tabs`, `KpiCard` and the shared tokens. Nothing is styled one-off.

- **Shopper (`OrdersView.tsx`, `OrderParts.tsx`):**
  - a `StatusBadge` "Protected until 5 Jan";
  - the line "Your payment is held by the marketplace until then";
  - **Received as described** and **Report a problem**.

  After the window or a confirm, the badge reads "Released to the seller". During a dispute it reads "Disputed – the marketplace decides by 8 Jan".
- **Business buyer (`EnterpriseOrders.tsx`):** the same badge and buttons, with the on-account wording from section 6. The buttons are hidden for read-only members.
- **Seller (`PartnerOrders.tsx`, `PartnerStatementLines.tsx`):**
  - on each order, "Paid – held until 5 Jan" (prepaid) or "On account – paid to you once accepted, or on 5 Jan";
  - "Disputed – frozen until the marketplace decides" during a dispute;
  - "Released 3 Jan" afterwards.

  On Statement lines, the held group shows protection holds with their date and original amount, and they are counted apart from structural holds.
  - *Reason:* "the seller knows the buyer has paid" means the seller can ship with confidence.
- **Operator › Buyer protection (new `OperatorProtection.tsx`):**
  - `KpiCard`s: under protection (count and amount, per currency), disputed, due to decide today, released this month;
  - Tabs:
    - **Disputed:** the queue, oldest due first. Each row shows the order, buyer (from `orders_protected`), seller, amount, reason and due date. **Decide** opens a `Drawer` with the items, refund amounts per item (default full) and the four outcomes.
    - **Protected:** every live window, filterable by market and seller, with the until date.
    - **Released:** the last 30 days, with how each was released.
    - **Terms:** one row per market (on, shipped days, activated days, decide days), edited through `save_protection_terms`.
- **Operator › Settlement › Not yet settled:** protection holds are left out of the held list (they have their own queue). A line links to it: "12 lines are under buyer protection – see Buyer protection".
- **Disputes desk (`OperatorDisputes.tsx`):** a protection case shows a "Buyer protection" badge, and its Close action opens the decision drawer.
- **Every screen degrades gracefully before the migration:** no table means no badge, no button and no error.
- **Help articles:**
  - `op-protection` (new);
  - `op-jobs` (updated: fourteen jobs);
  - `pt-protection` (new, seller);
  - a buyer article on the shopper and business help pages.

### 12. Notifications (spec 26)

- **Events added to `notification_events`:**
  - `protection.started` (consumer, enterprise, partner);
  - `protection.ending` (consumer, enterprise);
  - `protection.released` (partner);
  - `protection.decided` (consumer, enterprise, partner).

  A dispute raised reuses `dispute.raised` (partner, operator), and its deadline reuses `dispute.sla`.
- **Placeholder added:** `protected_until` (date, sample "05 Jan 2027", events `protection.*`).
- **Existing placeholders extended to the new events:** `order`, `listing`, `partner`, `buyer` (still flagged `pi`), `amount` and `due`.
- **Rules and templates.** Each event is seeded with one in-app rule per persona, and an email rule for the buyer's `protection.started` and `protection.decided`. The templates use catalogue keys only.
- **Sending.** `notify_protection(event, protection_id)` fills each live template through `notification_fill` and writes `notification_log` as `run_reminders` does. It is called after the state change, in its own block, so a notification fault never undoes a confirm, a release or a decision.

### 13. Personal data and access (spec 25)

- **RLS on `order_protection`:**
  - the shopper reads rows on their own orders, and account members read their account's;
  - the seller reads rows with their `partner_id`;
  - the operator reads all;
  - there are no direct writes from any role.

  `order_protection_terms` is read by everyone signed in and written only by the RPC.
- **All writes go through definer RPCs that check the caller:** `confirm_order_protection`, `raise_protection_dispute`, `withdraw_protection_dispute`, `decide_protection_dispute`, `save_protection_terms`. `release_due_protections` is for the scheduler or the operator. `anon` executes nothing new.
- **Personal data.** No function reads a tagged column from a base table. The queue reads buyer names from `orders_protected`. Claimant and customer text comes from `enquiry_actor_name()` or the account's company name, never from `orders.buyer_name` or `enterprise_users`.

### 14. Reports (spec 28)

- **No new report.** The Finance reports read written lines, so a protected sale shows in revenue and commission when it is released, consistent with section 5.
- `report_refunds_disputes` counts protection disputes with the other order cases, unchanged.
- The queue's KPIs cover "under protection".
  - *Reason:* keeps this M-sized. A protection report can be added to spec 28's registry later if asked.

### Recorded by the controller (2026-12-22)

- **Part refunds take commission on what the seller keeps.** A part refund decided under protection writes the line with commission on gross less the refund, not on the full gross, so the seller is not charged commission on money they never received. Full refunds already take none.
- **Sellers are told before it starts.** The migration does not switch protection on in any market: every market starts at 0 days (off), and the operator turns it on per market on the Terms tab. Turning it on sends each live seller in that market a notification (spec 26) saying payouts now follow the protection window. The demo data pass may switch it on for one market to show it.
- **Money held under protection stays off the ledger for now.** Nothing posts until release, as the spec says. A customer-deposits account to book it at capture is a backlog follow-up, not part of this spec.
- **Copy the latest bodies at build time.** `settlement_write_items` and anything else replaced is copied from whatever migration is newest when this is built (the ledger-gap fix may replace it first).

## Not changing

- `run_settlements_core`, `settlement_payout_leg`, carried shortfalls, statements, the seller `hold_days` holdback, withholding and reserves.
- `post_settlement_line`, `settlement_line_unbalanced`, `gl_mapping`, `gl_accounts`. No new account and no new charge.
- `release_held_settlement_lines` and `retry_settlement_holds`. Re-writing a protected line only holds it again, so Retry stays correct.
- The refund route, its reasons, decider and SLA, for refunds outside the protection window or for other reasons. The commission rule on partial refunds.
- `bill_account_orders`, invoices, dunning and exposure (spec 30).
- Checkout, `PaymentGateway`, `payment_attempts`, the risk scoring and holds.
- `open_dispute`, `release_source_on_resolution`, and the invoice, statement and note dispute kinds.

## Migration (for the user to apply)

`20261221100000_escrow_order_protection.sql`. It applies after spec 32 (20261219100000) and after the ledger-gap fix, and after 20261217200000 (the settlement-run fix). It is one transaction and idempotent, and it copies the latest version of every function it replaces.

**Contents:**

- **Tables:**
  - `order_protection_terms`, seeded for every market;
  - `order_protection`, with RLS and explicit grants as in section 13.
- **Columns:**
  - `settlement_lines.protection_id` (FK, indexed where not null);
  - `disputes.protection_id` (FK, unique where not null).
- **Functions, new:**
  - `protection_terms_for`, `protection_hold_reason` (read-only);
  - `open_order_protection`, `release_order_protection`, `close_dead_protections`;
  - `confirm_order_protection`, `raise_protection_dispute`, `withdraw_protection_dispute`, `decide_protection_dispute`;
  - `save_protection_terms`, `release_due_protections`, `notify_protection`.
- **Triggers, new:**
  - `zy_protect_delivered_part` on `order_part`;
  - `zy_protect_delivered_order` on `orders`.

  These are after-triggers named to fire before spec 15's `zz_settle_*`, so the protection exists before the lines are written. They open the protection only on the change into `delivered` or `active`, and only if the market's terms are on with days > 0.
- **Functions, replaced** (latest copies, only the stated changes):
  - `settlement_write_items` (20261216100000, or the ledger-gap fix if it replaces it): the fourth hold and `protection_id`;
  - `drop_dead_held_lines` (20261216100000): also drops held lines of a `refunded` protection;
  - `guard_dispute` (20260808310000): the protection refusal;
  - `run_nightly` (20261219100000): the `protection` job after `risk`, fourteen jobs.
- **Notifications:** the events, the placeholder, the rules and the templates (section 12). Seeded `where not exists`, so the operator's edits stay.
- **Help articles** as in section 11.

**Self-check, last, inside a savepoint rolled back with `ZZ999`.** Personas are set with `set_config(…, true)` inside the savepoint. Each case is built on its own `ZZ` order, using a seller with settlement terms and a plan and a market with a USD rate:

1. **Opening:** a shipped part delivered in a protected market opens one protection, with `protected_until = delivered + shipped_days`. Its lines are held, with `protection_id` set, figures 0, `partner_id` null and no `gl_postings`. A second delivery event opens nothing more.
2. **Activated:** an eSIM part going active uses `activated_days`. A part-less order opens one protection per seller.
3. **Off:** with the market's terms off, or the days at 0, nothing opens and the lines are written and posted at once, as before.
4. **Not protected:** a first-party item or a free item opens nothing.
5. **Confirm:** the buyer's confirm releases the protection (`confirmed`). The lines are written, priced at the delivery date and posted, `settlement_line_unbalanced` is null, and seller payable moves by the net. A second confirm changes nothing.
6. **Refusals:** another shopper, a seller, `anon`, a read-only business member, a confirm after the window and a confirm on a disputed protection are each refused.
7. **Window:** `release_due_protections` on the day after `protected_until` releases with `window`. One not yet due, and one disputed, are untouched.
8. **Dispute:** `raise_protection_dispute` writes one `kind 'order'` case with `protection_id`, `order_ref`, the owner `marketplace` and `due_on`. The protection becomes `disputed` and the held reason says so. A second dispute, a dispute after the window and a dispute with a changed-mind reason are refused.
9. **Desk guard:** closing the case by updating `disputes` directly is refused.
10. **Decide, release:** `upheld_seller` resolves the case and releases and posts the lines.
11. **Decide, full refund:** `refunded` writes `refunds` rows in `refunded`, makes the protection `refunded`, drops its held lines and posts nothing.
12. **Decide, part refund:** `partial` writes the refund rows, writes the lines with those refunds applied (net reduced), and the lines balance.
13. **Decide, send again:** `redelivered` returns the protection to `protected` with a fresh `protected_until`.
14. **Withdraw:** a buyer's withdrawal closes the case `withdrawn` and releases.
15. **Dead scope:** a protected part that is then refunded closes its protection, and its held lines are gone.
16. **Late release:** a release after the seller's period for the delivery date is settled dates the line in the open period with `late_from` set.
17. **On account:** a business order on account opens with `funding 'on_account'`. At release it posts Dr 1100 / Cr 2010 and no 1010.
18. **Risk hold:** a released protection on a `held` order writes no line until the order is released.
19. **The run:** `settle_to_date` on today's date does not settle a protected line. `run_settlements_core` and `settlement_payout_leg` are unchanged (by digest), and statements and their lines are unchanged (digest before and after, as specs 15 and 30 do).
20. **The night:** `run_nightly` lists fourteen jobs, with `'risk', 'protection', 'settlements'` adjacent, and the other thirteen in their old order.
21. **Notifications:** `protection.started` writes an in-app `notification_log` row for the buyer and the seller, with `{protected_until}` filled.
22. **RLS:** a seller reads only their own protections, a buyer only their own, and `anon` none. Only the operator can call `save_protection_terms`.

**On live data, the self-check NOTICEs and skips, and never aborts.** These cases are reported in a NOTICE and the check goes on:

- no seller with settlement terms and a commission plan, no market with a USD rate, no shopper user or no business member to build a case on (the case is skipped and named);
- an existing open dispute on the fixture's subject;
- a seller whose lines are already held for a structural reason;
- `run_nightly` not yet spec 32's copy (the night is left alone, and case 20 is skipped);
- the settlement-run fix not yet applied (the `settlement_payout_leg` digest in case 19 is skipped).

Only a defect in the migration's own objects raises.

**Init-plan rule:** no IF ever calls a writing function (`confirm_order_protection`, `raise_protection_dispute`, `decide_protection_dispute`, `release_due_protections`, `release_order_protection`, `settlement_try`, `settle_to_date`) together with scalar subqueries that read what it wrote. Each call is made on its own statement into a variable, and its effects are read in the next statement.

## Tests

- **Unit (`src/lib/protection.ts`):**
  - the window date (month and year ends, 0 days);
  - the badge wording per state, funding and kind;
  - which reasons are offered per kind;
  - the refund amounts in the decision drawer (default full, never above an item's total, at least one amount for a partial refund);
  - the job log summary.
- **DOM:**
  - the shopper's order with the badge, Received as described (with the confirm dialog) and Report a problem;
  - the business order, with the on-account wording, and buttons hidden for read-only members;
  - the seller's order chip and the protection group on Statement lines;
  - Operator › Buyer protection: each tab, the decision drawer for each outcome, and terms editing with validation;
  - Not yet settled leaving protection holds out, with the link;
  - the Disputes desk opening the drawer for a protection case;
  - graceful degradation before the migration on every one.
- **Migration (text checks):**
  - each replaced function is the latest copy with only the stated changes;
  - `run_nightly` has fourteen jobs with `protection` between `risk` and `settlements`, and `nightly.migration.test` is updated from thirteen to fourteen;
  - `run_settlements_core`, `post_settlement_line` and `gl_mapping` are untouched;
  - grants and revokes as in section 13;
  - no base-table read of a tagged column;
  - the init-plan rule;
  - the self-check is wrapped in a savepoint with `ZZ999`, and its only raises are its own.
- **After apply (live, read only):**
  - `settlement`, `disputes`, `nightly` and `ledger` integration tests run again;
  - `order_protection_terms` has a row per market;
  - no existing line has `protection_id`;
  - the first night's `protection` job logs `ok`.

## Order

- **Branch:** `order-protection`. Build it after spec 32 and the ledger-gap fix are merged and their migrations applied, and after the persona-fixes settlement-run migration (20261217200000) is applied, because it copies `settlement_write_items` and spec 32's `run_nightly`.
- **Steps:**
  1. terms and the protection table, with the opening triggers;
  2. the fourth hold in `settlement_write_items`, and release;
  3. confirm and the nightly job;
  4. disputes and the decision;
  5. notifications;
  6. screens;
  7. help articles.
- The migration is for the user to apply.
- **On merge:** update the README ("What changed recently", and the nightly table now has fourteen jobs), `backlog.md` and memory ("fourteen nightly jobs: reminders first, tax-rules then usage before invoices, protection after risk before settlements").

### Risks to watch

- **Sellers are paid later.** Every protected sale reaches settlement up to `shipped_days` after delivery. A delivery near a period end moves into the next statement. Sellers should be told before the migration is applied, and the `pt-protection` article and the `protection.started` message say it. The operator can shorten the window per market.
- **The ledger shows less than the marketplace holds.** Paid-but-unreleased money is not on the ledger, as paid-but-undelivered money is not today. If finance needs it booked, a follow-up should post captures to a customer-deposits liability and clear it at release. That is a new account and a new charge.
- **No fee.** Protection's cost (operator time, refunds the marketplace decides) is carried by commission. If it should be priced, that is a commission-plan change.
- **On-account refunds after invoicing.** A dispute decided after the order's invoice is raised relies on spec 30's refund-on-account path to reach the buyer. If that path does not reach the invoice book, the invoice and the ledger will disagree for that order, like the ledger-gap item.
- **Commission on part refunds.** A partial refund keeps commission on the full gross, as spec 15 does today. A seller may contest it on a dispute they lost in part.
- **Risk-held orders.** A window can pass while an order is held for risk review. The buyer still has the window, but the seller's line waits for the risk release as well.
