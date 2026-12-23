# Spec 36: device financing with third-party financiers (L)

On 2026-12-23 the user asked for "device financing / instalment plans with a credit check" and left the decisions to Claude. The user then settled the main question: **the financier is the lender**. A third-party financier makes the credit decision and owns the loan, the credit risk and the collections. The marketplace keeps no internal credit model. This spec designs phase 1 around integrating with financiers. Every other decision is recorded below with a one-line reason.

Phase 1 is one branch and one migration, `20261224100000_device_financing.sql`. Phase 2 is listed at the end of Decisions, so that nothing in phase 1 blocks it.

## Today

- **Two financed methods exist, both simulated redirects (20260807310000).**
  - `emi` (kind `emi`) is card EMI at the buyer's bank. It is offered in IN and AE.
  - `bnpl` (kind `bnpl`) is instalments with a named provider: Simpl and LazyPay (IN), Tabby and Tamara (AE), Lipa Later (KE).
  - Both have `financed = true`, `one_off_only = true`, indicative `tenures` and a `credit_note` saying the agreement is with the provider and not with Aventa.
  - The migration's own text says the marketplace "is not lending": the financier pays in full, and the customer owes the financier.
- **Market limits.** `payment_method_markets.min_amount` and `max_amount` are held in the market's currency. Floors and ceilings are seeded for `emi` and `bnpl`, and carrier billing's single 30,000 cap was split per market.
- **The attempt carries the plan.** `payment_attempts` has `tenure_months`, `instalment` and `financier`. `guard_financed_attempt` refuses to let a financed attempt succeed without a plan, and refuses a plan on a method that is not financed. `settle_payment_attempt` (20260807330000) takes `p_tenure`, `p_instalment` and `p_financier`.
- **Checkout (`Checkout.tsx`) and the gateway (`PaymentGateway.tsx`, `src/lib/gateway.ts`).**
  - `financingProblem` disables a financed option when the basket is recurring, under the floor or over the ceiling, and says why. It is tested in `gateway.test.ts`.
  - The option row shows "from X/mo over N months" using `instalmentOf`, which divides evenly and has no interest. It also shows "Indicative: {provider} sets the plan…".
  - The gateway's EMI and BNPL steps simulate the provider's page and its approval. Nothing is asked of any real provider, and nothing is mirrored after the order.
  - The option rows use inline styles. They predate the design-system rule.
- **Orders wait while payment is pending.** Checkout writes the order as `awaiting_payment` before the gateway opens. `expire_stale_payments` (latest copy in 20261214300000) expires every `initiated` attempt older than 15 minutes, and removes the items of its `awaiting_payment` order.
- **Risk (specs 13 and 22).** The built-in rule `o-carrier-emi` adds points when `payment_method in ('carrier_billing','emi')` and the order is above USD 200. That method list is hard-coded in `score_order` (latest copy in 20261205100000). `account_risk` holds a band (`low`, `review`, `high`) for each shopper. `order_risk` holds the review and hold decisions.
- **Telco facts.** `customer_network_status` (rebuilt over `consumer_profile_protected` by spec 25) gives `on_network`, `days_on_network`, `kyc_level` and `kyc_id_kind`. A marketplace-only shopper has no network row.
- **Shopper bills.** `consumer_bills` is seed data only. No billing run writes it, its dates are text, its status is `paid` or `open`, and it never goes overdue. Nothing in dunning opens a case automatically: `operator_dunning_cases` is a worklist.
- **Business credit (spec 30).** `credit_assessment`, `account_credit_position` and the requisition holds apply to business buyers buying on account through the requisition panel. A business never reaches Checkout.
- **Settlement and ledger (spec 15, spec 30, 20261217200000).**
  - A delivered order's settlement line posts `order.gross` as Dr 1010 / Cr 2010. On account it posts Dr 1100 instead.
  - `fee.payment` (Dr 5010 / Cr 1010) is the marketplace's own processing cost.
  - The settlement run settles each seller in its own subtransaction, and carries a negative statement forward.
  - `gl_postings` carries a `ref` and a period. Postings in a closed period go to the first open one.
- **Specs in flight that this builds on** (none of their migrations is on main yet):
  - spec 32 usage billing (20261219100000), with the 13th nightly job `usage`;
  - the ledger-gap fix (20261220100000);
  - spec 33 escrow (20261221100000), with `order_protection` and the 14th job `protection`. Nothing posts until release;
  - spec 34 TMF APIs (20261222100000). It brings the repo's first Edge Functions, `supabase/config.toml`, a Vault secret and the dispatcher-plus-dashboard-cron pattern;
  - spec 35 reseller sales (20261223100000). It takes GL account **5040**.
- **Integration patterns to reuse.**
  - Spec 24's `ticketing_connection` and spec 27's `tax_authority_connection` both carry `mode` (sandbox or live), `status`, `secret_hint` and the last test and last error. Both go live only after a passing test (`tax_connection_status_for`).
  - Spec 24's `ticketing_outbox` is the outbox.
  - Spec 34 adds `attempts`, `next_attempt_at`, an HMAC signature and retries at 1, 5, 30, 120 and 720 minutes.
  - `api_applications` and `partner_endpoints` belong to sellers (inbound API keys and seller webhooks). They are not the right home for a financier, which is a counterparty of the marketplace and not a seller.

## Decisions

### 1. Who can finance, and what

- **Shoppers only, in phase 1.** A shopper buying through Checkout can finance. Business buyers cannot.
  - *Reason:* business buyers already have net terms (spec 30), never reach the gateway, and B2B device leasing is a different product. It is phase 2.
- **Devices only.** A basket can be financed only if every line is in category `device`, one-off and not a subscription. A mixed basket shows "Instalments cover devices only. Buy the other items in a separate order."
  - *Reason:* an order has one payment, so financing part of a basket would need split tender, which does not exist.
- **The category list lives on the rate card** (`financing_products.category_ids`, default `{device}`), so a provider can add `iot` later without a migration.
- **A floor and a ceiling per market** sit in two places:
  - the method's `payment_method_markets` row, read by `financingProblem` as today;
  - each rate-card row, which can narrow them.
  - The sandbox rows are IN 5,000–200,000 INR, AE 500–15,000 AED and KE 5,000–300,000 KES.
  - *Reason:* this reuses the existing floor and ceiling code, and the currency is known on both rows.
- **A new method, `device_plan`, labelled "Device plan: pay monthly".**
  - Its kind is a new value, `financing`, and the kind check is widened.
  - It is `financed`, `one_off_only` and `redirects`, with `tenures {3,6,12,24}` and a `credit_note` naming the financier as the lender.
  - `emi` and `bnpl` stay as they are.
  - *Reason:* those two are any-basket simulated rails, and their tests describe that. Device plan is the one integrated through real provider connections. Folding `bnpl` into the provider catalogue is phase 2.

### 2. The financier is the lender

- **The financier decides credit, signs the agreement with the buyer, owns the loan, carries the credit risk and collects the instalments.** The marketplace never lends, never holds the buyer's debt and never chases it.
  - *Reason:* this is the user's decision. It also keeps the demo clear of any real lending.
- **Repayments go to the financier, not onto our bills.**
  - *Reason:* `consumer_bills` has no billing run, no overdue state and text dates. Putting a third party's loan on a telco bill would make us the collector, which the financier model is meant to avoid. No strong reason to do otherwise was found.
- **Dunning, bills and holds are unchanged.** Missed instalments are the financier's collections. We mirror arrears for visibility only (decision 8).
- **The device: nothing in phase 1.** There is no lock and no IMEI block.
  - *Reason:* a lock needs the financier's request, device management and a legal basis in each market. Phase 2 can add an outbox kind for a financier-requested block.

### 3. The pre-screen: eligibility, never a credit decision

`financing_prescreen(user, amount, market)` is a definer function the shopper can call for themselves. It returns `{eligible, reasons[]}` and nothing else.

- **What it checks.** Each check is plain and explainable:
  1. **Signed in.** A guest cannot apply.
  2. **One application at a time.** No other application is `submitted`, `pending` or `referred`.
  3. **Account in good standing.** `account_risk` band is not `high`, and no `order_risk` row was held and then cancelled in the last 90 days.
  4. **Recent failed payments.** Fewer than 3 failed payment attempts in the last 7 days. This is the same signal as `o-failed-payments`.
  5. **The rate card's minimums.** A product row can set `min_kyc_level` and `min_days_on_network`, read from `customer_network_status`. A row that sets neither does not need a network identity.
- **What it returns.** Reason codes and wording, but no score and no number:
  - "Sign in to apply."
  - "You have an application waiting on {provider}."
  - "Instalments need a verified identity. Verify your account to apply."
  - "Instalments are not available on this account at the moment. Contact support."
  - Each reason names what the buyer can do.
  - *Reason:* hiding an option for an unexplained reason is an adverse decision without a reason.
- **What the marketplace does not do.** It does not judge affordability, ask for income, call a bureau or send anything from the pre-screen to the financier.
  - *Reason:* the financier decides. Sharing telco signals with a financier is a separate data-sharing decision that needs its own consent (phase 2).
- **Storage.** The pre-screen is worked out each time it is read. At submission, its reason codes (not its inputs) are kept on the application for audit.
- **The risk rule.** `device_plan` is added to the `payment_method` attribute's help text and example values in spec 22's editor. No rule is added and `score_order` is not changed.
  - *Reason:* this is spec 30's approach, so scoring stays with the operator.

### 4. Providers, connections and the rate card

- **`financing_providers`** is the catalogue. Columns:
  - id, name, kind (`live` or `sandbox`);
  - the buyer-facing contact (`complaints_url`, `help_phone`), used in decline and arrears wording;
  - `adapter` (the adapter id used by the Edge Functions);
  - `notes`.
  - **Seeded:** only `sandbox`, named "Aventa Sandbox Financier (simulated: no real credit check)".
  - *Reason:* seeding real names with no real integration would claim a connection that does not exist.
- **`financing_connections`**, one per provider and market. It copies the spec 27 shape:
  - `mode` (sandbox or live) and `status` (`not_configured`, `untested`, `test_passed`, `test_failed`, `connected`, `failing`, `paused`);
  - `endpoint`, `merchant_id` and `auth_method`;
  - `secret_hint` and `webhook_secret_hint`, which hold the last characters only. The secrets themselves live in Vault, named `financing_<provider>_<market>_api` and `…_webhook`;
  - last test, last call and last error, pause and reason, and updated by and at.
  - **Status** is worked out by `financing_connection_status_for`, the same rule as `tax_connection_status_for`: `connected` only when the mode is `live` and the last test passed.
  - **Offers** appear at checkout only from a connection that is `connected`, or one in `sandbox` mode for a `sandbox` provider.
  - **Saving:** `save_financing_connection` and `test_financing_connection` are operator only, and each writes `operator_audit_log`.
  - *Reason:* this is the existing pattern, so there is nothing new for the operator to learn.
- **`financing_products` is the rate card.** It holds what a provider offers in a market. Columns:
  - provider, market, `term_months`;
  - `interest_rate_pct` (nominal yearly) and `apr_pct` (as the provider states it);
  - `upfront_fee` and `monthly_fee`, in market money;
  - `merchant_discount_pct`, which is what the financier keeps from our payout;
  - `funded_by`: `buyer` (interest-bearing), `marketplace` or `promotion`;
  - min and max amount, `category_ids`, `min_kyc_level` and `min_days_on_network`;
  - `cooling_off_days` and `representative_example` (text);
  - `effective_from` and `effective_to`.
  - It is synced from the provider (the adapter's `rateCard`) or edited by the operator for the sandbox.
  - *Reason:* checkout must show APR and total cost without waiting on a network call. The binding figures come back with the decision and are shown again before the buyer accepts.
  - **Sandbox rows for IN** (AE and KE use the same pattern in their own money):

    | Term | Rate | Paid for by | Merchant discount |
    |---|---|---|---|
    | 3 months | 0% | promotion | 4% |
    | 6 months | 0% | marketplace | 6% |
    | 12 months | 16% APR, with a 199 fee | buyer | 2% |
    | 24 months | 18% APR, with a 199 fee | buyer | 2% |

- **Seller-funded 0% is not in phase 1.** The `funded_by` check allows `buyer`, `marketplace` and `promotion` only.
  - *Reason:* charging the seller means a fee on their settlement line, which means changing `settlement_write_items` while four specs in flight copy it, and it needs the seller's recorded consent. Phase 2 widens the check, adds a charge (Dr 2010 / Cr 5050) and adds the opt-in.

### 5. The adapter, the outbox and the webhooks

- **The adapter interface** lives in `supabase/functions/_shared/financing/adapter.ts`. It is pure TypeScript with no Deno-only imports, so Vitest can test it.
  - Calls out: `createApplication`, `getDecision`, `acceptOffer`, `cancel`, `refund` (full or part, by amount and line), `notifyFulfilled`, `earlySettlementQuote`, `status`, `rateCard` and `ping`.
  - Calls in: `verifyWebhook(headers, rawBody, secret)` and `mapEvent(body)`. The second returns `{event_id, type, occurred_at, application_ref, provider_status, …}`.
  - Phase 1 ships one adapter, `sandbox`. A real provider is a new adapter file plus a connection row.
- **`financing_outbox`** follows the spec 24 and spec 34 shape:
  - `kind` is one of: `create_application`, `accept_offer`, `cancel`, `notify_fulfilled`, `refund`, `early_settlement_quote`, `status`, `rate_card` or `ping`;
  - `state` moves `pending` → `sent` → `confirmed`, or ends `failed` or `dropped`;
  - it also holds `attempts`, `next_attempt_at`, `expires_at`, `last_http_status`, `last_error` and `idempotency_key` (the row id, sent as the provider's idempotency header);
  - retries come at 1, 5, 30, 120 and 720 minutes, then the row is `failed`. A row past `expires_at` is `dropped` with the reason. For example, a `create_application` dies with its application's hold;
  - **the payload is built at send time** by `financing_outbound_payload(id)`, which only the service role can execute. It reads `consumer_profile_protected` and `orders_protected`. The outbox row stores only its kind and the ids;
  - *Reason:* spec 25. Personal data is never copied into a queue that outlives the call.
- **`financing_events`** is the inbound log: provider, market, `event_id`, type, `received_at`, `body` (the provider's JSON with personal fields removed by `mapEvent`), `state` (`applied`, `duplicate`, `stale`, `unmapped`, `failed`) and `error`.
  - **Idempotency:** `unique (provider_id, event_id)`. A repeat is recorded as `duplicate` and changes nothing.
  - **Order:** every application and plan state has a rank. An event that would move a state backwards is recorded as `stale` and changes nothing.
  - *Reason:* webhooks arrive twice and out of order, and the mirror must not flicker.
- **`financing_ingest_event(provider, market, event)`** can be executed by the service role only. It applies one mapped event and returns the event's state.
- **`financing_status_map`** maps each provider's status words to ours (provider, `provider_status`, `our_status`). A status with no mapping leaves the event `unmapped` and the record unchanged, and the operator sees it.
- **Our states:**
  - application: `submitted`, `pending`, `referred`, `approved`, `accepted`, `declined`, `cancelled`, `expired`, `error`;
  - plan: `active`, `in_arrears`, `settled_early`, `completed`, `defaulted`, `cancelled`, `refunded`.
- **The sandbox runs in the database.** For a sandbox connection, the function that enqueues a call then calls `financing_sandbox_run(outbox_id)` in its own statement. That function answers the call and feeds its synthetic events through `financing_ingest_event`, the same path the webhook function uses.
  - **What the sandbox decides:**
    - it approves when the amount ends in anything other than `.13` or `.77`;
    - it declines (`affordability`) on `.13`;
    - it refers on `.77`;
    - a referred application is decided by the operator's "Simulate financier decision", which shows only for sandbox.
  - **After fulfilment** it activates the plan, and its first payout is written on the next nightly run.
  - **On every screen** a sandbox application carries a "Sandbox: simulated financier" badge.
  - *Reason:* the demo then works end to end with no Edge Function deployed, and only the HTTP layer differs from a real provider.

### 6. The buyer's journey

1. **Checkout.** Device plan is shown when the basket qualifies (decision 1) and the pre-screen passes (decision 3). Otherwise it is shown disabled, with the reason, as `financingProblem` does today.
   - When it is selected, it lists the rate-card terms. Each term shows:
     - the monthly amount;
     - the APR;
     - the total payable and the total cost of credit (total payable less price);
     - fees;
     - who pays the interest ("0%: interest paid by Aventa", or "0%: launch offer");
     - the representative example.
   - The amounts come from `financingQuote(price, product)`, a new pure function in `src/lib/financing.ts`. It uses the standard annuity formula at the nominal rate, adds the fees, and gives an exact figure at 0%. `instalmentOf` stays for `emi` and `bnpl`.
   - A unit test checks that each seeded row's stated APR matches the figures within 0.1 percentage points, and a row that does not match is not shown.
   - *Reason:* showing an APR that disagrees with the monthly figure is the one disclosure mistake that matters.
2. **Consent and apply.** The gateway's financing step shows:
   - who the lender is;
   - exactly which fields will be sent (name, email, mobile and delivery city, plus the order's lines and amount);
   - a consent checkbox, with the time it was ticked stored on the application.
   - "Continue to {provider}" then calls `financing_apply(order, product)`. It creates the application (`submitted`) and the `create_application` outbox row. The provider's hosted page is opened from the `redirect_url` the provider returns. In the sandbox it is a clearly labelled simulated page.
   - *Reason:* identity documents, date of birth and income are entered on the provider's page and never reach us.
3. **Waiting.** The order stays `awaiting_payment` and the attempt stays `initiated`.
   - **Hold times:**
     - an application still `submitted` or `pending` is held for 30 minutes (`instant_hold`);
     - one `referred` is held until the earlier of the provider's `decide_by` and 48 hours;
     - `expire_stale_payments` (latest copy) skips a financed attempt whose application is still inside its hold, and the nightly job expires it afterwards (decision 9).
   - **The screen** polls the application every 5 seconds, then every minute, and says "Waiting for {provider}'s decision". When referred, it adds: "{provider} is reviewing your application. Your order is held until {time}. We will tell you when they decide."
   - *Reason:* 15 minutes is too short for a referral, and an open-ended hold keeps stock and a basket in limbo.
4. **Approved.** The binding offer is stored on the application (`offer` jsonb: term, APR, monthly, total, fees and `offer_expires_at`). The gateway shows it again with any difference from the rate card highlighted. The buyer accepts with "Accept {provider}'s offer".
   - `financing_accept_offer` enqueues `accept_offer`. On `accepted` from the provider, the application moves to `accepted`, a `financing_plans` row is written, and the attempt is settled `succeeded` with `tenure_months`, `instalment` and `financier`. That goes through the existing settle path, so `guard_financed_attempt` applies.
   - The order then leaves `awaiting_payment` exactly as a card order does.
   - **Build note:** if `settle_payment_attempt` checks that the caller is the shopper, its body is split into `settle_payment_attempt_core`, called by both. The public signature does not change.
5. **Declined.** The attempt is `failed`. The buyer sees:
   - "{provider} could not approve this plan. The decision was {provider}'s, not Aventa's. You can ask them why at {complaints_url}. You can still pay another way."
   - the provider's reason category in plain words, when the provider gives one (`affordability`, `identity`, `credit_history`, `other`).
   - The order stays `awaiting_payment` for another method.
   - *Reason:* this is adverse-action wording. It names who decided, where to ask and what to do next.
6. **Expired or cancelled.** The attempt is `expired`. A `cancel` call is enqueued if the provider holds an application, and the order is released as `expire_stale_payments` does.
- **The binding numbers win.** The checkout figures are labelled "Representative. {provider} confirms your plan before you accept."

### 7. The buyer's plan page

**Account › Plans** is a new tab in `AccountView`, built from `consumer/FinancingPlans.tsx` with `SectionCard`, `KpiCard`, `Fact`, `StatusBadge`, `Callout`, `Drawer` and `Tabs`.

- **The list:** one row per plan, with the device, provider, term, monthly amount, status and next payment.
- **The plan drawer:**
  - KPIs for paid so far, left to pay and the next payment (date and amount);
  - the schedule table (`financing_plan_instalments`), with each instalment's due date, amount and state (`due`, `paid`, `missed`, `waived`);
  - the facts: APR, total payable, cooling-off end date, and the order link.
  - The line "As reported by {provider} at {time}" is always shown.
  - *Reason:* it is a mirror and not our ledger, so the buyer should know whose figures they are.
- **"Pay off early":** this enqueues `early_settlement_quote` and shows the amount and the date it is valid until. "Pay {provider}" opens the provider's link. The plan becomes `settled_early` only when the provider says so.
- **"Manage with {provider}"** links to the provider, because changes to a plan are theirs to make.
- **In arrears:** a warning `Callout` says "{provider} reports a missed payment of X due {date}. Contact {provider} to arrange it." There are no fees or threats from us.

### 8. What the operator sees

There is one new screen, **Payments › Financing** (`operator/OperatorFinancing.tsx`), with shared components only and graceful degradation before the migration. Its tabs:

- **Connections:** one row per provider and market, showing mode, status chip, secret hints, the webhook URL to give the provider, last test, last error, and the Test, Go live and Pause actions. Go live is disabled until a test passes.
- **Rate card:** read only for live providers, and editable for sandbox. It shows the APR consistency check.
- **Applications:** a table by state, with filters and how long each has waited. Referred applications are shown as waiting on the provider and are not ours to decide. Sandbox applications also have "Simulate financier decision". The drawer shows the timeline of events and outbox calls, through `financing_applications_protected`.
- **Plans in arrears:** the mirror's `in_arrears` and `defaulted` plans, showing provider, amount overdue and days. They are for information only.
  - *Reason:* support can answer the buyer's call, but collections stay the financier's.
- **Integration health:**
  - failed or `unmapped` webhooks, with Retry (re-applies the stored event) and Mark ignored (with a reason);
  - failed outbox calls, with Retry and Drop (with a reason);
  - every action is in `operator_audit_log`.
- **Reconciliation:**
  - KPIs per currency: owed by financiers, received this month, discount this month, and mismatched;
  - a table of payouts and their lines, with each line's match state (decision 10).
- **The seller sees nothing new.** Their order and statement are what they would be for a card sale.

### 9. The nightly job: `financing`, after `protection`, before `settlements`

`run_nightly` (latest copy at build time, from spec 33) gains a 15th job, `financing`, which calls `run_financing(p_as_of)`. It does these things:

- expires applications past their hold;
- drops outbox rows past `expires_at`;
- for sandbox connections, writes the day's payout for plans activated before the run date;
- flags financed orders delivered more than `funding_days` (default 5) ago with no funding line as `late_funding`;
- returns `{expired, dropped, payouts, late}`.
- `jobLog.ts` gains the summary, for example "2 applications expired, 1 payout recorded".
- *Reason:* lines funded tonight are then reconciled before the settlement run, and running after `protection` keeps spec 33's order.

### 10. The money and the ledger

- **The seller is paid as today.** They are paid on delivery under spec 15, or on release under spec 33, for the full price, whatever plan the buyer took. `settlement_write_items`, `post_settlement_line` and the run do not change.
  - *Reason:* the seller sold a device for its price. The financing cost is not theirs in phase 1 (decision 4).
- **The financier owes the marketplace the order total** from the moment the plan is active. The financier collects any deposit itself and includes it in the payout.
  - *Reason:* one payer per order. A deposit taken by us would be split tender.
- **When we tell the financier.** At delivery, through the same triggers that write settlement lines, `notify_fulfilled` is enqueued. The financier activates the plan and starts the schedule. Under spec 33 the protection window runs as usual. A dispute that refunds becomes a `refund` call.
- **Two new accounts:**
  - `1150` Due from financiers (Asset);
  - `5050` Financing discount (Expense).
  - 5040 is taken by spec 35.
- **New charges in `gl_mapping`:**

  | Charge | Debit | Credit | Posted when | Amount |
  |---|---|---|---|---|
  | `financing.funded` | 1150 | 1010 | the plan becomes `active` | the order total |
  | `financing.received` | 1010 | 1150 | a payout line funds the order | the net cash received |
  | `financing.discount` | 5050 | 1150 | the same payout line, for a plan that is `buyer` or `marketplace` funded | the discount kept |
  | `financing.discount.promo` | 6010 | 1150 | the same, for a plan that is `promotion` funded | the discount kept |
  | `financing.refund` | 1010 | 1150 | a refund on a financed order is decided | the refund amount |
  | `financing.clawback` | 1150 | 1010 | a payout line takes back a refund already funded | the amount taken back |
  | `financing.discount.back` | 1010 | 5050 (6010 for a promotion) | the financier returns discount on a refund | the amount returned |

- **Why this shape.** The seller's line still posts `order.gross` Dr 1010 / Cr 2010, and a refund still posts Dr 2010 / Cr 1010. `financing.funded` reclassifies that 1010 to 1150 when the plan becomes active, and the payout clears it. The two sides never depend on which happens first, and 1150 clears to zero per order.
  - *Reason:* `post_settlement_line` stays untouched while four specs in flight replace it, and escrow's "nothing posts until release" still holds for the seller's side.
- **Worked example.** Price 1,000 and a 3% discount:
  1. Delivery posts Dr 1010 / Cr 2010 for 1,000.
  2. Activation posts Dr 1150 / Cr 1010 for 1,000.
  3. The payout posts Dr 1010 / Cr 1150 for 970, and Dr 5050 / Cr 1150 for 30.
  - The result: 1150 is 0, and the bank shows 970 in.
  - A 400 return after the payout posts Dr 2010 / Cr 1010 (the seller's refund line, as today) and Dr 1010 / Cr 1150 (`financing.refund`). The next payout then takes the 400 back (`financing.clawback`) and may return 12 of discount (`financing.discount.back`).
- **The posting function.** `post_financing_entry(charge, ref, amount, on)` posts through `gl_mapping`. Its `ref` is the application or payout line, and closed periods move to the first open one (spec 15's rule). It is idempotent per (charge, ref), so a repeated webhook or a retry posts nothing twice.
- **Currency.** Postings are in USD at the order-date rate, as spec 15 does. The payout's own-currency figures are kept on the payout line. FX differences are not in this spec, as in spec 30.

### 11. Payouts and reconciliation

- **`financing_payouts`** holds one row per payout: provider, market, currency, `paid_on`, `bank_ref`, `gross`, `discount`, `clawbacks` and `net`.
- **`financing_payout_lines`** holds the lines of each payout: payout, application (nullable), kind (`funding`, `clawback`, `discount_back`, `fee`), amount and discount.
- **Where payouts come from:** the provider's `payout.created` webhook, or the sandbox's nightly payout. The operator can also record one by hand ("Record payout", with a required reference and memo) for a provider that sends statements by email.
- **Matching.** Each financed order has an expected amount: total, less refunds, less the expected discount at the rate-card percentage. Its match state is one of:
  - `awaiting_funding`, `matched`, `short`, `over`;
  - `unmatched`, for a line naming an application we do not know;
  - `late_funding`, set by the nightly job.
- **When postings happen.** A line posts its charges only when it is matched or the operator accepts the difference with a reason. An accepted difference posts to 5050 as a discount difference.
  - *Reason:* finance decides on discrepancies, and nothing is written off silently.

### 12. Returns and cancellations

- **Before the plan is active** (cancelled before delivery): a `cancel` call is enqueued and nothing is posted.
- **After activation**, when a `refunds` row is decided for a financed order:
  - a `refund` call is enqueued, for the whole amount or for part of it by line and amount;
  - `financing.refund` is posted;
  - the seller's settlement is reversed by spec 15's existing refund path (the line's `refunds`, or an `SL-RF-` line).
  - The provider's answer either shortens the plan or closes it as `refunded`, and the mirror follows.
- **Inside the cooling-off period**, a buyer who withdraws from the credit agreement keeps the device and owes the price. That is the provider's process. Our order is untouched and the provider's `cancelled` event means a clawback on the next payout.
  - *Reason:* withdrawing from credit is not a return of the goods.

### 13. Personal data and access (spec 25)

- **What we store:**
  - on `financing_applications`: ids, amounts, term, state, consent time, pre-screen reason codes, the provider's reference, the decision category and the offer;
  - on `financing_plans` and `financing_plan_instalments`: dates, amounts and states.
  - No identity documents, date of birth, income or address are stored. The buyer gives those on the provider's page.
- **What is tagged** in `pii_columns`:
  - `financing_applications.provider_customer_ref` (pi, `hash`);
  - `financing_applications.decision_reason` (pii, `free_text`, `redact`). It is visible to the subject, and to the finance and risk operator roles by `operator_roles` id at build time.
  - `pii_build_view('financing_applications')` builds `financing_applications_protected`.
  - Screens and functions read applications only through that view, and buyer names only through `consumer_profile_protected` and `orders_protected`.
  - *Reason:* a credit decision is personal data.
- **What goes to the provider:** name, email, mobile and delivery city, read at send time and only after consent. Nothing goes from the pre-screen, and nothing from telco records.
- **RLS:**
  - the shopper reads their own applications and plans;
  - the operator reads all of them;
  - sellers read none;
  - every write goes through definer RPCs that check the caller (`financing_apply`, `financing_accept_offer`, `financing_request_payoff_quote`, `save_financing_connection`, `test_financing_connection`, `simulate_financing_decision`, `record_financing_payout`, `accept_payout_difference`, `retry_financing_event`, `retry_financing_call`);
  - `financing_ingest_event`, `financing_outbound_payload` and `financing_mark_sent` belong to the service role only;
  - `anon` executes nothing new.
- **Retention:** event bodies are purged 90 days after the plan closes, as part of the `financing` job.

### 14. Regulation: what the demo does and does not do

- **It does:**
  - show APR, the total payable, the total cost of credit, fees, the term and a representative example before the buyer applies, and again on the binding offer;
  - name the lender everywhere;
  - show the cooling-off days;
  - give adverse-action wording that names the decider and where to complain.
  - These follow the shape of consumer-credit disclosure in each market, for example India's Key Fact Statement for digital lending.
- **It does not:**
  - lend;
  - check that a provider is licensed;
  - generate the Key Fact Statement or the agreement, which come from the provider's page;
  - enforce cooling-off;
  - report to any bureau;
  - handle complaints for the provider.
- **What is labelled.** Sandbox screens and the help article (`KB-` article "Paying monthly for a device") say that it is a demonstration and that no credit is given.

### 15. Phase 2 (not built now)

- Real provider adapters, one per market.
- Seller-funded 0%: the charge, the seller's opt-in, and the fee on the settlement line.
- Business buyers: device leasing through the requisition panel.
- Telco signals shared with a provider with explicit consent.
- A financier-requested device block.
- `bnpl` and `emi` folded into the providers catalogue.
- A customer-deposits account, together with spec 33's follow-up.
- Automatic payout import from bank statements.

### Recorded by the controller (2026-12-23)

- **Built before escrow and reseller sales.** The user moved device financing ahead of specs 33 (escrow) and 35 (reseller), so this migration does not depend on them: no preflight on 33 or 35, the `financing` nightly job sits after spec 32's `usage` job (escrow's `protection` job will be placed relative to it when spec 33 is built), and accounts 1150 and 5050 stay reserved here (spec 35 keeps 5040). The migration is stamped after the latest one on main at build time; every replaced function (`run_nightly`, `expire_stale_payments`, `settle_payment_attempt`) is copied from the newest migration then.
- **Stock is held during a referral.** A referred application reserves the basket's stock for up to the 48-hour hold (released on decline or expiry), so a device cannot be sold twice while a financier decides.
- **A risk rule for the new method.** The migration adds `device_plan` to the payment-method risk signal's examples and seeds a built-in rule scored like `o-carrier-emi`, so financed orders are scored from day one.
- **Third-party decision (user, 2026-12-23).** The financier decides credit, owns the loan and collects it; the marketplace integrates and pre-screens for eligibility only.

## Not changing

- `emi`, `bnpl`, carrier billing and their checkout behaviour.
- `settlement_write_items`, `post_settlement_line`, `settlement_line_unbalanced`, the settlement run and statements.
- `score_order` and the bands.
- Consumer bills, business invoices, dunning ladders and `operator_dunning_cases`.
- Spec 30's credit, exposure and holds.
- Spec 33's protection rules.
- `api_applications`, `partner_endpoints` and `publish_event`. A financier is not a seller endpoint.

## Migration (for the user to apply)

`20261224100000_device_financing.sql` applies after spec 35 (`20261223100000`), and so after 20261219100000, 20261220100000, 20261221100000 and 20261222100000.

- **Preflight.** It raises "apply … first" if any of these is missing: `reseller_links`, `order_protection`, `vault.create_secret`, `consumer_profile_protected` or `orders_protected`.
- It is one transaction and idempotent, and it copies the latest version of every function it replaces.

**Contents:**

- **`payment_methods`:** the kind check is widened by `financing`. The `device_plan` row is added, with its `payment_method_markets` rows for IN, AE and KE (provider "Aventa Sandbox Financier", and the floors and ceilings above).
- **Accounts and charges:** `gl_accounts` 1150 and 5050. The seven `gl_charges` and their `gl_mapping` rows, each with its `why`.
- **Tables:**
  - `financing_providers`, `financing_connections` and `financing_products`;
  - `financing_status_map`, `financing_applications`, `financing_plans` and `financing_plan_instalments`;
  - `financing_outbox` and `financing_events`;
  - `financing_payouts` and `financing_payout_lines`.
  - Each has RLS, and the grants are narrowed.
- **The sandbox seed:** the provider, three sandbox connections, the rate card and the status map.
- **Personal data:** the `pii_tables` and `pii_columns` rows, and `pii_build_view('financing_applications')`.
- **Functions:**
  - `financing_connection_status_for`, `save_financing_connection`, `test_financing_connection`;
  - `financing_prescreen`, `financing_apply`, `financing_accept_offer`, `financing_request_payoff_quote`;
  - `financing_outbound_payload`, `financing_mark_sent`, `financing_ingest_event`, `financing_sandbox_run`, `simulate_financing_decision`;
  - `post_financing_entry`, `record_financing_payout`, `accept_payout_difference`, `retry_financing_event`, `retry_financing_call`;
  - `run_financing`;
  - the trigger functions for the fulfilment notice and for refunds on financed orders.
- **Replaced** (latest copies, with only the stated changes):
  - `expire_stale_payments`, which skips an attempt inside its application's hold;
  - `settle_payment_attempt`, split into `settle_payment_attempt_core` only if it checks the caller;
  - `run_nightly`, with the 15th job;
  - the risk attribute's help text.
- **The help article** and the scheduled-jobs article sentence.

**Self-check, last, inside a savepoint rolled back with `ZZ999`.** It uses a ZZ shopper, a ZZ device product and the sandbox connection:

1. `device_plan` is in the catalogue with `financed`, `one_off_only` and a `credit_note`, and every financed method still has a floor in each market (the 20260807310000 check, repeated).
2. The rate card is consistent: every row's stated APR matches its figures within 0.1 percentage points, and every row's floor and ceiling sit inside the method's market row.
3. Pre-screen: a guest, a shopper with an open application, and a shopper in band `high` each get the right reason code. An eligible shopper gets `eligible = true` with no reasons.
4. A mixed basket (a device plus a subscription) is refused with the "devices only" reason.
5. Apply and approve: `financing_apply` writes `submitted` and an outbox row with no personal data in it. The sandbox approves. Accepting the offer writes the plan and settles the attempt `succeeded` with the term, the monthly amount and the financier.
6. Decline (`.13`): the attempt is `failed`, the decision category is stored, and the order is still `awaiting_payment`.
7. Refer (`.77`): the application is `referred`. `expire_stale_payments` leaves it alone inside the hold. `run_financing` a day after the hold expires it, enqueues `cancel` and releases the order.
8. Webhooks: the same event twice gives `applied` and then `duplicate`, with one state change. An older event after a newer one is `stale`. An unknown provider status is `unmapped` and the application is unchanged.
9. The outbox: a failed call moves through the retry steps to `failed`, and a row past `expires_at` is `dropped`.
10. Connections: a live connection without a passing test is not `connected`, and offers from it are not shown.
11. Ledger, funding: delivery plus activation plus a sandbox payout posts `financing.funded`, `financing.received` and `financing.discount`. 1150 is 0 for the order, and a promotion-funded plan posts to 6010 instead of 5050. A repeated payout event posts nothing more.
12. Ledger, returns: a part refund after funding posts `financing.refund` and enqueues `refund`. A clawback line brings 1150 back to 0. A refund before activation posts nothing on the financier's side.
13. Escrow: a financed order under protection writes no seller line until release, and its financier postings still clear 1150.
14. Reconciliation: a short payout line is `short` and posts nothing until it is accepted, and then posts the difference to 5050. An unknown application is `unmatched`.
15. Personal data: `financing_applications_protected` masks `decision_reason` for a role without access. No new function reads a tagged column from a base table.
16. The settlement side is unchanged: `post_settlement_line`, `settlement_write_items` and `run_settlements_core` are compared by md5 digest before and after.
17. `run_nightly` lists 15 jobs, with `financing` after `protection` and before `settlements`.

**On live data, the self-check NOTICEs and skips, and never aborts.** These cases are reported in a NOTICE and the check goes on:

- no device product to use;
- an existing order already paid by `emi` or `bnpl` (left alone);
- a shopper already in band `high`;
- a period closed so that postings move;
- a case it cannot build.

Only a defect in the migration's own objects raises.

**Init-plan rule.** No IF ever calls a writing function together with scalar subqueries that read what it wrote. The writing functions are: `financing_apply`, `financing_accept_offer`, `financing_ingest_event`, `financing_sandbox_run`, `simulate_financing_decision`, `record_financing_payout`, `accept_payout_difference`, `post_financing_entry`, `run_financing`, `expire_stale_payments` and `settle_payment_attempt`. Each call is made in its own statement into a variable, and its effects are read in the next statement.

**No `= any ((select f()))`.** Category and state lists are read into a `text[]` variable first, or cast (`= any ((select f())::text[])`), so that it is ANY over the array and not over subquery rows.

### Edge Functions (for the user to deploy, after the migration and after spec 34's)

The demo works without these (decision 5). They are needed for a real provider.

1. **`financing-webhook`** receives `POST /functions/v1/financing-webhook/<provider>/<market>` and is deployed with `--no-verify-jwt`.
   - It verifies the provider's signature with the adapter and the Vault webhook secret, and answers 401 on a mismatch.
   - It then calls `financing_ingest_event` with the service role, and answers 200 for `applied`, `duplicate` and `stale`.
2. **`financing-dispatch`** keeps JWT verification and requires an `x-dispatch-secret` header (`FINANCING_DISPATCH_SECRET`).
   - It sends due outbox rows through each connection's adapter, with the idempotency key, and calls `financing_mark_sent`.
   - In the dashboard, under Integrations › Cron, add a job every minute that calls it.
3. **Secrets:** each connection's API and webhook secrets are added to Vault under the names in decision 4. Only the hints are kept in the table.

## Tests

- **Unit:**
  - in `src/lib/financing.ts`: `financingQuote` (annuity, 0%, fees, rounding, the APR check), the basket eligibility, the pre-screen wording, the decline and arrears wording, and the hold and expiry times;
  - in `gateway.ts`: `device_plan` through `financingProblem`, with the existing tests unchanged;
  - in `supabase/functions/_shared/financing/`: the sandbox adapter, signature checking, event mapping and the status map.
- **DOM:**
  - the Checkout option rows with term choices and the disclosures;
  - the gateway's consent, waiting, refer, approve-then-accept, decline and expiry steps;
  - Account › Plans and the plan drawer (schedule, arrears callout and pay off early);
  - each tab of Operator Financing;
  - each screen degrading gracefully before the migration.
- **Migration (text checks):**
  - each replaced function is the latest copy, with only the stated changes;
  - `post_settlement_line` and `settlement_write_items` are not in the file;
  - the init-plan rule;
  - no `= any ((select`;
  - no personal column in `financing_outbox`;
  - the self-check is wrapped in `ZZ999` and its only raises are its own.
- **After apply (live, read only):**
  - re-run `nightly.integration`;
  - a sandbox purchase end to end as the demo shopper;
  - 1150 is zero for every reconciled order.

## Order

- **Branch:** `device-financing`. Build it after spec 35's migration is applied, because `run_nightly`, `expire_stale_payments` and `settle_payment_attempt` must be copied from whichever is newest then.
- **Steps:**
  1. the catalogue, rate card, connections and status map;
  2. applications, the sandbox, ingest and the outbox;
  3. checkout and the gateway;
  4. plans and the buyer page;
  5. the ledger, payouts and reconciliation;
  6. the operator screen;
  7. the nightly job;
  8. the Edge Functions code.
- The migration is for the user to apply, then the Edge Functions steps.
- **On merge:** README ("What changed recently", and the nightly table gains `financing`), `backlog.md` and memory, in the same push.

### Risks to watch

- **Four specs in flight replace shared functions.** `run_nightly`, `expire_stale_payments` and `settle_payment_attempt` must be copied from the newest migration at build time. The preflight guards against applying too early, but not against copying a stale body.
- **Hold times keep stock and baskets waiting.** A 48-hour referral hold keeps an `awaiting_payment` order in place. Stock is not reserved today, so a device can sell out while a buyer waits. The buyer is told when the hold ends, but not that stock may run out.
- **Fraud liability.** If a provider pushes identity fraud back onto the merchant, a financed handset becomes a marketplace loss that `o-carrier-emi` does not score, because it is not in that rule's list. The operator should add a custom rule on `device_plan`.
- **The discount is a pure cost to the marketplace in phase 1.** 0% plans at 4–6% discount on large baskets can cost more than the commission earned. Reports show 5050 against 4010, but nothing stops a loss-making plan.
- **The mirror can be stale.** If webhooks fail, the plan page shows old figures. The "as reported at" line and the health tab are the only defence.
- **Payout timing and FX.** A provider paying days later, in local money, leaves exchange differences in 1150 that this spec does not post. As in spec 30, that is a follow-up.
