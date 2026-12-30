# UI revamp — backlog

Work agreed but not yet scheduled into a spec. Each item becomes its own
brainstorm → spec → plan → build cycle when it is picked up.

## Revamp specs

| # | Spec | Status |
|---|---|---|
| 1 | Foundation + public homepage | Done — merged 2026-11-04 (`5489bb2`) |
| 2 | Commerce — retail and enterprise storefronts, product listing and detail, cart, checkout, header search | Done — merged 2026-11-04 (`f5ee450`) |
| 3 + 4 | Workspace consoles — one pass over the shared console components (`operator/shared.tsx`, used by ~80 operator, partner and enterprise screens) and the three sidebars, then the operator's bento KPI dashboard, grouped navigation and Business Accounts screen. Merged from the original specs 3 and 4 at the user's choice (2026-11-04) | Done — merged 2026-11-04 (`49f40da`) |
| 5 | Account screens (Orders, Subscriptions, Rewards, My account) on a shared account layer and `Dialog`, the carried-over review items, and a validation sweep of every experience at 1280 / 1024 / 390 — spec `2026-11-04-ui-revamp-account-validation-design.md` | Done — merged 2026-11-05 (`b1becf9`) |

Every item carried over from the spec 1, spec 2 and consoles reviews was
closed by spec 5, except the two noted below.

## New enterprise features (deferred from spec 2 — 2026-11-04)

Done — merged 2026-11-05 (`8fd5759`): quote, demo, Contact Sales and enquiry tracking are spec 6
(`2026-11-05-enterprise-enquiries-design.md`), migration applied 2026-11-05.
Done — merged 2026-11-11 (`5a13e47`): buyer-built bundles are spec 7
(`2026-11-05-buyer-built-bundles-design.md`), migration applied 2026-11-11.
Today's bundles are fixed and composed by the operator (Catalogue Review →
Compose a bundle); spec 7 is the buyer-built kind.

The revamp brief asks for these on the enterprise storefront. None exist in
the app today, and each needs database tables with RLS, an operator-side
screen to answer it, and notifications — so they are features, not a
restyle, and get their own spec after the revamp.

- [x] **Request a quote** — buyer asks for pricing on a listing or a basket; operator/seller responds.
- [x] **Request a demo** — buyer books a demo of a product or service.
- [x] **Contact Sales** — a tracked enquiry rather than a mailto link.
- [x] **Enterprise enquiry tracking** — the buyer's list of quotes, demos and enquiries with status.
- [x] **Configurable product bundles** — buyer assembles a bundle with options and gets one price.

## Spec 8 — polish (2026-11-11/12)

Done — merged to main (`35d477a`, `78023e0`, `bea3f7a`, `86cbc33`): all 13 items below. The database check
(migration `20261111300000`) was applied 2026-11-12; its integration test passes.
Plan: `docs/superpowers/plans/2026-11-11-polish.md`.

## Spec 9 — account price books and guided buying (2026-11-12)

Done — merged to main (`a229421`), migration `20261112100000` applied 2026-11-12; its 11 integration tests pass and
the screens were checked in the browser (SmartBuild's seeded price on the book, the shelf and the desk). Spec `docs/superpowers/specs/2026-11-12-account-price-books-design.md`,
plan `docs/superpowers/plans/2026-11-12-account-price-books.md`. Never re-run `20261111300000` now: it would put back the
published-price-only check. Reverses CR-008 ("negotiated pricing not operated here" → "sold here") — confirmed by the user 2026-11-12, on the condition (enforced by the database) that an account price is never below the seller's floor.
Deferred minors: extra reads in the enterprise Price book reload; preference errors shown at the top;
Approvals' off-book marker follows the account's current rule. (Fixed in spec 10: the drawer re-checks prices on
Raise; Approvals and the note lift have tests.)

## Still open after spec 5 (small, non-blocking)

All closed by spec 8.

Found by the spec 5 reviews and sweep, judged not worth holding the merge.

- [x] **Component tests need a DOM.** Vitest runs in Node, so `Dialog`, `useFocusTrap`, `AccountTabs` and the price Retry state are covered by pure-function tests plus the browser sweep only. Adding `jsdom` (a dev dependency) would let them be tested directly.
- [x] My account form labels (`Field` in `AccountView.tsx`) are not tied to their inputs with `htmlFor`/`id` (pre-existing).
- [x] The public product window does not pass `onNotifyMe`, so its "Notify me when available" line stays plain text there (it opens `NotifyMeModal` on the signed-in product page).
- [x] Public `CategorySection` tiles have no description line (consumer tiles do).
- [x] Rewards figures lost their icons: `KpiCard` has no icon slot.
- [x] Order lines show a generic package tile: order items carry no image.
- [x] Rewards progress bar: its cyan end is 1.9:1 against the track (the text label carries the meaning, so not an AA failure).
- [x] Business Accounts: the Waiting chip counts 0 while a search is typed (applications have no searchable text).
- [x] `AccountTabs` sets no `aria-orientation` (the list is vertical only by CSS; arrow keys work both ways).
- [x] `Dialog` does not stop Escape propagating, so another document-level Escape listener open beneath a dialog (account menu, cart drawer) would also close — no such stacking exists today.
- [x] Contrast guard blind spots: a `catColors = {…}` assignment form and template strings inside style objects; the browser scanner skips `color()`/`oklch()` values.
- [x] Requisition lines take `unit_price` from the client; the database does not re-check it against the price book (spec 6 checks quoted lines only). Fixed by migration `20261111300000`, then account prices by spec 9.
- [x] Build warns that the main chunk is over 500 kB (pre-existing): split by persona with dynamic `import()`.

## Changes to be aware of (deliberate, from spec 5)

- `statusTone` now colours console and account pills that were grey: e.g. tickets `new` amber and `closed` green, settlement `paid` green, users `invited` amber, subscriptions `paused` amber and `cancelled` red, bills `open` blue, refunds `approved` green. Refund and ticket `escalated` stay amber, ticket `resolved` is blue ("waiting on you"), a refunded order stays amber.
- `--text-tertiary` is now `#556479` and rating stars use `--star` `#8F5A06` (both for contrast on tinted rows).
- The public header's nav collapses into the menu below 1024px (was 900px).
- A signed-in shopper is pinned to their home market (the picker ignores a switch), so a basket is never carried across markets; only signed-out visitors switch market.

## Candidate features from competitive research (2026-11-05)

From `docs/superpowers/research/2026-11-05-competitive-features.md` (web research with
sources; "lacks" judged from the README and backlog — confirm against the code before
scoping). Nothing here is scheduled; the user chooses. S < 1 week, M 1–3 weeks, L a month+.

Recommended first:
- [x] **Account price books and guided buying** (M) — spec 9, done 2026-11-12 — standing negotiated prices per account, preferred sellers, off-contract flags; builds on spec 6 quotes; closes the unchecked requisition `unit_price` gap.
- [x] **Reorder lists + buyer spend analytics** (S–M) — done: spec 29 reorder lists and spec 28 part 2 spend against budget, 2026-12-22 — repeat purchases and spend by category/cost centre/seller vs budget; also fixes the basket not surviving a reload.
- [x] **Net terms and credit line at checkout** (M) — done: spec 30 pay on account, 2026-12-22 — expose the existing credit & collections limits as a payment option with an invoice due date.
- [ ] **Punch-out (cXML) + invoice-to-PO matching** (L) — reach large accounts from Coupa/Ariba/SAP; behind a flag, one reference system first.
- [ ] **Self-serve eSIM activation + number-port tracking** (M) — QR/reissue on the existing eSIM pipeline; port requests with a spec-6-style status timeline.

Also worth considering:
- [x] Business-unit hierarchy with inherited roles and per-unit approval rules (M) — done, spec 31, 2026-12-22
- [ ] Device financing / instalment plans with credit check (L) — asked 2026-12-23, to start once the work in flight (demo data, usage billing) is done, ahead of the rest of the queue. Builds on the existing EMI method (tenures, floor and ceiling at checkout). User decision 2026-12-23: financing is provided by third-party financiers, so the design is an integration — a provider catalogue and connection per market, an adapter (apply, decision, accept, cancel, refund, early settlement), webhooks with an outbox, a labelled sandbox provider for the demo; the financier owns the credit decision, the loan and collections, and pays the marketplace less its discount. Spec 36 being written (docs/superpowers/specs/2026-12-23-device-financing-design.md); its migration is stamped after the latest one when it is built.
- [ ] Trade-in with instant valuation, credit at checkout (M)
- [ ] IoT self-serve console: activate/suspend SIMs, usage (L)
- [x] Usage-based and tiered billing for subscriptions (L) — done, spec 32, branch `usage-billing`, migration `20261219100000` to apply
- [ ] RFQ broadcast: one need, several sellers bid (M)
- [x] Escrow-style order protection (M) — merged 2026-12-24 after a review, a re-review and a rounding fix (decided: commission relief kept through repricing, fixed now; all six wording/column deviations accepted); built on branch `escrow-protection` 2026-12-24 (migration 20261221100000, to apply; report in the session scratchpad). Fix round 1 (2026-12-24, after review): commission relief kept through repricing (C1), refunded scopes never written again (I1), tax-basis pricing (I2), a full part refund is a full refund (I3), live-data notices (I4), honest evidence wording (I5), withdraw confirms (I6), M1 (no negative line net), M2 (case 19 on the fixture seller), M6/M7 ("will be paid in their next statement", local date). Deferred: M3 `released_on` is today, not the night's `p_as_of`, on a catch-up run; M4 a protection closed because its order failed or was refunded leaves held lines `drop_dead_held_lines` keeps (spec 15 drops only for cancelled; Retry would write them), say so on Not yet settled; M8 `loadProtectionHoldIds` capped at 1000 rows by PostgREST (page or filter on the server); M9 the business console reads role `can_raise` while the database reads `enterprise_users.can_raise`; the retax fee bound ignores relief (a basis flip on a part-refunded on-account line); a buyer path for dispute evidence (the spec's attachment picker); a customer-deposits account so held money is on the ledger from capture; a closed protection is not reopened by a re-delivery. Asked 2026-12-22 for shoppers and business buyers: the buyer's money held until delivery is confirmed or a window passes; a dispute freezes the seller's payout until the operator decides. Spec 33 being written (docs/superpowers/specs/2026-12-22-escrow-order-protection-design.md, migration 20261221100000); queued after the ledger gap. Spec committed 2026-12-22. Follow-up: a customer-deposits account so money held under protection is on the ledger from capture. **Applied 2026-12-24 and verified read-only:** IN, AE and KE all off at 0 days (the operator turns a market on); no protections yet and no ZZS33 rows left; 5 events, 14 rules and 14 templates; help KB-O50 and KB-P31; no open settlement faults; a shopper reads the terms but cannot save them; signed out reads nothing. The first night with fifteen jobs is tonight's.
- [ ] Automated KYB and sanctions screening in onboarding (M, needs a vendor)
- [x] Fraud and risk scoring on orders and accounts (M) — done, spec 13 (`docs/superpowers/specs/2026-11-13-fraud-and-risk-scoring-design.md`), migration `20261113600000` applied 2026-11-26
- [ ] **Omnichannel notifications and customer care (M–L, needs providers)** — asked 2026-11-13. Queued 2026-12-23 after the rest of the queue (device financing, ledger gap, escrow, TMF, reseller). Today: five notification kinds (in-app, email, push, SMS, WhatsApp) and six configured providers (Route Mobile, Twilio, SES, SendGrid, FCM, Meta) on the Channels screen, but no server-side sender, so nothing is actually delivered, and support tickets are in-app only. Wanted: more kinds (USSD menus, Viber, RCS, Telegram, voice), real delivery through an Edge Function with provider keys, and inbound messages that open and answer tickets. Spec 37 written (docs/superpowers/specs/2026-12-24-omnichannel-notifications-design.md): three phases, phase 1 (delivery, receipts, sandbox, existing kinds; migration 20261224100000) first.
- [x] TM Forum standard APIs (TMF620 catalogue, TMF648 quote, TMF668 partnership — not TMF650, which is onboarding) (M) — asked 2026-12-22, so telecom operators and enterprise IT can integrate without custom work (quotes already exist since spec 6; this exposes them, the catalogue and seller partnership in the TM Forum format). Spec 34 committed (docs/superpowers/specs/2026-12-22-tmf-open-apis-design.md, migration 20261222100000, plus Edge Functions for the user to deploy); queued after escrow.
- [x] Channel / reseller sales with reseller commissions (L) — built on branch `reseller-sales` 2026-12-29 (phase 1, referral; migration 20261225100000, to apply after 20261224100000; report in the session scratchpad). Fix round 1 (2026-12-29, after review): self-check on its own ZZ fixtures (C1); attribution columns guarded against client updates (C2); the cap re-clamped when settlement reprices the seller line (I1); Propose plan on the operator tab (I2); referrals convert only on payment (I3); only an active reseller with terms disputes, and upheld needs a payable claimant (I4); a dispute line holds the claimant's share (I5); M5-M7, M10, M12 fixed. Deferred:
  - M3: spec 32 usage credits do not reduce reseller commission; the statement commission rate and gross mix in reseller lines.
  - M4: a suspended or ended reseller keeps earning on subscription months stamped while it was active (needs a product decision).
  - M8: a refund claws back one line when an order has two items of the same product (refunds carry no order item).
  - M9: reseller faults show their raw kind on Not yet settled, and Channel sales is listed for sellers that are not resellers.
  - The re-clamp compares a dispute line with the seller line's full commission, not the claimant's share of it.
  - N3 (deferred, re-review 1): after a settled SL-RC-CX- clawback line, a give-back when the seller's commission rises again raises and leaves a `reseller:cap:<line>` fault that every retry hits.
  - N5 (accepted, re-review 1): the self-check's whole-row partner copy reads contact and email inside the migration only, overwrites them and is rolled back; nothing leaves the transaction.
  Fix round 2 (2026-12-29): N1 a retax correcting line re-clamps the cap and counts in it; N2 index on `reseller_commission_lines(earned_on_line)`; N4 the unused attribution tokens table removed.
  - The spec's self-check rules conflict (section 283 raises, section 347 never aborts); the build follows 283 and the controller's note.
  Phase 2 (assisted orders through quotes, on-platform buy-resell, withholding by line source, notifications) still open. Asked 2026-12-22. Builds on what exists (Beacon Reseller Co on plan CP-RESELL-T2, wholesale purchases, renewals). Spec 35 committed, phase 1 referral sales only (docs/superpowers/specs/2026-12-22-channel-reseller-sales-design.md, phase-1 migration 20261225100000); queued after the TMF APIs.
- [ ] Buyer-facing AI shopping assistant (M–L)
- [ ] Procurement AI: renewal alerts, spend classification (S–M)
- [ ] Delivery scheduling and consolidation (S)
- [x] **Ledger gap: reverse-charge and tax-exempt invoices** (S) — asked 2026-12-22. An order on account posts its gross including tax to the receivable (1100), but a reverse-charge or tax-exempt invoice bills the buyer without tax, so once it is paid the receivable is left short by that tax and never clears. Spec 30's self-check reports the size per currency. Wanted: post the receivable at what the invoice actually charges, and book the difference so the ledger and the invoice book agree. Spec committed 2026-12-22 (docs/superpowers/specs/2026-12-22-ledger-gap-reverse-charge-design.md). Built 2026-12-23 on branch `ledger-gap`, with migration `20261220100000_reverse_charge_and_exempt_in_the_ledger.sql` **to apply** after 20261219100000. Lines on account are written untaxed from the start, `bill_account_orders` re-taxes a line whose forecast the invoice contradicts, and settled lines get `SL-TB-` correcting lines in the open period. The backfill states the size per seller and currency in its first NOTICE. Decisions made in the build: **Applied 2026-12-24 and verified read-only:** 10 invoices stamped reverse charge (ENT-2012's AED invoices and the three INV-AE-2026 ones), no 0% invoice left standard; 8 subscription lines labelled; 1 unsettled line re-taxed and 3 SL-TB- corrections written (USD 230.29 of gross, USD 202.86 off what sellers are owed: PTR-1004 151.96, PTR-1008 101.55 as notified); USD 58.15 moved off 1100, the rest was on invoices already paid; no open faults; one audit row; the seller sees only their own corrected lines. The whole gap was ENT-2012 (UAE).
  - A correction carries negative figures, so the figure checks on `settlement_lines` (gross, tax, commission, fees, fee_flat) now admit a negative value only on a `tax_basis` line. Refunds stay non-negative.
  - Invoices are stamped with the two invoice guards switched off for that one UPDATE, because a historical reverse-charge invoice whose account has since dropped the flag would otherwise be refused. The guards are switched back on in the same block, and the self-check confirms they are on.
  - A settled line whose basis moves between two untaxed bases (reverse charge and exempt) has the same figures, so nothing is written. Its label keeps the old basis.
  - In the round trip, the fee's percentage part is rounded twice, so a line flipped there and back can come back a cent out. The self-check allows 0.01 and NOTICEs it.
  - Subscription and usage lines (`write_subscription_settlement_line`, copied from 20261219100000) carry their invoice's basis and are priced untaxed on a reverse-charge or exempt invoice. `settlement_write_items` reads only the order columns it uses (no `select *`, spec 25). `bill_account_orders` refuses the wrong persona with 42501. Before switching the invoice guards off, the backfill checks that the applying role owns `enterprise_invoices`, and it raises 42501 if not.
  - Deferred minor: spec 33 (escrow) must copy the newest bodies of every function replaced here, keeping the untaxed pricing, the `tax_basis` source and the `retax` kind.
  - Review fixes (2026-12-24), done on the branch:
    - The seller screen reads a positive correction as "Tax collected after all".
    - Self-check 5 NOTICEs, rather than raises, a settled line whose retax rightly wrote nothing (no tax in its figures).
    - Line tables on Statement lines and Revenue share write negative amounts as "−$52.35". This uses the new shared `fmtUsd`.
- [ ] **apply_refund_to_settlement on an untaxed line** (S), from the ledger gap review (I3). A tax-inclusive business refund can exceed the line's gross and over-credit the receivable. Nothing faults it. Cap or scale refunds on lines that are not standard, by 1/(1+r/100) or down to the untaxed gross, and fault the rest.
- [ ] **Ledger gap: deferred minors** (from the review, 2026-12-24):
  - M1. Stamping from the note prefix misses an invoice whose note was later overwritten (a dispute, a hand edit). Consider stamping from `tax_rate = 0` plus the guard's `note ~* '(reverse charge|exempt)'`, with the account's flags as a tiebreak. At least name those invoices in the backfill NOTICE.
  - M3. Self-check 5 passes the whole `orders` row to `order_is_billable`, which reads tagged columns into a composite, as `bill_account_orders` does. A narrowed helper would remove that.
  - M4. A settled line that moves between two untaxed bases, or has a zero difference, keeps its old label. `bill_account_orders` then calls `settlement_try('retax')` on it at every invoice, which is harmless noise. Document it, or derive the label on screen from the invoice's basis.
  - M5. The line counts in `report_commission_by_seller` and `report_sales_by_category` include correcting lines. Count with `source is distinct from 'tax_basis'`.
  - M6. The backfill's seller notification states the planned `d_net`, not the movement measured after the run, and its wording assumes the negative direction (true today). Take the amount from the postings.
  - M7. The spec's database integration scenarios are covered by the self-check only. Add them to the integration suite once the migration is applied.

## Spec 10 — loose ends (2026-11-12)

Done — merged to main (`7de0841`), migration `20261112200000` applied 2026-11-12; its 7 integration tests and the 32
enquiries tests pass. Plan `docs/superpowers/plans/2026-11-12-loose-ends.md`. Calendar invites (.ics) for demos and
quotes; quote expiry judged on the database's (UTC) day; a seller proposes its price on its lines of a desk quote
(private from the buyer); the requisition drawer re-checks prices on Raise; Approvals tests; 44px dialog Close.
Still open: real email needs a provider. Not taken up on 2026-11-13: choosing one (Resend, SendGrid, Postmark, SES…)
means an account, a sending domain and keys, which are the user's decision; the in-app notifications and the
.ics downloads carry everything until then. Follow-up migration `20261112300000` (applied 2026-11-12):
a seller no longer reads the desk's quoted price on its lines of a desk quote (it reads them only through
`my_desk_quote_lines`).

## Spec 12 — business invoices and recent trade (2026-11-13)

Built on branch `invoices-and-recent-trade`. Spec `docs/superpowers/specs/2026-11-13-business-invoices-and-recent-trade-design.md`.
Migrations `20261113400000` (billing run, ninth nightly job `invoices`) and `20261113500000` (demo orders Aug–Nov
2026, invoiced by the run) — **to be applied by the user, in that order**; `invoicing.integration.test.ts` skips until then.
Still open:
- [x] Business subscriptions are not billed by the run; their recurring invoices on file stop at July 2026. Done in spec 14.
- [x] Nothing moves an invoice from open to overdue after its due date (as before). Done in spec 14.
- [ ] Seller settlement lines and ledger postings are not written for the new orders.

## Now (2026-12-05)

- **Requirement drawer fix** (merged 7d624d1). Documents now have an explicit Mandatory / Optional / Conditional choice, and the condition is asked only for Conditional. Form rows line up at the top. There is a new shared `c-field-row--form` and `c-choice-group`.
- **Spec 22: risk rules the operator manages.** Merged 2026-12-05 (263af62) after review and one fix round. Migration `20261205100000` applied 2026-12-06 and verified (18 signals, channel unavailable; 17 built-in rules, all on; no self-check leftovers). Not done: the `op-risk` help article doesn't mention add/retire/restore yet; the `channel` signal is unavailable until orders record a channel.
  - On/off saves at once.
  - Operators add rules built from a signal catalogue.
  - Rules are retired and restored, never deleted.
  - Migration `20261205100000` goes to the user after the merge.
- **Spec 23: commission agreed per category.** The spec is written. It starts after spec 22 merges, on branch `commission-per-category`, with migration `20261205200000`.
  - Plans are managed and versioned by the operator.
  - Each seller has one accepted plan per category, and the Agreements gate requires it.
  - Settlement reads the category's plan. The seed keeps every current rate.
- **Spec 18 task 8a** (partner selling screens) merged (ccbb9c3). Its minor review points go into task 8b.
- **Ticket action bar** aligned (merged 49d20f8).
- **Spec 24: ticket SLAs and escalations from the central ticketing system.** Merged 2026-12-06 (4beb80e) after review and two fix rounds. Migration `20261205300000` applied 2026-12-06 and verified (connection sandbox/not configured; 23 tickets on the local estimate — 14 breached, 3 paused, 6 met, as the demo tickets are old; matrix 12 rows; no self-check leftovers). Not done: nothing sends outbox rows to a real system yet (choose a vendor first); sellers have no ticket list, so their due times don't show; the `ticket_sla_requester` view is security-definer by design (Supabase's advisor will flag it).
- **Spec 18 task 10c** merged 5ac1878: hover handlers to CSS, on-dark tokens, semantic header/footer/login classes, shared controls; the scripted numbered-class pass was reverted on review. 10d (81bfbed) then moved the remaining layout inline styles to named classes (approved first time). Still open: a browser check at 1280/390 of Checkout, PaymentGateway, ProductDetail, CompareTray and ApplyToSell; consolidate c-vstack with c-stack and move utilities to a utilities.css; point .sheet-backdrop at --scrim; map leftover literal paddings (6, 10, 18, 28px) to --space-*.
- **Spec 27: e-invoicing authorities** merged 2026-12-15 (f1f072c) after review and one fix round. Migration `20261214300000` applied 2026-12-15 and verified, after one self-check fix (3369884: a function with side effects was called in the same IF as subqueries that read its effects). IN, KE and AE unchanged and not gated; connections in sandbox, not configured; no pending revisions; no ZZ leftovers. Recent clearances show document ids as plain text: the operator console has no single-bill/invoice view yet.
- **Spec 18 task 10b** (storefront browse and checkout: colours, sizes, radii) merged 10e40e4, approved first time. **10c (storefront layout pass) still to do**: replace the 22 JS hover handlers (Header 8, AudiencePage 6, LoginScreen 4, Footer 2, PublicShell 2) with CSS :hover/:focus-visible; move ~580 layout inline styles to classes and spacing tokens; map raw rgba on dark surfaces to -on-dark tokens; swap hand-built buttons/inputs/chips in Checkout, LoginScreen, ApplyToSell for Btn/FormField/StatusBadge/c-chip; FilterBar and c-chip for Browse filters; Checkout and PaymentGateway last, with a browser check at 1280/390. Also: .sf-count-badge clips two-digit counts; link the disabled address hint with aria-describedby; stronger selected state in Checkout for forced colours; confirm the LoginScreen persona accents still read as distinct.
- **Spec 25 GDPR masking** merged 2026-12-15 (265627c) after review and three fix rounds plus a pre-merge bootstrap safeguard. Migration `20261215100000` applied 2026-12-16 and verified: the backfill linked the demo operator (ou-001 → role-001, Operator Admin; the bootstrap had nothing to do), she holds pii.view_pi and pii.view_pii and sees shopper emails in full through consumer_profile_protected, the base table refuses the API, 45 columns tagged, no self-check leftovers. After applying: look for the NOTICE listing operator rows linked (and any BOOTSTRAP notice); every other seeded staff row has no login and holds no role until someone with Roles & Access uses Link login. Follow-ups: R12 (a Hidden value can't be asked for), screens still without Show (see the spec 25 follow-ups list), untagged candidate columns, per-row masking cost on large lists, and any later migration adding a column to a tagged table must call `pii_build_view('<table>')`.
- **Spec 28 Reports, part 1** merged 2026-12-16 after review and two fix rounds. Migration `20261215200000` applied 2026-12-16 and verified as the demo operator: all six reports run (30, 15, 28, 9, 32 and 6 rows over the default year), report_totals answers (revenue gross USD 1,369,985.05), help article KB-O47 added. Known limits: disputes have no refunded amount (partial counts in full, noted on screen); invoices have no credited date (ageing uses today's status, noted). Part 2 next: operations reports 7–10 and the seller and business-buyer sets (add each new report id to `report_totals`' list).
- **Spec 15** (sales to settlement and ledger) merged 2026-12-16 (b4fc98c) after review and one fix round. Migration `20261216100000` applied 2026-12-18 (re-run 2026-12-21, nothing more to do) and verified: 57 lines written (25 parts, 32 subscription months) across 8 sellers, USD 66,934 gross, 22 late (moved into the open period), none held, no open faults, 163 ledger postings and no tax postings, no self-check leftovers; the 21 seeded unsettled lines (PTR-1003, 1006, 1009) left as they were. Decisions: the seller remits sales tax on their own goods (no tax leg to 2200; 2010 moves by net); the backfill never duplicates an order item that already has a line (item id, or order_ref + product); risk-held orders don't settle until released; late lines are priced at their sale date. Follow-ups: R1 guard `drop_dead_held_lines` explicitly (zero figures, no statement, no postings) as operators can edit settlement_lines; R2 record a payment fee too large for the lines as a fault/audit row, not only a WARNING; R3 self-check for a held line dropped on part failure and the flat fee charged once; R4 format the date on the seller's "Sold, not yet payable" card.
- **Spec 28 Reports, part 2** merged 2026-12-22 after review and two fix rounds. Migration `20261216200000` applied 2026-12-22 and verified read-only: as the operator all six reports run (orders 59 rows, ticket SLA 7, onboarding 25, risk 4, spend 29, requisitions 24); as the seller (Nimbus) sales 7, fulfilment 12, settlements 7; as SmartBuild spend 10 (budget beside its own quarter, e.g. IT and infrastructure 12.8% of 2,500,000), requisitions 12, ageing 3; report_totals answers for each; help articles KB-P29 and KB-B25 added. Live gate statuses are cleared/current/pending/failed and application states submitted/draft, so no filter choice is missing. Decisions: a cost centre's budget is set against its spend inside that quarter only, repeated on its rows and never totalled; FY27 is the fiscal year that ends in 2027 (a January start makes it calendar 2027); an undatable quarter shows its budget with no quarter spend; held orders are left out of spend. Follow-ups: an account risk history table so account bands can be shown over time; after applying, check the onboarding gate and application statuses against live data (`rejected` was dropped from the filter lists as nothing writes it); the requisition approvals report has no explicit persona guard (RLS is exact there).
- **Spec 29 Reorder lists** merged 2026-12-22 after review and one fix round. Migration `20261216300000` applied 2026-12-22 and verified read-only: both tables readable by SmartBuild, the operator and (empty) the seller; anonymous refused; `add_list_to_requisition` and `delete_reorder_list` answer a missing list as designed (P0002, deleted 0); no self-check leftovers. No reorder lists exist yet: seed a few for SmartBuild and Meridian in the synthetic-data pass. Decisions: lists belong to the account; Add to requisition reuses the basket path; the price rule is copied from `guard_requisition_line_price` and the self-check proves the guard accepts it; a list's cost centre is suggested when every added line agrees; bundle parts are left off lists; `save_reorder_list` takes the version read and refuses a stale save (40001). Follow-ups: N-1 Add to requisition could replace the panel's unsaved edits after a failed save (refuse while the save error shows); spec 31 copies `add_list_to_requisition`.
- **Spec 30 Pay on account** merged 2026-12-22 after review and two fix rounds. Migration `20261217100000` applied 2026-12-22 and verified read-only: on_account is in the catalogue and offered in no market; all 46 business orders read on_account; the three receivable charges exist (18 receivable postings); exposure as projected (ENT-2007 INR 3.10m against 990k, over limit; ENT-2011 456k; ENT-2012 AED 49.7k; ENT-2013 408k; ENT-2014 KES 639k); five accounts held for overdue, ENT-2015 ok; days to pay 30/45/30/30/30/15 from the contracts; SmartBuild reads its own figures and is refused ENT-2014's (42501), a shopper is refused; no open faults, no self-check leftovers. Decisions: holds, never refusals (refused band, overdue, no rate, over limit, in that order); no grace period on overdue; exposure and limit compared in the account's currency at the latest rate, a missing rate holds `no_rate`; committed exposure counts on-account orders from the 2026-08-01 billing floor (`billing_floor()`), and earlier orders stay on 1010 in the ledger; `net_days` filled from the terms once and kept on renewal; `open_subscription_invoice` replaced (the terms regex lives there). After applying: recheck enterprise, credit, requisitionOrder and bundles integration tests (new approvals on overdue accounts are held). Follow-ups: reverse-charge/exempt invoices leave the receivable short of the order gross by their tax; subscription settlement lines still post to 1010; spec 22's over-limit risk fact (20261205100000) compares converted exposure with the unconverted billing limit — use `account_credit_limit` next time that function is replaced; a definer reading exposure for another persona must not call the gated `account_exposure` directly.
- **Persona code fixes (B1–B5)** merged 2026-12-22 after review and four fix rounds. Migration `20261217200000` applied 2026-12-22 and verified read-only: `settlement_payout_leg` deducts a carried debt and floors the payout (100 less 10 withheld with 150 owed pays 0 and carries −60; 300 pays 145); no stored payout is negative; every complete run has a finished_at (the seeded Feb–Jul runs backfilled); a business user and a seller are refused `apply_notes` and `apply_settlement_adjustments` (42501). No Sep–Nov statements yet: the next nightly settlements run raises them (check the morning after: monthly sellers get Sep, Oct, Nov; PTR-1002's November carries its shortfall). Decisions: a negative statement pays 0 and its shortfall is deducted from later payouts until recovered; "latest statement" counts open ones (void excluded); no carry on an open statement, `close_open_statements` pays through `settlement_payout_leg`; notes only on the latest statement, operator or nightly run only; unsettled lines dated on or before a seller's latest statement (orphans) are reported, not settled, left for the demo data pass; catch-up tax certificates for past quarters are 'pending'. After applying: read its NOTICEs (orphan lines, skipped checks, sellers the dry run refused); run the integration suite once (wholesale test is read-only now). Follow-up: d2's post-close skip could raise instead. **First live run (night of 22–23 Dec), checked read-only:** three catch-up runs, RUN-20260930-C (5 statements), RUN-20261031-C (4) and RUN-20261130-C (3), all `complete`, `finished_at` set, nothing failed; 12 Sep–Nov statements raised (PTR-1002, 1004, 1008, 1010, 1011); quarterly and half-yearly sellers skipped as already settled; PTR-1012 (onboarding) and PTR-1015 (suspended) skipped as not live; no stored payout below zero. PTR-1002's November no longer fails. Under investigation: positive carried amounts (holdbacks) that are carried in but neither paid nor carried on (PTR-1002 Nov 2,905.77; PTR-1011 Oct 809.64), PTR-1002 Oct carrying 2,905.77 on a net of 0, and PTR-1011 Nov's 9.29 below the minimum payout not carried. **Explained 2026-12-23 (checked live): no money lost or paid twice** — the holdback has always been paid in the same payment and only labelled as carried; PTR-1002 Oct's net was taken by a 2,858.63 wholesale recovery (the carried 2,905.77 is a stale label); PTR-1011 Nov's 9.29 went into reserve tranche RSV-1011-202611 (back 29 May 2027). Both behaviours predate the fix.
- [x] **Enforce the holdback and the minimum payout** (user decision 2026-12-23: enforce both). Merged 2026-12-23 after one review fix round (re-review approved), from `enforce-holdback`, migration `20261219200000` (to apply after merge); review fix round 1 done (seller wording and capped figures, 42501, no PII `select *` in the run, reserve bound on the capped hold, `id desc` tiebreak on the carry, self-check skips on live data). Deferred: M7 (note sentences written before notes/wholesale can go stale; "held back until" names the next close, not the due date; `carry_shortfall`'s message on a covered new row) and M9 (a void new statement's carry is still read; a pay rounding to 0.00 with no minimum is neither paid nor carried; `hold_days` longer than the period; the minimum on recompute is the current contract's). Decisions: open statements on file (ss-1015-202601, ss-1006-202607) close on the old rule; the minimum is compared in the payout currency. New statements subtract the holdback from the payout and add a positive carried-in back; below the contract's minimum the payout is 0 and the amount carries. Cut-over: a positive carry from a statement raised before it counts as 0 (those holdbacks were already paid). Small follow-up migration; queued right after usage billing. Decided by the controller: the two open statements on file (ss-1015-202601, ss-1006-202607) close on the old rule; the minimum is compared after converting to the payout currency. Deferred: M7 (a statement's note can go stale after notes or wholesale change it), M9 edge cases (a voided statement's carry, a zero minimum's 0.01, a hold longer than the period, the minimum in force when raised), and a carry in used up paying a debt still reads 'paid with this statement'. **Applied 2026-12-23 and verified read-only:** all 79 statements on file are marked carry_paid (paid their holdback); the two open ones (ss-1006-202607, ss-1015-202601) close on the old rule; no payout below zero; no ZZHB test lines left; the running-period view reads for the operator (11 sellers) and for a seller (their own only); a business buyer reads no statements. The first statements under the new rule come with the next settlement run.
- **Spec 31 Business units** merged 2026-12-22 after review and one fix round (plus the controller's null fix). Migration `20261218100000` applied 2026-12-22 (the first attempt failed with 42883 `text = text[]` and rolled back whole: `= any ((select f()))` was read as ANY over subquery rows; fixed by casting `::text[]`, a1edf28) and verified read-only: one root `BU-<account>` for each of the 6 accounts, every person and cost centre in a unit (10 and 10 placed), no self-check leftovers; SmartBuild at the root sees what it saw before (14 requisitions, 17 orders, 4 cost centres, 6 subscriptions), spend report 10 rows with a unit; `place_requisition_order` answers. Decisions: roots `BU-<account>` made for every account and for new ones by trigger (`ensure_unit_root`); account rules root-only; business orders no longer carry the buyer's `user_id` (nothing read it); `place_requisition_order` checks its caller (operator, scheduler, or the account inside the requisition's scope, or its raiser or decider). After applying: read the `SPEC 31 ORDERS READ TIMING` NOTICEs (indicative); if the orders read is clearly slower, add an index on `orders (account_id, cost_centre)`. Follow-ups: refunds, tickets and enquiries stay account-wide (recorded); roots made later are stamped with the migration's name.
- **Demo data pass** merged 2026-12-23 after review and one fix round (plus the controller's fix for a read of the dropped `consumer_tickets` table). Migration `20261218200000` to apply (after 20261218100000). All or nothing: any area that fails stops the migration. Decisions: no commission-plan change for Nimbus (commercial, not data); existing records keep their requirement version; no back-scored 'hold' bands; deletes pinned (stub orders by ref, loyalty loops by the suite's exact signature, with balance checks); Wanjiru linked through `sso_link`; certificates filed only for closed quarters; old Jul/Aug shopper bills left as they were. Follow-ups: the Security tab says "no separate password" for telco-linked shoppers who do have one; the self-check's loop test uses the old broad match. **Applied 2026-12-23 (third attempt, after fixes 0c0d06b and d5f55c0) and verified read-only:** 6 stub orders and 218 + 204 loyalty loop rows gone; 12 overdue invoices paid, INV-2007-202610-INR kept overdue on purpose; 6 shopper orders (S06 held, band hold, score 80) and 9 business orders placed; 64 parcels dated; 31 invoices and 18 bills cleared, none failed; 5 reorder lists; no open settlement faults. The 7 new delivered orders (ORD-882101/104/107/108, D2612-S01/S02/S04) wrote 7 settlement lines (none held) and 21 ledger postings, which answers 'seller settlement lines are not written for new orders' (spec 15 does it).
- **Spec 32 Usage-based and tiered billing** merged 2026-12-23 (re-review approved) from `usage-billing` with one review fix round. Migration `20261219100000` to apply (after `20261218100000` and `20261218200000`). Thirteen nightly jobs: reminders first, tax-rules then usage before invoices. Decisions: business subscriptions only; graduated tiers over a pooled allowance, rounded once a month; offers per product, meter and currency, copied onto the subscription from a month start; `record_usage` answers each record and never fails the batch; corrections replace the record they name; a stuck account is held two nights and billed flat on the third; late usage is shown as billed next month and arrives as an adjustment; credits never take an invoice below 0 (the rest waits), and a 0.00 usage invoice is paid on issue; a credit is spread over the month's seller lines, capped at what each has left, the rest as an `SL-RF-` line; `subscription_billed_for` ignores usage lines. After applying: read the `SPEC 32 SELF-CHECK` NOTICEs (cases 2 to 11 run on ZZ fixtures), check SUB-7783 and SUB-7784 have meters and December records, and re-run `subscriptionBilling.integration`, `nightly.integration` and the settlement integration test. Follow-ups (minor, not done): M4 a carried credit repeats the full quantity change, M5 re-rating reads every month every night, M7 "Included" shows on any 0.00 subscription line, M8 the usage line's detail prints the word usage, M9 the spec names 20261217100000 for `bill_account_subscriptions` and omits `subscription_billed_for`, M10 held usage arrives as a usage line rather than an adjustment. Applies after `20261218200000`. Deferred minors: M4, M5, M7–M10 from the review; N1 the allowance type check runs after the cast (a text allowance gets the raw cast error); N2 a split credit's pieces can differ from the total by a cent in `orig_amount`. **Applied 2026-12-23 and verified read-only:** 4 offers (SKU-5002 data, SKU-6005 archive, USD and INR); meters on SUB-7783 (Aventa's own) and SUB-7784 (PTR-1010), both ENT-2007, from 1 Dec; 46 December records; no charges yet (December is rated on 1 January); no ZZ32 leftovers; help articles KB-O48 and KB-P30 published; the business buyer reads both meters, a seller who is not theirs and the shopper read none. The first night with thirteen jobs is tonight's.
- [ ] **Security hardening (spec 38), from the 2026-12-29 assessment — queued as top priority.** Assessment: docs/security/2026-12-29-security-assessment.md (35 findings after de-duplication: 3 Critical, 10 High, 9 Medium, 10 Low, 3 Info). Spec: docs/superpowers/specs/2026-12-29-security-hardening-design.md — eight migrations `20261229100000` to `20261229800000` (grants sweep; payments decided on the server and repricing; wallets, refunds and invoices through functions; owner column grants; operator capabilities; server-written audit chain; MFA at AAL2 and the SSO token exchange; URLs, masking and retention) plus a client/deployment part (demo logins behind `VITE_DEMO_LOGINS`, PSP card-entry interface, CSP and headers, toolchain, locked Edge imports, CI gates). Parts 1–3 before any real money or users. **Part 1 built 2026-12-29** on branch `security-hardening-1` (not merged): migration `20261229100000_signed_out_runs_nothing_it_should_not.sql`, to apply after `20261225100000`; report in the session scratchpad (spec38p1-report.md). Decisions: `anon_callable.fn` is the signature as text compared through `to_regprocedure` (a `regprocedure` column would block pg_upgrade); the list is written out (policy helpers, the applicant/registration/Telco RPCs, `sso_begin`/`sso_signin` until part 7) and completed at apply time from pg_policy, pg_rewrite and pg_depend (defaults, checks and invoker triggers on anon-writable tables; invoker functions followed to their definer callees), each such row saying "Found at apply time"; the sweep grants authenticated, the service role and the Auth/Storage admins explicitly whatever they could run before revoking PUBLIC and anon; default privileges revoked in schema public (anon, authenticated, PUBLIC) and globally for PUBLIC (a schema-level entry cannot revoke the built-in PUBLIC grant), so every new function must be granted by its migration; `test_channel` keeps the scheduler path spec 37 gave it; `publish_due_listings` narrows a seller to their own listings rather than refusing (their listing screen calls it on load and there is no nightly listings job); `com_send` sets `aventa.com_send` around `com_payload` so the order manager still gets the real MSISDN while `com_context` masks it for a reader without `pii.view_pii`; `release_number` checks the caller right after reading the row (the owner is on the row); internal-only functions keep a service-role grant. After applying: the self-check must end "SPEC 38 PART 1 SELF-CHECK: passed"; read the NOTICE of functions kept for anon at apply time and any "anon could not read" NOTICE; check the storefront, registration and Apply to sell signed out, the four personas' screens, and `nightly.integration`. Fix round 1 (review C1, I1-I4, minors): anon loses its default grant on `order_part` and `account_credit_position` (only signed-in screens read them; both already failed for anon), so `order_is_held`, `order_fraud_cancelled`, `partner_supplies_order`, `contract_in_force` and the credit helpers stay closed (asserted); the apply-time pass reads only policies on relations anon holds a privilege on and ignores names in comments; grants and anon refusals are snapshotted before the sweep and the self-check raises only on what the sweep changed; `com_context` masks name, e-mail and MSISDN by `pii.view_pi` (spec 25 class pi); a non-operator gets only a retail number for themselves, with no account or their own; negative cases for a live shopper, a live business user naming another account and a live seller receiving another seller's stock; a migration-text test that every function a migration from 20261229100000 on creates is granted or revoked in it; `signedOut.integration.test.ts`; the register test fails in CI without the service key; the unused TS rank helper removed (part 5 brings it with its first screen). Deferred: M1b raise when the apply-time pass adds a function nobody acknowledged; M2 domain checks, trigger WHEN clauses and rules are not followed by the pass; M5 a seller may receive stock into any warehouse; assign_number still writes p_order, p_serial, p_holder and p_plan as given on the self-service path. **Part 2 built 2026-12-29** on branch `security-hardening-2` (not merged): migration `20261229200000_payments_are_decided_by_the_server.sql`, to apply after `20261229100000`; Edge Function `payment-webhook` (not deployed: README "Payments"); report in the session scratchpad (spec38p2-report.md). Decisions: repricing applies to basket orders (no account, awaiting payment), whoever writes them; business orders keep `guard_requisition_line_price`; sources 1 and 2 of the spec (quote line, account price) are business-only, so a basket line is priced from `product_prices` for the order's currency, else the base row in that currency, else refused; no promotion is applied because checkout applies none (discount 0 on both sides); checkout writes its orders first and then calls `start_payment`, so `owner_insert_orders` accepts a reference not started yet (`payment_ref_open`); `start_payment` takes `order` and `topup` (`bill` and `invoice` answer "not paid on this page yet": no bill is paid through an attempt today, invoices are part 3); `payment_sandbox_simulate` takes an optional tenure for EMI and BNPL (financed methods need a plan; the longest is used otherwise) and refuses device plans; `payment_sandbox_tokenise` saves the card itself through `save_payment_method` (service role only) under a transaction flag; `payment_providers` has `verified_at`, and live needs a verified provider that is not the sandbox; a trigger guards `payment_settings` for every writer, and another stamps `sandbox` on each attempt from the mode and never lets it change; existing attempts are marked sandbox by adding the column with default true (no UPDATE, so no attempt triggers); UPI and M-Pesa instruments already stored are masked before the PAN guard is added; the PAN guard on saved cards covers kind and detail (not holder, a spec 25 column). Fix round 1 (review C1, C2, I1 and minors): a null outcome refused by the wrapper and the core; basket line quantities 1 to 999 and `order_items_quantity_positive`; a late provider success failed with a refund due, `late_capture_at` and an operator alert; mode fails closed and TRUNCATE refused; going live locks attempts; 12-character checkout references; PSP tokens in the service-only `consumer_payment_tokens`; "Bill to mobile" details masked; webhook Content-Length cap; a double start answered in words; README apply-then-deploy order. Deferred: a nightly clean-up of orphaned unpaid baskets and their never-charged subscriptions (later job; deletes shopper data); subscriptions written by checkout still carry the client's price (SEC-07, part 4, whose brief must price `subscriptions.price` and the bundle-hold price on the server); `wallet_ledger.what` keeps the UPI IDs of old top-ups ("Top-up by UPI …"); orders whose browser died between writing them and `start_payment` stay awaiting payment with no attempt (harmless, never placed; a clean-up job is a follow-up); the live CardEntry adapter waits for the PSP choice; a production project must be built without the demo's seeded payment attempts, or live mode stays refused. **Part 3 built 2026-12-30** on branch `security-hardening-3` (not merged): migration `20261229300000_wallets_refunds_and_invoices_move_through_functions.sql`, to apply after `20261229200000`; report in the session scratchpad (spec38p3-report.md). Decisions: wallet, ledger and closure writes revoked from anon and authenticated (operator write policies dropped too); `spend_from_wallet` (owner or a paying company member, `for update`, promo then cash, once per (wallet, ref) through the service-only `wallet_spends`); `pay_with_wallet` with a new `aventa_wallet` method (kind `stored_value`, no market link) that only it can succeed (the core refuses a stored-value success outside it); `credit_wallet_from_redemption` credits from the loyalty row once (`wallet_redemption_credits`; earlier redemptions marked credited); wallet returns through `request_wallet_return`, `cancel_wallet_return` and `mark_wallet_return_paid` (billing at full); `request_refund` takes an order line (uuid) or a business invoice line, caps at `refund_line_cap` under a per-line advisory lock, and routes by the published policy; `apply_refund_to_settlement` (latest copy) caps too; invoices paid through `start_payment('invoice', …)` (open amount, one in flight or succeeded per invoice by a unique index, not financed or on account) and marked paid by the core, or by `mark_enterprise_invoice_paid` (billing at full, service role); `guard_invoice_paid` refuses a client role setting `paid`; `dispute_enterprise_invoice` replaces the account's update policy; N1 fixed (a late capture or mismatch on any purpose sets `refund_due`; Refunds due shows what each paid for). Fix round 1 (review C1, I1-I4, M1, M3, M4, M7): a business refunds only through its paid invoice line (the order line of an account order is refused); auto-approval measured against the line's cumulative claims, and a duplicate approves only when the payments prove it; the settlement cap counts what other refunds applied and never takes back this refund's own; `guard_refund` pins first_party, seller, account_id, buyer_type and category_id for anyone without billing at full, and keeps an auto-approved refund approved; account admins (can_manage_users) pay and query invoices too, and Billing shows Pay and Query only to members who may (the SmartBuild demo lead does); the self-check's invoice payment skips when live data cannot start one; `spend_from_wallet` internal until checkout uses the wallet; invoice payment wording and the market fallback on the pay screen. Deferred: refund-decision RPCs (approve, partial, decline, escalate, mark refunded) with part 5 (a seller could never change amount; who pays is now pinned); M2 an operator screen for `mark_enterprise_invoice_paid` (a bank transfer is closed from SQL until then); M5 refund evidence with an IMEI, ICCID or long tracking number is refused (Luhn cannot tell them from a card; a device-identifier field is the follow-up); M6 invoice-line refunds share one cap per requisition or subscription and product; M8 integration tests for the new negative cases; checkout does not offer the wallet as a way to pay yet (`pay_with_wallet` is ready). Superseded follow-ups: if anon can still select `account_credit_position` (Supabase's default table grant; it was only ever granted to authenticated explicitly), the apply-time pass keeps `account_exposure`, `account_credit_limit`, `account_exposure_unconverted` and `contract_in_force` anon-callable (each is gated or returns little, but revoking anon SELECT on that view would drop them); `com_context` still returns the customer's name and e-mail unmasked to integrations readers; `email_is_registered` stays anon until SEC-23.
- **In progress (2026-12-29)**: spec 35 reseller (building, `20261225100000`), spec 37 phase 1 omnichannel delivery (in review, `20261224100000`). Spec 34 TMF merged 2026-12-29 after a review and two fix rounds (C1 anon grants, C2 integration identity, C3 credential ownership, I1–I7, N1 app_metadata mark); migration `20261222100000` applied and verified 2026-12-29 (third attempt: the first two stopped on a callee defined later and on the dropped `onboarding_gates.partner_name`); Edge Functions `tmf-api` and `tmf-hub-dispatch` still to deploy by hand; deferred minors N5 (a squatted integration address blocks the app with a 500), N6 (a self-check case no longer reaches the profile branch), N7 (the leftovers read drops its error).
- **Spec 34 TMF Open APIs** on `tmf-open-apis` (built 2026-12-24, not merged): migration `20261222100000` (applies after `20261221100000`, escrow), Edge Functions written, not deployed (README, "TM Forum APIs: the two Edge Functions"). CTK run against sandbox still to do by hand (expected 405s: POST, PATCH and DELETE on TMF620 resources, DELETE quote, every TMF668 write). Follow-ups: sellers answering quotes over TMF648; TMF668 writes (an external partner system submitting an application); TMF622 ordering from an accepted quote; TMF669 Party Role and TMF651 Agreement; spec 32 usage meters as `priceType: usage`; rotate and revoke keys for business-account and desk applications from their own screens (`rotate_credential` and `revoke_credential` are still seller-only); the integration user's business unit (account-wide today, spec 31); retired commission plans are left off a partnership specification (fix round 1). Fix round 1 deferred minors: M5 a live bundle lists the names of option products whatever their status; M6 rate-limited (429) calls count toward the next minute's limit; M8 `api_specs.sha256` keeps the 16-character prefix the other rows use; M9 `Callout` is imported from OnboardingJourney like every other screen, not moved to ui/; M10 `publish_event()` would record an unhandled delivery for a TMF hub topic; DNS rebinding between the send-time check and fetch is not pinned (fix round 2 normalises the registration-time host: zero-run IPv6, short, decimal, octal and hex IPv4, trailing dots; names are judged only at send time, on what they resolve to); CTK: the official TMF668 listener is `partnershipChangeEvent`, this build sends `PartnershipAttributeValueChangeEvent`. Spec 36 merged 2026-12-24; migration `20261220200000` to apply.
- **Docs caught up (2026-12-24)**: CONTEXT.md rewritten for specs 1–37 (df6ccba) and epics_and_stories.md v1.38 with 29 epics and 147 stories (1fcc6a3; specs 34, 35 and 37 marked [In progress], deferred follow-ups [Open]). From now on both are updated with every merge, beside README and this file.
- **Spec 36 device financing** on `device-financing`: merged 2026-12-24 after a review, two re-reviews and fixes (decisions: a payout before activation waits matched and posts after funding; the withdrawal debt posts Dr 1100 / Cr 1150 for phase 1, a dedicated shopper-debt account is a follow-up), rebased onto the ledger gap (migration `20261220200000`, to apply after `20261220100000`; Edge Functions written, not deployed). Deferred minors: M6 `o-device-plan` has no USD 200 threshold (a custom rule has one condition; a built-in one would need a `score_order` change); M14 `sent` outbox rows are never confirmed; M15 the rate card is read-only on the operator screen (spec 8 says editable for the sandbox); M16 the adapter's KEEP list passes the provider's `offer` and `payout` objects into event bodies unfiltered; M12 the screens still use a local money formatter rather than the market's `fmtIn`; M13 the order on a plan is plain text, not a link; a buyer's debt after a cooling-off withdrawal is booked at what the financier took back, not the price; accepting an offer from Account › Plans does not clear the checkout cart. Re-review follow-ups (accepted for phase 1): `financing.withdrawal` posts Dr 1100 / Cr 1150, but 1100 is spec 30's business receivable and nothing collects a shopper's withdrawal debt, so give it a dedicated account ("Due from buyers after withdrawal") or its own reconciliation line; if a clawback line arrives before the financier's plan `cancelled` event it is treated as a refund clawback (over, accepted, 5050) and no withdrawal posts, so re-book it when the cancellation arrives; a payout line waiting for activation shows a green "matched" for ever if the plan is cancelled before delivery (show "waiting for activation" and list it for clawback); N3 a sandbox rate card ended or edited before a re-apply makes the self-check's apply raise. **Applied 2026-12-24 and verified read-only:** device_plan offered in IN, AE and KE; 12 rate-card rows and 3 sandbox connections (test passed); GL 1150 and 5050; risk rule o-device-plan (10 points); help KB-C11 and KB-O49; no ZZ36 rows left; a shopper reads the IN rate card (4 terms, no merchant discount), passes the pre-screen and cannot read financing_products directly; a seller reads no applications or connections; signed out reads nothing. The first night with fourteen jobs is tonight's.
- **Flaky under full-suite load**: RequisitionPanel.reason, MaskedValue and OnboardingRequirements DOM tests sometimes time out in the full run; they pass alone. Raise their timeouts or find the slow wait.
- **Spec 18 task 10a** (shopper account and order screens) merged f51e75f, approved first time. Follow-ups: the shared Table needs a stacked phone mode (four AccountView tables stay on av-table); FormField/Table/Td should move to ui/ so shopper screens stop importing operator/shared; AccountView forms still use raw c-input. Folded into 10b: duplicate .av-section rule, ConfirmDialog cancelLabel, visible reason on the disabled address Remove.
- **Spec 26: notification placeholders** merged 2026-12-14 (69313b2) after review and one fix round. Migration `20261214200000` applied 2026-12-14 and verified (15 placeholders: 11 event, 1 recipient, 3 fixed — marketplace, support_email, support_phone; none retired; no self-check leftovers). Note: spec 25's migration (20261214100000) is older but not merged yet; it will be renamed to a newer timestamp when it merges, as spec 23's was.
- **Spec 18 task 9b** (business-buyer money and account screens, shell) merged 224b776 after review and one fix round (billing and subscription totals per currency). Follow-ups: the shell's signed-in user ("Vikram Shah / SmartBuild Ltd") and search box are hard-coded; the Team permission matrix is still a hand-built table. Not browser-checked at 1280/390.
- **Spec 25: GDPR PII masking** — spec written (docs/superpowers/specs/2026-12-14-gdpr-pii-masking-design.md); being built on branch `pii-masking`, migration `20261214100000`.
- **Spec 18 task 9a** (business-buyer buying screens) merged 9bfad66 after review and one fix round (totals per currency). Follow-ups: the shared Enquiries list/detail still need the sweep; RequisitionPanel could move onto the shared Drawer. Not browser-checked at 1280/390.
- **Spec 23** (commission per category): merged 2026-12-14 after review and two fix rounds. Migration `20261213100000` applied 2026-12-14 and verified (17 carried-over agreements, all seeded and accepted; 8 plans; 4 category aliases; no waivers; no self-check leftovers). Watch: new application category options need a row in `commission_request_aliases`; publishing a seller requirement version with no 'agree' step is now refused.
- **Spec 18 task 8b** (seller money and account screens, plus 8a's minor fixes) merged 3a56921 after review and one fix round. Not browser-checked at 1280/390 yet.
- **Follow-ups from 8b:** the seller Audit log entries, the shell's signed-in user ("Rajesh Kumar / Nimbus Sensors") and its search box are hard-coded; some Settlement figures hard-code "USD".
- **Follow-up from 8a:** Partner Performance shows demo figures as the seller's own (`./data` and hard-coded numbers). Replace them with real data or "Couldn't load", as the dashboards do.

## Spec 25 follow-ups: personal data (branch pii-masking, migration 20261215100000)

- [ ] **Show is still missing on some operator screens.** Masked values show correctly there, but there is no Show beside them yet:
  - Baskets (owner name and email);
  - Numbers & SIMs: holder names, and the age check's date of birth, which reads `[hidden]` for a role without PII;
  - Risk (buyer names);
  - Disputes (buyer names);
  - the Applications desk's documents and phone;
  - Accounts' enterprise users.

  Enterprise billing's account number is shown only on the business user's own profile, where they are the subject and always see it in full. No operator screen shows it.
- [ ] **A hidden value comes back as null** (an audience set to Hidden), so the screen shows nothing and offers no Show. To fix it, return a marker the screen can recognise.
- [ ] **Not tagged yet:**
  - loyalty_members.name
  - number_resource.holder_name
  - support_tickets.messages
  - enquiry_messages.author_name
  - disputes.claimant
  - application_answers.value
  - enterprise_onboarding.document_paths (text[])
  - operator_users (staff)
  - api_applications.contact_*
- [ ] **Speed.** Every tagged column of every row calls `pii_reveal` (volatile), plus one RLS check per row. Watch the Orders and Tickets lists as they grow.
- [ ] **New columns.** After a migration adds a column to a tagged table, run `select public.pii_build_view('<table>')`, or the new column cannot be read through the API.
- [ ] **Encryption at rest and right-to-erasure workflows**, from the spec's "Not changing" section.

## Paused 2026-12-01 (user asked to stop and save tokens for the week)

Where everything stands; nothing half-merged on main:
- **Main** is clean and pushed. Migration waiting for the user: `20261128200000` (spec 20, bill sections and adverts).
- **Spec 18 dashboards**: branch `ui-sweep`, worktree `scratchpad/wt-ui`.
  - Committed: operator dashboard (cb7a910), seller dashboard (a129327).
  - The business-buyer dashboard is half done, staged but not committed.
  - Next: finish the enterprise dashboard, review, merge.
- **Spec 21 onboarding by region** (merged 2026-12-04): branch `onboarding-requirements`, worktree `scratchpad/wt-onb`.
  - Backend, its review fixes and the UI are all done, and main is merged in. Tests pass (only the two timezone failures).
  - Not yet: the final whole-branch review. It was stopped before it reported, so run it again, then merge.
  - Migration `20261201100000` goes to the user after that.
  - Known UI points: the apply form names steps from fixed lists, and the follow-ups view shows ids rather than names.
- **Queue after that**: partner, enterprise and storefront screens; delete-confirmation follow-up; GDPR masking; notification placeholders; e-invoicing authorities; reports; spec 15; reorder lists; pay on account; business units; usage billing; more synthetic data including customers.

## Bundle line prices (2026-11-27, merged; migration 20261127300000 applied 2026-11-28)

User: "while creating a bundle I do not get the option of choosing a discounted price for each product". Chosen:
price per line. Each product gets a "Price in bundle" (seller floor ≤ price ≤ normal price), the bundle price is
the lines added up (read-only) with the saving, and "Apply % off to all" fills the lines. Branch
`bundle-line-prices`; migration `20261127300000_a_bundle_line_carries_its_price.sql` (`product_components.unit_price`,
with DB guards: per line floor..price, operator only, lines add up on insert/update/delete and on bundle price edits) — applied by the user 2026-11-28 (column verified readable). Also fixed: createBundle and composePack now set floor_price/list_price (NOT NULL since 20260731130000 — both inserts were refused before).

## Spec 20 — global bill sections and adverts on bills (merged 2026-12-01; migration 20261128200000 applied by 2026-12-04, verified)

Spec `docs/superpowers/specs/2026-11-28-bill-sections-and-bill-adverts-design.md`. User: "cannot see page to configure the
mandatory/optional sections of the template at global level; also do not see the place for banner/advertisement".
- A Sections tab on Bill Templates, with three rules per section: Required by law (masthead, parties, tax, summary) /
  Mandatory / Optional. Plus label, note, audiences and default order.
- A Bill adverts tab: placements of storefront banners on bills, by market, audience, dates and priority, never on
  dunning or final notices.
- Claude decided the details (user: "take best decisions"). As built:
- Five sections are Required by law (fiscal included). `locked` mirrors the rule.
- Templates are saved in one transaction through the `save_template` RPC, and deferred constraint triggers refuse a template missing a mandatory section.
- Real consumer bills, enterprise invoices and the preview all pick the advert with `pick_bill_advert`, which never shows one on dunning, final or overdue documents.
- A banner placed on bills can't be deleted; pause or end it instead.
- A duplicated template leaves out custom sections.
- Not built: a drag handle; Up/Down buttons only.

## Spec 21: onboarding steps and documents by region (merged 2026-12-04; migration 20261201100000 applied 2026-12-04, verified)

Spec `docs/superpowers/specs/2026-12-01-onboarding-requirements-by-region-design.md`. The user asked: "option of modifying/managing different onboarding steps/documents based on the regulatory requirement for the partners as well customers based on the region of business". Claude decided:
- Versioned requirement sets per audience (seller, business, shopper) and market, with `default` as the fallback.
- Steps and documents carry a regulatory reference, a condition, a validity period and a sensitivity flag.
- In-progress applications keep their version. On publish, the operator can ask everyone already approved to provide new documents, each with a deadline task.
- The operator edits these on a new Onboarding › Requirements tab, with a diff and a preview of what applicants will see.
- The seed reproduces today's ladders exactly. The market starting templates for IN, AE and KE are drafts only.

As built:
- `onboarding_requirement_sets`, `_versions`, `_steps` and `_documents`, plus `onboarding_followups`, with `publish_requirement_version` and `market_code_of`.
- The apply form, the desk and the documents job read each application's stamped version.
- Publishing makes a version effective that day. Scheduled publishing is not supported yet.
- Document types and sizes are limited to what the evidence bucket accepts: pdf, png, jpeg, txt, csv, xlsx, up to 20 MB. HEIC is removed.
- Decided: a follow-up's closing note is visible to the account. The operator's publish note is not.
- Open: re-paper follow-ups show to sellers on their onboarding screen and to businesses on My Details.

## Follow-ups for specs 13, 14 and 17 (merged 2026-11-29; migration 20261128100000 applied 2026-12-01 and verified)

Done, branch `followups-13-14-17`. Decisions:
- A payment whose amount differs from its orders' total fails with `refund_due` and appears on Orders under "Refund at the provider", with a "Mark refunded" action (note required, audited).
- `restate_order` is security definer. Sellers may change only an order part's state and carriage, and cannot move a part to another order.
- Billing: a month that already has a subscription invoice gets a "Part month" line on the next invoice; a month with none gets an `-S2`. Catch-up is at most ONE month before the billed month, so older missed months are not billed automatically.
- A scoring fault leaves `score_failed` plus the fault on order_risk, shown on a "Not scored" Risk tab. Flagged counts 30 days from the decision.
- Band labels read "Low risk" / "Needs review" / "High risk".
- Sellers can't see orders cancelled after a fraud review.
- setLineStatus is removed.

Still deferred (ask first): recalling a seller's push, and device/IP signals.


The user asked (2026-11-28) to keep specs 13, 14 and 17 in the work list. Their main work is merged and the migrations are applied. What is still open is ticked off in each spec's section below. It will be done as one follow-up spec, on its own branch, with one migration: **Built on branch `followups-13-14-17`, migration `20261128100000` — to be applied by the user** (no live run yet; the self-check runs on apply). Recalling a seller's push and device/IP signals stay deferred.
- Spec 17:
  - `settle_payment_attempt` refuses when the orders' total differs from the attempt amount;
  - a seller moving an order part recalculates the order header (`restate_order` as security definer, or an operator-side recalculation);
  - remove `orderOpsRepo.setLineStatus`, or back it with an operator policy.
- Spec 14:
  - proration of a part month;
  - a supplementary `-S2` invoice for a subscription that missed its month (never change a raised invoice).
- Spec 13:
  - a scoring fault leaves a trace on the order;
  - the Flagged list's 30 days count from the decision;
  - the five small UI items.
  - Deferred (feature-sized, ask first): recalling a seller's push, and device/IP signals.

## More synthetic data (2026-11-27, queued after the pending items)

User: "Please add more synthetic data into the platform once the above pending action items are over." To do after
the bundle line prices, spec 19 and the rest of spec 18. Delivered as seed migrations, applied by the user. Every
seeded order creates its `order_part` rows, and the seed respects the RLS and guards of specs 13, 17 and 19. Default
scope, to confirm with the user when it starts:
- more customers (user, 2026-11-27: "customers as well"): many more consumer shoppers and business accounts
  (with users, roles and cost centres) in every market, with addresses, preferences and a spread of sign-up dates,
  segments and activity levels;
- more sellers and listings per market (IN, AE, KE) with floors set;
- shoppers and business accounts with orders, invoices, payments and refunds spread over the last 6 months;
- baskets in every state (for spec 19's reminders);
- tickets, disputes and enquiries;
- bundles with per-line prices;
- notification log history;
- enough volume to make the dashboards, reports and charts meaningful;
- added 2026-12-13 (user confirmed synthetic data stays in the queue): data for the newer features too — open
  service tickets in every SLA state (today's 23 are all old and settled), a few custom risk rules and held/flagged
  orders, sellers on different commission plans per category with pending proposals (spec 23), applications on
  market-specific onboarding requirement sets (spec 21), bill adverts and basket reminders in the log.

## Spec 19 — scheduled reminders (n−x / n+x) and configurable basket windows (2026-11-27; merged 2026-11-28: part 1 backend, migration 20261127400000 applied and verified; part 2 UI — Basket rules drawer per market, Schedule section on dated rules, reminders job counts)

Spec `docs/superpowers/specs/2026-11-27-scheduled-reminders-and-basket-windows-design.md`. User chose "general,
baskets first". Basket windows (pending / abandoned / cleared days) become per-market settings. Notification rules on
dated events get steps (n−7, n−1, n+0, n+2 …) per channel with their own templates, sent by an eleventh nightly job
`reminders`, never twice. First dated events: basket abandoned and clearing, invoice due, subscription renewal,
agreement notice, quote expiry. Seeded steps are off until the operator turns them on.

## Spec 18 — alignment sweep, dashboards and charts (2026-11-27, in progress)

Spec `docs/superpowers/specs/2026-11-27-alignment-sweep-and-dashboards-design.md`, branch `ui-sweep`, no migration.
- [x] Part 1, shared pieces (merged): `Td kind/nowrap/clamp`, header alignment from cells, hidden "Actions" header,
  `RowActions` (2 inline + "More" menu, `ui/Menu`), `FilterBar`, `DateRangeFilter`, `FormField compact` + `FieldRow`,
  `PageHeader`, `KpiCard breakdown/status` + `KpiRow`, `ui/charts` (Column/Bar/Line/Area/Donut/Sparkline, 6D palette
  `--chart-1..6`, `categoryColour`), `/design-system` sections.
- [x] Part 2, filters (merged): Scheduled jobs (date range with 7/14/30 quick picks ending at the newest night, job,
  status; default = newest 14 nights; reads up to 90 days, capped at Supabase's 1000-row response), audit trail and
  notifications log (local-day date ranges, `src/lib/localDay.ts`), dunning, settlement statements, tickets.
  Job filter is single-choice (no shared multi-select yet); "Failures only" = Status: Failed. No date filter yet on
  dunning, settlements, tickets.
- [x] Part 3, operator group 1 (merged): Onboarding, Accounts, Sellers, Catalogue Review — PageHeader, FilterBar,
  shared Table/Td kinds, RowActions (optional stable `id` per action), Tabs with tab panels, KpiRow (new `tone`
  warning/success).
- [x] Part 4, operator group 2 Commerce (merged): Orders, Baskets, Renewals, Inventory, Numbers, Refunds, Rewards;
  shared: tab names "Name (n)" and tab ids/aria-labelledby, KPI headline ranked by converted value when every
  currency has a rate (else nominal), `groupsToKpi`, `.c-sub`/`.c-mono`, RowAction srOnly/expanded.
- [x] Part 5, operator group 3 Finance (merged): Settlement Runs, Revenue share, Credit, Collections, Wallets, Notes,
  Ledger, Bill templates, Markets; KpiCard `tone="danger"`; Menu items carry a visible hint and stay focusable when
  disabled; tab counts in en-US grouping. Logged: the Wallets drawer is not a dialog and its rows are not
  keyboard-openable (pre-existing, WCAG 2.1.1) — own task.
- [ ] `loadAccount` (enterpriseRepo) and the partner record load should return the failed sources as a typed list. The dashboards currently find which card failed by parsing source names out of the error text, so renaming a label would silently turn the error back into a zero.
- [x] **Money bug (found 2026-12-04, fixed in the dashboards work):** `budgetPosition` and `spentThisYear` in `src/lib/enterprise.ts` add invoice totals without checking their currency, so a business invoiced in two currencies gets a wrong budget figure. Group by currency, or convert at recorded rates.
- [x] (fixed in the dashboards work: real trailing 12-month volume on both screens) Partner dashboard: the commission-tier volume in "Where your money goes" still reads the demo `PARTNER_ORDERS`, as `PartnerSettlementPlan.tsx` does. Switch both to the seller's real volume together.
- [x] Done 2026-12-13 (8f0f0fb), plus tickets, roles, users, warehouses, statements and duplicate orders. The consumer-side removes (payment method, address, stock watch) followed in 10a (f51e75f); ConfirmDialog and Btn now live in components/ui. Was: deleting a promotion, channel, storefront banner or notification rule happens with no confirmation (`ConfirmDialog` is imported but not used in Channels and Promotions). Add a confirmation with the item's name.
- [x] Part 6a, operator group 4 Service + Platform (merged 2026-12-01): Tickets, Enquiries (shared EnquiryList: partner and enterprise get the FilterBar too), Disputes, Agreements, Price books, Developer, Promotions, Banners, Notifications (older parts), Channels, Scheduled jobs. Clamped cells keep their hover text.
- [x] Part 6b, operator group 4 Governance (merged 2026-12-01): Audit, Reviews, Content feedback, Roles & Users, Shelves & Rules, Risk, Knowledge base. `--font-mono` token defined (about 25 code/id spots had been rendering in the sans font). Every operator screen is now through the sweep.
- [x] Part 7, dashboards (merged 2026-12-04): operator, seller and business-buyer homes. They use real data only (invented figures removed), a KPI row, a Needs attention list and categoryColour charts. Seller sales count paid orders only (`isSale`), and the commission tier uses real trailing 12-month volume (`loadSellerVolume`), as does the Settlement plan. The budget counts only its own currency and names what it excludes. A failed load shows "Couldn't load", never a reassuring zero. Shared: `ui/Attention.tsx`, KpiCard `link`.
- [ ] Partner, enterprise and storefront screens (the remaining UI waves); dashboards (operator, partner, enterprise); partner/enterprise screens; storefront.
- Deferred minors: Donut has no keyboard focus (hidden table covers screen readers); a Menu whose items are all
  disabled looks dead; `Td clamp` hover title only for plain-string children; menu arrow keys bubble to the row.

## Spec 17 — orders are records once paid, and the risk follow-ups (2026-11-27)

Branch `order-integrity`, migration `20261127100000` — **to be applied by the user**. Spec
`docs/superpowers/specs/2026-11-27-order-integrity-and-risk-follow-ups-design.md`. A shopper may only create their own
unpaid order on their own open payment, add lines only to it, never update an order or line, and delete only an
unpaid, unscored order (checkout's undo); a held order of a shopper who changed market can be released or cancelled;
one bad account no longer fails the nightly rescore; an earlier held order is not "an earlier order"; held orders
show no activation promise and no stage moves.
Still open:
- [ ] `settle_payment_attempt` should refuse when the orders' total on a reference differs from the attempt amount.
- [ ] A seller moving an order part does not recalculate the order header (`restate_order` runs as the seller; sellers have no update policy on orders since 20260810000000).
- [ ] `orderOpsRepo.setLineStatus` has no update policy behind it and no callers — remove or back it with an operator policy.

## Spec 16 — design system v2, wave 1 of the UI modernization (2026-11-27)

Done — branch `design-system-v2`, no migration. Spec `docs/superpowers/specs/2026-11-26-design-system-v2-design.md`.
Direction A "Midnight & Indigo", balanced density (40px controls, 48px rows), tokens with the old names aliased,
upgraded shared components (buttons, inputs, checkbox/radio, Toggle, custom Dropdown behind `Select` with search,
Table with sort and sticky header, dot-and-text status, KPI variants, callouts and toasts, Dialog, Drawer, Tabs,
Skeleton), the `/design-system` reference page and a guardrail test (`UPDATE_GUARDRAIL=1` only lowers it).

**Re-themed 2026-11-27 to the 6D Technologies brand** (user: "design system should be taken from 6dtechnologies.com — colours and styles"), branch `theme-6d`, no migration:
token values only (names kept, `indigo-*` now hold the navy) — navy `#0A2D72` primary, deep navy `#081F52` chrome, orange
`--orange-500/600/700` (`#EE743B` fill only; `#B54A18` accent buttons, white label 5.31:1), `#F4A57E`/`#FADBC5` on dark,
teal `#20776D`, text `#1D1729`/`#4A4752`/`#6C6A72`, surfaces `#F4F2F9`/`#E4E0EE`, 4px controls, Poppins.
`.c-btn--accent` / `.btn-cyan` are the orange CTA; `.c-btn--primary` stays navy.
Next waves (each visual only): 2 console shell and navigation; 3 operator screens; 4 partner and enterprise
consoles; 5 shopper storefront; 6 charts. In wave 3 and after, apply the user's screenshot fixes everywhere:
filter bars on one line at one height (a shared filter bar), tables with one type size per row and right-aligned
tabular numbers, and list any operator-managed list that cannot be added to, edited or retired (ask first).
Still open from wave 1:
- [ ] Checkout not checked in a browser (needs a live basket); check it in wave 5.
- [ ] Dropdown: Tab does not choose the highlighted option; listbox named by its value for some screen readers; caller onBlur fires when focus moves to the search box.
- [ ] Hard-coded pressed/hover shades in console.css and old-palette rgba leftovers → tokens in wave 2.
- [ ] Toasts have no persistent live region; selected table row loses its tint on hover; Drawer height should be 100dvh; tab height ~36px.
- [ ] A built deploy needs the host's SPA fallback for `/design-system`.

## Spec 14 — subscription billing and overdue invoices (2026-11-26)

Merged. Migration `20261126100000` (applied 2026-11-26). Spec `docs/superpowers/specs/2026-11-26-subscription-billing-and-overdue-design.md`.
Still open:
- [ ] No proration: a subscription added after its month's invoice was raised is not billed for that month.
- [ ] A backfill applied late would miss November (not an issue now).
- [x] Seller settlement lines and ledger postings are not written for the new orders or subscriptions (spec 15, merged 2026-12-16).

## Spec 13 — fraud and risk scoring (2026-11-13)

Built on branch `fraud-risk-scoring`. Migration `20261113600000` (applied 2026-11-26; tenth nightly job `risk`).
Still open:
- [ ] A held order that a seller's order manager had already acknowledged is cancelled only on our side; the push is not recalled.
- [x] (fixed by spec 17, 20261127100000) A buyer can still edit an order's total or lines between placing it and the hold; a cancel refunds up to `orders.total`, which can differ from what was paid (tax, bundle price).
- [ ] The Flagged list's 30-day window counts from when the order was scored, not when it was decided.
- [ ] No device, IP or address-reputation signals; the rules use only what the marketplace already records.
- [ ] A scoring fault leaves no trace on the order. (One bad account stopping the nightly rescore: fixed by spec 17.)
Follow-up migration recommended by the final review (2026-11-26), in this order:
- [x] (fixed by spec 17, 20261127100000) **Important:** a buyer can delete their own held order (`owner_delete_orders`; `guard_order_delete` passes non-operators), and `order_risk` cascades with it — the order leaves the Held queue with no record. Refuse a non-operator delete of an order that is held or scored; consider `on delete restrict`.
- [x] (fixed by spec 17, 20261127100000) **Important (older hole):** a consumer can update their own `orders` rows — e.g. `awaiting_payment` → `placed` without paying or being scored, or a new `shipping_address` after release. A buyer should change status only through `settle_payment_attempt`, and not the address or lines once the order leaves `awaiting_payment`.
- [x] (fixed by spec 17, 20261127100000) A shopper who has changed market leaves a held order stuck (`guard_order_currency` refuses release and cancel).
- [x] (fixed by spec 17, 20261127100000) Catch a fault per account in `refresh_account_risk` so one bad account cannot fail the whole job.
- [ ] Smaller: the checkout confirmation still says digital services activate immediately under the held notice; Accounts/Credit show the raw band ("low") and shopper rows show none; Advance/Fail buttons show on a held order (the database refuses them); an undecided earlier hold counts as an earlier order for "First order"; sellers can see refunds (and the cancel note) on an order they never saw.

## Spec 11 — loose ends II (2026-11-13)

Done — branch `loose-ends-ii`, migrations `20261113100000` and `20261113200000` applied by the user 2026-11-13;
`bundleWhole` (5) and `baskets` (7) integration tests pass. Spec `docs/superpowers/specs/2026-11-13-loose-ends-ii-design.md`.
Scheduled jobs screen; the requisition basket kept in the database; flag and cap when stock goes; operator Baskets
screen with reminders; a bundle bought whole; bundle renewals; eight nightly jobs.
Still open (worked on 2026-11-13 on branch `loose-ends-iii`; migration `20261113300000` written, not yet applied):
- [ ] `nightly.integration.test.ts` expects eight jobs, so it passes only after the first night with both migrations (00:30 UTC on 14 Nov).
- [x] **Fixed in `20261113300000`** (answers `changed: false` with a note; `true` when it cleared a flag): `accept_basket_flag` on a line with no flag answers `accepted: true` and changes nothing.
- [x] **Fixed:** saved at once when the page is hidden, and sent as a `keepalive` request when it is closed. Up to ~400 ms of basket edits can be lost if the tab closes right after a change.
- [x] **Fixed:** a bundle part is priced at its selection's bundle price (`cartUnitPrice`). The operator's cart value is approximate (today's list price, not what checkout would charge).
- [x] **Fixed:** "Billed monthly; renews under your account’s agreement" in the configurator and the requisition drawer. A business monthly bundle shows no renewal note (its renewal follows the agreement).
- [x] **Fixed in `20261113300000`** (`report_renewal` charges `subscription_renewal_price` unless the seller names an amount; `vendor_renewal_book` shows that price): A bundle part renewed by its seller (not the marketplace) is not switched to list price after 12 months.
- [x] **Fixed in spec 12** (billing run `bill_account_orders`, migration `20261113400000`): Refund grouping needs `requisition_id` on the invoice line; lines without it are listed ungrouped. Checked 2026-11-13: no code writes enterprise invoice lines today (every invoice is seed data), so there is nothing to fix until a billing run for approved requisitions exists — that run is a feature, and it must set `requisition_id`.

## Still open after spec 7 (small, non-blocking)

- [x] **Fixed — migration `20261111200000` applied 2026-11-12, integration test passes — existing bug:** an ordinary (non-bundle) business requisition raised from the basket fails at approval: `raiseRequisition` never sets the requisition's `product_id` and `place_requisition_order` orders from that single header product, ignoring the lines. Spec 7 orders bundle requisitions line by line; ordinary multi-line requisitions still fail. Fixing it changes a live flow.
- [x] **Fixed in spec 11 (settle refuses a part-bought bundle):** Accepted risk: a shopper who removes the rest of a bundle mid-checkout buys one part at its bundle price. No seller goes below its floor; only the marketplace's discount is exposed. Each part can be ordered only once.
- [x] **Fixed in spec 11:** A requisition raised in a secondary currency cannot hold a bundle (bundles are priced in the account's currency).
- [x] **Fixed in spec 11:** Refund picker and operator order views do not group bundle lines yet (refunds work per part at its price).
- [x] **Covered in spec 11** (a template offering a paused part cannot go on sale; live test with SKU-5004, nothing paused): "A paused part blocks the bundle" is enforced by the database but not covered by a live test (it would pause a real product).
- [x] **Fixed in spec 10 (44×44):** The shared dialog's Close button is 36px tall (24px AA minimum met; 44px target not).
- [ ] Business templates are billed one way (all one-off or all monthly; migration `20261111100000`, 2026-11-11). A monthly business kit (SIMs, managed firewall) could be a second template.
- [x] **Fixed in spec 11 (keyed per user):** The bundle shelf cache is keyed by currency only, so after switching accounts it can be stale for up to 60 s.
- [x] **Decided in spec 11 (bundle price for 12 months, then published, floored):** Monthly parts of a bundle renew at the bundle price indefinitely; decide whether renewals revert to list price.
- [x] **Fixed in spec 11 (nightly `bundle selections` job):** Unused selections (configured, never added) are never cleaned up; only the operator can delete them.
- [x] **Fixed in spec 11 (nightly `payments` job; unpaid orders of another payment no longer count):** An abandoned checkout can leave a bundle half-ordered (parts already ordered can't be ordered again); re-configure to buy it.
- [x] **Fixed in spec 11:** The same selection can go on two requisitions; the second approval then cannot be ordered.
- [ ] Seller-authored templates and a free-form build-your-own are out of scope.

## Still open after spec 6 (small, non-blocking)

- [x] **Calendar invites done in spec 10** (.ics download); email still needs a provider. No calendar invites or email for demos and quotes — in-app notifications only (no gateway).
- [x] **Fixed in spec 10 (seller proposes; desk can use it):** The seller of a multi-seller desk quote can read its own lines but has no screen to tell the desk its price, and cannot read a desk-routed conversation; the desk has to reach the seller outside the enquiry, or reassign it to them.
- [x] **Fixed in spec 11 (kept in the database, watched by the operator, flagged when stock goes):** The requisition basket is not saved across a reload; an accepted quote offers "Add to requisition" again until it is on a live requisition.
- [x] **Fixed in spec 10 (UTC day everywhere):** Expiry is checked against the browser's date on screen and the database's date on accept; around midnight they can differ by a day.
- [ ] Seed enquiries name SKU-5004, which is paused on the live shelf. An accepted quote on it still reaches the requisition (its product facts are read by id, whatever the status); only raising a new enquiry from the shelf needs a live listing.

## Data to check (not code)

- [ ] Every seed agreement has fixed dates and ends during 2027 (SmartBuild CTR-2007-01 on 31 Mar 2027, CTR-2014-01 31 Jan 2027, CTR-2013-01 31 May 2027, CTR-2011-01 30 Jun 2027, CTR-2015-01 19 Jul 2027, Meridian CTR-2012-02 11 Nov 2027). A lapse stops that account buying on account and fails its integration tests. The two with auto-renew (CTR-2014-01, CTR-2011-01) now renew themselves each night once their notice deadline passes; the others need renewing in the operator console, then `scripts/make-agreement-copy.ts` (CONTRACT=<new id>) files the signed copy.

- [x] **A nightly schedule, 2026-11-12** (migrations `20261112600000`, `20261112700000`, applied). pg_cron runs `run_nightly()` at 00:30 UTC: agreements with auto-renew, enterprise subscriptions (renew a year, or end), the marketplace's own subscriptions, expired seller documents, and settlement (closes statements left open past their period, settles every missed month, then today). Each job is logged in `scheduled_job_log`. Run it by hand in the SQL editor with `select public.run_nightly();`; the app cannot call it.
- [x] **Demo data brought to 12 Nov 2026** (`20261112700000`): open refunds, disputes, listing queries and inbound stock moved forward 97 days (as old today as on 7 Aug); expired banners extended or ended; Beacon's treaty certificate renewed; 4 overdue credit reviews recorded; seller-reported renewals filed; FX for Sep–Nov. August settled.
- [x] **Orders and business invoices refreshed in spec 12** (`20261113500000`: Aug–Nov 2026 orders, invoiced by the new billing run). Still not refreshed: shopper bills, seller settlement lines and ledger postings. **Not refreshed (needs a trade backfill if wanted):** no orders, sales, shopper bills, enterprise invoices or ledger postings after 7 Aug. Four shopper bills and four enterprise invoices are still open from August; the ledger's last period is July (open); promotions and earn rules past their end dates still read active (they have no ended state).
- [ ] Beacon (PTR-1009) shows "7.5% reserve, nothing retained" until Q4 closes on 31 Dec: its Q3 payout was entirely taken by wholesale charge recovery, so there was nothing to retain. This makes `credit.integration` "does not disagree with itself" fail until then. The check could look at whether the closed statement had anything payable.
- [x] **Fixed in spec 11 (Scheduled jobs screen):** No operator screen shows `scheduled_job_log` yet; failures are only visible in the table.

- [x] Nimbus Sensors' (PTR-1004) AE market grant was left `suspended` by an interrupted pricing test (2026-11-05); set it back to approved.
- [ ] ~30 `notification_log` rows `NL-ENQ-*` point at deleted test enquiries (`ENQ-10xx`); only the service role can remove them.

- [ ] Beacon IoT Care (SKU-7011) has no INR price — confirm that is intended (seller not approved in India).
- [x] **Contracts and requisitionScope fixed 2026-11-12** (migration `20261112400000`: Meridian Foods renewed as CTR-2012-02 to 2027-11-11, test debris CTR-2012-03 removed; the contracts tests no longer depend on today's date; all 44 pass). - [x] **The other drifted live tests, re-checked 2026-11-12.** Most failures were Supabase sign-in throttling on a full run (run files with pauses). Real faults fixed: the settlement run could not write a statement (`note` column, then two ambiguous names), a won dispute could not void its note after 30 days (`20261112500000`, `20261112600000`); test leftovers cleaned (a dunning ladder, SmartBuild's 20,000 points); help coverage (CRLF), credit and withholding tests no longer depend on the date. All pass except the Beacon reserve item above.

- [ ] Account risk history table, so the account-bands report can show bands over time (spec 28 m9).

## Persona data audit (2026-12-22, read-only) and the demo data pass

Signed in as each of the seven demo logins (shopper IN/KE, seller IN Nimbus PTR-1004, seller KE Beacon PTR-1009, buyer IN SmartBuild ENT-2007, buyer KE Harbourpoint ENT-2014, operator), reading what each screen reads. No RLS or permission bugs; base personal-data tables refuse `select *` as intended. Scripts and raw counts: scratchpad/persona-audit/.

Code bugs (fixed in code, no data needed):
- [x] B3 (urgent): one seller's negative statement (ss-1002-202611, PTR-1002, −2,905.77 USD) aborts the whole nightly settlement run (failing since 19 Dec); the run only settles the current period, so Sep–Oct were never caught up.
- [x] B1: seller Performance renders static Nimbus data (partner/data.ts) to every seller.
- [x] B2: seller Team says "People at Nimbus Sensors" for every seller; seller Audit is a hard-coded July list.
- [x] B4: storefront and business catalogue don't filter by product/partner markets, and the business catalogue falls back to USD (Beacon SKU-7009/7010/7011 on Indian shelves).
- [x] B5: `settlement_run.finished_at` is never set.
- [ ] Follow-up of the settlement fix: nothing moves a withholding certificate from 'pending' to 'filed' (the desk files it, or the data pass does for past quarters).
- [ ] Security tab: a shopper whose account is linked to an Aventa ID (Priya, and Wanjiru after the data pass) is told there is "no separate password" and loses Change password, although a link confirmed with `sso_link` keeps the account's own password. `z_identity_source_follows_link` sets `identity_source = 'telco-sso'` on any link, while `sso_link` says a confirmed link stays 'self'; `securityOptions` reads identity_source. Decide which is right (likely: only a 'provisioned' link sets telco-sso) and fix both.

Data gaps (blank first):
- Seller KE Beacon: Orders, Enquiries, Integrations, Support, Refunds, Rewards, Reviews, Notifications blank; dashboard 0; team of 1; live SKUs have no product_markets rows.
- Buyer KE Harbourpoint: Enquiries, Numbers, pending approvals, price book, notifications blank; team of 1; 5 of 9 orders without a cost centre.
- Shopper KE: My number / eSIM blank.
- Operator Risk: no order scores.
- The calendar stops mid-November: no orders after 11 Nov; 13 active subscriptions with a past renewal; every open refund, dispute and ticket deadline past.
- Statements end in August; consumer bills stop Jul/Aug (73 subscription charges unbilled); 31 business invoices Sep–Dec have no e-invoice clearance.
- No despatch/delivery dates or tracking on any of 138 order parts (fulfilment medians blank).
- Onboarding requirements: only default sets; no regional sets published or linked.
- Test leftovers: loyalty loops (222 rows LM-4001 RDM-01; 209 rows LM-4104 RDM-02), 6 stub shopper-IN orders.
- Cosmetic: 10 KB articles held (B03, B04, O05, O07, O08, O10, P05, P06, P10, P11); no operator FAQs; Beacon's paid statements have no approver; tax-deducted rows without certificates; Nimbus persona card says "Paid in $".
- No reorder lists seeded (spec 29).

Scope approved by the user 2026-12-22: fill everything above and delete the test leftovers (the 431 repeated loyalty rows on LM-4001/RDM-01 and LM-4104/RDM-02, and the 6 stub shopper-IN orders). Code bugs B1–B5 are on branch `persona-fixes` (migration `20261217200000`); the data pass follows as its own migration.
Data pass also (decided 2026-12-22 with spec 30's review): settle the stale overdue invoices on ENT-2011 to ENT-2014 and keep one overdue on purpose, so pay-on-account holds show without blocking every approval. Written after specs 30 and persona-fixes merge, against their triggers.
- **Spec 37 phase 1, notifications are delivered** on `omnichannel-delivery` (2026-12-29), for review: migration `20261224100000_notifications_are_delivered.sql` (to apply after `20261221100000`; it schedules the `notify-tick` cron job), Edge Functions `notify-dispatch` and `notify-webhook` written, not deployed (README › Deploying delivery). Decisions: the spec's preflights on spec 34 (`tmf_settings`) and spec 35 (`reseller_links`) are notices, not refusals, as neither is merged and phase 1 uses nothing of theirs; push goes to the account's FCM topic `user_<id>` (no device-token table); the router reads addresses through the `_protected` views by setting the service-role claim for the duration of the read; gateway runtime state (circuit, pings, receipts, refused webhooks) is in `notify_gateway_state` so the failover guard on `channel_integration` never stops a send; `z_price_notification` no longer re-prices an update that changes nothing priced; WhatsApp needs an approved template only on live gateways (the sandbox simulates without one); Meta's verify token is a third Vault name, `notify_<id>_verify`; SES's webhook secret is the SNS topic ARN. Follow-ups: `run_reminders`' throttle counts only `delivered`, `sent` and `queued` (not `sending` or `read`); a mandatory message moved off a stopped kind can duplicate a row the same rule sends on that kind (phase 2's "Already sent by" rule); a future `pii_build_view('notification_log')` (for example from Governance) re-grants anon its untagged columns; marketing consent is per user, not per seller account; the 10-an-hour test-send cap counts by subject; the escrow reminders (`20261221100000`) write the legacy text too, so they are bridged.
- **Spec 37 phase 1, fix round 1** (2026-12-29, on `omnichannel-delivery`, rebased onto `4e294fe` with spec 34): I1 direct writes on `channel_integration` and `channel_test` revoked from the API, the old Notifications › Channels modal saves through `save_channel_integration`, a guard lets only a passing test or ping set `verified`, and a guard lets only the recipient (through `save_my_marketing_consent`) set `consented_at` (a kind added another way clears it); I2 https endpoints on each provider's own host only (`notify_endpoint_ok`, `hostAllowed`), and a changed endpoint, account or auth mode drops verification; I3 the push topic is an HMAC of the user id with `notify_push_topic_salt` (`my_push_topic()` for the app), and push texts are generic; I4 at most 25 claims a call, a 50 s budget with hand-back (`notify_release`), leases of 50 s plus twice the gateway timeout, a lapsed lease counted as an attempt, an accepted message never resent, the Twilio idempotency header; I5 disabled gateways are not claimed and their queue fails over or waits; I6 numbers and emails scrubbed from provider text (`notify_scrub`, `scrub`). Minors fixed: revokes swept (a test checks every function), the salt is required and read once per route, `retry_notification` re-checks opt-out and consent and counts attempts after the retry, test sends go only to listed recipients with a per-operator cap of 10 an hour under a row lock, honest key status, test-send result and sandbox cost wording, ConfirmDialog and audit (`save_gateway_enabled`) for Back to sandbox and Enable/Disable, the cron `Authorization` header in the README, a preflight for rules whose event no longer names their persona, the claims swap restores null exactly, unverified seller contacts are not used, the sandbox says when a live gateway would refuse a WhatsApp row for want of a template, Meta's billed figure stated as not captured, tests for the bridge in `protection_send`, the handlers and look-alike hosts, and a text check that every LANGUAGE sql function and view calls only what is defined before it. Deferred: m3 `pii_build_view` re-grants anon on a rebuild (fix once in spec 25's function); m6 a mandatory row written for every rule kind is sent on a kind the recipient deselected (suppress with "Sent by <kind> instead"); m10 the rule drawer cannot edit a rule's class, and a new mandatory rule defaults to `service`; m14 a GIN index on `notification_schedule_log.notification_ids`, an SNS certificate cache, and failed-never-sent rows in the cost estimate; m16 own-row readers see `address_hash`, `provider_message_id` and `last_error` through base-table column grants; consent is still one date per rule, not per kind.
- **Spec 37 phase 1, fix round 2** (2026-12-29): N1 Retry now clears the failed send's provider id, provider status and dispatch time, so it is sent again; the dispatcher's "already accepted" short-circuit is gone (it hid retries and never caught the case it was for); each send carries the idempotency key `<log id>:<attempt>`, and a send lost to a lapsed lease reuses its key. The key goes to Twilio as `I-Twilio-Idempotency-Token`, but Twilio documents that header on its own webhooks, not as dedup on Messages create, and Route Mobile, SES, SendGrid, FCM and Meta take no key; no adapter guarantees dedup, so a send they accepted whose answer was lost can still arrive twice (follow-up: reconcile by provider lookups where an API allows it). r2 the verified and consent guards test the schedule inline, so a signed-in caller sees their own 42501 message. r3 the endpoint allowlist is enforced at send and test time only for adapters that send to the saved endpoint (Route Mobile, Meta); Twilio, SendGrid, SES and FCM call fixed hosts (saving still refuses a foreign host for all). **Controller decision (m7):** the test-send cap is 10 an hour per operator, not per gateway; the operator is the abuse unit (recorded in the spec).
- **Spec 37 phase 1 migration applied 2026-12-29** (third attempt: the self-check's tagged-column text scan raised twice on notify_test_recipients; it now reads consumer_profile_protected). Verified read-only: mode sandbox, 4 sandbox gateways verified, live gateways not verified (no Vault keys), quiet hours IN/AE/KE, 12 keywords, 38 status-map rows, no ZZ37 leftovers, anon denied. Edge Functions notify-dispatch and notify-webhook still to deploy.
- **Spec 35 reseller migration applied 2026-12-29** (third attempt: `ea.name` → `ea.company`, then the self-check named `reseller_claw` without its sixth argument). Verified read-only: Beacon (PTR-1009) active on CP-CHAN-STD with 0 steps open, three CP-CHAN payout plans, links BEACON-KE and BEACON-IOT, account 5040, channel risk signal available, help articles, 131 direct orders and none attributed, no ZZ35 leftovers, no open reseller faults, anon denied.
- **TMF Edge Functions deployed 2026-12-29** (tmf-api and tmf-hub-dispatch, both --no-verify-jwt; the dispatcher authenticates by x-dispatch-secret; cron job tmf-hub-dispatch every minute). public_base_url set. Verified: unauthenticated calls 401 with TMF errors, wrong dispatch secret 401, GET token 405, spec servers and tokenUrl show the real host.
- **Spec 38 part 1 migration applied 2026-12-29** (`20261229100000`, first attempt). Verified read-only: signed out, the storefront still reads products, categories and help, and `email_is_registered` answers; anon is refused has_capability, com_context, com_send, set_channel_secret, release_number, roll_renewals, sweep_test_shoppers, order_part, account_credit_position and anon_callable (partners was already refused before this part). Signed in: the operator passes has_capability (integrations, full), is refused a level that does not exist and reads orders, channels and order_part; the shopper, seller and business user get "Your role does not allow this" from the guarded functions and still read their own orders, products, notify status, reseller status and credit position. Cron job tmf-hub-dispatch runs every minute and succeeds; pg_cron's "Succeeded" only means the request was queued, so the HTTP answer is in the Edge Function logs.
- **tmf-hub-dispatch cron confirmed 2026-12-29:** the first runs answered 401 (the job's x-dispatch-secret no longer matched TMF_DISPATCH_SECRET after the secret was reset several times); the secret was set once more and pasted into the job, and the Edge Function logs now show 200 every minute. Note: pg_cron's "Succeeded" only means pg_net queued the request; the HTTP answer is in the Edge Function logs.
- **Spec 38 part 2 re-review minors (deferred 2026-12-29):** N1 Refunds due does not list late-captured wallet top-ups (they show only in the operator alert); fix with part 3's wallet refunds. N2 the basket does not mirror the server's 999-per-line quantity cap (the server refuses with its message).
- **Spec 38 part 2 migration applied 2026-12-30** (`20261229200000`, first attempt). Verified read-only: mode sandbox, the sandbox PSP only (not verified, so live stays refused), all 49 existing attempts marked sandbox and none live, no full UPI IDs left in instruments, no ZZ999 leftovers, 131 orders. A browser's `settle_payment_attempt(…, 'succeeded')` and a null outcome both answer 42501 "A payment's result comes from the provider, not the browser."; a direct insert into payment_attempts, consumer_payment_tokens and payment_events are refused; start_payment refuses an unknown reference and (until part 3) invoices; another shopper's or a business user's sandbox simulate is refused; save_payment_mode needs billing at full (operator no-op works, seller and shopper refused). Anon is refused start_payment, payment_settings and payment_events, and the storefront still reads products. Saved cards seeded before part 2 have no brand or last4; the account screen falls back to their label.
- **Demo-data audit 2 (2026-12-30, read only):** the calendar has drifted (nothing since 22 Dec; refunds, disputes, tickets and quotes past due), and the newer features have nothing to show: no payment through start_payment or the sandbox yet, saved cards without brand or last four, protection off everywhere, no financing applications, no TMF applications, no reseller sales, usage without charges, root-only business units, no Harbourpoint reorder lists, SmartBuild on credit hold, notifications non-sandbox with no consent, 40 statements unpaid past due, GL July to November open. A data migration will fill them after spec 38 part 3 merges, written through the server functions (start_payment, the sandbox, the repricing triggers). Possible code bugs to look at first: B-1 the subscriptions job does not roll 3 KE renewals with past dates; B-2 the settlements job failed 19–22 Dec; B-3 no notification rows after 23 Dec although reminders run; B-4 no operator screen or RPC reads payment_events. The full audit is kept outside the repo.
- **Bug diagnosis of B-1 to B-4 (2026-12-30): none is a code defect today.**
  - B-1 is expected: seller-owned subscriptions wait for the vendor's `report_renewal`. The demo data will report them.
  - B-2 was fixed by `20261217200000`, and the run has been clean since 23 Dec.
  - B-3 is expected: no reminder step is enabled. The demo data will add and enable steps.
  - B-4 is by design.
  - Follow-ups:
    - [ ] `run_nightly` marks a settlements run partial when a seller-period fails (it logs ok=true today);
    - [ ] the reminders job says "No reminder steps are switched on" when steps is 0;
    - [ ] the jobs screen shows subscriptions awaiting a vendor's report, with days late;
    - [ ] optional: `payment_event_trail` for Operator › Payments (billing at read, provider id masked).
- **Spec 38 part 2 re-review minors (deferred 2026-12-29; N1 fixed in part 3):** N1 Refunds due does not list late-captured wallet top-ups (they show only in the operator alert); fix with part 3's wallet refunds. N2 the basket does not mirror the server's 999-per-line quantity cap (the server refuses with its message).
- **Spec 38 part 3 re-review (2026-12-30):**
  - N1 fixed at merge: `apply_refund_to_settlement` takes request_refund's line lock, so two decisions applied at once cannot both reach the cap.
  - [ ] N2 (true before part 3): business refunds never reach seller settlement, because their order reference is a requisition, subscription or invoice id rather than an order.
  - Behaviour change: operators below billing at full (support agents) can no longer change who bears a refund or overturn an auto-approval.
- **Spec 38 part 3 migration applied 2026-12-30** (`20261229300000`, first attempt). Verified read-only:
  - Anon is refused request_refund and pay_with_wallet; the storefront still reads products.
  - A shopper is refused direct writes to wallets, wallet_ledger and refunds, refunds on a line not theirs, spend_from_wallet (internal), wallet_spends and marking a wallet return paid. They still read their own wallet and refunds.
  - The business user is refused marking an invoice paid, paying or querying another account's invoice.
  - The operator gets "There is no invoice" for an unknown id. The aventa_wallet method exists (stored_value).
  - Sellers still read their refunds.
  - No ZZ999 leftovers. 28 refunds, 12 wallets, 0 refunds due.
