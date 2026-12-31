# Project Context — Aventa Telecom Marketplace

> Last updated 2026-12-24. For detail, read `README.md` ("What changed recently", the nightly jobs
> table, migrations), `docs/superpowers/backlog.md` (status, decisions and open follow-ups of every
> spec) and the design specs in `docs/superpowers/specs/`. This file is the map, not the record.

## Overview

A B2B and B2C telecom marketplace: a React + Vite + TypeScript app over a hosted Supabase
(Postgres) project. **Aventa Telecom** is a fictional white-label operator running the marketplace
in three markets — India (INR), the UAE (AED) and Kenya (KES), with USD as the settlement
currency. The visual brand is 6D Technologies (navy, orange call to action, teal, Poppins).

The app opens on a **public front** anyone can browse. Four signed-in personas sit behind it:

1. **Shopper (consumer)** — storefront, basket, checkout (cards, wallet, EMI, device plans through
   a financier), orders with buyer protection, subscriptions, bills, rewards, wallet, account.
2. **Operator** — the marketplace's console: 45 screens in seven groups (Overview, Partners &
   accounts, Commerce, Finance, Service, Platform, Governance).
3. **Seller (partner)** — onboarding by market, listings, orders, enquiries, wholesale, renewals,
   usage, settlement and statement lines, reports, developer keys, team.
4. **Business buyer (enterprise)** — catalogue and three vertical marketplaces, requisitions with
   approvals, quotes and demos, pay on account, business units, reorder lists, invoices, usage,
   reports.

All data is synthetic; the rules are real and enforced in the database.

The static HTML files in `docs/prototype/` (`consumer.html`, `operator.html`, `partner.html`,
`enterprise.html`, moved from the root by spec 38 part 9) are the earlier no-build prototypes. They
are not the app; `README.md` covers both.

## Tech Stack

- **Frontend**: React 18, TypeScript 5, Vite 5. No router: `App.tsx` holds a `Surface` union
  (`public` | `login` | `apply` | `register` | `sso` | `session`) and each console holds its own
  view state. There is no router package (spec 38 part 9 removed the unused `react-router-dom`).
- **Backend**: Supabase — Postgres with row-level security on every table, security-definer
  functions for every state change that matters, pg_cron for the nightly run, Supabase Auth,
  Storage (evidence bucket) and Vault (integration secrets).
- **Edge Functions** (Deno, in `supabase/functions/`): `financing-dispatch` and `financing-webhook`
  (spec 36) are on main, written but **not deployed**. Spec 34 (`tmf-api`, `tmf-hub-dispatch`) and
  spec 37 (`notify-dispatch`, `notify-webhook`) add more on their branches. Since spec 38 part 9
  every function's imports are exact inline `npm:` pins (no import map) and each is declared in
  `supabase/config.toml` with an explicit `verify_jwt`.
- **Hosting**: the build writes `dist/_headers` (CSP and security headers from
  `src/lib/securityHeaders.ts`, with the Supabase origin from `VITE_SUPABASE_URL`); `vercel.json`
  sends the CSP report-only. `src/lib/url.ts` `safeExternalUrl` guards every dynamic link.
- **Design system**: tokens in `src/styles/*.css` (6D palette, 40px controls, 48px rows, 4px
  radii), shared components in `src/components/ui/` and `src/components/operator/shared.tsx`,
  charts in `src/components/ui/charts/`, a `/design-system` reference page and a guardrail test
  (`src/lib/designGuardrail.baseline.json`, which `UPDATE_GUARDRAIL=1` may only lower).
  Every screen reuses the shared tokens and components; no one-off styles.
- **Icons**: lucide-react.
- **Tests**: Vitest 2 with jsdom and Testing Library.
  - `npm test`: about 5,700 unit, DOM and migration-structure tests, no network.
  - `npm run test:integration`: 67 files against the live project, signed in as the demo personas.
  - Each migration also checks itself at the end, on rolled-back fixtures (`SELF-CHECK` NOTICEs).

## Commands

```bash
npm install
npm run dev              # http://localhost:5173
npm run build            # tsc && vite build
npm test                 # unit, DOM and migration tests, no network
npm run test:integration # against the live Supabase project; run files one at a time
npm run assets           # rebuild public/assets/mp/ and src/lib/assets.ts from images/
```

`.env` holds `VITE_SUPABASE_URL` and `VITE_SUPABASE_ANON_KEY`. It is gitignored and must never be
committed; the app throws at import time without it (`src/lib/supabase.ts`). Restart the dev server
after editing it. On Windows PowerShell use `npm.cmd` if script execution is blocked.

Integration tests write to the real database and clean up after themselves. Supabase rate-limits
sign-ins, so a sudden "Incorrect email or password" during a full run is usually the limit.

## Personas and sign-in

**Demo sign-in** (public header or footer) opens four persona cards with their credentials
prefilled. The real sign-in (one address, one password, nothing prefilled) is the same form without
`demo`. The cards exist only in a build with `VITE_DEMO_LOGINS=true` (spec 38 part 9): the
accounts, passwords and cards live in `src/demo/`, behind a dynamic import, and
`npm run build:prod` checks that a production bundle has none of them. Without the flag the header's
"Sign in" opens the real form.

- Shopper: `priya.raman@example.com` / `demo1234`
- Operator: `anika.sharma@aventa.com` / `operator123`
- Seller: `rajesh.kumar@nimbussensors.com` / `partner123` (Nimbus Sensors, `PTR-1004`)
- Business buyer: `vikram.shah@smartbuild.in` / `enterprise123` (SmartBuild, `ENT-2007`)

Sign-in is real Supabase Auth (`signInWithPassword`). **The card does not choose the console**: the
persona comes back on the JWT from `app_metadata`, which only the service role can write, and the
database reads it through `current_persona()`, `current_partner_id()` and `current_account_id()`
(all from `profiles`). `scripts/seed-auth-users.mjs` creates or updates the four accounts and needs
`SUPABASE_SERVICE_ROLE_KEY`.

Other seeded logins are used by the persona audit and tests: a Kenyan shopper (Wanjiru Kamau), the
Kenyan seller Beacon Reseller Co (`PTR-1009`) and the Kenyan buyer Harbourpoint (`ENT-2014`).
Operators are linked to their login by `operator_users.user_id` (Roles & Users › Link login); roles
and audit names follow that link, never an email.

Shoppers can also register, and a customer the telco already knows can open an account from
what the telco holds (the `sso` surface). Sellers and businesses apply through *Apply to sell* or
the business application (the `apply` surface).

## Operator console (46 screens, seven groups)

| Group | Screens |
|---|---|
| Overview | Dashboard (KPIs from real data, Needs attention, per-currency money) |
| Partners & accounts | Onboarding (gates, applications desk, Requirements by audience and market), Accounts (business accounts, units drawer), Sellers (commission plans, markets, settlement tab), Catalogue Review (listings, bundle templates, compose a bundle) |
| Commerce | Orders (incl. Refund at the provider), Baskets (incl. Basket rules per market), Renewals, Inventory & WMS, Numbers & SIMs, Refunds, Rewards |
| Finance | Settlement Runs (incl. Not yet settled), Revenue Share, Credit & Exposure (Held, Who owes us), Collections, Usage, Wallets, Financing, Payments (sandbox or live, providers), Credit & Debit Notes, General Ledger, Reports, Bill Templates (Sections, Bill adverts, Statutory clearance), Markets & Currencies |
| Service | Tickets & SLA, Enquiries, Disputes, Buyer protection, Agreements, Price books |
| Platform | Developer Portal, Promotions, Storefront Banners, Notifications (rules, schedules, placeholders, log), Channels, Scheduled jobs, Ticketing connection |
| Governance | Shelves & Rules, Reviews, Content Feedback, Roles & Users, Audit Trail, Risk (rules, held, flagged, not scored), Data protection, Knowledge base |

My details, sign-in and security, and sessions sit in the account menu.

## Seller console (24 screens)

| Group | Screens |
|---|---|
| Overview | Dashboard (real sales, commission tier on trailing 12-month volume), Onboarding (gates and requirements for each market applied for) |
| Catalogue | My Listings, New Listing (six-step wizard, live commission split) |
| Trade | Orders (parts, protection holds), Enquiries (quotes routed to the seller; prices on desk quotes), Wholesale, Renewals (report a renewal), Usage (meters, records, ingest log), Refunds, Rewards, Settlement (statements, running period, held back, carried), Settlement Plan (commission by category, propose and accept) |
| Insight | Performance, Reports (sales and commission, fulfilment, settlements and refunds), Integrations (endpoints, test calls, sandbox order), Developer (applications and keys), Reviews, Disputes & Support |
| Account | Notifications, Your Team, Audit Log, My Details, Knowledge base |

Statement lines show each line's source (order, subscription, usage, refund, tax-basis
correction), held lines, protection holds and carried amounts.

## Business buyer console (24 screens)

| Group | Screens |
|---|---|
| Overview | Dashboard (budget per currency, approvals, orders in flight), Approvals (off-book marker, credit holds, unit) |
| Marketplaces | Browse Catalogue (market-filtered, account prices, compare, add to list), IoT, Security, Devices |
| Procurement | Orders, Enquiries (quotes, demos, Contact Sales), Refunds, Subscriptions, Numbers & SIMs, Billing (invoices, usage this month, dispute a usage line), Reports (spend against quarterly budget, approval times, ageing), Your Agreement, Price book, Reorder lists, Wallet, Rewards, Support |
| Account | Notifications, Team & Roles (business units card and drawer), Audit Log, My Details, Knowledge base |

The requisition panel (drawer) holds the basket, kept in the database. Its Paying section shows
available credit and the estimated due date.

## Shopper screens

Home, category and product pages (compare up to three, notify me when back in stock), basket
drawer, checkout and payment gateway (device plan: pay monthly through a financier), orders (parts,
tracking, protection: Received as described or Report a problem), subscriptions, rewards, account
(details, addresses, payment methods, wallet, stock watches, notification preferences, privacy,
security, Plans for device financing), knowledge base.

## The public front

`components/public/`: `PublicShell`, `LandingPage` (hero, carousel, banner strip, product rails),
one `AudiencePage` with three configurations (Partners, Retail, Enterprise), `Carousel`,
`ProductRail`. Images live in `public/assets/mp/` and are referenced only through `lib/assets.ts`.
These accessibility decisions are load-bearing. Do not undo them:

- The carousel container has `role="region"`; `aria-roledescription` is dropped without a role.
- Each rail's scroller is `tabIndex={0}` and named by its heading (`useId`).
- The carousel has a real stop control (`SLIDE_MS` is 6000, past the five-second limit).
- `shouldAdvance` refuses auto-advance under `prefers-reduced-motion`; reduced motion is state.

## Major systems

Each line names the spec. Specs are numbered in `docs/superpowers/backlog.md`.

**Onboarding.** A seven-gate machine (`lib/onboarding.ts`, pure). `canClearGate` has no override,
and the technical gate needs registered, authenticated endpoints, test calls and a sandbox order.
Requirement sets are versioned per audience (seller, business, shopper) and market, with Default as
the fallback (spec 21). Applications keep the version they started on, and re-paper follow-ups have
deadlines. The Agreements gate needs an accepted commission plan for every requested category
(spec 23).

**Catalogue and pricing.** Three-tier pricing with a seller floor nobody goes below; per-market
price books (`product_prices`, `product_markets`); listing rules and caps; operator bundles with a
price per line (bundle price = the lines added up); buyer-built bundle templates with slots and
options, settled as parts and bought whole (specs 7 and 11). Account price books, preferred sellers
and off-contract flags apply to business buyers. A requisition line's price is re-checked by the
database (spec 9).

**Enquiries** (specs 6 and 10). Quotes, demos and Contact Sales are one `enquiries` record. A
single-seller enquiry goes to that seller; multi-seller enquiries and Contact Sales go to the
operator desk. An accepted quote goes into the requisition at the quoted price. On desk quotes,
sellers propose their price privately. Expiry is judged on the database's UTC day. Demos and quotes
offer `.ics` calendar invites.

**Orders.** An order is its parts (one per fulfilment kind per seller). Once paid, an order is a
record: shoppers cannot update it, and can delete only their own unpaid, unscored order (spec 17).
A payment whose amount differs from its orders fails with `refund_due` (Orders › Refund at the
provider). Baskets are kept in the database, and a line whose stock or listing has gone is
flagged and capped (spec 11). Basket windows are set per market (spec 19).

**Payments** (spec 38 part 2). The server decides every payment: a provider's signed webhook
(`payment-webhook` → `ingest_payment_event`, deduplicated, stale events refused, amount mismatches
failed and alerted) or, in sandbox mode only, `payment_sandbox_simulate`. The browser may only
cancel. Attempts start through `start_payment`, at the server's amount: a basket order's lines are
repriced from the price book and its totals worked out by the basket's own rule, and a total
different from what the shopper saw is refused. `payment_settings` is sandbox on the demo project
and can never go live while sandbox payments exist. Saved cards are provider tokens (brand, last
four, expiry); the payment page shows a labelled `SandboxCardForm` in sandbox mode and the
provider's hosted fields in live mode, never card inputs of its own.

**Wallets, refunds and invoices** (spec 38 part 3). No client writes a wallet, its ledger or a
return: money moves through `spend_from_wallet`, `pay_with_wallet`, `credit_wallet_from_redemption`
and the wallet-return functions, each locking the wallet first. Refunds are raised only by
`request_refund`, capped at what the line was paid (a business claims against its paid invoice
line only). A business invoice is paid by its payment
(`start_payment('invoice', …)`) or by billing (`mark_enterprise_invoice_paid`), never edited to paid.

**Audit** (spec 38 part 6, `20261231200000`, applied 2026-12-31). No client writes
`operator_audit_log` or `consumer_audit_log`. The browser asks `log_event` (`src/lib/auditRepo.ts`),
and a BEFORE INSERT trigger (`audit_stamp`) stamps every row from the server: actor and role from
the signed-in persona (`server_actor`), `actor_id`, the time, and a SHA-256 hash chain (`seq`,
`prev_hash`, `hash`) under an advisory lock; the logs are append-only. Each persona files only its
own categories. `verify_audit_chain` (Audit at read) backs Operator › Audit's Verify chain.
Functions that took an actor name from their caller (`run_settlements`, `approve_note`, …) now
use the signed-in operator's.

**Links and personal data** (spec 38 part 8, `20261231300000`, on `security-hardening-8`). A
financier's endpoint, `redirect_url` and `manage_url` are kept only when `is_safe_external_url`
passes them against the provider's `allowed_hosts` (the same case table as the client's
`safeExternalUrl`, `src/lib/urlCases.json`). Refunds (`customer`, `detail`, `evidence`), units
(`customer`) and message bodies are tagged personal data: screens read `refunds_protected`,
`stock_unit_protected` and `notification_log_protected`, and a seller sees the buyer's initials. A
shopper asks to be erased on the Privacy card; an operator with compliance at full approves it and
presses Erase (Operator › Data protection › Requests), which calls the `erase-customer` Edge
Function: `erase_customer` as the operator, then `erase_customer_auth` with the service role.
Retention policies and last night's counts are on the Retention tab.

**Operator roles bind on the server** (spec 38 part 5, `20261231400000`, on
`security-hardening-5`). `operator_write_capability` names the capability (all at full) each
table's operator writes need; every operator INSERT, UPDATE, DELETE and ALL policy on those 179
tables requires `has_capability`, ALL policies split so reads are unchanged, and a policy shared
with a seller or a buyer keeps them. `financing_is_operator()`, `tax_authority_writer()` and
`run_settlements` need integrations, tax and settlement at full. `src/lib/capability.ts` mirrors the
ranks; the operator shell reads the role once (`CapabilityProvider`), shows `ReadOnlyNotice` on a
screen the role cannot change, and screens disable what `useCan` says the role may not do.
34 definer functions of the same groups require the capability too, and storage.objects is gated by
bucket; 43 definer functions that check only the persona are the follow-up (part 5b).

**Risk** (specs 13, 17, 22). Each shopper order is scored when its payment settles. Every account
is scored nightly. A score at or above Hold holds the order until the operator releases it or
cancels it with a refund. Business orders are never held. Operators manage the rules: turn them on
or off, or add one from a signal catalogue. Rules are retired and restored, never deleted. Scores
are visible to the operator only.

**Business accounts.**
- *Approvals and units* (spec 31). An account is a tree of up to four levels of units. A role
  applies at the user's home unit and below. A unit's rules can only tighten the account's.
- *Pay on account* (spec 30). Net terms come from the agreement. An approval is held for finance,
  never refused, when the account is over its limit, has an overdue invoice, has credit refused, or
  has no exchange rate to measure exposure with.
- *Reorder lists* (spec 29). Shared, price-free lists that feed the requisition through its usual
  path.

**Invoicing and billing.** On the 1st of each month, the nightly `invoices` job:
- invoices each business account for last month's delivered orders, one invoice per currency
  (spec 12);
- invoices its subscriptions, with part-month lines and supplementary `-S2` invoices (specs 14 and
  13/14/17 follow-ups);
- adds metered usage, rated by the `usage` job: allowances plus graduated tiers, and corrections
  as adjustments or credits (spec 32).

Open invoices past their due date become overdue. Shopper bills use templates with sections that
are Required by law, Mandatory or Optional, and can carry bill adverts, never on dunning, final or
overdue documents (spec 20). E-invoicing authorities are kept per market (IN, AE, KE), with
connections that start in sandbox, dated rule changes applied by the `tax-rules` job, and
clearance stamps (spec 27).

**Settlement and the ledger** (spec 15 and the fixes after it).
- *Lines.* Every delivered or activated order item, and every seller's monthly subscription
  charge, writes one `settlement_lines` row. Commission comes from the plan agreed for that category
  on the sale date. Amounts are in USD at the order-date rate, and the line is held when no rate
  exists. The seller remits sales tax, so the seller is owed the net.
- *Refunds and late lines.* A refund adjusts an unsettled line or writes a refund line. A line
  dated in an already-settled period moves into the open period.
- *The run.* The nightly run settles each seller in its own subtransaction, catches up every
  missed period oldest first, and never pays a negative amount: a shortfall carries forward.
- *Holdback and minimum payout.* Both are enforced: money held back, or a payment under the
  minimum, is carried to the next statement and paid once. Rolling reserves and wholesale netting
  predate these specs.
- *Untaxed sales.* Reverse-charge and exempt sales on account are settled at the untaxed price.
  A settled line is corrected only by an `SL-TB-` line, never rewritten (ledger gap).
  A refund reaching such a line is stated in the money the invoice billed (untaxed), so it is
  applied as stated and capped at the untaxed gross; what the cap keeps back beyond a cent is a
  `refund_untaxed` fault on Not yet settled (ledger follow-ups, `20261231500000`).
- *The ledger.* Every line posts a balanced entry. The main accounts are 1010 bank, 1100 business
  receivable, 1150 due from financiers, 2010 seller payable, 4010 commission and 5050 financing
  discount.

**Device financing** (spec 36). Third-party financiers lend; the marketplace pre-screens and
integrates. There is a provider catalogue, a connection per market, an adapter, webhooks and an
outbox. An in-database sandbox financier makes the demo work: amounts ending .13 are declined and
.77 referred. Checkout shows APR, monthly amount, total payable and a representative example before
consent. Operator › Financing has connections, the rate card, applications, arrears, integration
health and reconciliation.

**Buyer protection** (spec 33). The operator switches it on per market; all three are off at 0
days until then. A protected delivery holds the buyer's money and the seller's lines, with nothing
posted, until:
- the buyer confirms it;
- the window passes (the `protection` job);
- or the marketplace decides a reported problem: release, full refund, part refund, or send again.

A part refund stays off the commission base.

**Personal data** (spec 25). PI and PII columns are tagged on Governance › Data protection, each
with a masking rule and a visibility grid per role, seller and colleague. Reads go through
`<table>_protected` views; tagged base columns are closed to the API. An operator without the
right asks to unmask with a reason, and PII needs a second operator. Every unmask is logged. A
migration that adds a column to a tagged table must call `pii_build_view('<table>')`.

**Service.** Tickets have first-response and resolution clocks, escalation levels and a matrix from
the central ticketing system. Until a live connection syncs, these are labelled local estimates,
and escalations go through an outbox (spec 24). Disputes, refunds with an SLA, and a per-persona
knowledge base with guided walkthroughs complete the service tools.

**Notifications.** Operators write rules per persona and event, with templates per channel.
Dated events get n−x / n+x reminder steps, sent by the `reminders` job (spec 19). A placeholder
catalogue lists every `{key}` a template may use (spec 26). The channel integration records and
per-destination rate cards exist.

**Notification delivery** (spec 37 phase 1, `20261224100000`, on `omnichannel-delivery`).
`notification_log` is the queue. A BEFORE INSERT trigger, `notification_route`, routes every
external row, including the legacy `suppressed` "No gateway is connected for <kind>" rows that
`enquiry_send`, `run_reminders` and the escrow reminders still write (a transitional bridge, so
none of them is copied). It sets the class, applies consent (dated marketing opt-in, preferences,
opt-outs by salted address hash; a mandatory message is moved, never silenced), picks the gateway
(`notify_pick_channel`: the sandbox gateway per kind in sandbox mode, a verified live one in live
mode), checks the address (read through the `_protected` views), holds service and marketing
messages in each market's quiet hours, and sets the time to live, hash and hint. A routing fault
leaves the row `suppressed` with the reason; it never fails the sender. Sandbox gateways are
answered in the database by the one-minute `notify-tick` pg_cron job; live ones by the
`notify-dispatch` Edge Function (claims under a lease, retries 1/5/30/120 minutes, failover,
a circuit; at most 25 claims a call inside a 50-second budget, a lapsed lease counted as an
attempt), with receipts through `notify-webhook` (signatures checked in constant time). Keys
are in Vault only and are sent only to https endpoints on each provider's own host; a live gateway
is verified only by a provider ping, and guards stop anyone else setting `verified` or a recipient's
marketing consent. Provider text is scrubbed of numbers and emails before it is stored, and the push
topic is an HMAC of the user id. `notification_log.recipient`
is tagged and read through `notification_log_protected`.

**Reports** (spec 28). The operator has finance and operations reports; sellers and business buyers
have their own sets. Totals are per currency, computed in the database; tables go up to 5,000 rows
with CSV export and saved views. Each report reads only what RLS lets the viewer see.

**Developer portal.** Seller applications get per-environment credentials, issued once and stored
hashed, plus generated OpenAPI documents and a sandbox "Try it". Spec 34 (built, not merged) serves
TMF620 v5, TMF648 v4 and TMF668 v4 through an Edge Function. It uses OAuth2 client credentials,
with RLS deciding rows as an integration user, and TMF hubs over an outbox. Business accounts and
the desk can own applications too. Only definer functions write who an application is (its owner,
integration user and Can raise), only the desk suspends one, and rotate and revoke belong to the
application's seller, its account's procurement lead or the desk. A token acts only as the genuine,
active integration user. Listener callbacks must be public https hosts, checked again on every
resolved address at send time (DNS rebinding between the check and the send is a known residual risk).

## The nightly run

pg_cron runs `public.run_nightly()` at 00:30 UTC. It has sixteen jobs since `20261231300000` (spec 38
part 8 adds `retention`, last), each run separately so one failure does not stop the rest, in this order:

1. `reminders`
2. `agreements`
3. `enterprise subscriptions`
4. `subscriptions`
5. `documents`
6. `payments`
7. `bundle selections`
8. `baskets`
9. `tax-rules`
10. `usage`
11. `invoices`
12. `risk`
13. `protection`
14. `financing`
15. `settlements`
16. `retention`

The ordering rules:
- `reminders` runs first, so no other job has moved a date it reads.
- `tax-rules` and `usage` run before `invoices`.
- `protection` and `financing` run before `settlements`, so a sale released tonight is settled
  tonight.
- `retention` runs last and only on the schedule (a night run from a session logs it as skipped). It
  clears or deletes only what a `retention_policies` row says is due, on the tables written in
  `run_retention`; statutory records (orders, invoices, the ledger, settlement, refunds, payments,
  the audit logs) are `keep` rows it never acts on.

The README table says what each job does. Outcomes go to `scheduled_job_log`, which the operator
reads on Platform › Scheduled jobs. To run the night by hand, call `select public.run_nightly();`
in the SQL editor. The app cannot call it: only `is_scheduler()` or the operator may.

## Cross-persona connections

The consoles read the same records, so a change on one side shows on the others:

- A business requisition, once approved, becomes orders with parts. Each seller sees and fulfils
  its own parts.
- A delivered part writes the seller's settlement line and the ledger entry. On the 1st, it goes on
  the buyer's invoice.
- Quotes move between the buyer's Enquiries, the seller's Enquiries and the operator desk.
- Onboarding gates and requirement versions are one record for the applicant and the desk.
- Commission plans proposed by the desk are accepted by the seller. They then price every
  settlement line.
- A protected delivery shows as a badge to the buyer, "Paid – held until" to the seller, and a case
  on Buyer protection for the operator.
- Usage recorded by a seller is billed to the business and settled back to the seller as `SL-U-`
  lines.

Some screens still import constants and types from `partner/data.ts` and `enterprise/data.ts`. The
backlog lists the hard-coded shell names and search boxes that remain.

## Database

- **Migrations**: `supabase/migrations/`, 353 files, applied by hand in timestamp order in the
  Supabase SQL editor. Each runs in one transaction, copies the latest body of every function it
  replaces, and ends with a self-check. Each has a structural test (`*.migration.test.ts`). The
  latest applied is `20261229300000_wallets_refunds_and_invoices_move_through_functions.sql`
  (spec 38 part 3), applied 2026-12-30; every migration on main up to it is applied.
- **Row-level security** is scoped per persona (since `20260729130200` and `…130300`). Every
  predicate goes through `current_persona()`, never `auth.role() = 'authenticated'`. Writes that
  matter go through security-definer functions that check their caller. A refused write usually
  raises `42501`.
- **Rules that have bitten before** (see the backlog):
  - PostgREST reports an RLS-blocked UPDATE as success with no rows, so verify rows affected.
  - Never call a writing function in the same `IF` as subqueries that read its effects.
  - Never write `= any ((select f()))`; cast to `::text[]`.
- **Key table groups**:
  - catalogue: `products`, `product_prices`, `product_markets`, `bundle_templates`,
    `account_prices`;
  - orders: `orders`, order parts, `cart_items`, the requisition tables;
  - money: `settlement_lines`, `settlement_statements`, `enterprise_invoices`, the GL tables;
  - onboarding: `onboarding_gates`, `onboarding_requirement_*`, `applications`;
  - commission: `commission_plans`, `partner_category_plans`;
  - personal data: `pii_columns` and the `<table>_protected` views;
  - risk: `risk_rules`, `order_risk`;
  - billing and finance: `usage_*`, `financing_*`, the protection tables;
  - notifications: `notification_rules`, `notification_log`, `operator_channels`;
  - support: `support_tickets`, `ticket_sla`;
  - the night: `scheduled_job_log`.

## File structure

```
src/
  App.tsx                — surfaces, persona switching, console mounting
  types/view.ts          — View, OperatorView, PartnerView, EnterpriseView, Surface, Session
  lib/                   — pure rules (*.ts) beside the only modules that call Supabase (*Repo.ts);
                           e.g. onboarding/onboardingRepo, settlementLines, usage, financing,
                           protection, pii, risk, reports/, ticketSla, einvoice, businessUnits
  styles/                — tokens and global.css, console.css, storefront.css, ui.css and per-area sheets
  components/ui/         — shared components (Btn, Dialog, Drawer, Dropdown, Tabs, Menu, KpiCard,
                           StatusBadge, ConfirmDialog, Toggle, Skeleton) and charts/
  components/operator/   — the 45 operator screens, OperatorShell, shared.tsx (Table, Td, RowActions,
                           FilterBar, PageHeader, FormField)
  components/partner/    — seller screens and PartnerShell
  components/enterprise/ — business-buyer screens, EnterpriseShell, RequisitionPanel
  components/consumer/   — device financing pieces; shopper screens sit in components/
  components/public/     — public front
  components/{account,bundles,enquiries,pricebooks,reports,usage}/ — areas shared across consoles
supabase/migrations/     — SQL migrations (applied by hand)
supabase/functions/      — Edge Functions (written, deployed by the user)
scripts/                 — asset build, auth seeding, audits (contrast, tables, forms, currency)
docs/superpowers/        — specs/, plans/, research/, backlog.md
```

## Recent changes (Nov–Dec 2026)

Everything below is merged to `main` with its migration applied and verified, unless it is marked
otherwise. `README.md` "What changed recently" has one paragraph per item.

- **UI revamp and design system** (specs 1–5, 16, 18). Public homepage, storefronts, checkout,
  console components, the grouped operator navigation and account screens. Design system v2 was
  re-themed to the 6D brand. The alignment sweep covered every operator, seller and business
  screen, the three dashboards (real data only) and the storefront layout pass.
- **Buying.**
  - Enterprise enquiries (spec 6) and buyer-built bundles (spec 7).
  - Polish (spec 8) and account price books (spec 9).
  - Loose ends: seller desk-quote prices and `.ics` invites (spec 10), then baskets kept and
    watched, bundles bought whole and the Scheduled jobs screen (spec 11).
  - Bundle line prices, and reorder lists (spec 29).
- **Money.**
  - Business invoices (spec 12) and subscription billing with overdue (spec 14).
  - Sales into settlement and the ledger (spec 15).
  - The settlement run never stops for one seller (persona fixes), and the holdback and minimum
    payout are enforced.
  - Pay on account (spec 30), usage billing (spec 32), and the reverse-charge and exempt ledger
    gap.
  - Device financing (spec 36) and escrow-style buyer protection (spec 33).
- **Rules and governance.**
  - Fraud and risk scoring (spec 13), order integrity (spec 17), the 13/14/17 follow-ups, and risk
    rules the operator manages (spec 22).
  - Commission per category (spec 23) and onboarding requirements by region (spec 21).
  - GDPR masking (spec 25), e-invoicing authorities (spec 27) and reports (spec 28, parts 1 and 2).
  - Business units (spec 31).
- **Service and notifications.** Scheduled reminders and basket windows (spec 19), bill sections
  and adverts (spec 20), ticket SLAs from central ticketing (spec 24) and notification placeholders
  (spec 26).
- **Demo data pass**. The calendar was brought to December, and the Kenyan personas' screens filled.
- **December demo pass** (`20261230100000`, to apply; data only). The calendar brought to 30 Dec and the
  newer features filled through their functions: baskets paid through `start_payment` and the sandbox
  (one failed, one cancelled), sandbox cards from the tokeniser, an invoice paid on the payment page,
  Kenyan seller renewals reported (B-1), reminder steps on the dated events (B-3), units, reorder lists,
  usage and meters, buyer protection in IN and KE, a TMF sandbox app (no listener), Beacon's reseller
  customer and referral, a device plan, statements approved and paid to October, GL closed to November.
  Delivery dates, risk scores and clearances were added, and test leftovers removed.
- **Security hardening (spec 38, from the 2026-12-29 assessment)**, applied so far:
  - part 1 (SEC-03, `20261229100000`, applied 2026-12-29): definer functions are not executable
    by anon except the `anon_callable` allow-list; new functions get no default EXECUTE, so each
    migration grants its own; `has_capability` and `require_capability` gate operator functions;
  - part 2 (SEC-01, 06, 13, 30, `20261229200000`, applied 2026-12-30): payments are decided by
    the server (a signed provider webhook, or the sandbox in sandbox mode); attempts start at the
    server's amount; basket orders are repriced in the database; saved cards are provider tokens;
    Operator › Payments. The project is in sandbox mode; `payment-webhook` waits for a provider.
- **TM Forum Open APIs (spec 34)**, `20261222100000` applied and `tmf-api` and `tmf-hub-dispatch`
  deployed 2026-12-29 (cron job every minute). **Reseller sales phase 1 (spec 35)**,
  `20261225100000` applied 2026-12-29. **Omnichannel notifications phase 1 (spec 37)**,
  `20261224100000` applied 2026-12-29, in sandbox; `notify-dispatch` and `notify-webhook` are not
  deployed until real providers are chosen.
- **In progress**:
  - spec 38 part 3 (SEC-02, 05, 08): merged and `20261229300000` applied 2026-12-30. Wallets, refunds and invoices
    move through definer functions; late-captured top-ups and invoice payments are refunds due;
  - spec 38 part 9, client and supply-chain hardening (no migration) on `security-hardening-9`;
  - spec 38 part 6 (SEC-14): built on `security-hardening-6`, migration `20261231200000` (after
    part 4's `20261231100000`). The audit log is written and hash-chained by the server;
  - spec 38 part 4 (SEC-07, 09, 22) built on `security-hardening-4`, `20261231100000` to apply: the owner
    tables are updated by column from a pinned list (`owner_pinned_columns`), status, price, market,
    closure and a seller's or application's status move through definer functions, and checkout's
    subscriptions are priced from the order line;
  - spec 38 part 8 (SEC-15, 16, 17) built on `security-hardening-8`: migration `20261231300000`
    (links, masking, retention, erasure; sixteen nightly jobs) and the `erase-customer` Edge
    Function, neither applied nor deployed;
  - spec 38 part 5 (SEC-10) built on `security-hardening-5`: migration `20261231400000` (the
    operator write map and every operator write policy gated by `has_capability`), not applied;
  - then spec 38 part 7, part 5b (definer functions by capability), and spec 37 phases 2 and 3.

Open follow-ups for each spec are in `docs/superpowers/backlog.md`. Among them:
- show controls on a few masked screens;
- a customer-deposits account for money held under protection;
- device and IP risk signals;
- a stacked phone mode for the shared table;
- browser checks at 1280/390 of the remaining storefront pages.

## Earlier history (July–August 2026)

- **Real authentication and scoped RLS** (2026-07-29). Before it, the anon key was a full
  read/write credential.
- **The onboarding spine** (2026-07-28). `onboarding_gates` was joined to `partners` by a real FK,
  and `partners` was given write policies. A silent no-op go-live, found by the first integration
  test, was fixed.
- **August.** Loyalty with a funded-points liability, wallets, the gateway behind the channel
  names, the developer portal (applications, credentials, sandbox calls), wholesale netted against
  settlement, the rolling reserve, the renewal run, and renewals the marketplace does not own.
  `epics_and_stories.md` v1.26–v1.37 covers them.
