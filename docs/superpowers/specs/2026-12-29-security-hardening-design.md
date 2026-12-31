# Spec 38: security hardening (L)

This spec comes from the security assessment of 2026-12-29 (`docs/security/2026-12-29-security-assessment.md`). That assessment merged two independent audits: the server side (S-01 to S-25) and the client side, supply chain and PCI DSS scope (C-01 to C-19). After de-duplication it holds 35 findings, SEC-01 to SEC-35.

This spec designs the fixes for:
- every Critical and High finding: SEC-01 to SEC-13;
- the Mediums: SEC-14 to SEC-22;
- the Lows that are cheap: SEC-25, 27, 28, 29, 30, 31, 32, 34 and 35.

The rest are recorded under "Not in this spec".

**The product owner's context (2026-12-29).**
- In the real deployment, card details are stored at the integrated payment gateways, never by the marketplace.
- The aim is the smallest PCI scope: SAQ A.

The controller took the decisions below, as asked.

## Today

The assessment has the full evidence. In short:
- **Money and status are decided by the client.** These are all client-writable:
  - `settle_payment_attempt` accepts `succeeded` from the payer for every rail except financing (SEC-01);
  - the payer inserts the attempt's `amount`;
  - orders and order lines carry prices and totals the browser computed (SEC-06);
  - wallets and wallet ledgers (SEC-02);
  - refunds of any state and amount (SEC-05);
  - business invoices marked `paid` (SEC-08);
  - consumer subscriptions, bills and profile, including market, currency, KYC provenance and `mfa_enabled` (SEC-07);
  - a seller's own `partners` row (SEC-09);
  - API application status (SEC-22).
- **Grants.**
  - 172 SECURITY DEFINER functions are executable by `anon`. About 20 of them have no caller check at all (SEC-03).
  - Default privileges are never changed.
- **Operator roles.** `operator_roles.capabilities` is read by no write policy, so any operator is a superuser over business data (SEC-10). The helpers exist:
  - `operator_capability_level(text)`;
  - `operator_can(text)`;
  - `current_operator_role_id()` (all in `20261215100000`).
- **Audit.** Audit rows are inserted by clients, with client-supplied actor and hash. The chain is never computed (SEC-14).
- **Authentication.**
  - MFA is a flag the browser sets after any six characters.
  - "Sign out everywhere" sets a counter.
  - No policy reads `aal` (SEC-11).
  - The SSO stand-in returns a stored plaintext password to anon (SEC-04).
  - Demo credentials for every persona are compiled into every build (SEC-12).
- **Cards.**
  - Card number, expiry and CVV are typed into first-party React inputs.
  - Saved cards have no token.
  - Net banking asks for the bank password (SEC-13).
  - Nothing is stored or sent, so there is no cardholder data environment today. As designed, though, the payment page is not SAQ A eligible.
- **Deployment.**
  - There is no hosting config or CSP (SEC-18).
  - The dev toolchain has known vulnerabilities, and `server.host: true` (SEC-19).
  - An unused `react-router-dom` is still declared (SEC-28).
  - Edge Function imports are unlocked (SEC-20).
  - CI has no audit gate, secret scan or SBOM (SEC-21).
- **Links and personal data.**
  - The financier endpoint and URLs are unvalidated (SEC-15).
  - Sellers read buyer names in `refunds`, `stock_unit` and `notification_log` (SEC-16).
  - There is no retention or erasure (SEC-17).

**What already works, and is kept:**
- RLS on every table;
- persona from `app_metadata`;
- `search_path` on every definer function;
- spec 25 masking;
- Vault for integration secrets;
- the financing webhook pattern (HMAC, replay window, event dedup), which is the model for payments;
- the financing wrapper's refusal of a browser-asserted success;
- the idempotent `settle_payment_attempt_core`.

## Decisions

### 1. Nine parts: eight migrations and one client part, each applied and verified on its own

| Part | Migration | Findings | Needs |
|---|---|---|---|
| 1 | `20261229100000_signed_out_runs_nothing_it_should_not.sql` | SEC-03 | — |
| 2 | `20261229200000_payments_are_decided_by_the_server.sql` | SEC-01, 06, 13 (server side), 30 (server side) | part 1 (`has_capability`) |
| 3 | `20261229300000_wallets_refunds_and_invoices_move_through_functions.sql` | SEC-02, 05, 08 | parts 1 and 2 (`start_payment` for invoices) |
| 4 | `20261229400000_owners_edit_only_their_own_fields.sql` | SEC-07, 09, 22, 11 (the flags) | part 1 |
| 5 | `20261229500000_operator_roles_bind_on_the_server.sql` | SEC-10 | part 1 |
| 6 | `20261229600000_the_audit_log_is_written_by_the_server.sql` | SEC-14 | — |
| 7 | `20261229700000_sign_in_is_real.sql` | SEC-11, SEC-04 | part 4 (the read-only flags) |
| 8 | `20261229800000_links_and_personal_data.sql` | SEC-15, 16, 17 | part 1 |
| 9 | no migration: client, deployment and supply chain | SEC-11 (client), 12, 13 (client), 15 (client), 18, 19, 20, 21, 25, 27–32, 34, 35 | ships with or after parts 2 and 7 for the pieces that call them |

- **Order of application.** Parts 1 to 3 are Phase 0 of the assessment's roadmap: they must be applied before any real money or real users. Parts 4 and 7 (the SSO half) and the demo-login and card-entry pieces of part 9 are also Phase 0. Parts 5, 6, 8, the MFA half of 7 and the rest of part 9 are Phase 1.
- **Branches.** Each part is built on its own branch, `security-p1` to `security-p9`, reviewed, merged and applied before the next part that needs it.
- **Order of parts with no dependency between them.** Parts 6 and 9 need nothing and can go in parallel.

### 2. EXECUTE grants: a sweep with an allow-list (part 1)

- **Default privileges.** `alter default privileges for role postgres in schema public revoke execute on functions from public, anon, authenticated;`.
  - From this migration on, a function is callable only by the roles that its own migration grants.
  - The house pattern already grants explicitly, so nothing new breaks.
- **The allow-list is a table, not a comment:** `public.anon_callable(fn regprocedure primary key, why text not null)`.
  - It holds every function that `anon` must still execute. It is filled by this migration, and the builder enumerates it from three sources:
    1. **functions referenced by a policy that applies to `anon` or `public`, or by a view `anon` can select.** PostgreSQL checks EXECUTE as the querying user for functions inside policies and views, so revoking one breaks the public storefront.
    2. **RPCs that the signed-out app calls.** These are the `.rpc(` call sites reachable from the public shell, registration, applicant onboarding and SSO, for example `application_upload_open` and `email_is_registered`.
    3. **`sso_signin` and `sso_begin`**, with `why` = "until spec 38 part 7". Part 7 deletes those two rows.
  - `anon_callable` has RLS on and no client grants.
- **The sweep** is a DO block over `pg_proc` in schema `public` where `prosecdef`, excluding `anon_callable`. It runs `revoke execute on function %s from public, anon` with `format('%s', oid::regprocedure)`. It covers spec 34's 31 definer functions.
  - Invoker functions are left alone: they run under the caller's RLS.
  - Trigger functions are swept too. A trigger fires without an EXECUTE check on the firing role, so revoking is harmless.
- **`has_capability(p_capability text, p_level text default 'full') returns boolean`**, a stable definer function.
  - It is true when `current_persona() = 'operator'` and the role's level for the capability ranks at or above `p_level`. The ranks are `none` < `read` < `scoped` < `full`, read through `operator_capability_level`.
  - It is defined here, because part 1 is the first to use it. `require_capability(p_capability, p_level)` raises 42501 with "Your role does not allow this (needs <capability> at <level>)".
  - Revoked from `public` and `anon`, granted to `authenticated`.
- **The unguarded functions.** Each gets, as its first statement, the check below. Each is copied from its latest definition with only that change.

  | Function | Who may call after part 1 | Check |
  |---|---|---|
  | `set_channel_secret`, `test_channel` | operator | `require_capability('integrations','full')` |
  | `com_send`, `com_poll`, `push_to_com`, `com_state` | operator or the scheduler | `is_scheduler() or has_capability('integrations','full')` |
  | `com_context`, `com_payload` | operator or the scheduler | `integrations` at `read`. `msisdn` is returned through the spec 25 mask unless `operator_can('pii.view_pii')` |
  | `assign_number`, `release_number` | operator; a business user for a user in their own account; a shopper for themselves | `has_capability('inventory','full')`, or `p_user = auth.uid()`, or `p_user` is an `enterprise_users.user_id` of `current_account_id()` |
  | `claim_number`, `hold_number` | internal only (no client caller) | revoked from `authenticated` too |
  | `receive_units`, `despatch_units` | operator, or the seller that owns the order line | `has_capability('inventory','full')`, or the line's `partner_id = current_partner_id()` |
  | `open_dispute` | internal only (no client caller) | revoked from `authenticated` |
  | `raise_partner_charges`, `roll_renewals` | the scheduler or the service role | revoked from `authenticated` |
  | `publish_due_listings` | operator or the scheduler | `is_scheduler() or has_capability('listings','full')` |
  | `expire_stale_payments` | anyone signed in, narrowed | operators with `billing` full and the scheduler expire all. Anyone else expires only their own attempts (`user_id = auth.uid()` or their wallet or account). |
  | `sweep_test_shoppers` | the service role only | revoked from `authenticated`. The integration test that calls it uses the service key. |

  "No client caller" was established by grepping `src/` for `.rpc('<name>'`. The builder re-checks the grep against `*.integration.test.ts` before revoking.
- **Not in part 1:**
  - **`email_is_registered`** stays anon. Sign-up itself answers differently for a known address while auto-confirm is on, so hiding the RPC alone hides nothing. It is fixed with SEC-33 (Auth settings, a dashboard change) in Phase 1.
  - **`sso_*`** is part 7.

### 3. Payments are decided on the server (part 2)

- **Only two paths can settle a payment as succeeded or failed:**
  1. `ingest_payment_event(p jsonb)`. It is service-role only, and called by the new Edge Function `payment-webhook` after it verifies the PSP's signature.
  2. `payment_sandbox_simulate(p_attempt text, p_outcome text)`, in sandbox mode only.
- **`settle_payment_attempt`, the public wrapper,** keeps its signature, so existing callers compile.
  - For any `p_outcome` other than `cancelled`, it raises 42501 with "A payment's result comes from the provider, not the browser."
  - The financing branch is unchanged: it already refuses success, and `financingRepo` sends `cancelled`.
  - Revoked from `anon`.
- **`payment_settings`** is a single-row table: `mode` (`sandbox` or `live`), `live_since timestamptz`.
  - The demo project is `sandbox`. A production project is created `live` and never had sandbox mode.
  - `save_payment_mode(p_mode)` requires `billing` at `full`.
  - **`live` to `sandbox` is always refused.**
  - **`sandbox` to `live` is refused while any `payment_attempts.sandbox` row exists**, so play money can never meet real money. On the demo project that means it never goes live, which is intended.
- **`payment_sandbox_simulate`** is labelled in its name, in its comment ("Sandbox only: stands in for the payment provider. Refused in live mode.") and on screen.
  - It requires `mode = 'sandbox'`, `attempt.sandbox = true` and that the caller owns the attempt. Outcomes are `succeeded` or `failed`.
  - It calls `settle_payment_attempt_core` with `gateway_ref = 'SANDBOX-' || attempt_id` and an instrument label that the server builds (rule below).
  - It records a `payment_events` row with `source = 'sandbox'`.
  - In sandbox mode a shopper can therefore still "pay" without money. This is the demo's purpose, and the live switch rule above contains it.
- **Attempts are created only by `start_payment(p_purpose text, p_ref text, p_method text, p_expected_amount numeric, p_topup_amount numeric default null) returns jsonb`.**
  - The owner insert policy `owner_start_payment_attempts` is dropped, and INSERT on `payment_attempts` is revoked from `authenticated`.
  - **The amount comes from the server:**
    - for `order`: the sum of the server-priced totals of the orders the reference covers, using the same link columns that `gatewayRepo.ts:94-114` writes today;
    - for `topup`: `p_topup_amount` within the wallet's minimum, maximum and ceiling;
    - for `bill`: the bill's outstanding total;
    - for `invoice` (part 3): the invoice's open amount.
  - Currency and market come from the row being paid.
  - **If `p_expected_amount` (what the shopper saw) differs by more than 0.005,** it raises "The price changed. Refresh the basket and check the new total." No charge is made at a figure the shopper did not see.
  - `sandbox` is set from `payment_settings.mode`.
  - Financing attempts keep their own creation path, with the guards `guard_financed_attempt` and `guard_financed_purpose`. That path is unchanged.
- **The webhook.**
  - **`payment_providers`:** `psp`, `label`, `hosted_origin` (for the CSP), `allowed_hosts text[]`, `signature_scheme`.
  - **Secrets.** The signing secret is in Vault as `payment_webhook_<psp>`, read only by the service-only `payment_secret(name)`, with the same name-pattern check as `financing_secret`.
  - **`payment_events`:** `(psp, event_id)` is unique. It holds `attempt_id`, `kind`, `outcome`, `amount`, `currency`, `psp_payment_id`, `received_at` and `source` (`webhook` or `sandbox`). It holds no personal data and no card data, and is service-role only.
  - **`ingest_payment_event`:**
    - it deduplicates on `(psp, event_id)`; a repeat answers `duplicate`;
    - it refuses an event older than the attempt's last decision (`stale`);
    - it requires the event's amount and currency to equal the attempt's;
    - if they do not match, the attempt is marked `failed` with reason "amount mismatch", and an operator alert is raised;
    - otherwise it settles through the core.
  - **`payment_attempts` gains** `sandbox boolean not null default false`, `psp text`, `psp_payment_id text` (unique per psp) and `purpose text`.
  - **No live PSP is seeded.** The product owner chooses the PSP. The adapter interface ships with a signed "sandbox PSP" adapter, used by the tests only.
- **The instrument label is built on the server.** It comes from the PSP event (brand and last four) or, in sandbox, from the method. The masks are:
  - card: "card ending 1234";
  - UPI: `pri…@okhdfcbank`;
  - M-Pesa: "•••• 1234".

  This closes SEC-30 server-side.
- **A PAN-shaped data guard.** `check (instrument !~ '[0-9]{12,}')` on `payment_attempts.instrument`, and the same check on the label and detail columns of `consumer_payment_methods`.
  - Existing rows are validated first. If any match, the constraint is added `not valid`, with a NOTICE naming the count.
- **Saved cards are PSP tokens only.**
  - `consumer_payment_methods` gains `psp`, `psp_token`, `brand`, `last4`, `exp_month` and `exp_year`.
  - Owner INSERT and UPDATE on the table are revoked.
  - Writes go through two functions:
    - `save_payment_method(p jsonb)`. In live mode only `ingest_payment_event` calls it (a "setup completed" event). In sandbox mode it also accepts a token minted by `payment_sandbox_tokenise(p_brand, p_last4, p_exp_month, p_exp_year)`, which never takes a card number.
    - `set_primary_payment_method(p_id)` and `remove_payment_method(p_id)`, for the owner.
  - This also replaces the risky `update({is_primary:false}).neq('id','')` (`AccountView.tsx:688`).

### 4. Amounts: repricing triggers on order lines (part 2)

- **Decision: triggers, not a checkout RPC.** The precedent is `guard_requisition_line_price`. Every writer of order lines is priced by the same rule: the checkout, requisitions, accepted quotes and renewals. `Checkout.tsx` keeps its insert path, so the change is smaller.
- **`zz_reprice_order_item`**, BEFORE INSERT OR UPDATE OF `product_id`, `quantity` and `price` on `order_items`. It sets `price` from the first source that applies:
  1. the accepted quote line that the item names (spec 6), at the quoted price;
  2. the buyer's account price in force (spec 9, `account_prices`);
  3. `product_prices` for the order's market and currency.
  - Bundle lines keep `guard_bundle_order_line` and `price_bundle`, unchanged.
  - A line with no price source raises "This product has no price in <market>."
- **`zz_total_order`**, AFTER INSERT, UPDATE or DELETE on `order_items`. A definer function recomputes the order's totals:
  - **`subtotal`** from the lines;
  - **the promotion discount**, if the order names one, from the promotion row. The builder ports the client's rule, and a test pins both to the same figures.
  - **`tax`** through `order_tax_basis` and the market's regime;
  - **`total`**.
- **BEFORE INSERT on `orders`** sets `subtotal`, `tax` and `total` to 0 for any row written by a client. The line trigger fills them. Client UPDATE of order totals was already removed (`20261127100000:71-73`).
- **Settlement and commission** read the server figures, unchanged.

### 5. Wallets, refunds and invoices (part 3)

- **Wallets.**
  - Drop `owner_update_wallet` and `owner_insert_wallet_ledger`. Revoke INSERT, UPDATE and DELETE on `wallets` and `wallet_ledger` from `authenticated` and `anon`. SELECT stays.
  - **`spend_from_wallet(p_wallet text, p_amount numeric, p_ref text, p_purpose text) returns jsonb`**, definer:
    - the caller owns the wallet, under the same user-or-account rule as `guard_wallet_owner`;
    - it runs `select … for update`;
    - `p_amount > 0`;
    - promo is spent before cash, the same split as `walletRepo.ts:246-253`;
    - it raises "Not enough in the wallet" when short;
    - the ledger row and the balance are written in one statement block;
    - `(wallet_id, ref)` is unique, so a repeat returns the first answer.
  - **`pay_with_wallet(p_attempt text)`**: the wallet rail for an order. It spends and calls `settle_payment_attempt_core` in one transaction. The wallet is the one rail that needs no PSP, so the server decides it at once.
  - Every `.from('wallets').update` and `.from('wallet_ledger').insert` in `src/` is replaced by one of these two functions.
- **Refunds.**
  - Drop `customer_raise_refund` and `account_raise_refund`, and revoke INSERT on `refunds` from `authenticated`.
  - **`request_refund(p_order_item text, p_reason text, p_detail text default null, p_amount numeric default null)`**, definer:
    - the caller is the line's buyer: `orders.user_id = auth.uid()`, or the order's account is `current_account_id()`;
    - the line is in a state the current UI offers refunds for;
    - `state = 'requested'` and `refunded = null`;
    - `partner_id` comes from the line, and the decider from the existing routing;
    - `amount = coalesce(p_amount, line gross)`, and above the cap (line gross paid minus the non-rejected refunds already on the line) it raises.
  - **`apply_refund_to_settlement`** (latest copy, `20261216100000:926` or later) caps `v_want` at the same figure. This is defence in depth.
- **Business invoices.**
  - Drop `account_settle_enterprise_invoices`.
  - The buyer disputes through the existing `dispute_from_invoice`.
  - The buyer's "Pay" opens the payment page with `start_payment('invoice', …)`. On success the core marks the invoice paid, and `collect_on_invoice_paid` runs as before.
  - **`mark_enterprise_invoice_paid(p_invoice, p_reference, p_paid_on)`** is for an operator with `billing` at `full` (a bank transfer reconciled by hand), and for the service role.

### 6. Owners edit only their own fields (part 4)

- **The blanket owner policies are dropped.** `owner_update_%` and `owner_delete_%` go from these tables (`consumer_payment_methods` is in part 2):
  - `subscriptions`;
  - `consumer_profile`;
  - `consumer_bills`;
  - `consumer_household`;
  - `consumer_notifications`;
  - `cart_items`.
- **Column grants, with a pinned list rather than a guessed allow-list.** For each table:
  - UPDATE on the table is revoked from `authenticated`;
  - a DO block grants UPDATE on every column **except** a pinned list, enumerated from `information_schema.columns` at apply time;
  - a narrower owner UPDATE policy is recreated, for the row check.

  New columns therefore default to editable only when a later migration's own grant says so. The DO block runs once. The pinned columns are:

  | Table | Pinned (never client-writable) | Moved to |
  |---|---|---|
  | `subscriptions` | `unit_price`, `monthly`, `status`, `renews`, `currency`, `ends_at`, `resumes_at`, `seller`, `ref` | the existing pause, resume and cancel functions. Any missing one is added as a definer function that checks ownership. |
  | `consumer_bills` | all columns (no client UPDATE) | payment (part 2), and disputes through their existing function |
  | `consumer_profile` | `market`, `currency`, `identity_source`, `verified_by`, `verified_at`, `mfa_enabled`, `active_sessions`, `closure_effective` | `change_my_market(p_market)`, which re-derives currency and the tax regime under the existing market rules; KYC only from `sso_provision` and the operator; the flags in part 7 |
  | `consumer_household`, `consumer_notifications`, `cart_items` | `user_id` and every id column | — |

- **Owner DELETE** is kept only on `cart_items`, `consumer_household` (members) and `consumer_notifications`. It is recreated narrowly. Deleting subscriptions, bills or the profile is not a client action. Account closure keeps its existing `closure_requested_at` flow.
- **`partners`.**
  - Drop `partner_update_partners` and revoke UPDATE.
  - Grant UPDATE on the self-service contact and profile columns only. The pinned columns are `plan_id`, `tier`, `tier_id`, `status`, `rating`, `market` and `requirement_version_id`.
  - A BEFORE UPDATE guard `guard_partner_commercials` raises if a non-operator changes a pinned column. This is belt and braces, for definer paths that run as the owner.
- **`api_applications`.**
  - Replace `partner_own_applications` (for all) with three policies: select, insert (forced `status = 'pending'` or the current default) and update, plus a column grant on `name`, `description`, `contact_name` and `contact_email`.
  - Status changes go through `set_application_status(p_id, p_status, p_why)`, which requires `developer_portal` at `full`.
  - Spec 34's `tmf_may_manage_application` and its business-account and desk applications are unchanged.

### 7. Operator roles bind on the server (part 5)

- **Coverage.** `has_capability()` (part 1) is added to the operator write paths, generated from one map table:
  - `operator_write_capability(table_name text primary key, capability text not null, level text not null default 'full')`.
  - For each mapped table, every policy that grants an operator INSERT, UPDATE, DELETE or ALL is recreated, with `and public.has_capability('<cap>','<level>')` added to both USING and WITH CHECK.
  - SELECT policies are unchanged: read scoping is spec 25's job.
- **This part covers at least these groups:**
  - **money:** `settlement`, `billing`, `ledger`, `tax`, `dunning`. Tables: settlement statements and lines, payouts, GL postings and periods, invoices, credit notes, refunds, wallets, wallet ledger, commission plans, tax regimes and authority connections.
  - **credentials and integrations:** `integrations`, `developer_portal`. Tables: financing connections, channel integration, API applications and credentials, TMF settings and hubs.
  - **user administration:** `access`, `roles`, `sessions`. The `guard_operator_*` triggers already require these. The policies now agree with them.
  - **catalogue and pricing:** `catalogue`, `listings`, `promotions`. Tables: products, product prices, promotions, listings.

  Other operator write policies (support, merchandising, onboarding) are mapped in the same table, where the capability is obvious. The builder lists any left unmapped in the migration header and in the PR, and none is left silent.
- **Definer functions.**
  - `financing_is_operator()` becomes `has_capability('integrations','full')` for connection writes and `has_capability('billing','read')` for reads.
  - `tax_authority_writer()` becomes `has_capability('tax','full')`.
  - `run_settlements` requires `settlement` at `full`.
- **The self-check** asserts three things:
  - every operator write policy on a mapped table contains `has_capability`;
  - no operator write policy exists on a table missing from the map without a `waived` row;
  - the seeded "Read-Only Analyst" role fails `has_capability('settlement','full')`, and "Operator Admin" passes. It reads roles through variables, under the init-plan rule.

### 8. The audit log is written by the server (part 6)

- **Client inserts stop.** Drop `staff_insert_operator_audit_log` and `owner_insert_consumer_audit_log`, and revoke INSERT on both logs from `authenticated`. There is still no UPDATE or DELETE path.
- **`audit_stamp` trigger**, BEFORE INSERT on `operator_audit_log` and `consumer_audit_log`:
  - **actor:** sets `actor`, `role` and the user id from `auth.uid()`, `operator_users` or `partner_users` and the persona. With no JWT, the actor is `system:<current_user>`, or the scheduler.
  - **time:** sets `when_ts = now()`.
  - **hash chain:** takes `pg_advisory_xact_lock(hashtext('<table>'))` and reads the last row's `hash` as `prev_hash`. It then sets `hash = encode(digest(coalesce(prev_hash,'') || row_to_json(new without hash)::text, 'sha256'), 'hex')`.
  - Any client-supplied actor, time or hash is overwritten.
- **Client events go through `log_event(p_category text, p_action text, p_target text, p_outcome text, p_detail jsonb default '{}')`.**
  - It is a definer function, granted to `authenticated`.
  - It checks that `p_category` is in `operator_audit_categories` for operators and partners, or in a fixed list for consumers.
  - It inserts through the trigger.
  - The 18 client call sites move to it.
- **`run_settlements`** stops taking `p_actor` from the caller. It is kept as an ignored parameter for compatibility and derived from `requirement_actor()`. The same rule applies to any other function that takes an actor name.
- **`verify_audit_chain(p_table text, p_from timestamptz default null)`** is for `audit` at `read`. It returns the first broken link. The existing rows before this migration are chained once, in id order, by the migration, and their verification starts at that point.

### 9. Sign-in is real: MFA, sessions, SSO (part 7)

- **MFA (TOTP) through Supabase Auth.**
  - **The setting.** `auth_policy` is a single-row table, with `operator_aal2_required boolean not null default true`.
  - **`current_persona()` is replaced.** When the profile's persona is `operator` and `operator_aal2_required` is on, it returns `'operator'` only if `auth.jwt()->>'aal' = 'aal2'`. Otherwise it returns null. Every one of the 217 operator policies, and every function that tests the persona, therefore requires AAL2 with one change.
  - **Reading one's own profile** does not use `current_persona()`. The app can still tell that a signed-in operator needs to step up.
  - **Preflight.** The migration refuses to apply unless at least one operator whose role holds `access` at `full` has a verified TOTP factor in `auth.mfa_factors`. This prevents a lock-out.
  - **Break-glass.** Only the service role can set `operator_aal2_required = false` (SQL editor), and doing so writes an audit row.
- **The flags are read-only.**
  - `consumer_profile.mfa_enabled` is pinned in part 4. A definer `sync_my_mfa_flag()` sets it from `auth.mfa_factors` for `auth.uid()`, and the UI calls it after enrolment.
  - `partner_users.mfa`, the enterprise `mfa` fields and the operator profile flag are derived the same way.
- **Sessions.**
  - `my_sessions()` is a definer function that returns the caller's rows from `auth.sessions`: created, last refreshed, user agent and IP, masked.
  - `active_sessions` is no longer written by the client.
  - "Sign out everywhere" is `supabase.auth.signOut({ scope: 'global' })` (part 9).
- **The SSO stand-in: a server-side token exchange.**
  - **Secrets are hashed.** `telco_identities.id_secret` becomes `id_secret_hash`, filled with `crypt(id_secret, gen_salt('bf'))`. The plaintext column is dropped. The demo subjects keep working with their current secret.
  - **No password is stored.** `identity_links.mk_secret` is set to null and dropped, `sso_signin` is dropped, and `sso_provision` loses `p_mk_secret`.
  - **`sso_verify(p_subject, p_secret)`** is service-role only. It compares with `crypt()`. Attempts are recorded in `sso_attempts(subject, at, ok)`: after 5 failures in 15 minutes it refuses for 15 minutes, with a uniform error.
  - **`sso_begin`** becomes service-role only, and its row in `anon_callable` is deleted.
  - **The new Edge Function `sso-exchange`** (verify_jwt off, a CORS allow-list of the app origin):
    1. it calls `sso_verify`;
    2. for a first visit, it returns `sso_begin`'s consent details;
    3. on consent, it creates the account with `auth.admin.createUser({ email, email_confirm: true })` with no password, and calls `sso_provision`;
    4. it then calls `auth.admin.generateLink({ type: 'magiclink', email })`, and returns only `hashed_token`.
  - **The browser** calls `supabase.auth.verifyOtp({ token_hash, type: 'magiclink' })`. No password exists for these accounts, and none crosses the wire.
  - **On screen,** the flow stays labelled "Telco sign-in (simulated)". A real OIDC or SAML integration is roadmap Phase 2.

### 10. Links and personal data (part 8)

- **URLs.**
  - **`is_safe_external_url(p_url text, p_allowed text[]) returns boolean`**, immutable. It is true only when all of these hold:
    - the scheme is `https`;
    - the URL contains no credentials;
    - the host is not an IP literal in a private, loopback, link-local or CGNAT range, and is not `localhost` or `*.local` / `*.internal`;
    - the host equals an entry in `p_allowed` or is a subdomain of one.
    - It reuses spec 34's host normalisation for IP literal forms.
  - **`financing_providers` gains `allowed_hosts text[]`.** The seeded sandbox provider gets its own host.
  - **`save_financing_connection`** refuses an endpoint that fails the check against the provider's hosts.
  - **The webhook ingest, `financing_apply` and `financing_mark_sent_core`** store `redirect_url` and `manage_url` only if they pass. Otherwise they store null, and record "Link refused: not on the provider's allowed hosts" in the event detail.
  - **The adapter** (`_shared/financing/adapter.ts`) applies the same rule before it fetches or keeps a URL (part 9). The secret is read only for an allowed endpoint.
- **Masking.**
  - Tag these in `pii_columns`, with the spec 25 kinds:
    - `refunds.customer`, `refunds.detail`, `refunds.evidence`;
    - `stock_unit.customer`;
    - `notification_log.recipient`, `notification_log.destination`, `notification_log.body`.
  - Run `pii_build_view` for each table, and move the seller and operator reads in `src/` to the `*_protected` views.
  - `loyalty_ledger` is checked. If it carries a name or contact column, it is tagged too. Otherwise it is recorded as waived, with the reason.
  - Spec 37's `notification_log` changes (on its branch) carry the same tags. Whichever merges second keeps both.
- **Retention.**
  - **`retention_policies(table_name, column_name null, action, after interval, why)`**, operator-readable, with `compliance` at `full` to change. `action` is `null_column` or `delete_row`. Seeded:

    | Table | Action | After |
    |---|---|---|
    | `api_call_log` | delete rows | 90 days |
    | `notification_log` `body`, `destination` | null the columns | 180 days |
    | `notification_log` | delete rows | 2 years |
    | `pii_access_log` | delete rows | 3 years |
    | `scheduled_job_log` | delete rows | 1 year |
    | `sso_attempts` | delete rows | 30 days |
    | `telco_identities` not linked to any account | delete rows | 1 year |

  - **What is never purged by this job:** orders, invoices, the ledger, settlement, refunds and the audit logs. These are kept under statutory retention, 8 years by default, a figure in `retention_policies` that the job does not act on.
  - **A nightly job `retention`** is added last in `run_nightly`, making sixteen jobs. Its function, `run_retention()`, is scheduler-only and writes one `scheduled_job_log` row with the counts per policy.
- **Erasure.**
  - **`erase_customer(p_user uuid, p_request text)`** requires `compliance` at `full` and an approved `consumer_data_requests` row of kind erasure for that user.
  - **What it does:**
    - anonymises `consumer_profile`, addresses, household and notification recipients;
    - replaces names on financial rows with "Erased customer <short hash>";
    - deletes saved payment methods, which are PSP tokens: the PSP-side delete is listed for the operator;
    - deletes the auth user's sessions and factors, and bans the user through the service role, from the screen's Edge call;
    - records the request as completed.
  - Financial amounts and references stay.

### 11. Client, deployment and supply chain (part 9, no migration)

- **Demo logins (SEC-12).**
  - `DEMO_CREDENTIALS` and the persona cards move into `src/demo/` behind `import.meta.env.VITE_DEMO_LOGINS === 'true'`, behind a dynamic import, so a production build without the flag contains neither.
  - `.env.example` documents `VITE_DEMO_LOGINS=true` for the demo.
  - **The flag is off unless set.**
  - **CI check:** a `build:prod` job builds without the flag and fails if `dist/` contains any demo e-mail domain or the string `DEMO_CREDENTIALS`.
  - `scripts/seed-auth-users.mjs` refuses to run unless `ALLOW_DEMO_SEED=true`.
- **Card entry (SEC-13).**
  - **`src/lib/payments/cardEntry.ts` defines the interface:**
    - `CardEntry.mount(el, { attempt, purpose, onReady, onError })`;
    - `CardEntry.confirm()`, which returns `{ status: 'submitted' | 'redirected' | 'cancelled' }`. Never an outcome.
  - **The live implementation** is the PSP adapter's hosted fields (iframe) or a redirect to its hosted page, chosen with the PSP.
  - **`SandboxCardForm`** is today's simulated form. It renders only when `payment_settings.mode = 'sandbox'`, inside a banner: "Sandbox: this is not a real card form. Do not type a real card number." It never sends what is typed. On "Pay" it calls `payment_sandbox_simulate`.
  - **After `confirm()`,** the page waits for the attempt's outcome by polling the attempt, or by realtime. It never decides the outcome.
  - **Net banking** shows "You would now be redirected to your bank" in sandbox. The customer ID and password fields are removed.
  - **"Add a payment method"** uses the PSP's save-card flow in live mode, and `payment_sandbox_tokenise` (brand, last four, expiry, with no number field) in sandbox.
- **Other client changes:**
  - **MFA:**
    - an enrol and verify screen on `supabase.auth.mfa.enroll`, `challenge` and `verify`;
    - an operator step-up screen when the session is AAL1;
    - the old `MfaModal` code path is deleted.
  - **Sessions:** "Sign out everywhere" calls `signOut({ scope: 'global' })`, and the list comes from `my_sessions()`.
  - **Idle timeout (SEC-27):** operators are signed out after 15 minutes idle, with a 60-second warning.
  - **Links:** `safeExternalUrl(url, allowedHosts)` in `src/lib/url.ts`, used at every dynamic `href` and `window.open`: the financier links, `kb_assets.url` and the clearance `scan` link.
  - **CSV exports (SEC-29):** `toCsv` and `invoiceCsv` prefix `'` to cells that match `/^[=+\-@\t\r]/`.
  - **Payment labels (SEC-30):** the client masks UPI and M-Pesa labels too, for display before the server label arrives.
- **Hosting and headers (SEC-18).**
  - **`public/_headers` and `vercel.json`:** both formats are committed, so either host works, and the README names them.
    - **CSP:**
      - `default-src 'self'`;
      - `script-src 'self' <psp-origin>`;
      - `style-src 'self'`;
      - `font-src 'self'`;
      - `img-src 'self' data: https://<ref>.supabase.co`;
      - `connect-src 'self' https://<ref>.supabase.co wss://<ref>.supabase.co`;
      - `frame-src https://www.youtube.com https://player.vimeo.com <psp-origin>`;
      - `frame-ancestors 'none'`;
      - `base-uri 'self'`;
      - `form-action 'self' <psp-origin>`;
      - `object-src 'none'`;
      - `report-to csp`.
    - **Other headers:**
      - HSTS (2 years, includeSubDomains, preload);
      - `X-Content-Type-Options: nosniff`;
      - `Referrer-Policy: strict-origin-when-cross-origin`;
      - `Permissions-Policy` (camera, microphone and geolocation off; `payment` for self and the PSP);
      - `Cross-Origin-Opener-Policy: same-origin`.
  - **Fonts.** Google Fonts are self-hosted under `public/fonts`, and the `index.html` links go.
  - **A script inventory** lives in `docs/security/payment-page-scripts.md`: every script on the payment page, with a justification. This is the PCI 6.4.3 record, and it is updated whenever the bundle's entry chunks change. It is the one new doc this spec asks for.
  - **The prototype pages** move to `docs/prototype/` (SEC-35). The KB iframe gets `sandbox="allow-scripts allow-same-origin allow-presentation"`.
- **Dependencies (SEC-19, 28).**
  - `npm rm react-router-dom`.
  - Upgrade, in one commit, with the test suite green: vite 6.4.6+ (or the current major), vitest 4.1.11+, jsdom 29 and sharp 0.35.6. Then run `npm audit fix` for nanoid, source-map-js, ws and semver.
  - `vite.config.ts`: `server.host: false`. Use `npm run dev -- --host` to opt in.
- **Edge Functions (SEC-20, 25).**
  - `supabase/functions/deno.json` gets an import map: `npm:@supabase/supabase-js@2.110.9`, matching the app, and `npm:postgres@3.4.4`.
  - A committed `deno.lock`, and deploys with `--frozen`.
  - Every function is declared in `supabase/config.toml` with an explicit `verify_jwt`:
    - `financing-webhook`, `payment-webhook` and `sso-exchange`: false;
    - `financing-dispatch`: true;
    - the TMF functions: unchanged.
  - **Errors.** Responses carry a generic message and a request id. The detail goes to `console.error`. `safeEqual` compares in constant time, whatever the lengths.
  - **`_shared/financing/adapter.ts`** applies the URL rule from section 10.
- **CI (SEC-21, 34).** `.github/workflows/ci.yml` gains:
  - top-level `permissions: contents: read`;
  - actions pinned by commit SHA;
  - `npm audit --omit=dev --audit-level=high`, blocking;
  - a full `npm audit`, non-blocking;
  - gitleaks, with `.gitleaks.toml` allow-listing the named test fixtures;
  - `cyclonedx-npm`, publishing an SBOM artefact;
  - the `build:prod` demo check above.

  `.github/dependabot.yml` covers npm and github-actions, weekly.
- **Developer hosts (SEC-31, 32).**
  - `scripts/install_deps.sh` runs `npm ci --ignore-scripts && npm rebuild esbuild sharp`, with audit on.
  - `scripts/dev-proxy.mjs` uses `startsWith(DIST + path.sep)`.

### 12. Screens (shared design system only)

Every screen change uses the existing shared components and tokens, with no one-off styles.
- **Operator › Security** (existing area): MFA enrolment status per operator and the AAL2 setting, read-only except to the service role.
- **Operator › Payments settings:**
  - the mode badge (Sandbox or Live) and the switch, refused with its reason;
  - the provider list.
- **Operator › Audit:** "Verify chain" (the first broken link, or "Intact since <date>").
- **Operator › Data protection:**
  - a Retention tab: policies and last night's counts;
  - Erase on an approved request.
- **Shopper › Account:**
  - real MFA enrolment;
  - the sessions list and "Sign out everywhere";
  - saved cards showing brand, last four and expiry.
- **Payment page:** the Sandbox banner, and the hosted-fields container.

### 13. Access and grants (summary)

- **New definer functions callable by `authenticated`:**
  - `has_capability`, `require_capability`;
  - `start_payment`, `payment_sandbox_simulate`, `payment_sandbox_tokenise`;
  - `set_primary_payment_method`, `remove_payment_method`;
  - `spend_from_wallet`, `pay_with_wallet`;
  - `request_refund`;
  - `change_my_market`;
  - `log_event`;
  - `sync_my_mfa_flag`, `my_sessions`;
  - `verify_audit_chain`;
  - `save_payment_mode`, `set_application_status`, `mark_enterprise_invoice_paid`, `erase_customer`. These four check capability inside.
- **Service-role only:**
  - `ingest_payment_event`, `payment_secret`, `save_payment_method`;
  - `sso_verify`, `sso_begin`, `sso_provision`;
  - `run_retention` (also the scheduler).
- **No new function is executable by `anon`.** After part 7, `anon_callable` holds only the policy, view and storefront entries.

### Recorded by the controller (2026-12-29)

- **Spec 34 is in scope as reviewed, not re-audited.**
  - Spec 34 (TMF Open APIs) merged today at `8c2f505`, after its own security review over three rounds: a review and two fix rounds. They covered:
    - anon grants;
    - integration identity;
    - credential ownership;
    - only a login that the admin API marked is trusted;
    - Rotate only on active keys;
    - callback host normalisation;
    - Vault leftovers.
  - Both audits ran before the merge. Spec 38 therefore includes spec 34's definer functions in the part 1 sweep, its imports in part 9, and its operator write policies in the part 5 map, and changes nothing else in it.
  - Spec 34's migration `20261222100000` (applied 2026-12-29) comes before part 1; part 1's preflight checks for it.
- **Sandbox mode keeps a self-settling path, on purpose.** The demo needs payments without money. The rule that sandbox can never become live while sandbox attempts exist is what makes that safe.
- **The PSP is the product owner's choice.** Spec 38 ships the interface, the webhook, the signed sandbox adapter and the CSP placeholders. The first live adapter and its `hosted_origin` follow the choice. Until then, live mode cannot be switched on, because no provider is verified.
- **MFA for operators changes the demo.** Before part 7 is applied, the user enrols a TOTP factor for the demo operator (Anika). The integration tests read `OPERATOR_TOTP_SECRET` from the environment to step up. The persona cards say so when `VITE_DEMO_LOGINS` is on.
- **Repricing by trigger, not a checkout RPC.** The reasoning is in section 4. If the promotion rule cannot be ported exactly, the builder stops and reports, rather than approximating.
- **Spec 37's work on the channel secrets (Vault) is relied on** for SEC-24. Part 1 closes only the anon exposure of `set_channel_secret`.
- **Part 1, as built (2026-12-29, branch `security-hardening-1`).** Decisions the builder took:
  - **`anon_callable.fn` is `text`, not `regprocedure`.** It holds `public.name(argtypes)` and is compared with `to_regprocedure(fn) = p.oid`. A `regprocedure` column in a user table makes `pg_upgrade` refuse the cluster, which would block a Supabase major upgrade. The table also has `added_at`.
  - **The list is written out, then completed at apply time.** The written rows are the persona helpers and other functions the anon-applicable policies call, the applicant, registration and Telco sign-in RPCs, and `sso_begin`/`sso_signin` ("until spec 38 part 7"). A second pass reads `pg_policy`, `pg_rewrite` and `pg_depend`: functions in policies for `anon` or PUBLIC, in views anon can select (and the views they read), in defaults and checks of tables anon may write under a policy, and the definer functions that invoker functions and invoker trigger functions on those tables call. Each row it adds says "Found at apply time" and is listed in a NOTICE. This is what keeps a function hidden in a policy or view from breaking the storefront.
  - **The sweep keeps every other role whole.** Before revoking PUBLIC and anon it grants `authenticated`, `service_role`, `supabase_auth_admin` and `supabase_storage_admin` explicitly on each function they could execute. Revoking PUBLIC therefore takes nothing from a signed-in user, an Edge Function or Auth. It skips extension members and functions owned by a role the session cannot act for (named in a NOTICE). It uses `on routine` so a procedure does not stop it.
  - **Default privileges, both forms.** The schema form (`in schema public … from public, anon, authenticated`) removes Supabase's own grants. A schema-level entry cannot revoke PostgreSQL's built-in PUBLIC grant, so the global form (`for role postgres revoke execute on functions from public`) is also run. Consequence: every new function, definer or invoker, policy helpers included, must be granted by its own migration. README says so.
  - **`test_channel` keeps the scheduler.** Spec 37 had already guarded it (`notify_is_operator() or is_scheduler()`) and revoked anon. The operator half becomes `require_capability('integrations','full')`; the scheduler path stays. `set_channel_secret` (which saves nothing since spec 37) gets `require_capability` first.
  - **`publish_due_listings` narrows a seller instead of refusing.** The seller's listing screen calls it on load, and there is no nightly listings job, so refusing would leave a seller's scheduled listing unpublished until an operator opened the catalogue. The scheduler and `listings` at `full` publish everything due; a signed-in seller publishes only their own products; anybody else gets 42501.
  - **Personal data in `com_context`.** The customer's name, e-mail and MSISDN are spec 25 class `pi`, so they are masked (`initials`, `partial_email`, `partial_phone`) unless the caller is the scheduler, holds `pii.view_pi`, or is `com_send` building the payload it stores and sends (`com_send` sets `aventa.com_send` on around `com_payload` and off after). (Fix round 1; the first build masked only the MSISDN, by `pii.view_pii`.)
  - **Fix round 1.** Anon loses its default grant on `order_part` and `account_credit_position` before the apply-time pass (no signed-out page reads them, and both already failed for anon), so their policy and view helpers, `contract_in_force` among them, are swept. The self-check compares against snapshots taken before the sweep (grants per role, and what anon already could not read) and raises only on what the sweep changed. `assign_number` gives a non-operator only a retail number for themselves, with no account or their own (the business-member path is dropped). From 20261229100000 on, a migration-text test requires every function a migration creates to be granted or revoked from public in the same file. The TS rank helper is deferred to part 5, with its first screen.
  - **`release_number` reads the row before its check,** because the owner (user or account) is on the row. The check comes before "No such number", so a refused caller learns nothing about whether the number exists.
  - **`receive_units` and `despatch_units`** take "the seller that owns the line" as the product's `partner_id` (order lines carry no partner).
  - **Internal-only functions keep an explicit service-role grant,** so the register integration test can sweep with `SUPABASE_SERVICE_ROLE_KEY` (read from the test environment, never a `VITE_` variable). Without the key it warns and leaves its shoppers.
  - **`has_capability` with an unknown level is false,** and `none` is always met by an operator.
- **Part 2, as built (2026-12-29, branch `security-hardening-2`).** Decisions the builder took:
  - **Repricing is by the shape of the order, not by who writes it.** `zz_zero_basket_order_totals`, `zz_reprice_order_item` and `zz_total_order` act on basket orders: no account and still `awaiting_payment`. Only checkout writes those, and the client insert policy allows nothing else. Business orders are written by `place_requisition_order` at prices `guard_requisition_line_price` already held, and are not touched; nothing else writes order lines at run time (the seeds and self-checks of earlier migrations ran before these triggers exist).
  - **Sources 1 and 2 of section 4 are business sources.** An order line names no quote line, and an accepted quote reaches a buyer as an account price, which only a business order uses. A basket line is priced from `product_prices` for the order's currency, else the base row when it is in that currency (as `guard_requisition_line_price`), else refused: "This product has no price in <market>." The browser used the base price in any currency; the server is stricter only where the basket was already wrong.
  - **The promotion rule ports exactly: there is none.** Checkout writes `discount: 0`, and no order names a promotion (`operator_promotions` is configuration only). The server writes discount 0 on basket orders; a promotion wired to checkout later goes into `basket_order_figures` with its test.
  - **The tax rule is `basketMoney`, line by line** (`basket_line_figures`): inclusive prices have the tax worked back out, exclusive ones get it on top, each figure rounded half away from zero as `round2` is, at the market's rate (0 when `order_tax_basis` is not standard). `repricing.test.ts` and the self-check pin both sides to the same eight cases.
  - **Checkout writes its orders first, then `start_payment`.** The amount comes from the orders, so they must exist. `owner_insert_orders` (latest copy) now accepts a reference not started yet or the shopper's own open payment (`payment_ref_open`), and `start_payment` refuses a reference any other shopper's order carries. Orders left behind by a browser that died between the two stay unpaid with no attempt; they are never placed (a clean-up job is a follow-up).
  - **`start_payment` takes `order` and `topup`.** No bill is paid through an attempt today, and the settle core knows only orders and wallets, so `bill` (and `invoice`, part 3) answer "not paid on this page yet". The market of a top-up is one that takes the wallet's money and offers the method, the owner's own first. The method's per-market floor and ceiling, a wallet's minimum and ceiling, and a financed method's refusal of a subscription are the client's rules, checked again.
  - **`payment_sandbox_simulate` takes an optional tenure.** EMI and BNPL are financed, and the core refuses a financed success with no plan; the tenure chosen in the sandbox form (a number of months, not card data) is used, else the longest the method offers. Device plans are refused: their financier decides.
  - **The sandbox tokeniser saves the card itself.** `save_payment_method` is service-role only; `payment_sandbox_tokenise` calls it as its owner under a transaction-local flag, and the sandbox token is letters only, so it never looks like a card number. A token card's `holder` is written empty: no name is asked for.
  - **Live needs a verified provider.** `payment_providers` gains `verified_at`; the seeded sandbox PSP is never one. A trigger on `payment_settings` refuses live to sandbox and sandbox to live while a sandbox attempt exists, for every writer, the SQL editor included; another stamps `sandbox` on each attempt from the mode and never lets it change. `ingest_payment_event` refuses the sandbox provider in live mode.
  - **Existing attempts are marked sandbox without an UPDATE** (the column is added with default true, then the default is false), so no attempt trigger re-validates history. UPI IDs and M-Pesa numbers stored in full are masked first, so the PAN-shaped guard can be added valid.
  - **The PAN guard on saved cards covers `kind` and `detail`**, not `holder`: validating existing rows would read a spec 25 column.
  - **Deferred:** checkout's subscriptions still carry the client's price (SEC-07, part 4); `wallet_ledger.what` keeps the UPI IDs of old top-ups; the live `CardEntry` adapter waits for the PSP; a production project must be built without the demo's seeded payment attempts, or live mode stays refused.
  - **Fix round 1 (review C1, C2, I1, minors):**
    - **A null outcome is no outcome.** The wrapper refuses anything `is distinct from 'cancelled'` (a null passed `<> 'cancelled'`), and `settle_payment_attempt_core` (latest copy from 20261220200000, granted to nobody) refuses a null with the unknown outcomes, so no path reaches the success branch without one, and a client tenure can never approve a plan.
    - **Quantity.** A basket line of less than one (or more than 999) is refused by `reprice_order_item`, and `order_items_quantity_positive` (`quantity > 0`) is added, NOT VALID with a NOTICE if a live row fails.
    - **A late success is never dropped.** A provider's success on an attempt already cancelled, expired or failed, whatever its date, fails the attempt with "late capture", stamps the new `late_capture_at`, sets `refund_due` on an order (`refund_due_check` allows it only when failed), alerts the operators and answers `late_success`. It is checked before the stale refusal.
    - **Minors.** A missing `payment_settings` row reads as live (the sandbox is refused), and TRUNCATE is refused; going live locks `payment_attempts` in share mode before counting; checkout references carry 12 random characters; PSP tokens moved to `consumer_payment_tokens` (RLS, service role only), because `pii_build_view` would re-grant a column on the card table and show it in the protected view; "Bill to mobile" details are masked; the webhook refuses a declared body over 64 KB before reading it; a double start answers in words; the README gives the apply-then-deploy order.
    - **Deferred, with reasons:** the clean-up of orphaned unpaid baskets (orders written before `start_payment`, and the never-charged subscriptions written with them, when the browser dies in between, or whose attempt expired) goes to a later nightly job, because it deletes shopper data and wants its own window and test; it was partly true before this part (an expired attempt's subscriptions were never removed). Subscription prices stay with part 4 (SEC-07), whose brief must price `subscriptions.price` and the bundle-hold price on the server.

- **Part 3, as built (2026-12-30, branch `security-hardening-3`).** Decisions the builder took:
  - **Every wallet write is a function, the operator's included.** `operator_write_wallets`, `operator_write_wallet_ledger` and the owner's write policy on `wallet_closures` go with the two the spec names, and INSERT, UPDATE, DELETE and TRUNCATE on `wallets`, `wallet_ledger` and `wallet_closures` are revoked from anon and authenticated. SELECT stays.
  - **`spend_from_wallet` owner rule.** A person's own non-enterprise wallet, or a company wallet to a member of `current_account_id()` whose role approves finance (`account_member_may('pay')`). The repeat rule is `wallet_spends` (primary key wallet and ref, service role SELECT only): a repeat answers the first spend, a reused reference at another amount is refused.
  - **The wallet rail is a payment method.** `aventa_wallet` (kind `stored_value`, added to the kind check, no market link) is taken by `start_payment` for an order only; `pay_with_wallet` spends and settles under a transaction-local flag, and the core refuses a stored-value success without it. Checkout does not offer it yet.
  - **Rewards credit from the loyalty row.** `credit_wallet_from_redemption(ledger)` works the credit out from the `redeem_points` row, once (`wallet_redemption_credits`). Redemptions made before the migration are marked credited, because the browser credited them.
  - **Wallet returns.** `request_wallet_return` and `cancel_wallet_return` for the owner; `mark_wallet_return_paid` needs `billing` at `full`.
  - **`request_refund` takes an order line or a business invoice line.** A uuid is an `order_items` line (the buyer, or a member of its account whose role raises); anything else is an `enterprise_invoice_lines` line on a paid invoice. The cap is `refund_line_cap`: price times quantity for the order ref and product (or the invoice line's amount), less refunds not declined. A per-line advisory lock (security pass) makes two requests at once take turns. The customer name comes from `orders_protected`. The policy decides auto-approval on the server. A fifth argument, `p_evidence`, keeps the evidence the screen already asked for.
  - **`apply_refund_to_settlement`** is the 20261216100000 copy with only the cap added.
  - **Invoices.** `start_payment('invoice', …)` (latest copy from 20261229200000) reads the open amount under `for update`, needs a member whose role pays, and refuses a financed, on-account, EMI or BNPL method (security pass). A unique partial index allows one initiated or succeeded payment per invoice. The core (latest copy) marks the invoice paid with `paid_ref` and `paid_by = 'payment'`, or fails the payment with a refund due when the invoice was paid or changed meanwhile. `mark_enterprise_invoice_paid` is billing at full or the service role, never twice, never while a payment is in flight, audited. `guard_invoice_paid` (an invoker trigger) refuses `authenticated` and `anon` changing `status` to or from paid, `paid_on`, `paid_ref` or `paid_by`. The account's query is `dispute_enterprise_invoice`, the update that fires `dispute_from_invoice`.
  - **N1.** `ingest_payment_event` (latest copy) sets `refund_due` on a late capture or an amount mismatch for any purpose, and `refund_due_check` and `refunded_check` allow top-ups and invoices. Refunds due shows what each payment was for.
  - **Deferred:** the refund-decision RPCs (approve, partial, decline, escalate, mark refunded) go to part 5. Until then they are table updates under `partner_decide_own_refunds` and `operator_all_refunds`. A seller could never change `amount`: `guard_refund` pinned it, with `partner_id`, `user_id` and `decider`, and `refunds_amount_check` holds `refunded` to the amount. Fix round 1 pins the rest of who pays (below). The wallet as a checkout method waits for a checkout change.
  - **Fix round 1 (review C1, I1 to I4, minors):**
    - **C1. A business refunds its goods once.** `request_refund` refuses an order line whose order has an account ("A business asks for a refund against its paid invoice line, under Billing, not against the order."). On-account goods are refunded only through the paid invoice line, so the same goods have one cap key and one lock, and goods on account are not refunded before their invoice is paid. The self-check covers the order-line route before and after the invoice is paid, an open invoice's line, and a whole paid line claimed twice.
    - **I1. Auto-approval is proved.** The threshold is tested against everything already claimed on the line (open and approved) plus this request. A `duplicate` approves itself only when `payment_attempts` shows more than one succeeded payment for the order; otherwise it is requested. On an invoice line, a duplicate is always requested: one payment per invoice. The self-check covers a split claim and an unproved duplicate.
    - **I2. The settlement cap counts what was applied.** `apply_refund_to_settlement` caps at the line's gross less what the other refunds have applied in `settlement_refund_applied`, never what they ask. It never takes back what this refund has already applied, but a refund's own reduction still reduces. `request_refund` keeps the claim-based `refund_line_cap`. The self-check covers two overlapping refunds, the second written approved by a definer path, then the first refunded.
    - **I3. `guard_refund` (latest copy from 20260731190000).** For every application user without `billing` at `full`, it pins `first_party`, `seller`, `account_id`, `buyer_type` and `category_id`. There is no `refunds` capability; refunds are money, so billing is the capability. An auto-approved refund (decider `auto`) keeps its state unless billing at full changes it, though an operator may mark it refunded. A null persona is untouched, as before. `currency` was already pinned by `guard_refund_currency`.
    - **I4. Who pays an invoice.** Paying stays a finance act, but an account admin may pay too: `account_member_may('pay')` is `approves_finance or can_manage_users`, and `'billing'` adds both to `can_view_billing`. The SmartBuild demo login (vikram.shah@smartbuild.in, role `procurement-lead`) approves finance and manages users, so it still pays and queries. Billing shows Pay only to members who may pay (`mayPayInvoices`) and Query only to those who may query; others read "Ask your finance approver or account admin to pay this invoice." The server says "Your role does not pay invoices." rather than "not yours".
    - **M1.** The self-check's invoice `start_payment` is wrapped: when live data cannot start one, it gives a NOTICE and a skip.
    - **M7.** `spend_from_wallet` is internal (no client role) until checkout pays from the wallet; `pay_with_wallet` keeps its grant.
    - **M3, M4.** An invoice payment's result reads "paid" and "the invoice is still open", and the pay screen falls back to the account's market.
    - **Deferred, with reasons:** M2, an operator screen for `mark_enterprise_invoice_paid`, a later billing screen (backlog). M5, evidence with an IMEI, ICCID or long tracking number is still refused: IMEIs and ICCIDs pass the Luhn check too, so a card-number test cannot tell them apart, and a refused number is the safe side for PCI SAQ A. A separate evidence field for device identifiers is the follow-up. M6, invoice-line refunds share one cap per requisition or subscription and product, which matches the screen's `taken` key. M8, integration tests for these negative cases need a database; the self-check carries them.
- **Part 4, as built (2026-12-31, branch `security-hardening-4`).** Decisions the builder took:
  - **The migration is `20261231100000_owners_edit_only_their_own_fields.sql`**, not `20261229400000`: it must sort after the applied December demo data (`20261230100000`). The Part 4 heading under Migration keeps the planned name; this entry is the as-built one.
  - **The spec's subscription columns do not exist under those names.** `unit_price` and `monthly` are `price`; `renews` is `next_renewal`. Every subscription column is pinned except `auto_renew`, which the owner may switch only on an active subscription (`owner_edit_subscriptions`).
  - **The pinned list is a table,** `owner_pinned_columns` (RLS on, no client role, service role reads), and the DO block grants UPDATE on every column `information_schema` lists at apply time except those. A column a later migration adds is therefore granted only by that migration. `consumer_bills` is `'*'`: no column at all.
  - **Pinned beyond the spec, each with a reason in the table:** on the profile `closure_requested_at` and `closure_reason` (with `closure_effective`, so the closure is one server act), `dob_source` (KYC provenance: an invoker trigger marks a date the shopper types in `self`), `wallet`, `payment_method`, `since`, `customer_id`, `requirement_version_id`; on notifications `mandatory`; on the basket `product_id` and `bundle_selection_id` (id columns); on partners the id and dates; on applications every column but name, description and the two contact columns.
  - **Owner INSERT is dropped on `consumer_bills` and `consumer_profile` too** (bills come from the nightly job, a profile from registration and SSO, all definer functions; a shopper inserting a profile could have claimed any market or KYC provenance). DELETE goes from subscriptions, bills and the profile; it is recreated on the basket, on household members other than yourself, and on notifications that are not mandatory. anon loses every write and TRUNCATE on the eight tables, authenticated loses TRUNCATE.
  - **Checkout's subscriptions are priced by trigger, as order lines are (part 2).** `a_checkout_subscription_terms` (BEFORE INSERT, first of the subscription triggers so the currency and duplicate guards see the server's values) acts only for a signed-in shopper: the row must belong to the shopper's own basket order (no account, still `awaiting_payment`, the order locked) with this product on it, at most one subscription per line. Price is the order line's (repriced by part 2, or held to the bundle price by `guard_bundle_order_line`), currency the order's, name and seller the catalogue's, status active, auto-renewing, renewing a month from today, and a bundle part's price hold 12 months from today. This closes the part 2 deferral (SEC-07).
  - **The subscription functions are new** (none existed): `cancel_my_subscription` (ends on the renewal date that will not happen, today for a paused one), `pause_my_subscription(id, resumes)` (within three months; no screen offers it yet), `resume_my_subscription` (renews on the pause's end or today, never in the past). Each locks the row through `my_subscription_for_update`, which gives one answer for "not yours" and "no such row". Checkout's clean-up is `discard_unpaid_subscriptions(refs)`: only while the shopper's own basket order with that reference awaits payment, never a charged subscription.
  - **`change_my_market(p_market)`.** "The existing market rules" are that a customer is billed in one currency and buys in the market they are registered in, in a currency it trades in. So it keeps the currency when the new market takes it, else the market's default; it refuses while an active or paused subscription bills in another currency, or a bill is open; the tax regime is the market's (`markets.tax_rate`, returned for the screen). It writes the account's audit row itself. A wallet in another currency is not a refusal (no existing rule says so).
  - **Account closure** moves to `request_account_closure(reason)` (30 days' notice worked out on the server; a second request answers the first) and `cancel_account_closure()` (refused after the closure date). The wallet return is registered for the date the server answers.
  - **The MFA flag and the session count are pinned before part 7 makes them real.** The MFA dialog now only says where the account stands; "Sign out all devices" calls Supabase's global sign-out (the part 7 DOM test's behaviour), writing the audit row first.
  - **Partners.** `partner_edit_own_partner` keeps the row check; the partner console writes no partner column today. Status moves go through `set_partner_status(partner, status, reason)` (onboarding at full), which holds `partnerLifecycle.ts`'s transitions and the all-gates rule on the server and answers `changed: false` for a partner already there; `movePartner` and `clearGate` call it (the operator lost column UPDATE on `status` like everyone else). `guard_partner_commercials` refuses a signed-in non-operator changing a pinned column on any path, except a first plan the seller has accepted (what `accept_category_plan` writes), so no definer function had to be replaced. The scheduler and the service role are not refused.
  - **API applications.** Spec 34's `tmf_guard_application_identity` already refused a non-operator status change; the column grant and the three policies (select; insert only active and unsuspended; update) now make the API refuse it too. `set_application_status` needs developer_portal at full and stamps the suspension's time on the server.
  - **Every replaced function: none.** All thirteen functions are new, so the latest-copy rule has nothing to copy; no existing writer changed. Definer writers (the renewal run, bills, reminders, settlement, SSO, registration, risk, financing, TMF), the Edge Functions (service role) and the seeds run as the owner and are untouched by the column grants.
  - **Client.** `src/lib/ownFieldsRepo.ts` (each call says "This needs migration 20261231100000" before it is applied); SubscriptionsView, Checkout's undo, PrivacyCard, the profile form (no `dob_source`), movePartner, clearGate and `setApplicationStatus` moved; a Market card on My details (BentoCard, ConfirmDialog, the shared fields); `MarketContext.refreshHome` re-reads the home market after a move. The household invite no longer sends `initials` (no such column, so every invite failed silently).
  - **Tests.** `ownFields.migration.test.ts` checks the migration text and scans `src/` so no update on an owner table sends a pinned column, a spread or a non-literal; `ownFieldsRepo.dom.test.tsx`, `SubscriptionsView.dom.test.tsx`, `MarketCard.dom.test.tsx`. The onboarding integration test inserts its partner instead of upserting (an upsert asks for UPDATE on `status`).
  - **Deferred, with reasons:** `request_wallet_return` (part 3) still takes any date within 400 days rather than the closure's (the shopper's own money, paid out by billing by hand; tie it to `closure_effective` when part 3's function is next replaced). Operator KYC edits have no screen and no function yet (the spec's "the operator" path); build with part 5's capability map. `pwd_changed` stays self-service (a display date stamped after a real password change; part 7 can derive it from Auth).
  - **Fix round 1 (review I1, I2, minors):**
    - **I1. Pending until paid.** Checkout's subscription is written `pending` (no check constraint on the status; the one-active index, the renewal run, `renewal_watch`, the screens and every job read `active` only, so a pending row is billed and renewed by nothing). `subscriptions_follow_their_order` (AFTER UPDATE OF status OR DELETE on `orders`, definer) activates it, renewing a month from that day, when its basket order leaves `awaiting_payment` for anything but failed or cancelled (only the settle core does), and removes it, if uncharged, with an order that fails or is deleted: checkout's undo, the settle core's refusal, `expire_stale_payments` and a shopper deleting their own awaiting order all delete orders, so none of them had to be replaced. Existing active subscriptions are not touched. The insert refuses a product the shopper already subscribes to on another order (as `guard_duplicate_subscription` would at activation); a pending row whose product was meanwhile activated on another order stays pending rather than fail the payment. `discard_unpaid_subscriptions` removes only pending rows. My Subscriptions says "Waiting for payment" and offers no action.
    - **I2. The gates are the desk's.** `guard_onboarding_gate_decision` (BEFORE INSERT, UPDATE or DELETE on `onboarding_gates`): changing a gate's status, reviewer, review date, partner or order, removing a gate, or writing one already cleared needs onboarding at full; no uid (the scheduler, the service role, a signed-out applicant) passes. The seller's console writes no gate; `open_partner_journey` writes current and pending gates only, so it still works for the desk. Behaviour change: an operator below onboarding at full can no longer clear a gate.
    - **Minors fixed:** M1 household `is_you`, `status` and `spent` pinned; M2 `guard_mandatory_notification` (invoker) refuses switching a mandatory notice off or emptying its channels; M3 `partners.country` pinned (tax residency); M4 `change_my_market` names the subscriptions' currencies and the one the move lands on, MarketCard says the same rule, and the self-check works the landing currency out the same way; M8 checkout's undo reports a failed discard (the orders' deletion removes the pending rows anyway); M9 a re-suspension keeps the first `suspended_at`; M11 `ownFields.integration.test.ts` (refuse-only, with the personas; skipped before the apply); M12 a repeated closure request does not register the wallet return again.
    - **Deferred, with reasons:** M5 re-stamping `requirement_version_id` on a market change (the new market's onboarding requirements need their own screen to collect what is missing; the card now says a wallet keeps its currency); M6 a monthly line of quantity above one still renews as one unit (as the client always did; refusing at the subscription insert would leave a paid order with no subscription, so the basket should cap monthly lines at one, with its test); M7 resume turns auto-renew on (no column keeps the choice from before the pause; the old screen's "Resume now" did the same); M9's server-written audit for `set_partner_status` and `set_application_status` (part 6, `log_event`); M10 a telco-verified profile can still change its name and number (KYC re-verification belongs with part 8's personal-data work).
  - **Re-review (N1 to N4):** the checkout trigger reads the product before the duplicate check, so the friendly message names it (N1); `guard_onboarding_gate_decision` also pins `dual_control`, `waivable` and `owner` (N2); `change_my_market` also refuses while a subscription waits for payment in other money, with a self-check case (N4). Deferred: N3, a second paid subscription for a product already held active stays pending, and needs a refund or flag path (backlog).
- **Part 6, as built (2026-12-31, branch `security-hardening-6`).** Decisions the builder took:
  - **The migration is `20261231200000_the_audit_log_is_written_by_the_server.sql`, not `20261229600000`.** It must sort after part 4's `20261231100000` (built in parallel). It needs nothing from part 4.
  - **Columns.** `operator_audit_log` had `actor`, `role`, `when_ts`, `hash` and `prev_hash`; it gains `seq` (its place in the chain, unique) and `actor_id` (the login, no foreign key, so it never changes). `consumer_audit_log` had none of the chain: it gains `seq`, `when_ts`, `actor`, `role`, `actor_id`, `hash` and `prev_hash`. Its `user_id` stays whose account the row is about; who wrote it is `actor` and `actor_id`. pgcrypto's `digest` is in `extensions` on Supabase; the hash functions run with `search_path = public, extensions`.
  - **The chain is kept in `audit_chain_head`** (one row per log: last `seq` and `hash`, `anchor_seq`, `chained_at`), locked `for update` after `pg_advisory_xact_lock(hashtext('audit_chain:<table>'))`, so the link is the last committed row's whatever the snapshot. RLS on, no client grants.
  - **What is hashed.** `sha256(prev_hash || '|' || a JSON array of the row's fields in a fixed order)`, not `row_to_json(new)`: a column added later would change every old row's text. Timestamps are written in UTC with microseconds, so a session's TimeZone cannot change a hash. The consumer log's `user_id` is left out, because its foreign key clears it when an account is deleted (the register test's sweep deletes users).
  - **Who is named.** `server_actor` and `server_actor_role`: a signed-in login by its persona (an operator by `operator_actor_name()` and their role's name; a seller by `partners.name` and "Seller <id>"; a business by its company and "Business buyer <id>"; a customer as "Account holder", "Customer": their name is spec 25 pi and is not read). A signed-out JWT is "Signed-out visitor". With no JWT at all (pg_cron, the SQL editor, a service-role Edge Function) the writer's own name stands, else `system:<session_user>` (`current_user` inside a definer trigger is always the owner, so the spec's `current_user` would name nobody). The time is `now()`, except that a direct database session (`is_scheduler()`) may backdate, as a migration's demo data does; the chain order is `seq`, so this cannot break a link.
  - **An insert whose id is already in the log chains nothing:** it is about to conflict (a plain insert fails, `on conflict do nothing` drops it), and a link to a row that never lands would break the chain.
  - **Append-only.** `audit_append_only` refuses every UPDATE, for the owner too, unless the transaction sets `aventa.audit_chain` to `on` (this migration's chaining and its self-check). The one change allowed is the foreign key clearing the consumer log's `user_id`. DELETE is not refused (retention, part 8, owns it); `verify_audit_chain` reports a removed row, and a retention job moves `anchor_seq` on.
  - **Client writes.** Both insert policies dropped (and any other write policy found on either log), INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES and TRIGGER revoked from public, anon and authenticated. TRUNCATE matters: RLS does not govern it, and the API roles held it by Supabase's default grants.
  - **`log_event(category, action, target, outcome default 'success', detail jsonb default '{}')`.** `detail` carries `before`, `after` and `severity` (operator log) or `label`, `detail` and `severity` (a customer's own log; `target` has no column there). An operator files under any category in `operator_audit_categories`; a seller under Partners, Onboarding or Commercial (what the seller screens write); a customer under Preferences, Security and Privacy only (not Orders, Billing or Rewards, which the server writes). Severities info, notice, warn, warning, high; lengths capped; sixty a minute per login, so nobody can hold the chain's lock. Enterprise logins write nothing through it (no client site needs it).
  - **Categories.** Commercial, Finance and Notifications, which the server's own writers already used, are added to `operator_audit_categories` (`on conflict do nothing`), so `log_event` accepts the ledger, refund and rewards entries the screens file under Commercial. `partnerRepo`'s status change filed under "Partner", which never existed; it files under Partners.
  - **`verify_audit_chain(table, from)`** needs `audit` at `read`, recomputes every link from `anchor_seq` (or from the first row at or after `from`, whose link is checked against the row before it) and returns the first break: contents changed, a link that does not match, a gap in `seq`, a row with no `seq` (written around the trigger), or an end that is not the head's. It returns ids, positions and times only.
  - **The existing rows are chained once** in time then id order (operator ids are not chronological) and id order (consumer rows carry only a text date). The 12 hashes clients had written are replaced. Skipped when a head exists, so a re-run chains nothing twice.
  - **Actor parameters.** `run_settlements`, `approve_note`, `confirm_partner_bank_change`, `release_credit_hold`, `renew_subscriptions` and `test_channel` (latest copies) each gain one line, `p_x := public.server_actor(p_x)` (`v_by` in the bank change): the caller's string is ignored when somebody is signed in, and the scheduler keeps its own name. `approve_note`'s is only one of three doors on the four-eyes rule, which `guard_settlement_note` checks by name: a client could also write `raised_by` itself, or patch the approval fields straight to issued. Fix round 1 (I1) closes the other two (below). `run_settlements_core` is revoked from authenticated (it was callable directly, naming the run itself); `run_settlements` and the scheduler still call it. `renew_contract`'s `p_signed_by` is the customer's signatory, not an actor, and is unchanged.
  - **Client.** The 17 direct inserts (the assessment counted 18) move to `logEvent` in `src/lib/auditRepo.ts`, which sends no actor, time, id or hash. The helpers keep their `actor` parameter for their callers, unused. Operator › Audit's Chain integrity card showed fixed figures ("Gaps found 0", an anchor date, "SIEM destinations 3"); it is replaced by `AuditChainCard`, whose Verify chain asks the server for both logs and shows the first broken link or "Intact since <date>", and degrades in words before the migration. The page header no longer says reading the log is audited (it is not).
  - **Tests.** `auditServer.migration.test.ts` (the part 1 grant rule passes), `auditRepo.dom.test.tsx` (a source scan that nothing in `src/` inserts into either log, and two call sites through the mocked client), `AuditChainCard.dom.test.tsx`. `creditNotes.integration` calls `approve_note` only on a note the signed-in operator raised or first approved, since the server now names the approver and any other call would approve for real.
  - **Fix round 1 (review I1, I2, M1 to M12):**
    - **I1. A credit note is approved only through `approve_note`.** `guard_note_approval` (BEFORE INSERT OR UPDATE on `settlement_note`, named to run before `z_guard_settlement_note`) stamps `raised_by` (`server_actor`) and `raised_on` for a signed-in caller and pins both on update; a note starts as an unapproved draft; any change to `approved_by`, `approved_on`, `second_approved_by` or `second_approved_on`, or a move into pending or issued from draft or pending, is refused unless `approve_note` makes it (it sets `aventa.approve_note` to the note's id around its two updates, cleared after). A dispute resolved back to issued and a statement re-run putting an applied note back to issued are not approvals and pass; jobs and migrations (no login) pass. The self-check raises a note as the operator under another name (overwritten), patches it to issued under two invented approvers (refused), moves it to issued (refused) and approves it as its raiser (refused).
    - **I2.** Main (part 4) merged in: AccountView keeps part 4's MFA dialog (no write) and its real sign-out everywhere; the remaining customer entries (preferences, password, sessions) go through `logEvent`, 16 sites in all, and the test counts them from the source. Part 4's `change_my_market` is a server writer of `consumer_audit_log` (category Account, its own `when_date`, which the stamp overwrites for a signed-in caller): 26 server writers in all.
    - **M1.** Only the foreign key's own clearing of `user_id` (not null to null, nothing else) passes `audit_append_only`. **M2.** TRUNCATE revoked from the service role too (no job or Edge Function truncates) and refused by a statement trigger, `audit_no_truncate`, for every role; the service role cannot write `audit_chain_head`. **M3.** anon loses SELECT on both logs. **M4.** `verify_audit_chain(…, from)` starts at the first `seq` written at or after `from`, so a backdated row is not a false gap. **M5.** A hashed `source` column (`server`, or `client` for `log_event`), shown as "Reported by a screen" on Operator › Audit. **M7.** The credit-note integration cases say when they skip. **M8.** `logEvent` warns when an entry is refused. **M9.** The new categories sort 19 to 21. **M12.** A customer's history sorts by `when_ts`, then the text date.
    - **M6, M11 (risk, recorded).** The chain's advisory lock is held until the writing transaction commits, so every audit write waits for any transaction that wrote one before it; the nightly run writes over about 2 seconds. Keep audit writes last in long functions; two transactions that touch a common row on either side of their audit writes can deadlock. The rate limit is read before the lock, so concurrent calls can briefly pass sixty a minute.
    - **M10 (for part 8).** If retention ever removes audit rows: delete in a transaction that takes `pg_advisory_xact_lock(hashtext('audit_chain:<table>'))` and the head row `for update`, only a contiguous prefix by `seq`, then set `anchor_seq` to the lowest remaining `seq` (or `head.seq + 1` when none remains). Erasure cannot redact a consumer row's `detail` without breaking its link, so free text there stays free of personal data.
  - **Fix round 2 (re-review I3, N1, N2):**
    - **I3.** For a signed-in caller, a note that has left draft or carries a first approval keeps its content: amount, tax, tax rate, kind, reason, seller, currency, reference, evidence, detail and period. The state, dispute, void and statement fields still move, so `apply_settlement_adjustments` and `release_source_on_resolution` work as before. The self-check puts a ZZ999 note to pending and fails to change its amount.
    - **N1.** A dispute is opened only on a note that was issued, never on a draft or a pending note. A move into pending or issued outside `approve_note` is refused unless the note comes back from disputed or applied and already has an approver. A small note can no longer reach issued with no approver. The self-check fails to move a draft to disputed.
    - **N2.** The self-check's TRUNCATE case catches only 42501 with `audit_no_truncate`'s message. Any other error fails the migration, and so does no error.
  - **Deferred, with reasons:** an external anchor or WORM copy of the chain (Phase 2, "Not in this spec"; the table owner can still recompute the whole chain); refusing DELETE (retention, part 8); `bill_adverts.edited_by` is still written by the client (the audit row's actor is stamped regardless; column pins are part 4); verification reads the whole log each time (fine at about 4,600 rows; checkpoints later); a writer that wrote both logs in opposite orders could deadlock (none does).
- **Part 9 (partial), as built (2026-12-30, branch `security-hardening-9`).** No migration. Decisions the builder took:
  - **The demo module loads before the first render.** `src/demo/registry.ts` is the one door: `loadDemo()` is a dynamic import behind `DEMO_LOGINS` (`src/demo/flag.ts`), and `main.tsx` awaits it before rendering, so `LoginScreen`, `ContinueWithAventaId` and `isDemoAccount` read it synchronously. Without the flag Rollup drops the branch and the chunk; `check-no-demo.mjs` looks for `DEMO_CREDENTIALS`, `DEMO_ACCOUNT_EMAILS`, the demo domains (`@nimbussensors.com`, `@smartbuild.in`, `@harbourpoint.co.ke`), the demo addresses on the shared `example.com` and `aventa.com` (those domains are also placeholders) and the demo passwords. `build:prod` forces `VITE_DEMO_LOGINS=false` in the process environment, which wins over `.env`. The Aventa ID stand-ins move too; without them the SSO page says Aventa ID is not connected.
  - **Allowed hosts per link.** A financier: `allowed_hosts` once section 10's column exists, else the hosts of its `manage_url` and `complaints_url` with `www.` dropped (client `financierHosts`, adapter `providerHosts`, the same rule). A KB asset: an authored `url` may be any public https host (`'public'` mode: the rule without a host list), a hosted file only the project's storage. The clearance link: `kra.go.ke`, `gst.gov.in`, `tax.gov.ae`, `zatca.gov.sa`. Signed storage links: the project's host from `VITE_SUPABASE_URL`. TMF spec downloads: a same-site `/specs/` path (`safeAppPath`).
  - **CSV.** The regex is the spec's; a cell that is a plain number (`-12.50`) is left alone, since it cannot be a formula and prefixing it would make every refund text.
  - **CSP.** As listed, plus `Reporting-Endpoints` for `report-to csp`, `X-Frame-Options: DENY` for old browsers, and three interim sources: `fonts.googleapis.com` (style) and `fonts.gstatic.com` (font) while the fonts are not self-hosted, and `images.pexels.com` (img) for the demo catalogue's photos.
  - **Edge Functions.** All seven are declared, `notify-dispatch` with `verify_jwt = true` and `notify-webhook` false (spec 37's own auth), each with `import_map = "./functions/deno.json"`. `sso-exchange` does not exist yet. The financing adapter keeps its `safeEqual` export but uses `_shared/crypto.ts`'s, which has no length shortcut. The dispatcher refuses an off-host endpoint before it reads the secret, and records "Endpoint refused".
  - **CI.** A `supply-chain` job beside `verify`: blocking `npm audit --omit=dev --audit-level=high`, a non-blocking full audit, gitleaks v8.21.2 (`dir` over the checkout, `.gitleaks.toml`), a CycloneDX SBOM through `npx @cyclonedx/cyclonedx-npm@1`. Both jobs install with `--ignore-scripts`.
  - **Deferred, with reasons:** self-hosted fonts (no font files available and no downloads allowed); `deno.lock` (no deno; README gives `deno cache --lock=deno.lock` and the frozen deploy); actions by SHA (not verifiable offline; TODO in ci.yml); the dependency upgrades, which change the shared node_modules and wait for part 3 (until `react-router-dom` goes, the blocking audit fails); MFA, sessions and idle timeout (part 7).

  - **Fix round 1 (review C1, I1 to I6, M1, M2, M5, M7 to M11):**
    - **C1. Headers are generated, never filled in.** `src/lib/securityHeaders.ts` builds the CSP and headers; a Vite plugin writes `dist/_headers` with the Supabase origin from `VITE_SUPABASE_URL` (https and wss, or http and ws for a local stack). No PSP origin until one is chosen; `report-to` only with `CSP_REPORT_URL`; HSTS `preload` only with `HSTS_PRELOAD=true` (M11). `vercel.json`, which cannot be generated, sends the same CSP as `Content-Security-Policy-Report-Only` for `*.supabase.co`, with the other headers enforced; a test keeps it in step, and `build:prod` fails on a `<` in either file.
    - **I1.** `safeStorageUrl` accepts exactly the origin of `VITE_SUPABASE_URL`, whatever its scheme, under `<base path>/storage/v1/`.
    - **I2.** A test call the browser refuses (a CSP violation or a TypeError) records nothing and leaves the endpoint's health alone; the seller is told it is blocked. The server-side ping is on the backlog.
    - **I3.** Inline exact `npm:` pins everywhere, no `import_map`; `deno.json` is for local tooling.
    - **I4.** `react-router-dom` removed (package.json and lockfile only).
    - **I5.** The demo-account password refusal is always on, by FNV-1a hashes of the seven addresses; `.env.example` ships `VITE_DEMO_LOGINS=false` (M7) and the README says to set it for the demo and rebuild.
    - **I6, M1.** PartnerDeveloper's download through `safeAppPath`, which refuses encoded dot segments; a source scan test fails on a raw dynamic link.
    - **Deferred:** M3, M4 (beyond the kept numeric exemption), M6, `[[allowlists]]`.

- **Part 8, as built (2026-12-31, branch `security-hardening-8`).** Migration `20261231300000_links_and_personal_data.sql` (not `20261229800000`: it must sort after parts 4 and 6, `20261231100000` and `20261231200000`, built beside it); it needs part 1 and the December demo data, not parts 4 or 6. Decisions the builder took:
  - **One case table.** `src/lib/urlCases.json` drives the client's `safeExternalUrl` test, the Edge copy's and the self-check (a migration-text test holds the SQL rows to the file). New rows: octal, short and one-number loopback, a percent-encoded host, a backslash before an `@`, a numeric last label, an IPv4 address in brackets, IPv4-mapped in hex, IPv4-compatible, NAT64, IPv6 unspecified and multicast, the default port written out, a port with a leading zero, a capitalised scheme. The client copies now also refuse IPv4-compatible, NAT64 and the discard prefix in `'public'` mode.
  - **`is_safe_external_url`** reads the authority with `safe_url_authority` (no `@`, `%`, backslash, space or control character; ASCII labels; a numeric last label through spec 34's `tmf_ipv4_from_numeric` or refused; IPv6 through `inet`, an IPv4 address in brackets refused; port 443 is no port) and refuses spec 34's callback ranges. Where a browser would quietly repair a URL (a backslash in the path, an empty user name, a non-ASCII host), the server refuses it: it is never looser than the client. Both are granted to the service role only; definer callers run them as owner.
  - **Financiers.** `allowed_hosts text[]` (sandbox `aventa.example`; others from their configured pages, `www.` dropped). `save_financing_connection` checks a new endpoint, or any endpoint in live mode (so a legacy one never stops a pause), except the sandbox's `sandbox://in-database`; a legacy endpoint off its hosts is named in a NOTICE. `financing_ingest_core` drops the link before the body is stored or applied (the plan keeps its link) and writes the note in the event's `error`; `financing_mark_sent_core` keeps the note in the call's `last_error`; `financing_apply` hands back a redirect only on the hosts (the sandbox's in-app `sandbox://` link included, which the client never followed).
  - **Masking.** Tagged: `refunds.customer` (name, initials), `refunds.detail` and `evidence` (free text, redact), `stock_unit.customer` (name, initials), `notification_log.body` (free text, redact); spec 37's `recipient` kept. A unit's subject is its order's buyer. The seller sees the customer masked on refunds and units; what the buyer wrote and offered stays full for the seller deciding the claim (the grid can change it). **`notification_log.destination` is not tagged**: it is the recipient's market code, not an address, and `notify_cost_by_provider` (security invoker) reads it. `loyalty_ledger` is waived: `member` is a member id and `note` is written by the platform. anon loses `refunds`, `stock_unit`, `notification_log` and `telco_identities` and their protected views. `PII_TAGGED_LATER` holds the guardrail to the new tags.
  - **Retention.** `retention_policies` has an `enabled` flag and a `keep` action for the statutory rows (8 years), and a check constraint refuses a clearing or deleting policy on any statutory table. `run_retention(as_of, dry_run)` acts only on the tables written in the function, each with its date column and what it never touches; the 180-day clearing covers `body`, `recipient` and `address_hint` (the spec's `destination` replaced, as above), a NOT NULL column taking "[removed by retention]"; `telco_identities.created_at` is added (now() for existing rows) so the year runs from when the marketplace first held the row; `sso_attempts` is skipped until part 7 creates it. Clearing a message keeps what it was priced at (`z_price_notification` passes an update made under `aventa.pii_scrub`). The job's log row is written by `run_nightly`, like every job; a night run from a session logs retention as skipped. `save_retention_policy` (compliance at full, 7 to 3650 days, audited).
  - **Erasure.** `consumer_data_requests` gains the decision and completion columns and a status check; a shopper's insert policy requires `open` and the insert grant names the five columns the Privacy card writes; one erasure in hand per shopper. `decide_data_request` (compliance at full; a refusal needs a reason). `erase_customer` runs its writes with the claims cleared and put back (the persona guards on orders, refunds and tickets are for application users), deletes the address book, saved payment methods and the Telco link, cuts an order's delivery address to its city and country, keeps identity documents and device-plan applications (KYC and consumer-credit retention), and lists PSP tokens in the service-only `erasure_psp_tokens`. `erase_customer_auth` (service role only, after a completed erasure) deletes refresh tokens, sessions and factors, replaces the login's e-mail and identity data, empties its metadata and bans it for a century. The `erase-customer` Edge Function (`verify_jwt = true`, CORS for `APP_ORIGIN` only, fixed answers) calls the first as the operator and only then the second with the service role.
  - **Kept as copied:** the per-job `when others` in `run_nightly` and the one around applying an event in `financing_ingest_core` (one job's or one event's fault must not stop the rest); every handler this migration writes re-raises 42703, 42883, 42P01, 42804 and 42702 first.
  - **Fix round 1 (review I1, I2, M1 to M9, and the controller's decision on the API call log):**
    - **I1.** `log_stock_unit` (latest copy, 20260807140000) writes "Delivered to the customer on <order>" and "Came back from the customer on <order>", never the name: every holder of a unit, its supplier included, reads `stock_unit_event`. The events written before are rewritten once, and `erase_customer` rewrites its units' events too (`unit_events` in the summary).
    - **I2.** `erase_customer` also clears the profile's `city`, `payment_method` (card digits), `verified_by`, `verified_at` and sets `identity_source` to self; market, currency, language and time zone stay (they price and word the records). Ticket messages the shopper wrote lose their author and text, and their name in anybody else's message is replaced.
    - **API call log.** Its 90-day policy is seeded off on the demo project (its history dates from July and August 2026, and the developer portal would empty); switching it on is compliance at full. The others are on.
    - **M1.** The preflight raises a WARNING when the migration's role cannot delete auth sessions, refresh tokens or factors, or update auth users and identities. **M2.** `erase_customer_auth` deletes `auth.one_time_tokens` and blanks `email_change`, `phone_change` and `email_change_token_new`; `auth.audit_log_entries` (Auth's own log) is kept. **M3.** Masking the name on refunds and units matters for suppliers and operators without PI; the order's own seller still reads `orders.buyer_name` in full by its grid (fulfilment). **M4.** The refund integration test writes a name with other initials, so a rewrite shows through the masked read. **M5.** `decided_by` and `completed_by` hold the operator's role name (`data_request_desk`), not the person; the audit names the person. **M6.** 6to4, Teredo, documentation and site-local IPv6 refused on both sides, and NAT64 as 64:ff9b::/32 on both, with case rows. **M7.** `notification_log.address_hash` is cleared after 180 days too. **M8.** README: deploy the app first, then apply. **M9.** New refund audit rows name no buyer; the old ones in the append-only operator audit log are kept (statutory), and the erasure summary says so.
  - **Deferred, with reasons:** a two-person rule on erasure (the spec asks for one approved request, not two people); the PSP-side token delete (no live PSP adapter yet); storage objects of identity documents (kept under KYC retention, listed in the summary); `loyalty_members.name` (a name column the spec did not list); an export job for the shopper's data-copy requests; the first night deletes every demo API call log row (all older than 90 days): the README says how to look first.
- **Part 5, as built (2026-12-31, branch `security-hardening-5`).** Migration `20261231400000_operator_roles_bind_on_the_server.sql`, not `20261229500000`: it must sort after the applied parts 4, 6 and 8 (`20261231300000`). It needs part 1 (`has_capability`) and part 6 (`server_actor`, the latest `run_settlements`). Decisions the builder took:
  - **The map.** `operator_write_capability(table_name, capability, level, waived, reason, added_at)`: `capability` references `operator_capabilities` and is null only on a waived row (a check says one or the other); every row says why. RLS on, SELECT to `authenticated` (operators only, by policy) and the service role, no client write. 179 tables, all at `full`; **unmapped and waived: none**. The rows were found offline by rebuilding every policy the migrations leave standing (static policies, the `foreach` loops with `format` templates, the drop-everything pass of `20260729130200`, part 6's drop of the audit write policies) and taking every INSERT, UPDATE, DELETE or ALL policy whose condition admits an operator: 185 policies on 179 tables. The migration-text test repeats that rebuild, so a table missing from the map fails it.
  - **Capabilities chosen where the console has none of its own.** Orders, order parts, enquiries, the knowledge base, content feedback, notification preferences and business requisitions go to `support` (there is no orders capability; the service desk moves an order on request); tickets to `tickets`; notification rules and steps to `routing`; delivery channels, the order managers (`com_*`) and the notification plumbing to `integrations` (the spec's "channel integration"); markets, currencies and the invoice issuer to `mor`; FX rates to `ledger`; account price books, buying rules and basket windows to `catalogue`; shelf rules to `listings`; seller and business records (partners, contacts, go-live, tiers, markets, categories, business accounts, units and cost centres) to `onboarding`; partner bank, disputes, purchases, security and charges to `settlement`; credit assessments, agreements, wallet limits and payment methods to `billing`; the dashboard figures to `reports`. Operator users, seller users and business users to `access`; operator and business roles to `roles`; business sessions to `sessions`.
  - **The gate is written so a shared policy keeps its other personas.** Each operator write policy on a mapped table is recreated, read from `pg_policy` at apply time, with its condition as it was and `((select current_persona()) is distinct from 'operator' or (select has_capability(cap, level)))` added to USING and WITH CHECK (to whichever it had). For a policy only an operator passes this is the spec's `and has_capability(...)`; written this way a policy that also admits a seller or a buyer keeps admitting them. Both calls are scalar subqueries, so they run once per statement.
  - **ALL policies are split, so reads do not change.** USING on an ALL policy also governs SELECT, and DELETE reads USING alone, so one gated ALL policy would have restricted reads or left deletes open. The SELECT half keeps the policy's name, roles and USING exactly; `<name>_insert`, `<name>_update` and `<name>_delete` carry the gate. The self-check compares a hash of every read (SELECT policies, and the read half of each ALL policy before the split) before and after.
  - **The write half of a policy that applied to PUBLIC goes to `authenticated`.** `has_capability` is not executable by anon (part 1), and PostgreSQL checks EXECUTE when the policy expression is set up, so an anon write would have failed with "permission denied for function" instead of being refused by RLS. Anon was never an operator, so nothing it could do changes; the migration narrows only a policy whose condition is the operator test alone and raises on any other (none today: all 46 such policies are `current_persona() = 'operator'` alone).
  - **Definer functions** (latest copies, only these changes): `financing_is_operator()` is `has_capability('integrations','full')`. The spec's "`billing` at read for reads" has no separate home: every caller of the helper is a connection or financier write (save, test, simulate a decision, record a payout, accept a difference, retry, run) except `financing_prescreen` for another user, a read, which now needs integrations at full too (tighter; a read helper waits for that function's next copy). Payouts stay with integrations, as the spec's helper puts them. `tax_authority_writer()` is the scheduler, the service role or `has_capability('tax','full')`; `tax_regime_on` lays a due revision over only for that writer, so an operator without tax sees the rules in force. `run_settlements` (part 6's copy) refuses with 42501 "Only the marketplace runs settlement, with a role that holds Settlement in full." unless the scheduler or settlement at full, before naming the actor; the nightly run is the scheduler and passes; an operator without settlement who runs the night from Scheduled jobs sees that one job fail (each job is caught on its own).
  - **The demo operator breaks nothing.** Anika Sharma (the only operator with a login) holds Operator Admin, read live with supabase-js as her (scratchpad `peek38p5.mjs`): all 30 capabilities at full. Every capability the map requires is among them, so no seeded role changes. No other operator row is linked to a login.
  - **Writers.** Definer functions run as their owner and bypass RLS (no table forces it); jobs run as postgres; Edge Functions as the service role. Four invoker functions write mapped tables, each the same capability as the table that fires it: `add_custom_section` (invoice sections, billing), `guard_run_not_empty` (settlement run), `log_stock_unit` (unit events, inventory), `z_charge_recovered` (partner charge, settlement). The integration tests write as Anika or as a non-operator persona, which the gate passes.
  - **The self-check** (variables only, rolled back with ZZ999): no operator write policy on a mapped table lacks `has_capability`; none is on a table missing from the map (it raises with the list: map it, or add a waived row with its reason); every mapped capability exists; reads are unchanged; anon runs none of the capability functions and nobody writes the map through the API. Then, on live data: Anika's operator row is pointed at Operator Admin (as the scheduler), who passes `has_capability('settlement','full')` and `financing_is_operator()`, inserts and updates a ZZ999 note reason; then at Read-Only Analyst, who fails `has_capability`, `financing_is_operator()` and `tax_authority_writer()`, is refused the insert (42501), updates no row, still reads the row, and is refused `run_settlements`; a shopper fails `has_capability` and is refused the insert; anon is refused it.
  - **Client.** `src/lib/capability.ts` mirrors `has_capability`'s ranks (`meets`, `can`; a unit test reads the ranks out of part 1's SQL) and says what each operator screen's changes need (`SCREEN_NEEDS`, from the map). `CapabilityProvider` in `OperatorShell` reads the role once (`current_operator_role_id`, then the role row); `ReadOnlyNotice` (the shared callout) says "Your role (<name>) cannot change this. Changes here need <capability> in full." on a screen the role cannot change; `useCan` disables Run settlement, the financing connection and payout actions, the tax authority saves, and New role and Invite user, each with the reason in its title. Until the role is read, or if it cannot be, everything is offered and the server answers. The account menu shows the role's name. This closes part 1's deferred TS rank helper.
  - **Picked up from earlier parts.** Part 3's refund decisions: `refunds` writes by an operator now need billing at full (`operator_all_refunds` split and gated); the decision RPCs themselves are still deferred (the screen writes the table under that policy and `guard_refund`). Part 4's operator KYC edits: still no screen or function; when one is built it takes `compliance` at full (the map has `consumer_documents` there).
  - **Deferred, with reasons:** definer functions that write and check only the operator persona (77 at first build; 43 after fix round 1, below) still let any operator act; they are part 5b. A `scoped` holder (Compliance Officer's onboarding) can no longer write the onboarding tables: scoping by seller or market has no server rule yet, so `full` is the safe reading. Later migrations: a migration-text test fails any migration after this one that creates an operator write policy without `has_capability`.
  - **Fix round 1 (review I1, I2, M1 to M9):**
    - **I1. Section 7's definer functions take a capability.** 34 definer functions that write a table of the four named groups and checked only the operator persona now call `require_capability(<group capability>, 'full')` right after their persona check (a seller or buyer is told what they were told before; on `cancel_partner_purchase`, `subscribe_application` and `tmf_delete_hub`, which serve other personas too, only on the operator path). Each is its latest copy across all migrations (`approve_note` and `release_credit_hold` from part 6), with only that change; the copied `when others` handlers of `decide_protection_dispute` and `tmf_delete_hub` now re-raise 42703, 42883, 42P01, 42804 and 42702 first. Settlement: `approve_note`, `cancel_partner_purchase`, `carry_shortfall`, the commission plan and waiver functions, `withdraw_reseller_plan`. Billing: the bill section and template functions, `mark_provider_refund_done`, `decide_protection_dispute`, `release_credit_hold`, `decide_held_order`, `set_renewal_date`. Promotions: `reverse_movement`. Catalogue: `set_account_price` (so `promote_quote_line`, which calls it, needs catalogue too). Developer portal: `issue_credential`, `decide_production_access`, `publish_event`, `subscribe_application`, `register_operator_application`. Integrations: the six notification gateway functions and the two TMF hub functions. Access: `link_operator_login`. `notify_is_operator()` itself is unchanged (reads use it). The self-check calls one of each group as the Read-Only Analyst (refused with "Your role does not allow this") and as Operator Admin (never refused for the role). `apply_settlement_adjustments`, `close_open_statements` and `run_settlements_core` are internal (no client role), reached only through `run_settlements` or the night.
    - **Part 5b (deferred, the list cannot grow):** the 43 persona-only definer writers left: `accept_application`, `activate_partner_role`, `apply_settlement_adjustments`, `assign_reseller_customer`, `attach_subscription_meter`, `auto_renew_contracts`, `bill_account_orders`, `bill_account_subscriptions`, `close_open_statements`, `close_unanswered_tickets`, `create_requirement_draft`, `decide_attribution_dispute`, `decide_partner_role_step`, `delete_unused_bundle_selections`, `end_partner_role`, `lapse_expired_documents`, `mark_overdue_invoices`, `open_application_by_desk`, `open_pii_grant`, `place_requisition_order`, `publish_requirement_version`, `purge_usage_record`, `rate_usage`, `reassign_enquiry`, `refresh_account_risk`, `remind_basket_owner`, `renew_contract`, `renew_subscriptions`, `request_pii_unmask`, `restore_risk_rule`, `retire_requirement_version`, `retire_risk_rule`, `retry_settlement_holds`, `run_baskets_night`, `run_nightly`, `run_reminders`, `run_settlements_core`, `save_notification_placeholder`, `save_protection_terms`, `save_risk_rule`, `set_risk_bands`, `update_risk_rule`, `withdraw_application`. A migration-text test fails if any other definer writer checks only the persona.
    - **I2. storage.objects.** Its four operator write policies (`evidence_operator_all`, `kb_assets_operator_write`, `listing_media_operator_all`, and the shared `ticket_attachments_own_folder`) are mapped by bucket in `operator_write_capability` (`storage.objects/<bucket>`, read by `policy_map_key`): evidence to compliance, kb-assets to support, listing-media to catalogue, ticket-attachments to tickets (the owner's own folder stays the owner's). They are split and gated like the public ones, and all the self-checks scan `storage.objects` too.
    - **Minors fixed:** M1 a NOTICE lists any write policy that says "operator" but is not read as an operator test; M3 the read check names the lines that differ; M4 role names quoted once; M5 the split DELETE half is exercised (the Analyst deletes nothing, Admin deletes the ZZ999 row), and anon's refusal by RLS or by a missing grant both count; M6 the map's comment says it is read when the policies are rewritten; M8 the notice points to an operator who holds Access; M9 DELETE on the map is checked; M2 README gives a read-only query to run before applying.
    - **Deferred, with reasons:** M7, the Roles editor saying that `scoped` grants reads only for now (it wants the scoping rule per capability first; backlog). The capability written into each policy is not re-derived when a map row changes (M6, recorded in the comment): re-running the rewrite needs the policies' original text.

## Not in this spec

- **SEC-23**, a uniform `email_is_registered`, and **SEC-33**, e-mail confirmation and a CAPTCHA. These are Auth settings in the dashboard, Phase 1. The RPC follows once sign-up stops answering differently.
- **SEC-24**, channel credentials in Vault: spec 37 phase 1.
- **SEC-26**, upload sniffing and scanning, audited anon deletes, `Content-Disposition`: Phase 2.
- **Wider MFA:** enterprise and partner MFA enforcement, WebAuthn, an external WORM audit store, CodeQL and branch protection, real OIDC SSO, client error telemetry, DNS pinning for TMF hubs. All Phase 2.
- **PCI paperwork:** the PSP's AOC, the 12.8 matrix, the incident response plan, ASV scans, an 11.6.1 monitor service, a penetration test. These are organisational, Phase 1, and listed in the assessment.

## Not changing

- **RLS SELECT policies and spec 25 masking.** Masking changes only by the tags in part 8.
- **Payments core and financing:**
  - `settle_payment_attempt_core`: its idempotency, ledger and order placement;
  - the financing tables, adapters, webhook and wrapper branch, apart from the URL rule (part 8).
- **Pricing rules:** `guard_bundle_order_line`, `price_bundle`, account price books, quotes and their rules.
- **Settlement and posting:** settlement, commission and GL posting logic. Only the inputs become server-computed, and `run_settlements` gets its actor change.
- **Operator role guards:** `guard_operator_user_write`, `guard_operator_role_write` and the role grid itself. Part 5 reads it.
- **Spec 34** beyond the inclusions recorded above.
- **The nightly jobs,** apart from adding `retention` last.
- **Storage bucket definitions.**

## Migration (for the user to apply)

**Rules for every part:**
- **Shape.**
  - Each part is one transaction and idempotent.
  - It copies the **latest** definition of every function it replaces, and states the source file in a comment.
  - Its preflight raises "apply … first" for each missing dependency.
- **Self-checks.**
  - The self-check is last, inside a savepoint rolled back with `ZZ999`.
  - Only a defect in the part's own objects raises. On live data it NOTICEs and skips.
- **Init-plan rule.** No IF calls a writing function together with scalar subqueries that read what it wrote. Each such call is made in its own statement into a variable, and its effects are read in the next statement. The writing functions are:
  - `start_payment`, `payment_sandbox_simulate`, `ingest_payment_event`;
  - `spend_from_wallet`, `pay_with_wallet`;
  - `request_refund`;
  - `log_event`;
  - `run_retention`, `erase_customer`.
- **No `= any ((select f()))`.** Lists are read into a `text[]` variable first, or cast `::text[]`.
- **SQL function order.** LANGUAGE sql functions and views are validated at create time, so callees are defined first. `has_capability` comes before anything that calls it.
- **No subagent applies or probes with the Supabase MCP.** The user applies each part in the SQL editor. Verification after apply is read-only, by the controller.

### Part 1: `20261229100000_signed_out_runs_nothing_it_should_not.sql`

- **Preflight:** `operator_capability_level`, `is_scheduler` and spec 34's `tmf_may_manage_application` exist.
- **Contents:**
  - `has_capability` and `require_capability`;
  - `anon_callable`, filled;
  - the guarded copies of the functions in section 2;
  - the sweep;
  - `alter default privileges`.
- **Self-check:**
  1. **Nothing unexpected is callable by anon.** It lists every definer function in `public` with `has_function_privilege('anon', oid, 'execute')` that is not in `anon_callable`. If the list is not empty, it raises with the list.
  2. **The signed-out app still works.** Under `set local role anon`, it selects `limit 1` from every table and view that anon holds SELECT on, each in its own `begin … exception when insufficient_privilege`. A "permission denied for function" raises with the relation's name. This proves the sweep broke no public policy or view.
  3. **The guards fire.** Under `set local role authenticated` with claims for a fresh non-persona uid, each guarded function from section 2 is called inside `begin … exception when sqlstate '42501'`. Any other outcome raises.
- **After apply (read-only):**
  - the storefront, registration and applicant upload work signed out;
  - the four personas' screens load;
  - `nightly.integration` is unchanged.

### Part 2: `20261229200000_payments_are_decided_by_the_server.sql`

- **Preflight:** part 1; `settle_payment_attempt_core`; `order_tax_basis`; `vault.create_secret`.
- **Contents:**
  - `payment_settings`, set to `sandbox`;
  - `payment_providers`, `payment_events`, and the `payment_attempts` columns;
  - the PAN guard;
  - the `consumer_payment_methods` columns and functions;
  - `start_payment`, `payment_sandbox_simulate`, `payment_sandbox_tokenise`, `ingest_payment_event`, `payment_secret`, `save_payment_mode`;
  - the wrapper change;
  - the drop of the insert policy;
  - the repricing triggers.
  - Existing attempts are marked `sandbox = true`, because the demo project has only played.
- **Self-check:**
  - the wrapper refuses `succeeded` for a card attempt;
  - `start_payment` computes an order's amount and refuses a wrong `p_expected_amount`;
  - a line inserted at price 1 is repriced to the catalogue price;
  - `save_payment_mode('live')` is refused while sandbox attempts exist;
  - `ingest_payment_event` deduplicates a repeated event, and refuses an amount mismatch, on a ZZ999 attempt.
- **After apply:**
  - a demo checkout in sandbox completes through `payment_sandbox_simulate`;
  - a browser call of `settle_payment_attempt(…,'succeeded')` answers 42501.

### Part 3: `20261229300000_wallets_refunds_and_invoices_move_through_functions.sql`

- **Preflight:** parts 1 and 2; `apply_refund_to_settlement`; `dispute_from_invoice`; `collect_on_invoice_paid`.
- **Contents:** section 5.
- **Self-check:**
  - a direct UPDATE of `wallets.cash` as authenticated is refused;
  - `spend_from_wallet` is atomic and idempotent per ref;
  - `request_refund` caps the amount and forces `requested`;
  - `apply_refund_to_settlement` caps;
  - an invoice cannot be set `paid` by its account.

### Part 4: `20261229400000_owners_edit_only_their_own_fields.sql`

As built: `20261231100000_owners_edit_only_their_own_fields.sql` (it sorts after the applied December demo data; see "Part 4, as built").

- **Preflight:** part 1.
- **Contents:** section 6.
- **Self-check:**
  - for each table, the pinned columns are not updatable by `authenticated` (`has_column_privilege`);
  - a self-service column still is;
  - `guard_partner_commercials` refuses a seller's `plan_id` change;
  - `set_application_status` refuses a non-operator.

### Part 5: `20261229500000_operator_roles_bind_on_the_server.sql`

Built as `20261231400000_operator_roles_bind_on_the_server.sql` (see "Part 5, as built").

- **Preflight:** part 1; the seeded roles "Operator Admin" and "Read-Only Analyst" exist (NOTICE and skip the role assertions if not).
- **Contents:** section 7.
- **Self-check:** as described in section 7.

### Part 6: `20261229600000_the_audit_log_is_written_by_the_server.sql`

Built as `20261231200000_the_audit_log_is_written_by_the_server.sql`, so that it sorts after part 4's `20261231100000` (see "Part 6, as built").

- **Preflight:** `pgcrypto` `digest`; `requirement_actor`.
- **Contents:** section 8, including the one-time chaining of existing rows.
- **Self-check:**
  - a client INSERT is refused;
  - `log_event` stamps the actor from the claims, not from the input;
  - two inserts chain;
  - `verify_audit_chain` reports a hand-broken link on a ZZ999 row.

### Part 7: `20261229700000_sign_in_is_real.sql`

- **Preflight:**
  - part 4;
  - at least one verified TOTP factor for an operator with `access` at `full`. This raises with instructions to enrol first.
- **Contents:** section 9.
- **Self-check:**
  - `current_persona()` returns null for an operator at `aal1` and `'operator'` at `aal2`. Claims are set with `set_config('request.jwt.claims', …, true)`;
  - `sso_signin` is gone, and `mk_secret` is gone;
  - `sso_verify` locks after 5 failures;
  - `sso_begin` is not executable by anon.
- **After apply:**
  - the demo operator signs in, is asked for TOTP and reaches the console;
  - at AAL1, an operator read returns nothing.

### Part 8: `20261229800000_links_and_personal_data.sql`

Built as `20261231300000_links_and_personal_data.sql`, so it sorts after parts 4 (`20261231100000`) and 6 (`20261231200000`), which were built at the same time ("Part 8, as built").

- **Preflight:** part 1; `pii_build_view`; `consumer_data_requests`; `run_nightly`.
- **Contents:** section 10, including `run_nightly` with `retention` last.
- **Self-check:**
  - `is_safe_external_url` is checked against a table of good and bad cases (`http:`, credentials, `10.0.0.1`, `[::1]`, `0x7f000001`, a look-alike host, a subdomain);
  - the seller's protected view masks `refunds.customer`;
  - `run_retention` on ZZ999 rows nulls and deletes only what is due;
  - `erase_customer` refuses without an approved request.
- **After apply:**
  - the seller reads masked names in refunds and the stock pages;
  - the first night with sixteen jobs logs `retention`.

## Edge Functions and deployment (for the user to do by hand)

- **`payment-webhook`** (part 2):
  - deploy with `--no-verify-jwt`;
  - Vault secret `payment_webhook_<psp>` (the sandbox PSP's for the tests);
  - the PSP dashboard's webhook URL, once a PSP is chosen.
- **`sso-exchange`** (part 7):
  - deploy with `--no-verify-jwt`;
  - its CORS origin is the app's origin.
- **Redeploy** `financing-webhook` and `financing-dispatch` with the locked imports and the URL rule (part 9), with `--frozen`.
- **Auth settings** (Phase 1):
  - e-mail confirmation;
  - CAPTCHA;
  - refresh-token rotation with reuse detection;
  - leaked-password protection;
  - rate limits;
  - MFA (TOTP) enabled.
- **Hosting:**
  - deploy with the committed `_headers` or `vercel.json`;
  - fill in `<ref>` and `<psp-origin>`;
  - confirm the headers with a scanner;
  - set the CSP report endpoint.
- **Production builds** without `VITE_DEMO_LOGINS`. Never run the seed script against production.

## Tests

- **Unit:**
  - `has_capability` rank logic, mirrored in a TS helper for the UI;
  - `safeExternalUrl` and `is_safe_external_url`, against the same case table;
  - the CSV neutraliser;
  - the UPI and M-Pesa masks;
  - the PAN-shaped regex;
  - the payment adapter's signature check, with good and bad vectors, a replay window and a duplicate event;
  - `safeEqual` with unequal lengths;
  - the sandbox PSP adapter's event mapping;
  - the idle-timeout timer.
- **DOM:**
  - the payment page renders `SandboxCardForm` only in sandbox mode, with the banner, and the hosted container in live mode;
  - no `input` named number or cvv exists in live mode;
  - the page never shows success before the attempt's server outcome;
  - net banking has no password field;
  - the MFA enrol and step-up flow;
  - "Sign out everywhere" calls global sign-out;
  - the persona cards are absent when `VITE_DEMO_LOGINS` is unset;
  - `FinancingGateway` drops an unsafe `redirect_url`;
  - the retention and audit-chain screens;
  - each screen degrades before its migration.
- **Migration (text checks):**
  - each replaced function is the latest copy, with only the stated changes;
  - no part grants EXECUTE to `anon`, except part 1's `anon_callable` entries;
  - the init-plan rule;
  - no `= any ((select`;
  - callees are defined before callers in LANGUAGE sql;
  - the self-check is wrapped in `ZZ999`;
  - part 2 drops `owner_start_payment_attempts`;
  - part 3 drops `owner_update_wallet`, `owner_insert_wallet_ledger`, `customer_raise_refund` and `account_settle_enterprise_invoices`;
  - part 6 drops both audit insert policies.
- **Build and CI:**
  - `build:prod` contains no demo credentials;
  - `npm audit --omit=dev` reports 0;
  - gitleaks passes with the fixture allow-list;
  - the SBOM artefact exists.
- **After apply (live, read only, by the controller):**
  - anon `has_function_privilege` over all definer functions equals `anon_callable`;
  - each persona's row counts match the assessment's probe table, apart from the masked columns now added;
  - `nightly.integration` passes, with sixteen jobs after part 8.

## Order

1. **Part 1** on `security-p1`. Apply it, then verify the signed-out storefront.
2. **Part 2** on `security-p2`, together with the part 9 card-entry and payment-page pieces, because the page must stop calling `settle_payment_attempt` for success in the same merge.
3. **Part 3**, together with the part 9 wallet, refund and invoice call sites.
4. **Part 4**, together with the profile and partner screens that write the pinned columns, and the change-market flow.
5. **Part 7** (SSO first, then MFA), with the part 9 MFA and session screens. The user enrols the demo operator's TOTP before applying it.
6. **Parts 5, 6 and 8,** in any order.
7. **The rest of part 9** (headers, dependencies, Edge locks, CI, cheap fixes), in parallel from the start, since it needs no migration.

**On each merge:** README ("What changed recently"; the nightly table after part 8), `backlog.md`, CONTEXT.md, `epics_and_stories.md` and memory are updated in the same push. List the migration to apply and the deployment steps.

### Risks to watch

- **The anon sweep can break the public storefront** through a function hidden inside a policy or a view. Self-check 2 of part 1 exists for this. If it raises, the fix is a row in `anon_callable`, not a re-grant by hand.
- **Repricing can disagree with the basket.** If the client's promotion or tax rule differs from the server's, shoppers see "The price changed" at payment. The test pins both, and the message tells the shopper what to do.
- **AAL2 for operators can lock everyone out.** The preflight and the service-role break-glass are the defence. Keep the TOTP secret for the demo operator somewhere the user controls.
- **Column grants interact with `select *` updates.** supabase-js `update({...})` sends only the given keys, but any screen that sends a whole row back will now fail. The DOM tests and a grep for `.update(` on these tables find them.
- **The hash chain serialises audit inserts** under an advisory lock. Volume is low (tens per minute), so this is accepted. If it ever matters, chain per category instead.
- **Retention deletes data.** The seeded periods are conservative, and the first run on the demo project is checked by hand from the job log counts.
- **Sandbox payments stay self-settling on the demo project.** That is acceptable only because the demo project never holds real money. The production project must be a new project created in live mode.
