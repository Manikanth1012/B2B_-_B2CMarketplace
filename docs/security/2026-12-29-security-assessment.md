# Aventa marketplace: security assessment (2026-12-29)

**Readers:** engineering leads, and a security or compliance reviewer.
**Sources:** two independent audits that finished on 2026-12-29:
- the server side: database, RLS, SECURITY DEFINER functions, Edge Functions and data protection (findings S-01 to S-25);
- the client side, supply chain, deployment and PCI DSS scope (findings C-01 to C-19).

This document merges the two, removes duplicates, maps every finding to the standards and sets out a remediation roadmap. The design for the fixes is spec 38 (`docs/superpowers/specs/2026-12-29-security-hardening-design.md`).

**What this is not.** It is an assessment of the code and configuration against the standards named below. It is **not** a certification, a PCI DSS Report on Compliance or a completed Self-Assessment Questionnaire, and it is **not** a penetration test. No finding was exploited. Where a status says "compliant" it means "no gap was found in what was examined", not "attested".

---

## 1. Executive summary

**Overall posture.** The foundations are better than the findings count suggests:
- RLS is on for all 270 public tables;
- personas come from claims that only the service role can write;
- every SECURITY DEFINER function pins `search_path`, and there is no injectable dynamic SQL;
- personal data is masked by role (spec 25);
- integration secrets are in Vault, and the financing webhook is signed and replay-protected;
- the React app has no XSS sinks, and card data is never stored, logged or sent to the backend.

The weaknesses are concentrated in one place: **the server still trusts the client on money and on status**. A shopper can:
- mark their own payment as succeeded, at an amount they chose;
- write their own wallet balance;
- insert a refund that debits a seller;
- price their own order.

On top of that:
- about twenty operator functions run for anyone, signed in or not;
- operator roles are enforced only in the UI;
- MFA is cosmetic;
- the demo credentials for every persona, the operator administrator included, ship in every build.

None of this matters while the project holds only demo data. **All of it must be fixed before real money or real users touch the system.**

**Counts after de-duplication.** The two audits held 44 findings: 25 server and 19 client. Eight of them were merged into others, and one (S-25, a negative result) moved to "Controls in place". That leaves **35 findings**.

| Severity | Count | IDs |
|---|---|---|
| Critical | 3 | SEC-01 to SEC-03 |
| High | 10 | SEC-04 to SEC-13 |
| Medium | 9 | SEC-14 to SEC-22 |
| Low | 10 | SEC-23 to SEC-32 |
| Info | 3 | SEC-33 to SEC-35 |

**The five things to fix first**
1. **SEC-01.** Payments are settled by the payer's browser, at an amount the browser chose. Payment outcomes must be decided only on the server, from a signed gateway webhook.
2. **SEC-02.** A shopper can write their own wallet balance and ledger. Wallets must be written only by locked, atomic definer functions.
3. **SEC-03.** About twenty SECURITY DEFINER operator functions have no caller check and are executable by **anon**. They cover messaging secrets, fulfilment, MSISDN allocation, stock, disputes and deleting auth users.
4. **SEC-04.** The SSO stand-in returns a stored plaintext account password to anon, in exchange for a secret that is seeded in a public migration.
5. **SEC-05.** A shopper can insert a refund in any state and for any amount, and it debits a seller's settlement.

**PCI DSS conclusion**
- **Today.** The marketplace stores, processes and transmits no cardholder data. The PAN and CVV never leave the browser, and only the last four digits are kept. Strictly, there is no cardholder data environment.
- **The design is not SAQ A eligible, however.** Card fields are rendered by the marketplace's own page and held in its JavaScript state. Wired to a real PSP as built, the marketplace would be **SAQ A-EP**. If card data were relayed through Supabase, it would be **SAQ D**.
- **The intended model**, where the gateway stores the cards, reaches **SAQ A** once five things are true:
  - all card entry moves to the PSP's hosted fields or a redirect;
  - only PSP tokens are kept;
  - outcomes arrive by signed webhook;
  - the payment page's scripts and headers are controlled;
  - the PSP's AOC and a responsibility matrix are on file.

  Admin MFA and the removal of demo credentials also have to be in place. Section 6 sets out the gap table.

---

## 2. Scope and method

### 2.1 What was examined

- **Server side** (on `main`, 353 migrations, all applied to the shared demo project):
  - every `create function` was parsed: 654 functions, 515 of them SECURITY DEFINER, keeping the latest body of each;
  - every grant and revoke was replayed in file order, to get each function's effective EXECUTE for `anon` and `authenticated`;
  - every `create policy` and `drop policy` was replayed, including the dynamic drop-all (`20260729130200`) and the `format()` loops (`20260729130300`);
  - the Edge Functions `financing-webhook`, `financing-dispatch` and `_shared/financing`.
- **Client side** (`main` at `1ff17e9`):
  - all of `src/`, searched for sinks, storage, logging, URLs and uploads;
  - the payment components, read in full;
  - `vite.config.ts`, `index.html`, `package.json` and the lockfile, `npm audit` and `npm ls`;
  - `.gitignore`, `.env.example`, the CI workflow, `.claude/settings.json`, the scripts;
  - the Edge Function imports and CORS;
  - git history across all refs (1,196 commits), for secrets.
- **PCI DSS v4.0.1 scope** for checkout, wallet top-up, EMI, saved cards, BNPL, net banking and device financing.

### 2.2 Live probes (read-only)

- The probes used supabase-js `select` only, signed in as **anon** and as the **four demo personas**:
  - the shopper (Priya);
  - the seller (Rajesh, PTR-1004);
  - the business buyer (Vikram, ENT-2007);
  - the operator (Anika).
- No RPC was called, nothing was written, and no Supabase MCP tool was used.
- The probes recorded row counts and column access per persona (section 2.5 of the server report). They confirmed that the masking layer holds, and they found the unmasked tables in SEC-16.
- Every finding that needs a write or an RPC to exploit (SEC-01 to SEC-12) comes from static analysis of the latest definitions. None was exploited.

### 2.3 Spec 34 (merged today)

- Spec 34, the TM Forum Open APIs (TMF620 catalogue, TMF648 quotes, TMF668 partnership), merged to `main` today at `8c2f505`. Its migration `20261222100000` was applied and verified on 2026-12-29; its Edge Functions are not yet deployed.
- Both audits ran on `main` **before** that merge, so neither covers spec 34's migration or its Edge Functions (`tmf-api`, `tmf-hub-dispatch`).
- **Spec 34 had its own security review, over three rounds:** a review, then two fix rounds. They covered:
  - anon grants (C1);
  - the integration identity (C2), and credential ownership (C3);
  - I1–I7;
  - in fix round 2:
    - only a login that the admin API marked for the application is bound or trusted (N1);
    - Rotate acts only on active keys (N2);
    - callback hosts are normalised before the SQL check (N3);
    - Vault leftovers are kept and retried (N4).
- **Open from that review:**
  - DNS rebinding between the send-time check and the fetch is not pinned;
  - deferred minors N5–N7 and M5–M10 (backlog.md).
- **This assessment spot-checked how spec 34 interacts with the findings:**
  - It makes `api_applications.partner_id` nullable. It moves `rotate_credential` to `tmf_may_manage_application()`, which closes the server auditor's side note on credential ownership.
  - It revokes `select` on `api_applications` from anon.
  - It adds `supabase/config.toml` with `verify_jwt` per TMF function, which partly answers SEC-20.
  - `_shared/tmf-deno/db.ts` imports `npm:postgres@3.4.4`. That version is pinned, but there is no `deno.lock`, so SEC-20 applies to it too.
  - Its 31 definer functions must be included in the SEC-03 sweep.

### 2.4 What was not examined

- **SECURITY DEFINER functions with internal checks:** fewer than half of the ~170 authenticated-callable ones were read in full. Triage used a body grep, so "checked" is not proof that every branch is correct (for example, scope logic in reports, enterprise approvals).
- **Settings outside the repository:**
  - Supabase Auth settings: password policy, confirmation, JWT expiry, refresh-token rotation, leaked-password protection, rate limits;
  - Storage bucket settings beyond those in migrations;
  - pg_cron ownership;
  - database logging (pgaudit, `log_statement`);
  - GitHub branch protection.
- **Unmerged branches:** spec 35 (reseller) and spec 37 (omnichannel delivery).
- **Runtime testing:** no live HTTP headers (no deployment exists), and no runtime testing in a browser. Whether `javascript:` URLs execute in `target=_blank` anchors was not tested.
- **Organisational controls:** policies, training, incident response, vendor management, physical security, HR.

### 2.5 Severity

Severity uses CVSS 3.1-style reasoning, adjusted for business impact:
- AV:N throughout;
- PR:N for anon;
- PR:L for any user, because sign-up is open and auto-confirming.

It reflects the risk **if the system shipped to production as built**. Several features are labelled simulations in the demo, and each finding says so where it applies. Where the two audits rated a merged finding differently, the higher rating is kept and the reason is given.

---

## 3. De-duplicated findings

**Standards abbreviations**
- **OWASP:** OWASP Top 10 2021 (A01–A10).
- **API:** OWASP API Security Top 10 2023 (API1–API10).
- **ASVS:** ASVS 4.0.3.
- **NIST:** NIST SP 800-53 r5.
- **SSDF:** NIST SP 800-218.
- **CIS PG:** CIS PostgreSQL Benchmark.
- **PCI:** PCI DSS v4.0.1.
- **GDPR/DPDP:** EU GDPR and India's Digital Personal Data Protection Act 2023.

**Merges made**

| New ID | Merged from | Why |
|---|---|---|
| SEC-01 | S-01, C-01 | The same defect (client-settled payment), seen from both sides |
| SEC-03 | S-03, S-17 | S-17 is the root cause of S-03 (default EXECUTE), and one sweep fixes both |
| SEC-11 | S-14, C-04, C-07 (session part) | MFA and session revocation exist only in the client |
| SEC-12 | C-03, S-24 | Demo and seed credentials |
| SEC-14 | S-10, C-07 (audit part), S-21 | Audit rows and actor names are client-supplied |
| SEC-15 | S-13, C-06 | Unvalidated financier endpoint and URLs |
| SEC-26 | S-22, C-14 | Upload controls |
| (controls) | S-25 | A negative result (no injectable dynamic SQL), so it is not a finding |

### Critical

#### SEC-01: The payer's browser settles its own payment as succeeded, at an amount it chose

- **Severity:** Critical.
  - The CVSS formula gives 6.5 (AV:N/AC:L/PR:L/UI:N/S:U/C:N/I:H/A:N).
  - It is raised to Critical for direct monetary loss: anyone can sign up, and one RPC does it.
- **Component:** `settle_payment_attempt`, the `payment_attempts` insert policy, the payment page.
- **Evidence:**
  - `supabase/migrations/20261220200000_device_financing.sql:3349-3404`:
    - the public wrapper is granted to authenticated and never revoked from anon;
    - it accepts `p_outcome='succeeded'` with a free-text `p_gateway_ref` and `p_instrument`;
    - its only check is ownership;
    - it refuses `succeeded` only for `kind='financing'` (line ~3388);
    - it then calls `settle_payment_attempt_core` (`:3008`), which credits the wallet or places the orders.
  - `20260805080000_paying_for_an_order_goes_through_the_same_door.sql:134` (`owner_start_payment_attempts`) lets the owner insert any `amount`.
  - `src/components/PaymentGateway.tsx:54-73`. `finish('succeeded')` follows an OTP that the page itself displays (`src/lib/gateway.ts:721-725`, `PaymentGateway.tsx:180-190`). The client also invents `gatewayRef` (`:69`).
  - `src/lib/gatewayRepo.ts:94-114` inserts the amount; `:150-172` settles.
  - There is no server-to-server confirmation for card, UPI, net banking, EMI, BNPL, wallet, carrier billing or bank transfer.
- **Impact:**
  - Unlimited wallet credit, up to the ceiling, repeatably.
  - Orders released as paid without payment.
  - Sellers settled for unpaid sales.
  - Loyalty points accrue on fake sales.
  - The ledger stops reconciling with any PSP.
- **Standards:**
  - OWASP A04, A08;
  - API6;
  - ASVS V1.11.3, V4.1.1, V11.1.2–V11.1.5, V13.1.3;
  - NIST SI-10, AC-3, SC-23, SA-8;
  - SSDF PW.1.1;
  - PCI 6.2.4, 10.2.1. It also breaks the trust model that SAQ A and A-EP assume.
- **Fix:**
  - Only a server path may record `succeeded`: a signed PSP webhook in an Edge Function (the `financing-webhook` pattern), or the labelled in-database sandbox.
  - The browser may report `cancelled` only.
  - Create attempts through a definer function that computes the amount on the server. Drop the client insert policy.
  - Revoke the wrapper from anon at once. (Spec 38 part 2.)
- **Sources:** S-01, C-01.

#### SEC-02: A shopper can write their own wallet balance and ledger

- **Severity:** Critical. The user creates stored value directly (AV:N/AC:L/PR:L/I:H).
- **Component:** `wallets`, `wallet_ledger`, `src/lib/walletRepo.ts`.
- **Evidence:**
  - `20260731150000_wallets.sql:295` (`owner_update_wallet`, update of the owner's own row) and `:307` (`owner_insert_wallet_ledger`). Neither is dropped by any later migration, including the dynamic drops.
  - There is no column grant on `cash` or `promo`.
  - `20260805050000:48` says that the hole "closes", but the policy was never dropped.
  - `src/lib/walletRepo.ts:246-253` spends by inserting ledger rows, then sets `cash` and `promo` to values the client computed. This is non-atomic and races across tabs.
- **Impact:**
  - The balance can be set to any value and spent at checkout.
  - The ledger can be forged to agree with it.
- **Standards:**
  - OWASP A01, A04;
  - API3;
  - ASVS V4.2.1, V11.1.4;
  - NIST AC-3, AC-6, SI-7;
  - CIS PG 4 (least privilege on objects).
- **Fix:**
  - Drop both policies, and revoke insert, update and delete on both tables from clients.
  - Add `spend_from_wallet` and siblings as definer functions that `select … for update`, check the balance and write the ledger and the balance in one transaction. (Spec 38 part 3.)
- **Sources:** S-02.

#### SEC-03: SECURITY DEFINER operator functions with no caller check, executable by anon, and EXECUTE by default

- **Severity:** Critical. About 9.3 (AV:N/AC:L/PR:N/UI:N/S:C/C:L/I:H/A:L): no account is needed.
- **Component:** about 20 definer functions; the default privileges of the `public` schema.
- **Evidence:** each of these functions has no `current_persona()`, uid or helper check. Each was only ever granted to authenticated and never revoked from `public` or `anon`, so Supabase's default privileges keep anon EXECUTE (`20260803000000:309-327` explains the mechanism).

  | Function | Latest definition |
  |---|---|
  | `set_channel_secret`, `test_channel` | `20260807110000…:409`, `20260807120000` |
  | `com_state`, `com_send`, `com_poll`, `push_to_com` | `20260807500000…:83`, `20261113600000`, `20260807510000`, `20260807480000` |
  | `com_context`, `com_payload` (these return the **MSISDN**) | `20260807480000…:312` |
  | `assign_number`, `claim_number`, `hold_number`, `release_number` | `20260807290000…:392,476`, `20260807200000`, `20260807170000` |
  | `receive_units`, `despatch_units` | `20260807150000`, `20260807140000` |
  | `open_dispute` | `20260808310000` |
  | `raise_partner_charges`, `roll_renewals` | `20260810100000`, `20260810240000` |
  | `publish_due_listings`, `expire_stale_payments` | `20260805030000`, `20261220200000:3411` |
  | `sweep_test_shoppers` (deletes `auth.users`) | `20260808400000…:40` |

  - **The wider pattern:**
    - 172 definer functions are executable by anon;
    - 34 were revoked from `public` only;
    - `alter default privileges` is never changed, so each new migration repeats the exposure;
    - pure-read helpers open to anon include `email_is_registered`, `contract_in_force` and `loyalty_points_for`.
- **Impact:**
  - An unauthenticated attacker can:
    - overwrite messaging credentials;
    - mark network orders provisioned or delivered;
    - allocate or release numbers against any user;
    - mint or despatch stock;
    - open disputes;
    - write partner charges;
    - run batch jobs, including one that deletes unpaid orders;
    - trigger auth-user deletion;
    - read MSISDNs.
- **Standards:**
  - OWASP A01;
  - API5;
  - ASVS V4.1.3, V4.2.1, V13.1;
  - NIST AC-3, AC-6(10), CM-7;
  - SSDF PW.9;
  - CIS PG 4 (least privilege, restrict SECURITY DEFINER).
- **Fix:**
  - Revoke EXECUTE from `public` and `anon` on every definer function not on an allow-list. Change the default privileges.
  - Add a persona or capability check as the first statement of each unguarded operator function.
  - Add a self-check that lists any function still executable by anon. (Spec 38 part 1.)
- **Sources:** S-03, S-17.

### High

#### SEC-04: The SSO stand-in hands a stored plaintext account password to anon

- **Severity:** High.
  - The CVSS formula gives about 9.1 (AV:N/AC:L/PR:N/C:H/I:H).
  - It is held at High because the feature is a labelled simulation, but it is deployed and its secret is seeded.
- **Component:** `telco_identities`, `identity_links`, `sso_signin`, `sso_begin`, `sso_provision`.
- **Evidence:** in `20260806190000_a_customer_the_telco_already_knows_does_not_fill_the_form_again.sql`:
  - `telco_identities.id_secret` is plaintext, seeded `'telco1234'` for every subject (`:155-175`);
  - `identity_links.mk_secret` holds the account's Supabase password in plaintext (`:105`);
  - `sso_signin` (`:449`) is granted to anon and returns `(email, mk_secret)`;
  - the comparison is not constant-time, and there is no attempt limit;
  - `sso_begin` returns the name, address, MSISDN and KYC level to anon;
  - the `read_own_link` policy exposes `mk_secret` on the table.
- **Impact:**
  - Anyone who knows a subject id (they are in the repository) can sign in as any SSO-provisioned customer.
  - `id_secret` can be brute-forced online.
- **Standards:**
  - OWASP A02, A07;
  - API2;
  - ASVS V2.2.1, V2.4.1, V6.2;
  - NIST IA-2, IA-5(1), AC-7;
  - GDPR Art 32.
- **Fix:**
  - Use a server-side token exchange: an Edge Function verifies a bcrypt-hashed secret under a rate limit and returns a one-time magic-link token hash.
  - Store and return no password, and drop `mk_secret`.
  - Make `sso_begin` service-only. (Spec 38 part 7.)
- **Sources:** S-11.

#### SEC-05: A shopper can insert a refund in any state, for any amount, against any seller

- **Severity:** High. About 7.7 (AV:N/AC:L/PR:L/S:C/I:H).
- **Component:** `refunds`, `apply_refund_to_settlement`.
- **Evidence:**
  - `20260731190000_refunds.sql:417` (`customer_raise_refund`) checks only `user_id = auth.uid()`. It checks neither the state, the amount, the decider, the partner nor order ownership.
  - `guard_refund` runs only on BEFORE UPDATE.
  - On insert, `zz_settle_refund` calls `apply_refund_to_settlement` (`20261216100000:926`). That writes a negative settlement line with `v_want = amount` and no cap, then posts it to the GL.
- **Impact:**
  - Forged approved refunds debit a seller's payout and the ledger.
  - If a refund in the `refunded` state is ever paid out, this is direct theft.
- **Standards:**
  - OWASP A01, A04;
  - API1, API3;
  - ASVS V4.2.1, V5.1.3;
  - NIST AC-3, SI-10.
- **Fix:**
  - Add a definer `request_refund(order_item, reason)` that forces `requested`, takes the amount from the line, and caps it at paid minus already refunded.
  - Drop the insert policy, and cap `v_want` in `apply_refund_to_settlement`. (Spec 38 part 3.)
- **Sources:** S-04.

#### SEC-06: The client sets order prices and totals

- **Severity:** High (6.5). It is a pricing bypass that remains even after SEC-01 is fixed.
- **Component:** `orders`, `order_items`, `src/components/Checkout.tsx`.
- **Evidence:**
  - `owner_insert_orders` and `owner_insert_order_items` (`20261127100000:88,98`) check ownership and status only.
  - `total`, `subtotal`, `tax` and `price` come from `Checkout.tsx:179, 278-326`.
  - No trigger reprices against `product_prices` or `account_prices`. Only `guard_bundle_order_line` checks bundle lines.
- **Impact:**
  - A shopper buys at any price they choose.
  - Commission, tax and loyalty are all computed from the forged figures.
- **Standards:**
  - OWASP A04;
  - API6;
  - ASVS V11.1.3;
  - NIST SI-10;
  - PCI 6.2.4.
- **Fix:** add repricing triggers that set the line price and recompute the order totals from the catalogue, account prices, accepted quotes, promotions and tax. The amount to pay comes from those totals. (Spec 38 part 2.)
- **Sources:** S-05.

#### SEC-07: Consumer tables keep blanket owner UPDATE and DELETE policies

- **Severity:** High (6.5).
- **Component:**
  - `subscriptions`, `consumer_profile`, `consumer_bills`;
  - `consumer_household`, `consumer_payment_methods`, `consumer_notifications`, `cart_items`.
- **Evidence:**
  - The `20260729130300:93-121` loop created `owner_update_%` and `owner_delete_%`. Later migrations removed them only for orders, order items and loyalty.
  - `guard_subscription_change` (`20260804160000:87`) pins fields for persona `enterprise` only. A consumer can edit `unit_price`, `monthly`, `status`, `renews` and `currency`.
  - `consumer_bills` has no guard, so `status='paid'` and `total` are writable.
  - On `consumer_profile`, these are writable:
    - `market` and `currency`, which set the tax regime and the price book;
    - `identity_source`, `verified_by` and `verified_at`, which are KYC provenance;
    - `mfa_enabled` and `active_sessions`.
- **Impact:**
  - A shopper can avoid charges, switch tax markets, misstate KYC and fake MFA.
- **Standards:**
  - OWASP A01, A04;
  - API3;
  - ASVS V4.2.1;
  - NIST AC-3;
  - DPDP s8(3).
- **Fix:**
  - Drop the blanket policies.
  - Grant UPDATE on self-service columns only, and move status and money changes into definer functions. (Spec 38 part 4.)
- **Sources:** S-08.

#### SEC-08: A business buyer can mark its own invoices paid

- **Severity:** High (6.5). It bypasses accounting integrity.
- **Component:** `enterprise_invoices`, `collect_on_invoice_paid`.
- **Evidence:**
  - `20260801000000_enterprise_account.sql:670` (`account_settle_enterprise_invoices`) allows `status` to change from open, overdue or disputed to `paid`, with no payment check.
  - The AFTER UPDATE trigger `collect_on_invoice_paid` (`20261220100000:662`) then posts the collection to the GL and to settlement.
- **Impact:**
  - Invoices are cleared without payment, so dunning and credit holds are bypassed.
  - Seller collections post against cash that never arrived.
- **Standards:**
  - OWASP A01;
  - API3, API5;
  - ASVS V4.2.1;
  - NIST AC-3, AU-10.
- **Fix:**
  - The client may set `disputed` only, through `dispute_from_invoice`.
  - `paid` is set only by a payment-confirmation function (service role or an operator with `billing` full). (Spec 38 part 3.)
- **Sources:** S-06.

#### SEC-09: A seller can edit its own `partners` row, including commission plan, tier and status

- **Severity:** High (6.5). A seller can lower its own commission.
- **Component:** `partners`.
- **Evidence:**
  - `20260729130300_scoped_rls_personas.sql:166` (`partner_update_partners`) has no column grant and no guard.
  - `z_audit_partner_plan_change` (`20261213100000:1265`) audits a change but does not refuse it.
  - The exposed columns are `plan_id`, `tier`, `tier_id`, `status`, `rating`, `market` and `requirement_version_id`.
- **Impact:** a seller can choose a cheaper plan, raise its tier or rating, and lift its own suspension.
- **Standards:**
  - OWASP A01;
  - API3;
  - ASVS V4.2.1;
  - NIST AC-3, AC-6.
- **Fix:** revoke UPDATE on the table, and grant UPDATE only on the self-service columns. (Spec 38 part 4.)
- **Sources:** S-07.

#### SEC-10: Operator role capabilities are not enforced on the server

- **Severity:** High (6.6, PR:H). It is an insider risk, and it contradicts what the roles promise.
- **Component:** about 154 operator write policies, `financing_is_operator()`, `tax_authority_writer()`.
- **Evidence:**
  - 217 policies test `current_persona()='operator'`, and 154 of them grant write. 0 of them consult `operator_roles.capabilities`.
  - `operator_can()` (`20261215100000:284`) is used only for PII, role and user writes, and bank-change confirmation.
  - `financing_is_operator()` (`20261220200000:743`) and `tax_authority_writer()` (`20261214300000:114`) accept any operator.
- **Impact:** a "Read-Only Analyst" can, through PostgREST:
  - edit products, prices, commission plans, wallets and refunds;
  - change financing and tax connections;
  - run settlement.
- **Standards:**
  - OWASP A01;
  - API5;
  - ASVS V4.1.3, V4.1.5;
  - NIST AC-5, AC-6, AC-6(1);
  - PCI 7.2.1–7.2.2;
  - CIS PG 4.
- **Fix:** add `has_capability(cap, level)` to the operator write paths, at least for finance, money, credentials and user administration, with a role-by-table test. (Spec 38 part 5.)
- **Sources:** S-09.

#### SEC-11: MFA and "sign out everywhere" exist only in the client

- **Severity:** High.
  - The server audit rated it Medium; the client audit rated it High.
  - High is kept because operator administrators have no second factor at all, and the UI tells users they are protected.
- **Component:** `MfaModal`, `SessionsModal`, `consumer_profile.mfa_enabled` and `active_sessions`, `authRepo.ts`.
- **Evidence:**
  - `src/components/AccountView.tsx:596-622` accepts any six characters, then writes `mfa_enabled = true` from the browser.
  - There is no `supabase.auth.mfa.*` call in `src/`, and no migration reads `aal`.
  - `AccountView.tsx:781-800` "signs out all devices" by setting `active_sessions = 0`. `authRepo.ts:57-58` uses `scope:'local'`.
  - The enterprise `mfa` and `mfa_required` fields are display-only (`EnterpriseProfile.tsx:232-238`, `EnterpriseTeam.tsx:206,493`), and so are the partner and operator MFA flags.
- **Impact:**
  - Every account, the operator administrator included, falls to a password alone.
  - Stolen sessions stay valid after "sign out everywhere".
  - The security UI is misleading.
- **Standards:**
  - OWASP A07;
  - API2;
  - ASVS V2.7, V2.8.1–V2.8.7, V3.3.1, V3.3.3, V3.3.4, V4.3.1;
  - NIST IA-2(1), IA-2(2), AC-12;
  - PCI 8.4.1–8.4.3, 8.5.1, 8.2.8.
- **Fix:**
  - Use Supabase TOTP MFA, required for operators, with AAL2 checked on the server.
  - Make the flags read-only and derived from the real factors.
  - Use `signOut({ scope: 'global' })`. (Spec 38 part 7 and part 9.)
- **Sources:** S-14, C-04, C-07 (session part).

#### SEC-12: Demo credentials for every persona ship in the production bundle

- **Severity:** High. Pointed at a production project with these users, anyone could sign in as the operator administrator from the public header.
- **Component:** `LoginScreen.tsx`, `PublicShell.tsx`, `scripts/seed-auth-users.mjs`, migrations.
- **Evidence:**
  - `src/components/LoginScreen.tsx:71-75` (`DEMO_CREDENTIALS`, a module-level constant) and `:302`.
  - The persona cards are reachable from `src/components/public/PublicShell.tsx:132` via `App.tsx:441`.
  - `scripts/seed-auth-users.mjs:28-31` creates the accounts with `email_confirm: true`.
  - CONTEXT.md publishes the demo passwords, and `telco1234` is in a migration.
- **Impact:** takeover of the operator console, and of the seller and business accounts.
- **Standards:**
  - OWASP A05, A07;
  - ASVS V2.10.4, V14.3;
  - NIST IA-5;
  - PCI 2.2.2, 8.3.5, 8.3.6;
  - CIS SSC 1.x.
- **Fix:**
  - Put the demo logins behind `VITE_DEMO_LOGINS`, off by default in production builds, so the constant is tree-shaken out.
  - Add a CI check on the production bundle.
  - Never seed these users in a production project. (Spec 38 part 9.)
- **Sources:** C-03, S-24.

#### SEC-13: Card data and bank credentials are typed into first-party fields

- **Severity:** High.
  - In the demo nothing leaves the browser.
  - As built for production, the design disqualifies SAQ A, and any script injection could skim the PAN and CVV.
- **Component:** `PaymentGateway.tsx`, `gateway.ts`, the "Add a payment method" form, `consumer_payment_methods`.
- **Evidence:**
  - `src/lib/gateway.ts:397-407` (card) and `:436-445` (EMI) ask for the number, expiry and CVV.
  - `PaymentGateway.tsx:41-43, 128-141` keeps them in React state, in the same SPA document.
  - `gateway.ts:776-792` asks for the net-banking customer ID and password on the merchant page.
  - `AccountView.tsx:701-711, 751` takes a free-text card number and stores only `'•••• ' + last4`, with no token.
  - **Verified negatives:** no PAN or CVV is sent to Supabase (`gateway.ts:569-585`), and none is stored or logged.
- **Impact:**
  - SAQ A-EP or SAQ D scope.
  - Skimming exposure through any XSS or compromised dependency.
  - Bank-credential capture is a phishing pattern.
  - Saved cards can never actually be charged.
- **Standards:**
  - OWASP A02, A04;
  - ASVS V8.2, V8.3.1;
  - NIST SC-28;
  - PCI 3.3.1, 3.4.1, 4.2.1, 6.4.3, 11.6.1, and the SAQ A eligibility criteria.
- **Fix:**
  - A card-entry interface whose live implementation is the PSP's hosted fields or a redirect.
  - The simulated form appears only in sandbox mode, clearly labelled.
  - Saved cards are stored only as PSP tokens.
  - Net banking goes by bank redirect. (Spec 38 parts 2 and 9.)
- **Sources:** C-02.

### Medium

#### SEC-14: Audit rows are written by the client, and the hash chain is never computed

- **Severity:** Medium (4.3).
- **Component:** `operator_audit_log`, `consumer_audit_log`, 18 client call sites, `run_settlements`.
- **Evidence:**
  - `20260729130300:150` (`staff_insert_operator_audit_log`) and `:146` (`owner_insert_consumer_audit_log`). Every column is client-supplied: `actor`, `role`, `action`, `outcome`, `hash` and `prev_hash`.
  - There is no BEFORE INSERT trigger, and 0 of the 20 server writers compute the hash. Live rows show `prev_hash: null`.
  - There are 18 `*_audit_log').insert(` call sites in `src/`, for example `AccountView.tsx:606-613, 792-797`.
  - `run_settlements(p_as_of, p_actor, …)` takes the actor as a parameter.
  - **In its favour:** there is no UPDATE or DELETE path for any client role.
- **Impact:**
  - Entries can be forged, including in another operator's name.
  - A user can omit entries about themselves.
  - Genuine entries cannot be proven untampered.
- **Standards:**
  - OWASP A08, A09;
  - ASVS V7.1.3, V7.3.3, V7.3.4;
  - NIST AU-3, AU-9, AU-10;
  - PCI 10.2.1.x, 10.2.2, 10.3.2;
  - CIS PG 3.
- **Fix:**
  - Revoke client INSERT.
  - A BEFORE INSERT trigger stamps the actor and time and computes `hash = sha256(prev_hash || row)` under an advisory lock.
  - Client events go through `log_event()`, which stamps the actor.
  - Derive `p_actor` on the server. (Spec 38 part 6.)
- **Sources:** S-10, C-07 (audit part), S-21.

#### SEC-15: Unvalidated financier endpoint, `redirect_url` and `manage_url`

- **Severity:** Medium.
  - The endpoint scores 4.4 (AV:N/AC:H/PR:H/C:H).
  - The URLs score 4.7 (UI:R, open redirect or phishing from inside checkout).
- **Component:** `save_financing_connection`, `_shared/financing/adapter.ts`, `FinancingGateway.tsx`, `FinancingPlans.tsx`.
- **Evidence:**
  - `save_financing_connection` (`20261220200000`) stores `p->>'endpoint'` unchecked. `financing-dispatch` POSTs there with the Vault secret as a bearer token (`adapter.ts:118-127`).
  - `adapter.ts:138` takes `redirect_url` and stores it (`device_financing.sql:2383, 2399`), and `FinancingGateway.tsx:162` renders it.
  - `manage_url` comes from webhook events (`device_financing.sql:1701`) and is rendered at `FinancingPlans.tsx:136, 151`.
  - Lower trust: `KbAssets.tsx:54` and `OperatorClearance.tsx:278`.
- **Impact:**
  - Any operator (see SEC-10) can exfiltrate a financier secret by pointing a connection at their own host. This is SSRF from the Edge runtime.
  - A compromised financier can send shoppers to a look-alike site.
- **Standards:**
  - OWASP A01, A03, A10;
  - API7, API10;
  - ASVS V5.1.5, V5.2.6, V12.6.1;
  - NIST SC-7, SI-10;
  - PCI 6.2.4.
- **Fix:**
  - Require `https:`, no private hosts, and the provider's allow-listed hosts, in the database and in the adapter.
  - Add a `safeExternalUrl()` helper at every dynamic `href`. (Spec 38 parts 8 and 9.)
- **Sources:** S-13, C-06.

#### SEC-16: Personal data outside the masking layer

- **Severity:** Medium (4.3).
- **Component:** `refunds`, `stock_unit`, `notification_log`, `loyalty_ledger`.
- **Evidence:** the live probe shows that the seller reads all of these unmasked:
  - `refunds.customer`, `detail` and `evidence`;
  - `stock_unit.customer`;
  - `notification_log.recipient`, `destination` and `body`;
  - `loyalty_ledger` rows.

  `com_context` exposes the MSISDN (SEC-03).
- **Impact:** sellers see buyer names and contact details beyond what fulfilment needs.
- **Standards:**
  - GDPR Art 5(1)(c), 25, 32;
  - DPDP s8(4), s8(5);
  - ASVS V8.3.4;
  - NIST AC-3, SC-28.
- **Fix:**
  - Tag the columns in `pii_columns` and rebuild the protected views.
  - Move the reads to those views, and add a CI check for untagged personal-looking columns. (Spec 38 part 8.)
- **Sources:** S-15.

#### SEC-17: No retention or erasure mechanism for personal data

- **Severity:** Medium. It is a compliance gap, not an exploit.
- **Component:** `notification_log`, `pii_access_log`, `api_call_log`, `telco_identities`, `consumer_data_requests`.
- **Evidence:**
  - The only purge is `purge_usage_record`.
  - `consumer_data_requests` exists, with 0 rows, but there is no erasure function and no retention job among the fifteen nightly jobs.
- **Impact:** personal data is kept indefinitely, and erasure requests cannot be carried out.
- **Standards:**
  - GDPR Art 5(1)(e), 17;
  - DPDP s8(7), s12;
  - NIST SI-12;
  - ASVS V8.3.8.
- **Fix:**
  - Add a retention schedule table and a nightly `retention` job.
  - Add `erase_customer()`, which anonymises the person but keeps financial records for their statutory period. (Spec 38 part 8.)
- **Sources:** S-16.

#### SEC-18: No hosting configuration, CSP or security headers

- **Severity:** Medium.
- **Component:** deployment.
- **Evidence:**
  - There is no `_headers`, `netlify.toml`, `vercel.json`, nginx config or Dockerfile.
  - `index.html` has no CSP, no referrer policy and no frame protection, and it loads Google Fonts (`:28-30`).
  - **In its favour:** no source maps are built.
- **Impact:**
  - The checkout and wallet top-up can be clickjacked.
  - Nothing contains an injected script, and the session token is in localStorage (SEC-27).
  - There is no evidence for PCI 6.4.3 or 11.6.1.
- **Standards:**
  - OWASP A05;
  - API8;
  - ASVS V14.4.1–V14.4.7, V14.5;
  - NIST CM-2, CM-6, SC-18;
  - PCI 4.2.1, 6.4.3, 11.6.1.
- **Fix:**
  - A committed hosting config with CSP (including `frame-ancestors 'none'`), HSTS, `nosniff`, a referrer policy, a permissions policy and COOP.
  - Self-hosted fonts, and CSP reporting. (Spec 38 part 9.)
- **Sources:** C-05.

#### SEC-19: Vulnerable dev toolchain, with the dev server on every interface

- **Severity:** Medium. It is dev-only, but the dev server listens on every interface.
- **Component:** vite 5.4.21, vitest 2.1.9, tinypool, esbuild 0.21.5, jsdom, sharp, ws, nanoid; `vite.config.ts`.
- **Evidence:**
  - `npm audit` reports 15 issues: 3 critical, 7 high and 5 moderate. 13 of them are dev-only.
  - `vite.config.ts:6-9` sets `server.host: true`.
- **Impact:** a malicious page or a host on the same network can read source code and `.env` from a running dev server, and there is a theoretical RCE path through the test tooling.
- **Standards:**
  - OWASP A06;
  - SSDF PW.4.4, RV.1.1;
  - NIST SI-2, RA-5;
  - CIS SSC 3;
  - PCI 6.3.3.
- **Fix:**
  - Upgrade vite, vitest, jsdom and sharp.
  - Set `server.host: false` by default. (Spec 38 part 9.)
- **Sources:** C-08.

#### SEC-20: Edge Function imports have no lockfile or integrity check

- **Severity:** Medium. These functions run with the service-role key and the financier secrets.
- **Component:** `financing-dispatch`, `financing-webhook`, and the spec 34 `tmf-*` functions.
- **Evidence:**
  - `financing-dispatch/index.ts:10` and `financing-webhook/index.ts:9` import `https://esm.sh/@supabase/supabase-js@2.45.4`, with unpinned transitive imports.
  - Spec 34's `_shared/tmf-deno/db.ts:8` imports `npm:postgres@3.4.4`.
  - There is no `deno.json` or `deno.lock`.
  - `supabase/config.toml` now exists (spec 34), but it declares only the TMF functions.
- **Impact:** a CDN-side or transitive change would run with full database rights.
- **Standards:**
  - OWASP A06, A08;
  - SSDF PW.4.1, PS.2;
  - NIST SR-3, SR-4, SA-12;
  - CIS SSC 3.1–3.2.
- **Fix:**
  - Use `npm:` or `jsr:` specifiers with a committed `deno.json` and `deno.lock`, deployed frozen.
  - Declare `verify_jwt` for every function. (Spec 38 part 9.)
- **Sources:** C-09.

#### SEC-21: CI has no dependency gate, SAST, secret scan or SBOM

- **Severity:** Medium.
- **Component:** `.github/workflows/ci.yml`.
- **Evidence:**
  - CI runs typecheck, tests and the build only: no `npm audit`, CodeQL, gitleaks, SBOM or Dependabot.
  - Actions are pinned by tag, not by SHA, and there is no `permissions:` block.
  - Branch protection is unknown.
- **Impact:** regressions and vulnerable dependencies go unnoticed. The repository is largely agent-maintained, which raises the value of automated gates.
- **Standards:**
  - OWASP A06, A08;
  - SSDF PO.3, PS.1, PS.3.2, PW.7, PW.8, RV.1;
  - NIST SA-11, SA-15, CM-3, SR-4;
  - CIS SSC 1, 2, 3;
  - PCI 6.2.3, 6.2.4, 6.3.2.
- **Fix:**
  - Add `npm audit --omit=dev --audit-level=high` (blocking), gitleaks, a CycloneDX SBOM and Dependabot.
  - Pin actions by SHA and set `permissions: contents: read`. (Spec 38 part 9. CodeQL is in Phase 2.)
- **Sources:** C-10.

#### SEC-22: A seller can lift its own API application suspension

- **Severity:** Medium (4.3).
- **Component:** `api_applications`.
- **Evidence:** `20260806350000:171` (`partner_own_applications`, `for all`, `partner_id = current_partner_id()`) has no column restriction, so a seller can set `status='active'` and `suspended_why=null`. Spec 34 does not change this policy.
- **Impact:** a seller can undo an operator's suspension of a misbehaving integration.
- **Standards:**
  - OWASP A01;
  - API3;
  - ASVS V4.2.1;
  - NIST AC-3.
- **Fix:** grant UPDATE only on the name, description and contact columns, and change the status only in an operator function. (Spec 38 part 4.)
- **Sources:** S-12.

### Low

#### SEC-23: Anonymous user enumeration

- **Evidence:** `email_is_registered` (`20260803030000:147`) is granted to anon.
- **Standards:**
  - OWASP A07;
  - API2;
  - ASVS V2.2.1;
  - NIST AC-7, SI-11.
- **Fix:**
  - Return a uniform answer and add a rate limit.
  - This only helps once sign-up stops answering differently too (SEC-33).
- **Sources:** S-18.

#### SEC-24: A channel gateway secret is stored as unsalted SHA-256, with a 4-character hint

- **Evidence:** `set_channel_secret` stores `digest(p_secret,'sha256')` plus the last 4 characters. It cannot be used outward, and the hint reduces entropy.
- **Standards:**
  - ASVS V2.10.4, V6.4.1;
  - NIST SC-12, SC-28.
- **Fix:**
  - Use Vault, as financing does.
  - Spec 37 phase 1 already moves channel keys to Vault. Spec 38 closes only the anon exposure (part 1).
- **Sources:** S-19.

#### SEC-25: Edge Functions return database error text

- **Evidence:**
  - `financing-webhook/index.ts:41` and `financing-dispatch/index.ts:28` return `error.message`.
  - `safeEqual` exits early on a length mismatch.
- **Standards:**
  - ASVS V7.4.1, V14.3;
  - NIST SI-11.
- **Fix:** return generic errors and log the detail on the server. (Spec 38 part 9.)
- **Sources:** S-20.

#### SEC-26: Uploads are not content-checked or scanned; anon can delete during an open application

- **Evidence:**
  - `storage.application_docs_anon_write` and `_anon_delete` (`20260803020000`).
  - The browser declares the MIME type (`attachmentRepo.ts:54, 113, 251`).
  - The scan state is modelled (`attachments.ts:194-205`), but there is no scanner.
  - `listing-media` (50 MB) and `kb-assets` (100 MB) are public buckets.
  - **In its favour:**
    - buckets have size and MIME limits;
    - there is no SVG or HTML;
    - private buckets use signed URLs.
- **Standards:**
  - OWASP A04;
  - ASVS V12.1.1, V12.2.1, V12.4.1, V12.4.2;
  - NIST SI-3.
- **Fix:**
  - Magic-byte sniffing and malware scanning in an Edge Function, with quarantine until clean.
  - Audited deletes.
  - `Content-Disposition: attachment` for non-images. (Phase 2.)
- **Sources:** S-22, C-14.

#### SEC-27: Session tokens in localStorage, and no idle timeout

- **Evidence:** `src/lib/supabase.ts:10-16` uses the default storage. There is no client idle timeout.
- **Standards:**
  - OWASP A07;
  - ASVS V3.2.3, V3.3.2;
  - PCI 8.2.8.
- **Fix:**
  - The CSP from SEC-18.
  - A 15-minute idle sign-out for operators.
  - Refresh-token rotation and reuse detection in the Auth settings. (Spec 38 part 9.)
- **Sources:** C-11.

#### SEC-28: Vulnerable `react-router-dom` declared but never imported

- **Evidence:** `npm audit --omit=dev` reports 1 high and 1 moderate (GHSA-wrjc-x8rr-h8h6 and three others). `src/types/view.ts:119` confirms the package is never imported.
- **Standards:**
  - OWASP A06;
  - SSDF PW.4;
  - PCI 6.3.2, 6.3.3.
- **Fix:** `npm rm react-router-dom`, which takes the production audit to zero. (Spec 38 part 9.)
- **Sources:** C-12.

#### SEC-29: CSV and formula injection in exports

- **Evidence:**
  - `src/lib/ledger.ts:622-626` (`toCsv`) and `src/lib/enterpriseRepo.ts:572-590` (`invoiceCsv`) do not neutralise `= + - @ \t \r`.
  - Sellers and buyers control some of the exported text.
- **Standards:**
  - OWASP A03;
  - ASVS V5.3 (output encoding);
  - PCI 6.2.4.
- **Fix:** prefix such cells with `'`. (Spec 38 part 9.)
- **Sources:** C-13.

#### SEC-30: UPI IDs and M-Pesa numbers stored unmasked in `payment_attempts.instrument`

- **Evidence:** `src/lib/gateway.ts:576-577`, whereas the other rails use `mask()`.
- **Standards:**
  - GDPR Art 5(1)(c);
  - ASVS V8.3.4.
  - It is not card data, so PCI does not apply.
- **Fix:** mask them on the client, and mask the instrument again in the server path that records it. (Spec 38 parts 2 and 9.)
- **Sources:** C-15.

#### SEC-31: The committed agent hook runs `npm install` with lifecycle scripts

- **Evidence:** `.claude/settings.json` has a SessionStart hook that runs `scripts/install_deps.sh:21`, which does `npm install --no-audit --no-fund || true`.
- **Standards:**
  - SSDF PO.5;
  - NIST CM-7;
  - CIS SSC 2, 3.
- **Fix:** use `npm ci --ignore-scripts`, then rebuild esbuild and sharp. (Spec 38 part 9.)
- **Sources:** C-16.

#### SEC-32: `scripts/dev-proxy.mjs` has a weak path-containment check

- **Evidence:** `:78-79` uses `startsWith(DIST)` with no separator, and `:49-63` relays every request header. It binds to localhost only.
- **Standards:**
  - ASVS V12.3.1;
  - CWE-22.
- **Fix:** use `startsWith(DIST + path.sep)`. (Spec 38 part 9.)
- **Sources:** C-17.

### Info

#### SEC-33: Open, auto-confirming sign-up

- Any e-mail address can get an `authenticated` session (the `20260729130300` header).
- This is mitigated: an unregistered session has no persona and is denied by every persona predicate. That is exactly why SEC-01, SEC-03 and SEC-05 matter more.
- **Fix:** e-mail confirmation and a CAPTCHA in the Auth settings (NIST IA-12, ASVS V2.1). This is a dashboard change.
- **Sources:** S-23.

#### SEC-34: Strings that look like secrets in git history (no live secret)

- The anon JWT appears in built bundles committed before `1a2ca45`. It is public by design.
- Test fixtures on the unmerged `omnichannel-delivery` branch hold a test private key and `sk_live_`-shaped dummies.
- `.env` was never committed.
- **Fix:** a `.gitleaks.toml` allow-list for the fixtures. (Spec 38 part 9.)
- **Sources:** C-18.

#### SEC-35: Legacy static prototype pages in the repository root

- `consumer.html`, `operator.html`, `partner.html` and `enterprise.html` use `innerHTML` with an `esc()` helper.
- They are not in the build, but the dev server serves them.
- **Fix:** move them under `docs/prototype/`. (Spec 38 part 9.)
- **Sources:** C-19.

---

## 4. Standards coverage matrices

**Key**
- **C:** compliant. No gap was found in what was examined.
- **P:** partially compliant.
- **NC:** not compliant.
- **N/A:** not applicable, or outside this assessment (said where so).

### 4.1 OWASP Top 10 (2021)

| Category | Status | Findings / control in place |
|---|---|---|
| A01 Broken Access Control | NC | SEC-02, 03, 05, 07, 08, 09, 10, 22. Control in place: RLS on all 270 tables, persona from claims only. |
| A02 Cryptographic Failures | NC | SEC-04 (plaintext password), SEC-13, SEC-24. Controls in place: bcrypt API secrets, Vault, TLS to Supabase. |
| A03 Injection | P | SEC-15 (URL context), SEC-29 (CSV). Controls in place: no injectable dynamic SQL, no XSS sinks. |
| A04 Insecure Design | NC | SEC-01, 05, 06, 07. |
| A05 Security Misconfiguration | NC | SEC-12, SEC-18. |
| A06 Vulnerable and Outdated Components | NC | SEC-19, 20, 28. Control in place: lockfile with integrity hashes, `npm ci`. |
| A07 Identification and Authentication Failures | NC | SEC-04, 11, 12, 23, 27, 33. Control in place: 12-character minimum, re-authentication on password change. |
| A08 Software and Data Integrity Failures | NC | SEC-01, 14, 20, 21. Control in place: the signed financing webhook. |
| A09 Security Logging and Monitoring Failures | NC | SEC-14. No client error telemetry. Control in place: logs are append-only for clients. |
| A10 SSRF | NC | SEC-15 (the financier endpoint). |

### 4.2 OWASP API Security Top 10 (2023)

| Item | Status | Findings / control in place |
|---|---|---|
| API1 Broken Object Level Authorization | P | SEC-05 (refund against any seller). Elsewhere, row ownership holds under RLS (live probes). |
| API2 Broken Authentication | NC | SEC-04, 11, 23. |
| API3 Broken Object Property Level Authorization | NC | SEC-02, 07, 08, 09, 22. |
| API4 Unrestricted Resource Consumption | P | No rate limit on the SSO secret (SEC-04) or on enumeration (SEC-23). Spec 34 rate-limits the TMF APIs. |
| API5 Broken Function Level Authorization | NC | SEC-03, 08, 10. |
| API6 Unrestricted Access to Sensitive Business Flows | NC | SEC-01, 06. |
| API7 SSRF | NC | SEC-15. Spec 34 normalises and checks callback hosts (DNS rebinding is open). |
| API8 Security Misconfiguration | NC | SEC-18, SEC-03 (default privileges). |
| API9 Improper Inventory Management | P | No SBOM (SEC-21). The API spec files are published for TMF (spec 34). |
| API10 Unsafe Consumption of APIs | P | SEC-15 (financier URLs taken unvalidated). The webhook signature and dedup are in place. |

### 4.3 ASVS 4.0.3 chapters

| Chapter | Status | Findings / control in place |
|---|---|---|
| V1 Architecture | P | SEC-01 (trust boundary on payments). The persona model is sound. |
| V2 Authentication | NC | SEC-04, 11, 12, 23, 33. |
| V3 Session Management | NC | SEC-11 (no global revoke), SEC-27. |
| V4 Access Control | NC | SEC-02, 03, 05, 07, 08, 09, 10, 22. |
| V5 Validation, Sanitization and Encoding | P | SEC-15, 29. No injectable SQL, and no HTML sinks. |
| V6 Stored Cryptography | P | SEC-04, 24. Vault and bcrypt are used elsewhere. |
| V7 Error Handling and Logging | NC | SEC-14, 25. |
| V8 Data Protection | P | SEC-13, 16, 17, 30. Spec 25 masking is in place. |
| V9 Communication | P | Supabase is TLS-only. HSTS is undefined (SEC-18). |
| V10 Malicious Code | P | SEC-20, 31. No backdoors were found, and the lockfile has integrity hashes. |
| V11 Business Logic | NC | SEC-01, 05, 06. |
| V12 Files and Resources | P | SEC-26, 32. Size and MIME limits, no SVG or HTML. |
| V13 API and Web Service | P | SEC-03. The webhook and dispatch are signed and the secret is compared in constant time. |
| V14 Configuration | NC | SEC-12, 18, 19, 21, 28. No source maps are built. |

### 4.4 NIST SP 800-53 r5 families

| Family | Status | Findings / control in place |
|---|---|---|
| AC Access Control | NC | SEC-02, 03, 05, 07–10, 22. AC-12: SEC-11. |
| AT Awareness and Training | N/A | Organisational, not assessed. |
| AU Audit and Accountability | NC | SEC-14. AU-9 is partly met (no client update or delete). |
| CA Assessment, Authorization and Monitoring | P | This assessment. There is no continuous monitoring or penetration test. |
| CM Configuration Management | NC | SEC-03 (CM-7), 18, 21. |
| CP Contingency Planning | N/A | Backups are managed by Supabase. Not assessed. |
| IA Identification and Authentication | NC | SEC-04, 11, 12, 23, 33. |
| IR Incident Response | N/A | Organisational, not assessed. Required by PCI 12.10.1. |
| MA, MP, PE | N/A | Physical and maintenance controls are with the hosting providers. |
| PL, PM, PS | N/A | Organisational, not assessed. |
| PT PII Processing and Transparency | P | SEC-16, 17. Spec 25 masking and the unmask log are in place. |
| RA Risk Assessment | P | `npm audit` was run once (SEC-19). There is no recurring scanning. |
| SA System and Services Acquisition | P | SEC-01 (SA-8), 20, 21. |
| SC System and Communications Protection | P | SEC-13, 15, 18. Vault (SC-12, SC-28) and TLS are in place. |
| SI System and Information Integrity | NC | SEC-01, 05, 06 (SI-10), 17 (SI-12), 19 (SI-2), 26 (SI-3). |
| SR Supply Chain Risk Management | NC | SEC-20, 21. |

### 4.5 NIST SSDF (SP 800-218)

| Group | Status | Findings / control in place |
|---|---|---|
| PO Prepare the Organization | P | SEC-31 (PO.5). The specs and reviews are written down. |
| PS Protect the Software | P | No SBOM (PS.3.2, SEC-21). Edge imports are unpinned (SEC-20). |
| PW Produce Well-Secured Software | P | SEC-01 (PW.1.1), SEC-03 (PW.9 secure defaults). Migration self-checks and 373 test files (PW.8) are in place. |
| RV Respond to Vulnerabilities | NC | There is no dependency gate or Dependabot (SEC-19, 21). |

### 4.6 PCI DSS v4.0.1, requirements 1–12

Status against the target SAQ A model. "N/A" means not applicable under SAQ A.

| Req. | Topic | Status | Findings / control in place |
|---|---|---|---|
| 1 | Network security controls | N/A | No CDE. Hosting and Supabase are managed. |
| 2 | Secure configurations | NC | 2.2.2: demo accounts and passwords (SEC-12). |
| 3 | Protect stored account data | C | No PAN or SAD is stored. Last four only (3.4.1). Saved cards are not tokenised (SEC-13). |
| 4 | Strong cryptography in transit | P | Supabase is TLS-only. Hosting TLS and HSTS are undefined (SEC-18). |
| 5 | Malware protection | N/A | Not in SAQ A. Uploads are unscanned (SEC-26), which is a general hygiene gap. |
| 6 | Secure systems and software | NC | 6.2.4: SEC-01, 15, 29. 6.3.2: SEC-21. 6.3.3: SEC-19, 28. 6.4.3: SEC-18. |
| 7 | Restrict access by need to know | P | RLS is strong. Operator roles are not enforced (SEC-10). |
| 8 | Identify users and authenticate | NC | 8.2.8: SEC-27. 8.3.5 and 8.3.6: SEC-12. 8.4.x and 8.5.1: SEC-11. |
| 9 | Physical access | N/A | No physical media. |
| 10 | Log and monitor | NC | 10.2 and 10.3.2: SEC-14. |
| 11 | Test security regularly | NC | No ASV scan (11.3.2), no penetration test, no 11.6.1 monitor (SEC-18). |
| 12 | Policies and programmes | NC | No PSP AOC or responsibility matrix (12.8). No incident response plan in evidence (12.10.1). |

### 4.7 CIS PostgreSQL Benchmark (as it applies to a managed Supabase database)

| Section | Status | Findings / control in place |
|---|---|---|
| 1 Installation and patching | N/A | Managed by Supabase. |
| 2 File and directory permissions | N/A | Managed by Supabase. |
| 3 Logging and auditing | P | SEC-14 (the application audit log). pgaudit and `log_statement` were not examined. |
| 4 User access and authorization | NC | SEC-02, 03, 07–10, 22. Control in place: RLS on every table. |
| 4 (SECURITY DEFINER) | P | Every one of the 515 sets `search_path`. Anon EXECUTE is the default (SEC-03). |
| 5 Connection and login | N/A | Managed. Pooler and SSL are provider settings. |
| 6 PostgreSQL settings | N/A | Not examined. They need dashboard access. |
| 7 Replication | N/A | Managed. |
| 8 Special considerations (backups, extensions) | N/A | Not examined. |

### 4.8 GDPR and DPDP Act 2023

| Item | Status | Findings / control in place |
|---|---|---|
| GDPR Art 5(1)(c), minimisation | P | SEC-16, 30. Masking in place (spec 25). |
| GDPR Art 5(1)(e), storage limitation | NC | SEC-17. |
| GDPR Art 17, erasure | NC | SEC-17. `consumer_data_requests` exists, but nothing acts on it. |
| GDPR Art 25, by design and by default | P | Spec 25 masking and the two-person unmask. SEC-16. |
| GDPR Art 32, security of processing | NC | SEC-01–05, 11. |
| GDPR Art 30, 33–34 (records, breach notification) | N/A | Organisational, not assessed. |
| DPDP s8(3), accuracy | NC | SEC-07 (KYC provenance is user-writable). |
| DPDP s8(4)–(5), reasonable safeguards | NC | As GDPR Art 32. |
| DPDP s8(6), breach intimation | N/A | Organisational, not assessed. |
| DPDP s8(7) and s12, erasure and correction | NC | SEC-17. |

---

## 5. Controls already in place

| Control | Evidence | Standards |
|---|---|---|
| RLS on all 270 public tables. Every pre-July-2026 policy dropped dynamically. | `20260729130200`, the parser check | ASVS V4.1.1, NIST AC-3, CIS PG 4, OWASP A01 |
| Persona comes from `profiles` and `app_metadata`, which only the service role writes. Registration uses a literal persona. | `20260729130000`, `register_as_consumer` | ASVS V4.1.2, NIST AC-2, IA-2 |
| All 515 SECURITY DEFINER functions set `search_path` | parser: 0 missing | CIS PG 4, ASVS V5.3 |
| No string-concatenated dynamic SQL. `format(%I/%L)` and `USING` are used. | S-25 | OWASP A03, ASVS V5.3.4, NIST SI-10 |
| Spec 25 masking: column-level closure, protected views, a two-person unmask, an unmask log | live probes, `20261215100000` | GDPR Art 25/32, DPDP s8, ASVS V8.3 |
| Operator role and user changes are guarded: no self-elevation, PII changes need `pii.view_pii`. The enterprise role and user guards prevent self-elevation. | `guard_operator_*`, `guard_enterprise_*` | NIST AC-5, AC-6(1), ASVS V4.1.3 |
| Newer modules (financing, tax authority, ticketing, units, settlement run, TMF) check the caller and revoke from anon | `financing_*`, `run_settlements_core`, spec 34 | API5, ASVS V4.1.3 |
| API client secrets use bcrypt, are shown once, keep only the prefix and last four, and rotate with a grace period | `20260806360000` | ASVS V2.10, V6.4, NIST IA-5 |
| Financier and TMF secrets are in Vault, readable only by the service role | `20261220200000:2340`, spec 34 | NIST SC-12, SC-28 |
| Financing webhook: HMAC-SHA256, constant-time compare, 5-minute replay window, event-id dedup, personal fields dropped. The dispatcher uses a shared secret and idempotency keys. | `adapter.ts`, `financing-*` | ASVS V13.1, V13.2, OWASP A08, NIST SC-8 |
| Payment idempotency: a unique `ledger_id`, a repeat callback answers the same, `for update` locks | `settle_payment_attempt_core` | OWASP A04 |
| Financing refuses a success asserted by the browser | `device_financing.sql:3388-3390` | ASVS V11.1 |
| Audit logs have no client UPDATE or DELETE path | `20260729130300` group 4 | NIST AU-9, PCI 10.3.2 (in part) |
| Migration self-checks (`has_function_privilege`, `raise exception`) and a migration text-test suite | e.g. `20260803000000`, 161 assertions in `20261220200000` | SSDF PW.8 |
| No card data or CVV is stored, logged or sent to the backend. Only the last four are kept, and the UI says the payment is simulated. | `gateway.ts:569-585`, storage grep | PCI 3.2.1, 3.3.1, 3.4.1 |
| No XSS sinks. All user content renders as text. KB embeds are allow-listed by exact host on both sides. | grep, `kb.ts:77-83`, `kb_embeddable` | OWASP A03, ASVS V5.3.3 |
| The anon key is the only client credential. The service-role key appears only in Edge Function and seed-script environments. `.env` was never committed. | git history over 1,196 commits | ASVS V14.3, SSDF PS.1 |
| Lockfile v3 with integrity hashes for 274 packages, all from the npm registry. CI uses `npm ci`. | `package-lock.json` | SSDF PW.4, CIS SSC 3 |
| No source maps in builds. `dist/` is untracked. | `vite.config.ts`, `.gitignore` | ASVS V14.3.2 |
| Storage buckets have size limits and MIME allow-lists, with no SVG or HTML. Private buckets use signed URLs. | `20260801700000`, `20260801880000` | ASVS V12.1, V12.5 |
| Password change re-authenticates. The minimum is 12 characters. | `authRepo.ts:73-90`, `password.ts:41` | ASVS V2.1.1, V2.1.6 |
| Edge Functions have no permissive CORS | the financing and TMF functions | ASVS V14.5.3 |
| CI runs typecheck, 373 test files and the build on every push | `ci.yml` | SSDF PW.8 |

---

## 6. PCI DSS

### 6.1 Current state

- **Card data is never stored, logged or sent to the backend.**
  - `instrumentLabel` sends "card ending NNNN" only (`gateway.ts:569-585`).
  - Saved cards keep `'•••• ' + last4` (`AccountView.tsx:706-709`).
  - The PAN and CVV are not written to localStorage or sessionStorage, and no `console.*` call touches them.
- **But card fields are first-party.** The "provider's page" is a styled component inside the SPA (`PaymentGateway.tsx:1-18`).
  - The PAN, expiry and CVV are typed into the marketplace's own inputs and held in React state until unmount, for:
    - checkout and wallet top-up (`gateway.ts:397-407`);
    - EMI (`:436-445`);
    - "Add a payment method" (`AccountView.tsx:751`).
  - 3-D Secure is simulated: the OTP is derived from the reference and shown on screen.
- **Net banking** asks for the bank customer ID and password on the merchant page (`gateway.ts:776-792`). This is not PCI, but it is a pattern that must never ship.
- **Self-settlement (SEC-01).**
  - The payer's browser tells the server that a payment succeeded, and at what amount.
  - Whatever the SAQ, this is an integrity failure (6.2.4) that a real PSP integration must close. Outcomes must come from a signed PSP webhook or a server-side retrieve.
- **Out of card scope:**
  - BNPL takes a mobile number and a tenure only.
  - Device financing sends consented personal data to the financier, with no card data.

### 6.2 SAQ determination

| Model | SAQ | Why |
|---|---|---|
| **Today** (simulated, nothing live) | None | No cardholder data is stored, processed or transmitted, so there is no CDE. |
| A real PSP wired into **the current page** (fields on our page, data handed to the PSP's JS or by direct post) | **SAQ A-EP** | The merchant's page controls capture. The SPA origin, hosting, build pipeline and every script and dependency come into scope. |
| Card data relayed **through Supabase or an Edge Function** | **SAQ D** (merchant) | The Supabase project, the Edge Functions and their administrators join the CDE. |
| **Intended:** the gateway stores the cards, through hosted fields or a redirect | **SAQ A** | All card entry is in the PSP's iframe or on its page, and only tokens reach us. It is reachable with the gaps in 6.3 closed. |

**Note on SAQ A in v4.0.1.**
- The January 2025 revision of SAQ A removed 6.4.3 and 11.6.1 as listed requirements.
- It added an eligibility criterion instead: the merchant confirms that its site is not susceptible to attacks from scripts that could affect its e-commerce system.
- Meeting 6.4.3 and 11.6.1 on the page that embeds or redirects to the PSP is the recognised way to support that confirmation, so this plan does that.
- The acquirer or a QSA should confirm which form version applies when the SAQ is completed.

### 6.3 Gap table to reach SAQ A

| Req. / criterion | What is needed | Current state | Gap | Closed by |
|---|---|---|---|---|
| SAQ A eligibility: all card entry outsourced | PSP hosted fields (iframe) or redirect for checkout, wallet top-up, EMI and "add a card". No PAN, expiry or CVV input in our DOM. | First-party inputs | **Gap** | SEC-13, spec 38 part 9 (the `CardEntry` interface) |
| 3.2.1 / 3.3.1 / 3.5.1: tokens only | Store the PSP's payment-method or customer token, brand, last four and expiry. Charge saved cards server-side with the token. Any CVV re-prompt happens in the PSP iframe. | Last four only, no token | **Gap** | SEC-13, spec 38 part 2 (`psp_token`, a PAN-shaped-data check) |
| 6.2.4 (integrity): server-side confirmation | The outcome comes from a signed PSP webhook (HMAC, replay window, event dedup) or a server-side retrieve. The browser may only cancel. Amounts are bound on the server. | The browser settles | **Gap** | SEC-01 and SEC-06, spec 38 part 2 |
| 6.4.3 / script-attack criterion | A CSP restricted to self and the PSP origin. An inventory of the payment page's scripts, with a justification for each. SRI on any non-bundled script. | No CSP, no inventory | **Gap** | SEC-18, spec 38 part 9 |
| 11.6.1 | Change and tamper detection of the payment page's headers and scripts, at least weekly (CSP reporting plus a monitor) | None | **Gap** | SEC-18, spec 38 part 9, plus a monitor in Phase 1 |
| 12.8.1–12.8.5 | Obtain the PSP's AOC (Level 1 Service Provider) and review it annually. Sign a written agreement (12.8.2). Keep a responsibility matrix (12.8.5) and a service-provider list. | No PSP chosen | **Gap** (organisational) | Roadmap Phase 1 |
| 8.4.1 / 8.5.1: MFA for admin access | TOTP at AAL2 for operator access to the console, the hosting account and the Supabase dashboard. SAQ A does not list 8.4. It is required here because admin compromise is the route to script injection, and it becomes mandatory if scope ever widens to A-EP. | Cosmetic | **Gap** | SEC-11, spec 38 part 7 |
| 2.2.2 / 8.3.5 / 8.3.6: no default or demo credentials | No demo logins in production builds. No seeded persona users in production. Unique accounts. | Shipped in the bundle | **Gap** | SEC-12, spec 38 part 9 |
| 4.2.1 | TLS 1.2+ and HSTS on the hosting origin | Undefined | **Gap** (deployment) | SEC-18 |
| 6.3.1 / 6.3.3 | Vulnerabilities identified and patched | 2 production findings in an unused package. No gate. | **Gap** | SEC-21, 28 |
| 11.3.2 | Quarterly external ASV scan of the hosting origin | None | **Gap** | Roadmap Phase 1 |
| 12.10.1 | Incident response plan, including a compromise of the PSP or of the payment page | Not evidenced | **Gap** (organisational) | Roadmap Phase 1 |

Once all of this holds, the marketplace's cardholder-data footprint is:
- the parent page that embeds the PSP's fields or redirects to it;
- PSP tokens;
- truncated PANs.

---

## 7. Remediation roadmap

Effort: **S** is under a day, **M** is one to three days, **L** is more than three days. Spec 38 holds the design for every item marked "38".

### Phase 0: before any real money or real users

| # | Item | Findings | Effort | Spec 38 part |
|---|---|---|---|---|
| 0.1 | Revoke anon and public EXECUTE on definer functions (allow-list sweep, default privileges, self-check). Add persona checks to the ~20 unguarded functions. | SEC-03 | M | 1 |
| 0.2 | Payment outcomes decided only on the server: a signed webhook, the labelled sandbox, client limited to cancel. Amounts computed on the server. | SEC-01 | L | 2 |
| 0.3 | Order prices and totals repriced on the server | SEC-06 | M | 2 |
| 0.4 | Wallets written only by locked definer functions | SEC-02 | M | 3 |
| 0.5 | Refunds through `request_refund`, capped. Invoices paid only by confirmation. | SEC-05, SEC-08 | M | 3 |
| 0.6 | Blanket owner policies replaced by column grants (consumer tables, partners, api_applications) | SEC-07, 09, 22 | M | 4 |
| 0.7 | SSO token exchange, with no password stored or returned | SEC-04 | M | 7 |
| 0.8 | Demo logins behind `VITE_DEMO_LOGINS`. No seeded personas in production. | SEC-12 | S | 9 |
| 0.9 | Card entry behind PSP hosted fields or redirect. The simulated form only in sandbox. Tokens only. | SEC-13 | L | 2, 9 |

### Phase 1: before production

| # | Item | Findings | Effort | Spec 38 part |
|---|---|---|---|---|
| 1.1 | `has_capability()` in the operator write paths (finance, money, credentials, user administration first) | SEC-10 | L | 5 |
| 1.2 | Operator MFA (TOTP) at AAL2. Read-only MFA and session flags. Global sign-out. | SEC-11 | M | 7, 9 |
| 1.3 | Server-written audit log with a hash chain. Actor stamped. | SEC-14 | M | 6 |
| 1.4 | URL validation for the financier endpoint, redirect and manage URLs. A `safeExternalUrl` helper. | SEC-15 | S | 8, 9 |
| 1.5 | Mask buyer names for sellers (refunds, stock_unit, notification_log). A retention job and `erase_customer`. | SEC-16, 17 | M | 8 |
| 1.6 | Hosting config with CSP and security headers. Self-hosted fonts. CSP reporting. | SEC-18 | S | 9 |
| 1.7 | Toolchain upgrade, `server.host` false, `npm rm react-router-dom` | SEC-19, 28 | M | 9 |
| 1.8 | Pin Edge imports (`deno.json`, `deno.lock`). `verify_jwt` for every function. Generic errors. | SEC-20, 25 | S | 9 |
| 1.9 | CI: `npm audit` gate, gitleaks, SBOM, Dependabot, SHA-pinned actions, `permissions` | SEC-21, 34 | S | 9 |
| 1.10 | Cheap fixes: CSV neutralising, UPI and M-Pesa masking, operator idle timeout, agent hook `npm ci --ignore-scripts`, dev-proxy containment | SEC-27, 29, 30, 31, 32 | S | 9 |
| 1.11 | Auth settings: e-mail confirmation, CAPTCHA, refresh-token rotation, leaked-password protection, rate limits. Then a uniform `email_is_registered`. | SEC-33, 23 | S | (dashboard) |
| 1.12 | PCI paperwork: choose the PSP, AOC, 12.8 matrix, incident response plan, first ASV scan, a script and header monitor (11.6.1) | PCI §6.3 | M | — |
| 1.13 | An external penetration test after Phase 0 and Phase 1 land | all | M | — |

### Phase 2: hardening

| # | Item | Findings | Effort |
|---|---|---|---|
| 2.1 | Upload content sniffing, malware scanning and quarantine. Audited anon deletes. `Content-Disposition` for public buckets. | SEC-26 | M |
| 2.2 | MFA for enterprise roles with `mfa_required` and for partner admins. WebAuthn. | SEC-11 (extension) | M |
| 2.3 | Ship the audit log to an external WORM store | SEC-14 (extension) | M |
| 2.4 | CodeQL or Semgrep SAST in CI. Branch protection with required review and checks. | SEC-21 (extension) | S |
| 2.5 | Channel credentials in Vault (spec 37 phase 1) | SEC-24 | — (spec 37) |
| 2.6 | Move the prototype pages under `docs/prototype/`. A `sandbox` attribute on the KB iframe. | SEC-35 | S |
| 2.7 | Replace the SSO stand-in with a real OIDC or SAML integration | SEC-04 (extension) | L |
| 2.8 | Client error telemetry without personal data | A09 | S |
| 2.9 | Pin DNS resolution between the send-time check and the fetch for TMF hubs (spec 34 follow-up) | API7 | S |
| 2.10 | A CI check that every personal-looking column is tagged or explicitly waived | SEC-16 (extension) | S |
