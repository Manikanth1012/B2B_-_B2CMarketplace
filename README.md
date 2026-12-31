# Telecom Marketplace — persona prototypes

Working HTML for a telecom marketplace platform spanning the marketplace categories you specified, built to the **nim-ui-design-system-v2** visual contract on one consistent synthetic dataset.

Open `index.html` and pick a persona. Every file is self-contained — no server, no build step, no network dependency except the Poppins webfont, which falls back to system sans-serif offline.

The React application in `src/` is a separate thing from those prototypes and does need a server — see **[Running the React app](#running-the-react-app)**.

| File | Persona | Brand | Marketplaces covered | Screens |
|---|---|---|---|---|
| `consumer.html` | Priya Raman — consumer shopper | 6D | Consumer, Device, Digital content | 10 |
| `partner.html` | Nimbus Sensors — partner / seller | 6D | Partner, IoT, Device | 11 |
| `operator.html` | Ananya Krishnan — marketplace operator | 6D | All six | 11 |
| `enterprise.html` | Brightline Foods — enterprise buyer | Neutral / white-label | IoT, Security, Device | 11 |

---

## Running the React app

Vite + React + TypeScript against a hosted Supabase project. There is no local
database — the app talks to Supabase directly.

**Run every command from the repository root**, the folder holding `package.json`.
Running `npm run dev` from your home directory fails with *"Could not read
package.json"*; that is the wrong working directory, not a broken install.

```bash
git clone https://github.com/Manikanth1012/B2B_-_B2CMarketplace.git
cd B2B_-_B2CMarketplace
npm install
cp .env.example .env      # then fill in the two values
npm run dev               # http://localhost:5173
```

**For the demo, turn the demo logins on** (spec 38 part 9): set
`VITE_DEMO_LOGINS=true` in `.env` **and** in the hosting (or Bolt) environment,
then restart the dev server or rebuild and redeploy. It is read at build time, so
a page refresh does nothing. Without it, "Sign in" is the real form with empty
boxes and the Aventa ID page has no stand-in subscribers. The seeded demo
accounts still cannot change their passwords, with or without the flag.

Node 18 or newer.

### Windows PowerShell

PowerShell refuses to run `npm.ps1` under the default execution policy:

```
npm : File C:\Program Files\nodejs\npm.ps1 cannot be loaded because
running scripts is disabled on this system.
```

Two ways past it. Either allow locally-created scripts for your own account, once:

```powershell
Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser
```

…or leave the policy alone and call the batch shim instead, which is not affected:

```powershell
npm.cmd install
npm.cmd run dev
```

`cmd.exe` and Git Bash are unaffected either way.

### Environment

`.env` is gitignored, so every clone needs its own — copy `.env.example` and fill in
`VITE_SUPABASE_URL` and `VITE_SUPABASE_ANON_KEY` from **Project Settings → API** in
the Supabase dashboard. Both are read at build time, so **restart the dev server**
after editing; a page refresh will not pick them up. A blank page with *"Missing
Supabase environment variables"* in the console means this file.

**Demo logins.** The persona cards on "Sign in", with the demo passwords filled
in, and the stand-in Aventa ID subscribers exist only when `VITE_DEMO_LOGINS=true`
(`.env.example` ships it as `false`; spec 38 part 9, SEC-12). Without it, "Sign in" is the
real form with empty boxes. The demo accounts are in `src/demo/accounts.ts` and
are seeded by `ALLOW_DEMO_SEED=true node scripts/seed-auth-users.mjs`, which
refuses to run without that variable. Never set either for a production project.

### Scripts

| Command | What it does |
|---|---|
| `npm run dev` | Dev server on localhost:5173 only; `npm run dev -- --host` to open it to the network |
| `npm run build` | Type-check and build to `dist/` (untracked — build where you serve) |
| `npm run build:prod` | The production build: `VITE_DEMO_LOGINS` forced off, then `check:demo` fails if `dist/` holds a demo account, password or `DEMO_CREDENTIALS` |
| `npm run check:demo` | The check alone, on an existing `dist/` |
| `npm run assets` | Resize source artwork in `images/` to WebP in `public/assets/mp/` and regenerate `src/lib/assets.ts` |
| `npm test` | Unit tests — no network |
| `npm run test:integration` | Integration tests **against the live project** |

`npm run test:integration` signs in as the seeded demo personas and writes to the
real database. It cleans up after itself, but do not point it at anything you would
mind it touching. Supabase rate-limits sign-ins, so run integration files one at a time
with a pause between them; a sudden "Incorrect email or password" is usually the limit,
and "JWT issued at future" is clock skew — rerun.

### Migrations and the nightly run

Database changes are SQL files in `supabase/migrations/`, applied by hand in the
Supabase SQL editor in timestamp order. Each runs in one transaction and checks itself
at the end, so a failure leaves nothing half-applied. Each has a structural test
(`*.migration.test.ts`) that runs without a database.

Since `20261229100000` (spec 38 part 1) a new function is executable by nobody until its migration says so: grant it to `authenticated` (and to `service_role` for Edge Functions) explicitly, by its own signature, or put `-- internal: no client role` on the line that revokes it (`signedOut.migration.test.ts` checks every migration from `20261229100000` on). A SECURITY DEFINER function in `public` that a signed-out visitor must run needs a row in `public.anon_callable` with its reason (and `20261229100000` re-applied, which is idempotent, or the grant made by its own migration with that row); never an unexplained grant to `anon`.

Since `20261112600000` the database looks after itself every night. pg_cron runs
`public.run_nightly()` at 00:30 UTC, with sixteen jobs (since `20261231300000`, which adds `retention` last; `20261221100000` added `protection` after `risk`, `20261220200000` `financing` before `settlements`, `20261219100000` `usage`, `20261214300000` `tax-rules`), each
run separately so one failure does not stop the rest. `reminders` runs first, so no other job has moved a date it reads:

| Job | What it does |
|---|---|
| reminders | Sends every scheduled notification step that is switched on (n−7, n−1, n+0 … against a dated event: basket abandoned or clearing, invoice due, subscription renewal, agreement notice, quote expiry), once per subject; a reminder held back by the rule's throttle is retried, never lost (`run_reminders`) |
| agreements | Renews an agreement with auto-renew once its notice deadline passes (`CTR-2014-01` → `CTR-2014-02`) |
| enterprise subscriptions | Renews an active auto-renew subscription for a year under an agreement in force; ends one that is not renewing once its date has passed |
| subscriptions | Renews Aventa's own shopper subscriptions |
| documents | A seller document past its expiry stops counting as accepted, and renewal is requested |
| payments | A payment nobody answered for 15 minutes expires, and the unpaid orders behind it go (`expire_stale_payments`). Since `20261220200000` a device-plan application past its hold (30 minutes, or up to 48 hours on a referral) expires first and gives back its stock; one still inside its hold is left alone |
| bundle selections | Deletes a priced bundle whose hold ended more than 7 days ago and that no basket, requisition, order or subscription uses |
| baskets | Checks every basket line against stock again and flags it where it no longer fits; clears baskets untouched for their market's clear-after days (Basket rules, 90 unless changed) |
| tax-rules | Applies every e-invoicing rule change whose effective date has come (`tax_regime_promote_due`), before `invoices`, so that night's bills are issued under that day's rules |
| usage | Rates last month's metered usage, one charge per meter on each metered business subscription (zero included), restates a charge still pending, and turns a late record or a correction to a month already invoiced into an adjustment for the next invoice (`rate_usage`). Runs after `tax-rules` and before `invoices`, so the month's usage rides on its own invoice |
| invoices | On the 1st, invoices each business account for last month's delivered orders, one line per order line carrying its requisition (`bill_account_orders`), then for last month's subscriptions and pending usage charges (`bill_account_subscriptions`; an account whose usage is not rated yet waits two nights and is billed flat on the third), then marks open invoices past their due date overdue (`mark_overdue_invoices`); all three run as `run_invoicing`. Since `20261128100000` a subscription a month's invoice missed is billed as a "Part month" line on the next invoice, or a supplementary `-S2` invoice if that month had none (at most one month of catch-up) |
| risk | Refreshes every shopper's and business's account risk score (`refresh_account_risk`) |
| protection | Buyer protection (spec 33): closes protections whose delivery failed or was cancelled, reminds buyers whose window ends tomorrow, and releases every protected delivery whose window has passed to the seller's settlement (`release_due_protections`). Runs after `risk` (and before `financing` and `settlements`), so a sale released tonight is in tonight's run. Disputed deliveries wait for the marketplace |
| financing | Device plans (spec 36): applications past their hold expire and give back their stock and basket, a basket an expired or cancelled application left behind is released, calls past their expiry are dropped, the sandbox financier pays out (and claws back refunds) for plans activated before the run date, plans not funded within the connection's funding days are marked late, and event bodies are purged after 90 days (`run_financing`). Runs just before `settlements` |
| settlements | Closes statements left open after their period, settles every missed month oldest first, then runs today |
| retention | Personal data kept no longer than its policy (spec 38 part 8, `run_retention`; a policy switched off is skipped): deletes the API call log after 90 days (seeded off on the demo project), clears message bodies, recipients and address hints after 180 days and deletes messages after 2 years (never one still queued or sending), deletes the PII access log after 3 years, the job log after a year, single sign-on attempts after 30 days (once part 7 adds them) and Telco subscribers never linked to an account a year after the marketplace first held them. The policies are on Operator › Data protection › Retention (compliance at full to change). Orders, invoices, the ledger, settlement, refunds, payments and the audit logs are statutory `keep` rows the job never acts on. Runs last, and only on the schedule (a night run from a session logs it skipped); its log row has the count per policy |

**Outside the nightly run** (since `20261224100000`): a second pg_cron job, `notify-tick`,
runs `public.notify_tick()` every minute. It puts lapsed dispatch leases back in the queue,
fails messages past their time to live, answers the sandbox gateways one step per message,
and closes gateway circuits after five minutes. It is idempotent, needs no key and is cheap
when idle; the migration schedules it (and unschedules a previous copy), so nothing is set by
hand. The nightly jobs are unchanged by it. To stop it: `select cron.unschedule('notify-tick');`.

#### Deploying delivery (spec 37)

The demo delivers in sandbox mode with none of this. For real delivery, after applying `20261224100000`:

1. `supabase functions deploy notify-dispatch` (JWT verification kept) and
   `supabase functions deploy notify-webhook --no-verify-jwt`.
2. `supabase secrets set NOTIFY_DISPATCH_SECRET=<32+ random characters>`.
3. Dashboard › Integrations › Cron: every minute, `POST /functions/v1/notify-dispatch` with headers
   `x-dispatch-secret: <that secret>` and `Authorization: Bearer <anon key>` (the function keeps JWT
   verification, so the gateway answers 401 without it). (`notify-tick` is already scheduled by the migration.)
4. Put each provider's key in Vault: `select vault.create_secret('<secret>', 'notify_<gateway>_api');`
   Route Mobile: the API password; Twilio: the auth token; SES: `<access key id>:<secret>`;
   SendGrid: the API key; FCM: the service-account JSON; Meta: the system-user token. Where the
   provider signs callbacks, `notify_<gateway>_webhook`: the Twilio auth token, the Meta app secret
   (and `notify_<gateway>_verify` for Meta's verify token), the SendGrid event webhook public key,
   the SES SNS topic ARN, a Route Mobile path token. `notify_address_salt` and `notify_push_topic_salt`
   are created by the migration. Enter only the last four characters as hints on Operator › Channels › Edit;
   the Key column says "Set in Vault" only when Vault has the key.
   Endpoints must be https on the provider's own host (`api.twilio.com`, `graph.facebook.com`,
   `api.sendgrid.com`, `email.<region>.amazonaws.com`, `*.rmlconnect.net` or `*.routemobile.com`); changing
   the endpoint, account or authentication drops verification until the next passing test.
5. Point each gateway at its https API. Route Mobile and Meta send to the saved endpoint, so it must be on
   their own host (Route Mobile's HTTP API URL, not the SMPP host); Twilio, SendGrid and FCM always call their
   fixed hosts, and SES calls `email.<region>.amazonaws.com` for the region its endpoint names and set the account field (Twilio Account SID, Meta phone number id,
   Route Mobile username).
6. Register `https://<project>.supabase.co/functions/v1/notify-webhook/<gateway>/receipt` with each
   provider (Route Mobile with `?t=<token>`; SES through an SNS HTTPS subscription).
7. Register senders and templates where required (DLT in India, a sender ID in Kenya, WhatsApp
   template approval), then set `wa_template`, `wa_language` and `wa_params` on each WhatsApp template.
   The app subscribes to its push topic from `my_push_topic()` (an HMAC of the user id, never the id itself);
   push texts say only "You have an update in Aventa". Meta's status webhook carries no amount, so WhatsApp's
   billed figure stays empty; Twilio's is recorded when its callback carries a price.
8. Operator › Channels: Test connection on each live gateway (a provider ping), Test send, then Switch to live.

Each outcome is written to `scheduled_job_log`, which the operator reads on the
**Scheduled jobs** screen (Platform group). To run
the night by hand: `select public.run_nightly();` in the SQL editor. The app cannot
call it, because only the scheduler (`is_scheduler()`) or the operator may.
`src/lib/nightly.integration.test.ts` checks that the last night ran and that
nothing it handles was left behind.

The demo data was brought up to 12 Nov 2026 by `20261112700000`. Open work (refunds,
disputes, listing questions, inbound stock) was moved forward so it is as old today
as it was on 7 Aug, and overdue credit reviews, renewals and FX were filled in. No
trade was backfilled, so orders, bills, invoices and ledger postings stop at 7 Aug.
`docs/superpowers/backlog.md` lists what that leaves.

### TM Forum APIs: the two Edge Functions (deployed by hand)

Spec 34 serves TMF620, TMF648 and TMF668 from the Edge Function `tmf-api`; `tmf-hub-dispatch` sends listener events. Nothing is deployed for you. Apply `20261222100000` first, then:

1. Set the public base URL once, in the SQL editor:

   ```sql
   update tmf_settings set public_base_url = 'https://<ref>.supabase.co/functions/v1/tmf-api';
   ```

2. Set the dispatcher's secret (at least 16 characters, random; keep it in a password manager, never in the repo):

   ```
   supabase secrets set TMF_DISPATCH_SECRET=<random> --project-ref <ref>
   ```

   `SUPABASE_URL`, `SUPABASE_SERVICE_ROLE_KEY` and `SUPABASE_DB_URL` are provided by Supabase. `SUPABASE_DB_URL` must be the **transaction pooler** URL (port 6543); if the project's default is the direct URL, also set `supabase secrets set TMF_DB_URL=<pooler URL>`. Supabase Vault must be enabled (the migration's preflight says so if it is not): listener signing secrets live there.

3. Deploy the API function (it checks its own TMF tokens, so platform JWT checks are off; `supabase/config.toml` says the same):

   ```
   supabase functions deploy tmf-api --no-verify-jwt --project-ref <ref>
   ```

4. Deploy the dispatcher. It checks the `x-dispatch-secret` header itself (constant time, 16+ characters), so the platform JWT check is off and no service key goes in the cron job:

   ```
   supabase functions deploy tmf-hub-dispatch --no-verify-jwt --project-ref <ref>
   ```

5. In the dashboard, Integrations › Cron › Create job named `tmf-hub-dispatch`: every minute (`* * * * *`), type Edge Function, function `tmf-hub-dispatch`, method POST, one header `x-dispatch-secret: <the TMF_DISPATCH_SECRET value>`, body `{}`. Do not put a service-role or `sb_secret_` key in the job; none is needed. If a secret key is ever pasted anywhere it should not be, revoke it in Project Settings › API Keys.

Until step 3 the portal documents the APIs as before and Business console › Integrations shows "Not deployed yet". Without step 5, events from console actions wait until the next API write drains the outbox. A business account gets its own production secret by pressing Rotate on the production key in Integrations once the desk approves (the approval's key goes to the desk). Listener callbacks must be public https hosts; the dispatcher checks every resolved address before sending, but a name that resolves differently between that check and the send (DNS rebinding) is not pinned. The integration user is the login tmf-api makes through the admin API, marked in its app metadata for that application; a login somebody signed up with on the same address is never used. A deleted listener whose signing secret could not be removed from Vault is listed on Operator › Developer › TM Forum and retried by the dispatcher every minute. A POST quote takes up to 100 lines here; `raise_quote` still refuses more than 50 with a 422. CTK note: the official TMF668 v4 file names its listener `partnershipChangeEvent`; this build sends `PartnershipAttributeValueChangeEvent`, as the spec decides, so the CTK's listener checks will differ. Clients call `https://<ref>.supabase.co/functions/v1/tmf-api/oauth2/token`, then `…/productCatalogManagement/v5/…`, `…/quoteManagement/v4/…` and `…/partnershipManagement/v4/…`. `src/lib/tmf.integration.test.ts` runs against the deployed function once `TMF_BASE_URL` and the test keys it names are set.

### Artwork

Source images live in `images/`, which is tracked in git. `npm run assets` (`scripts/build-assets.mjs`, using `sharp`) slices the sprite sheets (carousel, banners, device collage), crops individual photographs, and writes the resulting WebP to `public/assets/mp/` (including `home/`). It also copies the brand marks from `assets/brand/` into `public/assets/brand/`, and regenerates `src/lib/assets.ts`, which exports the paths the app uses (`HOME` among them). The app never references `images/` directly; change the source, rerun the script, commit both outputs.

### Serving it

`dist/` is build output and is not in the repository, so a checkout is not
servable on its own — build it first, on the machine that serves it:

```
npm ci && npm run build     # with the VITE_* variables set
```

They are needed at build time rather than run time: Vite inlines
`import.meta.env.VITE_*` into the bundle, so a build made without them produces
an app that throws on boot. For production use `npm run build:prod`, which
leaves the demo logins out and checks that it did.

### Hosting and security headers

The headers are built from `src/lib/securityHeaders.ts` (spec 38 part 9, SEC-18),
so nothing has to be filled in by hand and no placeholder is ever deployed:

- **Netlify, Cloudflare Pages (and Bolt's hosting):** the build writes
  `dist/_headers`, with the Supabase origin taken from `VITE_SUPABASE_URL` (its
  `https:` origin for REST and storage images, and `wss:` for realtime). Set
  `CSP_REPORT_URL` (https) at build time to add CSP reporting, and
  `HSTS_PRELOAD=true` only for a production apex you submit to the preload list.
- **Vercel:** `vercel.json` is static, so its CSP is sent as
  `Content-Security-Policy-Report-Only`, for any `*.supabase.co` project. The
  other headers are enforced. To enforce the CSP on Vercel, rename the key to
  `Content-Security-Policy` and replace `https://*.supabase.co` and
  `wss://*.supabase.co` with the project's own host (and keep
  `securityHeaders.test.ts` in step).

`npm run build:prod` fails if `dist/_headers` or `vercel.json` contains a `<`.

The CSP is `default-src 'self'`, scripts from self only (no PSP is chosen; when
one is, its origin goes into `script-src`, `frame-src`, `form-action` and the
`payment` permission in `securityHeaders.ts`), images from self, `data:` and the
project, connections to the project's REST, storage and realtime, frames from
YouTube and Vimeo, `frame-ancestors 'none'`, `object-src 'none'`. The other
headers are HSTS (two years, subdomains), `nosniff`,
`strict-origin-when-cross-origin`, a permissions policy (camera, microphone and
geolocation off; payment for self), `Cross-Origin-Opener-Policy: same-origin`
and `X-Frame-Options: DENY`. Three interim allowances, each to remove when its
cause goes: `fonts.googleapis.com` and `fonts.gstatic.com` (Poppins still comes
from Google Fonts; self-hosting is deferred) and `images.pexels.com` (the demo
catalogue's product photos). Images an operator links from any other host
(banners, adverts, KB) are blocked; put them in storage.

Consequences to know: the browser can no longer reach other hosts, so the
"Test" button on a webhook endpoint says that testing from the browser is
blocked and records nothing (a server-side test is on the backlog); and any new
third-party script, style or frame needs `securityHeaders.ts` and `vercel.json`
changed. Every script on the payment pages is listed in
`docs/security/payment-page-scripts.md` (PCI DSS 6.4.3), which is updated
whenever the bundle's entry chunks change.

The prototype pages (`consumer.html`, `operator.html`, `partner.html`,
`enterprise.html`) now live in `docs/prototype/` (SEC-35), out of what the dev
server serves.

### Edge Functions: imports and the lockfile

Every package an Edge Function imports is an exact inline pin:
`npm:@supabase/supabase-js@2.110.9` (the app's version) and `npm:postgres@3.4.4`
(spec 38 part 9, SEC-20). No function relies on an import map, so every deploy
path works as written, including the commands above:
`supabase functions deploy <name>` (plus `--no-verify-jwt` for the functions
`config.toml` marks `verify_jwt = false`, and `--project-ref <ref>`).
`supabase/functions/deno.json` repeats the pins for local tooling only.
`supabase/config.toml` declares each function with an explicit `verify_jwt`. A
test fails if a function imports a bare name, a URL or an unpinned version, or is
not declared.

**Redeploy and smoke-test the financing and notify functions.** Their
supabase-js moved from `esm.sh/@supabase/supabase-js@2.45.4` to
`npm:@supabase/supabase-js@2.110.9` (payment-webhook already used it). tmf-api
and tmf-hub-dispatch are unchanged: they import only `npm:postgres@3.4.4`, as
deployed.

The lockfile is not committed yet (deno was not available where this was built).
To make it, on a machine with Deno 2:

```
cd supabase/functions
deno cache --lock=deno.lock */index.ts
git add deno.lock
```

Before each deploy, `deno cache --lock=deno.lock --frozen */index.ts` (in
`supabase/functions`) must pass, so a changed dependency fails the check
instead of deploying.

Errors: a function that fails on our side answers
`{ "error": "Something went wrong on our side. Quote the request id if you report it.", "request_id": "…" }`,
and the detail is in the function's logs under that id; database error text no
longer reaches the caller (SEC-25).

---

## The marketplace categories

| Marketplace | Audience | What sells there | Listings |
|---|---|---|---|
| Consumer | B2C | Mobile plans, eSIM, insurance, bundles | 6 |
| Partner | B2B2X | White-label storefronts, wholesale packs, API and sandbox access | 3 |
| IoT | Enterprise | IoT SIM plans, sensors, trackers, gateways, device + connectivity bundles | 8 |
| Security | Enterprise | Managed firewall, MDR, VPN / ZTNA, endpoint, email security | 6 |
| Device | Consumer & Enterprise | Phones, routers, CPE, tablets, wearables, accessories | 8 |
| Digital content | Consumer | Streaming, gaming, music, cloud storage | 8 |

**Explicitly out of scope, and verified absent:** SD-WAN, MPLS and any configure-price-quote journey. A build-time check greps the whole catalogue for those terms and fails if any appear. Enterprise buying is catalogue-driven with an approval workflow — a requisition, not a quote.

---

## The demo dataset

One deterministic dataset shared by all four files, so every figure reconciles whichever portal you open.

- **Aventa Telecom** — a fictional white-label operator running the marketplace across India, UAE and Kenya
- 15 partners: 11 live, 1 onboarding, 1 in review, 1 suspended, 1 rejected at KYC
- 39 listings, 36 live, 3 in the review queue
- 2,600 orders · **$711,109 GMV** · $66,304 commission · **9.3% blended take rate**
- 8 commission plans with volume tiers · 30 settlement statements across 3 periods
- 5 disputes, 5 listings awaiting catalogue review, 59 failed orders

All synthetic. Fictional operator, partner and buyer names throughout.

---

### Payments: the payment-webhook Edge Function (deployed by hand)

Spec 38 part 2 (`20261229200000`) makes the server the only place a payment is decided: a payment provider's signed webhook, through the Edge Function `payment-webhook`, or, in sandbox mode only, the labelled sandbox (`payment_sandbox_simulate`). Nothing is deployed for you, and the demo keeps working in sandbox mode without the function.

**Order: apply the migration first, then deploy the app built from this branch, within minutes, or both in a quiet window.** The two only work together: the old app writes `payment_attempts` and saved cards directly, which the migration revokes, so its checkout and top-ups fail once the SQL is applied; the new app calls `start_payment`, which does not exist until it is. Between the two steps no payment can be started; nothing already paid is affected. The Edge Function can be deployed any time after the migration.

1. Apply `20261229200000` in the SQL editor (after `20261229100000`). The output ends `SPEC 38 PART 2 SELF-CHECK: passed. Payment mode sandbox; N attempts marked sandbox.`; NOTICEs say which checks live data did not allow, and whether a PAN-shaped guard had to be added `NOT VALID`.
2. For the signed sandbox PSP (tests only), put its webhook secret in Vault (random, 32+ characters; keep it in a password manager, never in the repo):

   ```sql
   select vault.create_secret('<random>', 'payment_webhook_sandbox');
   ```

3. Deploy the function. The provider carries no Supabase JWT, so the platform check is off (`supabase/config.toml` says the same); the function checks the provider's HMAC signature itself, in constant time, inside a five-minute replay window:

   ```
   supabase functions deploy payment-webhook --no-verify-jwt --project-ref <ref>
   ```

4. When the product owner chooses a PSP: its adapter goes in `supabase/functions/_shared/payments/`, a `payment_providers` row gives its label, `hosted_origin` and `allowed_hosts` (https only), its secret goes in Vault as `payment_webhook_<psp>`, its dashboard's webhook URL is `https://<ref>.supabase.co/functions/v1/payment-webhook/<psp>`, and its origin goes in the CSP (`src/lib/securityHeaders.ts`, part 9). `verified_at` is set once it has been checked end to end.
5. Live mode is switched on from Operator › Payments (billing at full), and the server refuses it with the reason while any sandbox payment exists or no provider is verified. It never goes back. The demo project therefore never goes live, on purpose: production is a new project, created without the demo's payment history.

Answers are generic (`Not accepted`, `Not processed`) with a `request_id`; the detail is in the function's log under the same id. A repeated event answers `duplicate`, an event older than the attempt's last decision `stale`, and an amount or currency that differs from the attempt's fails it ("amount mismatch", refund due on an order) and alerts the operators.

### Wallets, refunds and invoices (spec 38 part 3)

Apply `20261229300000` in the SQL editor after `20261229200000`, then deploy the app built from the same branch within minutes (the old app writes wallets, refunds and invoices directly, which the migration revokes). The output ends `SPEC 38 PART 3 SELF-CHECK: passed.`; NOTICEs say which behaviour cases live data did not allow. After applying, raise a refund as a shopper, pay a business invoice in sandbox, and check that a browser `update` of `wallets.cash` answers 42501.

### Owners edit only their own fields (spec 38 part 4)

Apply `20261231100000` in the SQL editor after `20261230100000`, then deploy the app built from the same branch within minutes: the old app cancels and resumes subscriptions, schedules closures, moves a seller's status and suspends API applications by writing the columns this migration takes away, and its checkout clean-up deletes subscriptions directly. The output ends `SPEC 38 PART 4 SELF-CHECK: passed.`; NOTICEs say which behaviour cases live data did not allow, and list any self-service column beyond the expected ones (granted, as designed). After applying: as Priya, cancel and resume a subscription and try Account › My details › Market (she has rupee subscriptions, so a move to Kenya is refused in words); as the operator, suspend and reinstate a seller and an API application; check that a browser `update` of `subscriptions.price` or `consumer_profile.market` answers 42501. **A later migration that adds a column to one of the eight owner tables must grant UPDATE on it explicitly if the owner should edit it** (`owner_pinned_columns` lists what is never client-writable).

### The December demo data pass

Apply `20261230100000` in the SQL editor after `20261229300000`. It is data only (no function, trigger, policy or grant changes) and runs as one transaction: each item is its own sub-block, so an item a function refuses is NOTICEd (`DEMO DEC …`) and skipped while the rest applies. The read-only self-check at the end prints what each feature now holds (`DEMO DEC ZZ: …`) and raises only if its own reminder rules are missing, a message it wrote sits on a live channel, a sign-in was left set, anon is no longer refused, or a test row is left. Payments and notifications must be in sandbox mode (they are on the demo project); otherwise those parts are skipped. Re-running it changes nothing.

### The audit log is written by the server (spec 38 part 6)

Apply `20261231200000` in the SQL editor after `20261230100000` (and after part 4's `20261231100000` once that is merged; part 6 needs nothing from it), then deploy the app built from the same branch within minutes: the old app inserts audit rows directly, which the migration revokes, so its entries would be lost (the actions themselves still work). The migration locks both audit logs, chains every existing row once (about 4,600 operator rows and 25 customer rows), and ends `SPEC 38 PART 6 SELF-CHECK: passed.`; NOTICEs say how many rows were chained and which behaviour cases live data did not allow. After applying: open Operator › Audit and press **Verify chain** (both logs should read "Intact since" today), change a shopper's language and see the entry appear with "Account holder" as the actor, and check that a browser `insert` into `operator_audit_log` answers 42501. A later migration that must rewrite audit rows sets `aventa.audit_chain` to `on` for its transaction (the logs are append-only otherwise); one that removes old rows moves `audit_chain_head.anchor_seq` on.

### Links and personal data (spec 38 part 8)

1. **Deploy the app built from this branch first, then apply** `20261231300000` in the SQL editor (after `20261230100000`; it does not need part 6). The new app reads the base tables until the protected views exist, while the old app's `select *` on `refunds` and `stock_unit` fails once those columns are tagged. The output ends `SPEC 38 PART 8 SELF-CHECK: passed.`; NOTICEs say which behaviour cases live data did not allow and name any financing connection whose endpoint is off its financier's hosts. A WARNING says so if the migration's role cannot write the auth sessions, factors and users that Erase closes.
2. **Before the first night, look at what retention will do:** `select public.run_retention(current_date, true);` counts without changing anything (it skips policies that are off). The API call log policy (90 days) is seeded **off** on this demo project: every row there dates from July and August 2026, and the developer portal would empty. On a production project, switch it on from Operator › Data protection › Retention (compliance at full). The other policies are on; on the demo the first night clears one old message. Check the first night's counts by hand on Platform › Scheduled jobs (`retention`).
3. Deploy the `erase-customer` Edge Function (the operator's session JWT is checked by the platform; `supabase/config.toml` says `verify_jwt = true`), and set the app's origin for its CORS:

   ```
   supabase secrets set APP_ORIGIN=https://<the app's origin> --project-ref <ref>
   supabase functions deploy erase-customer --project-ref <ref>
   ```

   Until it is deployed, Erase on Data protection › Requests answers that the erasure did not go through, and nothing is erased (approving a request erases nothing).
4. After applying: sign in as a seller and check that a refund's customer and a despatched unit's customer show initials; as the operator, open Data protection › Retention and Requests.

### Operator roles bind on the server (spec 38 part 5)

0. Optional, read only, before applying: list operator write policies on tables the map does not name (the migration stops on any). Every row this returns needs a map row first:

   ```sql
   select n.nspname, c.relname, p.polname from pg_policy p join pg_class c on c.oid = p.polrelid join pg_namespace n on n.oid = c.relnamespace
    where (n.nspname = 'public' or (n.nspname = 'storage' and c.relname = 'objects')) and p.polcmd in ('a','w','d','*')
      and (coalesce(pg_get_expr(p.polqual, p.polrelid),'') || coalesce(pg_get_expr(p.polwithcheck, p.polrelid),'')) ~* 'operator'
    order by 1, 2, 3;
   ```

   Compare with the 179 tables and four buckets in the migration's map.
1. Apply `20261231400000` in the SQL editor after `20261231300000` (part 8; it needs part 1 and part 6), then deploy the app built from the same branch. The order between the two does not matter much: the old app sends the same writes, and the server now refuses the ones the role does not hold. The output ends `SPEC 38 PART 5 SELF-CHECK: passed.`; a NOTICE gives the number of policies gated. If it stops with "operator write policies on tables missing from operator_write_capability", a policy exists on the project that no migration created: add a row to the map (or a waived row with its reason) and apply again.
2. After applying: as the demo operator (Operator Admin, every capability at full) nothing changes. The demo has no second operator login, so the self-check plays the Read-Only Analyst by pointing Anika's operator row at that role inside its rolled-back block (refused a write, still reads). A role without a capability sees "You can read this page" on that screen, and Run settlement and the other actions named below disabled; a direct write through the API answers 42501 (an insert) or changes no row (an update or delete).

### Ledger follow-ups (refunds on untaxed lines)

Apply `20261231500000` in the SQL editor after `20261231300000` (it does not need part 5's `20261231400000`). It changes no table a client writes and no screen depends on it, so the app can be deployed before or after. The output ends `LEDGER FOLLOW-UPS SELF-CHECK: passed (… cases skipped on live data).`; NOTICEs name any zero-rated invoice still marked standard, any untaxed line already refunded past its untaxed gross, and how many business refunds name an invoice line and so are on no seller line yet (backlog N2). After applying, the operator's Not yet settled list should show no `refund_untaxed` fault, and `npm run test:integration -- reverseChargeLedger` (read only) passes.

## What changed recently (Nov–Dec 2026)

Each item is merged to `main`; the spec or backlog entry says why and what was decided. Migrations are applied by hand (see above).

- **Ledger follow-ups: refunds on untaxed lines and the ledger gap's minors** (`20261231500000`, applied and verified 2026-12-31; see "Ledger follow-ups" above). A refund that reaches a reverse-charge or exempt seller line is stated in the money the invoice billed (protection refunds and invoice-line refunds are both untaxed), so `apply_refund_to_settlement` (its spec 38 part 3 copy, lock and cap kept) applies it as stated and caps it at the untaxed gross; anything the cap keeps back beyond a cent of rounding is a `refund_untaxed` fault on Not yet settled, cleared when it no longer applies, so the receivable is never credited past what the invoice billed. `settlement_try` still files every failure as a fault, so a night's job is never rolled back; only the self-check's transaction-local `settlement.strict` flag makes it raise schema errors. The self-check runs the refund cases on a live untaxed line, rolled back. Refunds are read by column (the buyer's name and words are personal data since part 8). The invoice run tests orders on the columns it needs rather than passing whole order rows (M3) and no longer re-taxes a settled line that only moves between reverse charge and exempt (M4); the commission and category reports no longer count a tax correction as a line (M5). New read-only integration scenarios check the ledger gap on live data (M7).
- **Security hardening, part 5: operator roles bind on the server (spec 38, SEC-10)** (`20261231400000`, applied 2026-12-31; see "Operator roles bind on the server" above). An operator's role now decides what they can change, on the server and not only on screen. New `operator_write_capability` maps 179 tables to the capability their writes need (all at full): settlement, billing, ledger, tax, merchant of record and dunning for money; catalogue, listings and promotions for what is sold; integrations and developer portal for credentials; access, roles and sessions for user administration; onboarding, support, tickets, routing, inventory, warehouses, banners, compliance and reports for the rest. Every operator INSERT, UPDATE, DELETE and ALL policy on those tables (185) is recreated with `has_capability` in USING and WITH CHECK; ALL policies are split so reads are exactly as before, and a policy that also admits a seller or a buyer keeps admitting them. `financing_is_operator()` needs integrations at full, `tax_authority_writer()` tax at full, and `run_settlements` settlement at full (the nightly run is unaffected). The demo operator holds every capability, so nothing it does changes. On screen: the console reads the role once; a screen the role cannot change says so ("Your role (Read-Only Analyst) cannot change this. Changes here need Settlement in full."), and Run settlement, the financing connection and payout actions, the tax authority saves and New role / Invite user are disabled with the reason; the account menu shows the role's name. Definer functions of the same groups (34: commission plans, credit notes, bill sections, credit holds, held orders, API credentials, gateways, TMF hubs, account prices, the points ledger, linking a login) need the capability too, and the operator write policies on storage (evidence, KB assets, listing media, ticket attachments) are gated by bucket. Still open: 43 definer functions that check only the operator persona (part 5b).
- **Security hardening, part 8: links and personal data (spec 38, SEC-15, SEC-16, SEC-17)** (`20261231300000`, on branch `security-hardening-8`, not applied; deploy `erase-customer` by hand, see "Links and personal data" above). `is_safe_external_url(url, hosts)` is the server's half of the client's `safeExternalUrl`, checked against the same case table (`src/lib/urlCases.json`): https only, no user name or password, no localhost, `*.localhost`, `*.local` or `*.internal`, and no private, loopback, link-local, CGNAT or other reserved IP literal in any form (decimal, hex, octal, short, IPv6, IPv4-mapped, IPv4-compatible, NAT64; the client now refuses the last two too), on an allowed host or a subdomain of one. Financiers gain `allowed_hosts` (the sandbox: `aventa.example`): a connection's endpoint off them is refused, and a `manage_url` or `redirect_url` off them is dropped by the webhook ingest and the dispatcher's answer ("Link refused: not on the provider's allowed hosts"). The buyer's name, what they wrote and their evidence on a refund, the buyer on a serialised unit and a message's body are now tagged personal data: refund and unit screens read the new protected views, and a seller sees the buyer's initials (what the buyer wrote on a refund stays readable to the seller deciding it); signed-out roles lose those tables entirely. New `retention_policies` and the sixteenth nightly job, `retention`, last (statutory records are never purged; see the jobs table). A shopper can ask to be erased on the Privacy card; on the new Operator › Data protection › Requests an operator with compliance at full approves or refuses it and presses Erase, which anonymises the shopper (names on orders, refunds and units become "Erased customer" and a short code; amounts and references stay), deletes their saved payment methods (the PSP tokens are listed for the PSP-side delete) and, through the `erase-customer` Edge Function and the service role, signs the login out everywhere, removes its factors and bans it. Data protection › Retention shows the policies and last night's counts.


- **Security hardening, part 6: the audit log is written by the server (spec 38, SEC-14)** (`20261231200000`, applied 2026-12-31; deploy the app built from this branch right after). No client role writes `operator_audit_log` or `consumer_audit_log` any more: both insert policies are dropped and INSERT, UPDATE, DELETE and TRUNCATE are revoked from `anon` and `authenticated` (SELECT stays). A BEFORE INSERT trigger, `audit_stamp`, stamps every row on the server: the actor and role from the signed-in login's persona (an operator by their operator row, a seller by the seller's name, a business by its company, a customer as "Account holder"; a nightly job or service-role writer keeps its own name), `actor_id`, the time, and the row's link in a SHA-256 hash chain taken under an advisory lock (`seq`, `prev_hash`, `hash`; timestamps hashed in UTC). Anything a writer sends for those is overwritten, and the logs are append-only (an UPDATE is refused). The browser's audit inserts (16 since part 4) move to `log_event(category, action, target, outcome, detail)` (`src/lib/auditRepo.ts`), which names nobody: an operator files under the categories in `operator_audit_categories`, a seller under Partners, Onboarding or Commercial, a customer under Preferences, Security or Privacy in their own log, sixty a minute at most. `verify_audit_chain(table, from)` (Audit at read) recomputes every link and returns the first broken one; Operator › Audit's **Verify chain** shows it, or "Intact since <date>", in place of the fixed figures the card showed before. The existing rows are chained once by the migration (the 12 hashes clients had written are replaced). `run_settlements`, `approve_note`, `confirm_partner_bank_change`, `release_credit_hold`, `renew_subscriptions` and `test_channel` ignore the actor name the caller passes and use the signed-in operator's (so the credit-note four-eyes rule compares real names); `run_settlements_core` is no longer callable by a signed-in client. Commercial, Finance and Notifications, which the server's own writers already used, join the audit categories. A credit note is approved only through `approve_note`: its raiser is stamped by the server, and a direct change to who approved it, or to issued, is refused (fix round 1). Entries a screen reports through `log_event` carry `source = client` and read "Reported by a screen"; nobody, the service role included, can truncate either log.
- **Security hardening, part 4: owners edit only their own fields (spec 38, SEC-07, SEC-09, SEC-22)** (`20261231100000`, applied 2026-12-31; deploy the app built from this branch right after). The blanket owner UPDATE and DELETE policies go from subscriptions, the shopper's profile, bills, household, notifications and basket, and `partner_update_partners` and `partner_own_applications` go too. UPDATE is now granted by column: every column except a pinned list (`owner_pinned_columns`), worked out at apply time, so a column added later is not client-writable unless its migration says so. Pinned: a subscription's price, status, dates, currency, seller and reference (only `auto_renew` is the owner's, on an active one); every bill column; the profile's market, currency, KYC provenance, MFA flag, session count, closure dates, wallet and payment method; a seller's plan, tier, status, rating and market; an application's status and suspension. Checkout's subscriptions are priced by the database from the order line, in the order's currency, with the bundle price hold worked out there; they are `pending` until the order is paid and go with an order that is never paid, and a subscription with no basket order of the shopper's is refused (the part 2 deferral). Onboarding gates are cleared only by onboarding at full. New functions: `cancel_my_subscription`, `pause_my_subscription`, `resume_my_subscription`, `discard_unpaid_subscriptions` (checkout's clean-up), `change_my_market` (keeps a currency the new market takes, else its own; refuses while a subscription bills in another currency or a bill is open), `request_account_closure` and `cancel_account_closure` (30 days' notice on the server), `set_partner_status` (onboarding at full; the lifecycle's moves and the all-gates rule on the server) and `set_application_status` (developer_portal at full). `guard_partner_commercials` refuses a seller's own path changing what the marketplace decides, apart from the first plan they accepted. On screen: a Market card on My details, the MFA dialog says where the account stands (real enrolment is part 7), "Sign out all devices" really signs out everywhere, and a household invite works again (it sent a column that does not exist).
- **The demo catches up with December** (`20261230100000`, data only, applied 2026-12-31). Brings every persona's screens up to 30 Dec and fills the newer features through the app's own functions: open refunds, disputes and tickets re-dated around today, four refunds decided and two order disputes closed (an escalated refund for Nimbus, the note dispute and the statement dispute stay open for the integration tests), the expired quote re-quoted; the Kenyan renewals sellers own reported with `report_renewal` as each seller (B-1); five shopper baskets paid the spec 38 way (`start_payment`, then the sandbox), one failed and one cancelled; stale orders moved on (S06 released through the hold path); SmartBuild's October invoice paid on the payment page (its July requisitions stay pending for the tests; its new demand needs a second approver with a sign-in, which the demo lacks, so it is skipped); sandbox Visa 4242 and Mastercard 4444 saved through the tokeniser; a December top-up per shopper; business units and unit rules for SmartBuild and Harbourpoint; two Harbourpoint reorder lists; December usage for SmartBuild and a Beacon data meter on Harbourpoint's SIM estate; buyer protection on in India and Kenya, with one problem reported; a SmartBuild TMF sandbox application (TMF620 and TMF648, no listener); Harbourpoint assigned to Beacon with two requisitions raised and decided signed in (its rules allow self-approval) and delivered today, attributed to Beacon (commission arrives with the settlement lines once buyer protection releases them, about 7 days), and Wanjiru referred by BEACON-KE before her basket; a device plan for Priya; reminder rules and steps on the dated events (B-3), consent and an SMS STOP, this pass's sandbox messages played to delivered; June to October statements approved and paid (a demo fix: no payout record behind them), November approved, GL July to November closed, Q3 withholding certificates filed. Priya's July bill and BILL-450031's August bill marked paid with no payment record (a demo fix); Wanjiru's two July bills stay open for the two-currency test. Every handler re-raises SQL mistakes (42703, 42883, 42P01, 42804, 42702) instead of NOTICEing them. Skipped, with the reason in the migration: the TMF listener (Vault secret), declined and referred finance applications (the sandbox decides by cents), the attribution dispute (needs a second reseller), a clawback, raising SmartBuild's credit limit.
- **Security hardening, part 9 (partial): client, deployment and supply chain (spec 38, SEC-12, 18, 19, 20, 21, 25, 29, 31, 32, 34, 35)** (no migration; redeploy the Edge Functions, see "Edge Functions: imports and the lockfile"). The demo logins (accounts, passwords, persona cards, Aventa ID stand-ins) move to `src/demo/` behind `VITE_DEMO_LOGINS=true` and a dynamic import, so a production build has none: `npm run build:prod` checks, and CI runs it; the seed script needs `ALLOW_DEMO_SEED=true`. **On merge: set `VITE_DEMO_LOGINS=true` in `.env` and the hosting environment, then rebuild**, or the demo shows the real sign-in form; the demo accounts' password refusal works either way. Every dynamic link goes through `safeExternalUrl` (`src/lib/url.ts`: https, no credentials, no private or local host, an allowed host): a financier's links only on its own hosts, KB downloads, the clearance verification link only on a tax authority's domain, signed storage links, TMF spec downloads. CSV exports put `'` before a cell a spreadsheet would run as a formula. the build writes `dist/_headers` with the CSP and security headers from `VITE_SUPABASE_URL`, and `vercel.json` sends the CSP report-only (see "Hosting and security headers"); the payment pages' scripts are listed in `docs/security/payment-page-scripts.md`; the KB player iframe is sandboxed; the prototype pages move to `docs/prototype/`; the dev server binds to localhost. Edge Functions import exact inline `npm:` pins (financing and notify move from supabase-js 2.45.4 to 2.110.9: redeploy and smoke-test them), are all declared in `config.toml`, answer generic errors with a request id, and the financing adapter calls and keeps URLs only on the provider's hosts. CI: `contents: read`, a blocking production `npm audit`, gitleaks, a CycloneDX SBOM, Dependabot. The unused `react-router-dom` is removed (package.json and the lockfile), which takes the production audit to zero high. Deferred: self-hosted fonts, `deno.lock`, actions pinned by SHA, and the toolchain upgrades (vite, vitest, jsdom, sharp).
- **Security hardening, part 3: wallets, refunds and invoices move through functions (spec 38, SEC-02, SEC-05, SEC-08)** (`20261229300000`, applied 2026-12-30; deploy the app built from this branch right after, because the old app writes wallets, refunds and invoices directly). No client role writes `wallets`, `wallet_ledger` or `wallet_closures` any more (the owner and operator write policies are dropped; SELECT stays). Money leaves a wallet through `spend_from_wallet` (the owner, or a company member whose role pays; the wallet locked `for update`; promo before cash; "Not enough in the wallet" when short; once per reference) and pays a basket through `pay_with_wallet` with the new `aventa_wallet` method, which spends and settles in one transaction (no sandbox or provider can succeed a wallet payment). Points redeemed for wallet credit are credited by `credit_wallet_from_redemption` from the loyalty row, once; a wallet return is scheduled and reopened by `request_wallet_return` and `cancel_wallet_return`, and marked paid by `mark_wallet_return_paid` (billing at full). Refunds are raised only by `request_refund(line, reason, detail, amount, evidence)`: the buyer's own line (a business's paid invoice line, never the order line too), in a state that can be refunded, at most what the line was paid less its refunds not declined (two requests at once are taken in turn), with the seller, amount and decider from the server; it approves itself only under the threshold counted over the line's claims, or for a duplicate the payments prove. `apply_refund_to_settlement` caps at what the line was paid less what other refunds applied, and `guard_refund` stops a seller changing who pays or undoing an auto-approval. A business member whose role approves finance or administers the account pays an invoice on the payment page (`start_payment('invoice', …)`, at the invoice's open amount, one payment at a time, not on credit or on account; others are told to ask them); the payment marks it paid, once, and a late or second payment is failed with a refund due. Billing marks a bank transfer paid with `mark_enterprise_invoice_paid`; a trigger refuses any other client route to `paid`. Queries go through `dispute_enterprise_invoice`. Orders › Refund at the provider now lists late-captured top-ups and invoice payments too, saying what each paid for (part 2 minor N1).
- **Security hardening, part 2: payments are decided by the server (spec 38, SEC-01, SEC-06, SEC-13, SEC-30)** (`20261229200000`, applied 2026-12-30; the `payment-webhook` Edge Function is deployed by hand once a payment provider is chosen, see "Payments" above). The browser no longer decides a payment. `settle_payment_attempt` keeps its signature but answers 42501 "A payment's result comes from the provider, not the browser." to anything but `cancelled`; only `ingest_payment_event` (service role, from the signed webhook: deduplicated per provider event, a stale event refused, an amount or currency mismatch failed and the operators alerted) and, in sandbox mode, `payment_sandbox_simulate` (the attempt's owner, a sandbox attempt) settle a payment. Attempts are created only by `start_payment(purpose, ref, method, expected, topup)`: the amount comes from the server (a basket's orders, a wallet's limits), and a total more than half a cent from what the shopper saw is refused with "The price changed. Refresh the basket and check the new total." The client insert policy is gone. Basket orders are priced in the database: each line from the price book for the order's currency (bundle parts keep their selection's price), each order's subtotal, tax and total from its lines by the basket's own rule (`basketMoney`, pinned on both sides by the same figures), no promotion (checkout applies none). Checkout now writes its orders first and starts the payment at their total. New `payment_settings` (starts in sandbox; never back from live; never live while a sandbox payment exists or no provider is verified), `payment_providers` (the sandbox PSP only; no live PSP is chosen), `payment_events` (service role only, no personal or card data); every existing attempt is marked sandbox, and UPI IDs and M-Pesa numbers already stored are masked. The instrument label is built on the server ("card ending 1234", "UPI pri…@okhdfcbank", "M-Pesa •••• 1234"), and a PAN-shaped guard (`!~ '[0-9]{12,}'`) sits on attempts and saved cards. Saved cards are provider tokens with brand, last four and expiry: "Add a payment method" has no number field (sandbox: `payment_sandbox_tokenise`; live: the provider's own page), and primary and remove go through `set_primary_payment_method` and `remove_payment_method`. The payment page shows `SandboxCardForm` only in sandbox mode, under "Sandbox: this is not a real card form. Do not type a real card number.", sends nothing typed, and waits for the attempt's outcome from the server; in live mode it shows the provider's hosted-fields container (`src/lib/payments/cardEntry.ts`). Net banking asks for no customer ID or password. New Operator › Payments: the mode badge, the switch refused with its reason, and the providers. After applying, walk a demo checkout and a wallet top-up in sandbox, and check that a browser call of `settle_payment_attempt(…, 'succeeded')` answers 42501.
- **Security hardening, part 1: signed out runs nothing it should not (spec 38, SEC-03)** (`20261229100000`, applied 2026-12-29): every SECURITY DEFINER function in `public` stops being executable by `anon` and through `PUBLIC`, except the ones on the new allow-list table `anon_callable` (each with its reason: the persona helpers and other functions that policies and anon-readable views call, the applicant, registration and Telco sign-in RPCs, and `sso_begin`/`sso_signin` until part 7). The migration writes the list out and completes it at apply time from the database's own policies, views and dependencies, so the signed-out storefront cannot lose a function it reads. Whatever `authenticated` and the service role could run before, they still can. Default privileges change too: a function created from now on is executable only by the roles its own migration grants, so **every new function's migration must `grant execute` explicitly** (definer or invoker, policy helpers included). New `has_capability(capability, level)` and `require_capability(...)` (none < read < scoped < full; 42501 "Your role does not allow this (needs integrations at full)"). The functions that had no caller check now check it: the order-manager pushes (`com_send`, `com_poll`, `push_to_com`, `com_state`: the scheduler or integrations at full; `com_context` and `com_payload`: integrations at read, with the customer's name, e-mail and MSISDN masked unless the role holds `pii.view_pi`), `set_channel_secret` and `test_channel` (integrations at full), numbers (`assign_number`: inventory at full, or anyone else a retail number for themselves with no account or their own; `release_number`: inventory at full, or the number's own user or account), stock (`receive_units`, `despatch_units`: inventory at full or the product's seller), `publish_due_listings` (the scheduler or listings at full publish everything; a seller only their own), and `expire_stale_payments` (the scheduler or billing at full expire everybody's; anyone else only their own). `claim_number`, `hold_number`, `open_dispute`, `raise_partner_charges`, `roll_renewals` and `sweep_test_shoppers` are internal only (the register integration test now sweeps with `SUPABASE_SERVICE_ROLE_KEY` from the test environment, and leaves its shoppers with a warning without it). Anon also loses its default grant on `order_part` and `account_credit_position`, which only signed-in screens read. Nothing changes for pg_cron, `run_nightly`, the Edge Functions or the four personas, but an operator role below the level a function now asks for is refused: Retry on the order-manager pushes needs integrations at full, and the catalogue's publish-on-load does nothing for a role without listings at full. After applying, check that the output ends "SPEC 38 PART 1 SELF-CHECK: passed", read the NOTICE that lists the functions kept for anon because a policy or view needs them, and open the storefront, registration and Apply to sell signed out. Then run `signedOut.integration` (anon is refused the closed functions and still runs the signed-out ones).
- **Channel and reseller sales, phase 1 referral (spec 35)** (`20261225100000`, applied 2026-12-29 after `20261224100000`): a live partner applies for the reseller role (Partner › Trade › Reseller programme; steps from the new `reseller` audience of onboarding requirements), the operator clears the steps, agrees a payout plan (Commission plans, kind Payout: CP-CHAN-STD, -DEVICE, -SAAS seeded) and activates it. A shopper or business who signs in within 30 days of following `/?ref=CODE` is referred; their first paid order (or a business subscription's first paid invoice) makes them the reseller's customer for 12 months, moved on by every paid attributed sale, so an abandoned unpaid basket changes nothing; the operator can also assign a business, and proposes each reseller's payout plan from Partners › Reseller programme (Propose plan). Orders and business subscriptions are stamped `channel` direct or reseller when they are placed, and no client can change it afterwards (the spec 22 `channel` risk signal is now available). Once the seller's line is written and not held (so a protected sale earns at release), the reseller gets its own `SL-RC-` settlement line: the plan's rate at its 12-month attributed value on the sale value without tax, capped at the marketplace's commission on that line, and clawed back to it if settlement later prices that line lower (uncapped on Aventa's own items), posted Dr 5040 Reseller commission Cr 2010; subscription months earn for the plan's recurring months; a refund within 180 days claws back in proportion. The seller's line, rate, fees and net never change, and seller volume and the sales reports leave reseller lines out. Resellers see customers as company names or a per-reseller shopper code, sales, links and disputes; the operator has Partners › Reseller programme (resellers, applications, customers, disputes); sellers see a Channel column on Orders; a business sees "Your reseller" on its profile with Ask to end. No new nightly job. Beacon Reseller Co is enrolled on CP-CHAN-STD with links BEACON-KE and BEACON-IOT. After applying, check that the output says "SPEC 35 SELF-CHECK: the behaviour checks passed on ZZ fixtures", not a notice that the behaviour checks were skipped.
- **6D Technologies brand**: navy, orange call to action, teal, Poppins, AA-checked (see Branding).
- **Tidy tables, filters and dashboards (spec 18)**: one alignment rule set for every table (`Td kind`), row actions with a "More" menu (`RowActions`), one-line `FilterBar` with date ranges, KPI cards with a per-currency breakdown, charts in `src/components/ui/charts/`. Every operator screen and the three dashboards are done, and so is the whole seller console (selling screens, plus Settlement, Settlement plan, Statement lines, Details, Developer, Integrations, Support, Onboarding, Team and audit, Notifications). The whole business-buyer console is done too (buying screens, plus Agreement, Billing, Wallet, Support, Team, My details, Subscriptions, Notifications and the shell), with every total shown per currency. The shopper's account and order screens are done too (account, orders, subscriptions, rewards, wallet, addresses, stock watches, notification preferences). The storefront browse and checkout pages are on the design tokens too (colours, sizes, radii). The storefront's hover effects are now CSS (keyboard focus rings included), dark-surface colours use on-dark tokens, and the login, header and footer use the shared controls. Storefront layout now uses named, reusable classes on the spacing scale (about 150 shared `c-*` utilities plus screen-prefixed classes), with small-screen rules on the pages that needed them.
- **Filters on log screens**: Scheduled jobs (date range up to 90 days, job, status), audit trail, notifications log, dunning, settlement statements, tickets.
- **Bundle prices per product**: in Compose a bundle each product has its own price between the seller's floor and its normal price; the bundle price is the lines added up (`20261127300000`).
- **Basket rules and scheduled reminders (spec 19)**: pending / abandoned / cleared days per market (Baskets › Basket rules); notification rules on dated events get n−x / n+x steps per channel (Notifications › Rules › Schedule), sent by the nightly `reminders` job (`20261127400000`).
- **Spec 13/14/17 follow-ups** (`20261128100000`): a payment that does not match its orders is refused and listed under Orders › Refund at the provider (Mark refunded, audited); a seller's part move restates the order header and a part cannot be moved to another order; part-month and `-S2` subscription billing; a scoring fault leaves a trace (Risk › Not scored); band labels; sellers never see fraud-cancelled orders.
- **Bill sections and bill adverts (spec 20)** (`20261128200000`): Finance › Bill templates gets a Sections tab, where each section is Required by law, Mandatory or Optional (the database refuses a template missing a mandatory section), and a Bill adverts tab, which places storefront banners on bills by market, audience, dates and priority. Adverts never appear on dunning, final or overdue documents, and real bills use the same pick as the preview.
- **Risk rules the operator manages (spec 22)** (`20261205100000`): Risk › Rules switches a rule on or off at once (audited); "Add rule" builds a rule from a catalogue of signals (order total in USD, account age, failed payments, payment method, market and more; accounts: refunds, disputes, overdue invoices, orders in 30 days) with a comparison, value, points and an optional per-item cap, previewed in plain words; rules are retired and restored, never deleted. The 17 built-in rules score exactly as before.
- **Ticket SLAs from the central ticketing system (spec 24)** (`20261205300000`): Tickets & SLA shows each ticket's first-response and resolution clocks (elapsed against target, time left or overdue, paused time), its escalation level, the next escalation and the history; the queue has a Time left column and On track / At risk / Breached / Paused badges. Platform › Ticketing connection holds the link to the central system (goes live only after a passing test; secret hint only) and shows the escalation matrix. Until a live connection syncs, every figure is a labelled local estimate. Escalate goes through an outbox the integration claims; an unconfirmed request expires after 30 minutes and can be retried. Business buyers and shoppers see reply-by and resolve-by times on their own tickets.
- **Commission agreed per category (spec 23)** (`20261213100000`): Operator › Partners › Commission plans manages versioned plans (a change to the rate, ladder or model makes a new version; retire, never delete). Each seller has one agreed plan per approved category: the desk proposes, the seller accepts (rate effect shown), and the Agreements step can't clear until every requested category is agreed (a waiver needs a second operator). Settlement prices each unsettled line at its category's agreed plan; existing sellers settle exactly as before.
- **Notification placeholders (spec 26)** (`20261214200000`): Notifications › Placeholders lists every `{key}` a template can use — where its value comes from (the event, the recipient, or a fixed value such as the support email), which events provide it, its sample and whether it carries personal data. Add, edit, and retire with a reason (refused while a live template uses it). The template editor only offers keys the rule's event provides and warns about the rest; the database fills fixed and recipient values (`notification_fill`).
- **E-invoicing authorities (spec 27)** (`20261214300000`): Bill templates › Statutory clearance shows each market's authority with its connection (endpoint, auth, secret hint only, sandbox or live, last call) and the last 30 days of clearances. Rules can be changed from a date (only the changed rules are stored and merged in when it comes), an authority can be added for a market without one (sandbox until its connection passes a test) and paused rather than deleted (documents queue and are sent on resume). A twelfth nightly job, `tax-rules`, applies dated changes before invoices are raised. `clear_einvoice` is now operator or scheduler only.
- **Personal data masked by role and persona (spec 25)** (`20261215100000`): personal fields are tagged PI or PII on Governance › Data protection, each with a masking rule (partial email, last 4, initials, city only, hidden, hash) and a visibility grid per operator role, per seller serving the buyer and per business colleague (Full / Masked / Hidden; the data's owner always sees it in full). Masking happens in the database through `<table>_protected` views; tagged columns are closed on the base tables. An operator without the right asks to see a value with a reason (PII needs a second operator's approval); every unmask and every read of an unmasked PII value is logged. Operators are now linked to their login by `operator_users.user_id` (Roles & Users › Link login) — roles and audit names follow that link, never an email.
- **Reports (spec 28, part 1)** (`20261215200000`): Operator › Reports — revenue by market and month (tax, gross incl. tax, net of tax), commission by seller and category against the plan agreed on each line's date, settlement statements and payouts (paid out and payable apart, in the payout currency), receivables ageing by days past due, refunds and disputes, and e-invoicing clearance. Each has filters, totals per currency computed in the database over every row, a chart, a sortable table up to 5,000 rows (it says when capped) and CSV export; filters can be saved as named views.
- **Every sale reaches the seller's settlement and the ledger (spec 15)** (`20261216100000`): a settlement line is written when an order part is delivered or activated (one per order item, never twice), and for each seller's monthly subscription charge. Commission comes from the plan agreed for that category on the sale's date; amounts are converted to USD at the order-date rate, or held until a rate exists. The seller remits the sales tax, so the seller is owed the net. Refunds adjust an unsettled line or add a refund line; a line falling in an already-settled period moves to the open one (`late_from` keeps the date). Every line posts a balanced ledger entry. Settlement gains a "Not yet settled" view (held and late lines), and sellers see their held lines. The migration backfills delivered parts since 2026-08-01, so the next run pays a large one-off catch-up.
- **Reports (spec 28, part 2)** (`20261216200000`): Operator › Reports gains Operations — orders by status and stage with time to fulfil, ticket SLA (met, breached, at risk, median first response), the onboarding funnel with days in each stage, and risk (held and flagged orders; account bands by the month last scored). Sellers get Reports: sales and commission by category, fulfilment times, and their settlements and refunds. Business buyers get Reports: spend by cost centre, category and seller against each cost centre's quarterly budget (spend inside that quarter only; `2026-Q3` and `Q1 FY27` quarters, FY27 being the year that ends in 2027), requisition approval times, and receivables ageing. Each report reads only what row-level security lets the viewer see, plus an explicit own-account check for business spend.
- **Reorder lists (spec 29)** (`20261216300000`): Business console › Reorder lists — named lists of products and quantities shared by the account ("Monthly site consumables"), made from a past order, a requisition, from scratch, or with "Add to list…" in Browse. Add to requisition puts every line into the requisition panel through its usual path (today's price, stock, approvals and budget unchanged); a line that can no longer be bought is skipped and named, never replaced. When every added line names the same cost centre it is suggested on the requisition. Lists keep no prices. Requisition-raisers edit; read-only users view; a colleague's change is never silently overwritten.
- **Pay on account (spec 30)** (`20261217100000`): business buyers pay on account with net terms. The requisition panel has a Paying section showing available credit (limit less what is owed and committed) and the estimated due date from the agreement's days to pay; an approval over the limit, on an account with an overdue invoice, with credit refused, or with no exchange rate to measure it, is held for finance (never refused), with the reason shown in Approvals and Credit › Held. Exposure counts every open item converted into the account's currency at the latest rate, and the limit is compared in the same currency. Contracts carry Days to pay; Credit › Who owes us shows overdue and terms. On-account sales debit accounts receivable (1100) and clear to the bank when the invoice is paid. Credit figures are readable only by the operator, the nightly run and the account's own users.
- **Settlement never stops for one seller; sellers see their own data** (`20261217200000`): the nightly settlement run catches one seller's fault and carries on for the others, and settles every closed period a seller has not been settled for, oldest first. A statement that would pay a negative amount pays 0 and carries the shortfall forward, deducted from later payouts until recovered (never paid twice, never a negative payout); "due" totals add what each statement pays. Notes go only on a seller's latest statement, and only the operator or the nightly run applies them. Seller Performance, Team and Audit show the signed-in seller's own records (no more Nimbus data for everyone); the storefront and business catalogues offer only what the market may buy, in its own currency. Run records say when they finished.
- **Business units (spec 31)** (`20261218100000`): a business account becomes a tree of units (up to four levels) under one root, each cost centre in a unit. Each user has a home unit; their role applies there and below, never above or in siblings. A unit's rules can only tighten the account's (lower threshold, security sign-off, no self-approval, stricter off-contract), and only the root changes the account's own rules. Requisitions, orders, subscriptions and cost centres are scoped to the user's subtree plus what they raised themselves; credit, price books, reorder lists and invoices stay account-wide. Team & Roles gains a Business units card and drawer (with a warning before moving someone), approvals and the business reports gain a unit, and the operator has a read-only Units drawer. Every account starts with one root unit holding everyone, so nothing changes until units are made. Placing a requisition's order now checks who is asking.
- **TM Forum Open APIs (spec 34)** (`20261222100000`, applied 2026-12-29; Edge Functions `tmf-api` and `tmf-hub-dispatch` deployed 2026-12-29, the dispatcher's cron job running every minute): TMF620 Product Catalogue v5 (read-only: catalogs per market, categories, offerings including bundles, specifications, prices including an account's own price, to that account only), TMF648 Quote Management v4 (a business account raises, accepts, rejects and cancels spec 6 quotes; a seller reads the quotes routed to it; accepting does not add to a requisition) and TMF668 Partnership Management v4 (read-only, not TMF650: requirement versions as partnership specifications, each seller's onboarding state, gates, markets and category agreements, with no contact, bank or reviewer names). OAuth2 client credentials over the existing keys, an opaque one-hour token (only its hash is kept), and one integration user per application, so RLS decides every row; five failed token requests in ten minutes lock a client id. Filtering, `fields`, paging (206 with `X-Total-Count`), TMF errors, merge-patch, sandbox writes rolled back (`X-Sandbox: rolled-back`). Listeners (`POST /hub`) get signed events (`X-Aventa-Signature: sha256=…`) from an outbox, read as the listener at send time, retried after 1, 5, 30, 120 and 720 minutes. Business accounts and the desk can now own applications (`api_applications.owner_kind`); the application contact is tagged personal data and read through `api_applications_protected`. New screens: Business console › Integrations, Listeners on the seller Developer screen, Operator › Developer › TM Forum (outbox with Retry, token failures). The nightly table is unchanged.
- **Notifications are delivered (spec 37, phase 1)** (`20261224100000`, applied 2026-12-29): email, SMS, push and WhatsApp are sent for real. The notification log is the queue: a routing trigger (`notification_route`) takes every external row, including the ones `enquiry_send`, `run_reminders` and the escrow reminders still write as "No gateway is connected", and decides its class (transactional, service, marketing), consent (marketing needs a dated opt-in; a stopped kind gets no non-mandatory message; a mandatory one is moved to another chosen kind or in-app), gateway, address, quiet hours (IN 21:00–09:00, AE 21:00–08:00, KE 20:00–08:00, service and marketing only, never email) and time to live (24 h, marketing 12 h). Sandbox is the default mode: one sandbox gateway per kind answers inside the database every minute (an address ending 13 fails, 77 fails twice then goes, WhatsApp reaches read), labelled "Sandbox: simulated" everywhere. Live mode is refused until every kind in use has a verified live gateway; a live gateway is verified only by a provider ping, and keys live in Vault (`notify_<gateway>_api`, `_webhook`), never in a table (`secret_hash` is no longer written). Retries at 1, 5, 30 and 120 minutes, failover after the gateway's attempts, five in all; a circuit opens after ten failures in five minutes. SMS segments follow the encoding (GSM-7 160/153, UCS-2 70/67); the billed figure is kept beside the estimate, never converted. `notification_log.recipient` is tagged (spec 25) and screens read `notification_log_protected`. Operator › Channels shows the mode (Switch to live lists what blocks it), the day's KPIs, each gateway's key status (hint and date only), webhook URL, health and circuit, with Test connection and Test send; Notifications › History is now the Delivery log (gateway, hint, class, attempts, estimate and billed cost, a timeline drawer, Retry now). Each persona's preferences page states the quiet hours, lets a recipient stop or resume a kind, and takes dated consent to marketing. Edge Functions `notify-dispatch` and `notify-webhook` (six adapters: Route Mobile HTTP, Twilio, SES v2, SendGrid, FCM v1, Meta WhatsApp) are written, not deployed: see Deploying delivery below.
- **Device financing through third-party financiers (spec 36)** (`20261220200000`, applied 2026-12-24): a shopper can pay for a basket of devices monthly with a financier, who is the lender (decides credit, owns the loan, collects the instalments); the marketplace only pre-screens for eligibility and integrates. Checkout's "Device plan: pay monthly" shows each term's nominal APR, monthly amount, total payable, cost of credit, fees and representative example up front; the financing step names the lender and what is sent, asks for consent, and shows the binding offer to accept. A labelled in-database sandbox financier makes the demo work with no Edge Function (approves any amount, declines .13, refers .77; a referral holds the stock for up to 48 hours and is decided from Operator › Finance › Financing). Account › Plans lists open applications (accept or cancel) and plans as the financier reports them. Operator › Financing: connections (live only after a passing test; the sandbox never goes live), rate card with its APR check, applications, plans in arrears, integration health (retry or ignore events, retry or drop calls), reconciliation with Record payout and Accept difference. Ledger: 1150 Due from financiers and 5050 Financing discount; activation posts the plan's price to 1150 and a matched payout clears it; a cooling-off withdrawal books the buyer's debt to 1100 (`financing.withdrawal`). A fourteenth nightly job, `financing`, before `settlements`. Edge Functions `financing-webhook` and `financing-dispatch` are written, not deployed (see their READMEs).
- **Usage-based and tiered billing (spec 32)** (`20261219100000`, applied 2026-12-23): a business subscription can carry meters (data, storage, messages), each an allowance per unit plus graduated tiers over what is used beyond it. A listing's offer (`product_meters`, per currency) is copied onto the subscription as its contract from a month start. Usage comes in through `record_usage` (sellers for their own subscriptions, the operator, or the integration), idempotent by external id, each record answered on its own, with corrections that replace a record and a log of every batch. A thirteenth nightly job, `usage`, rates each ended month before `invoices`; usage rides on the month's `-S` invoice as usage lines, corrections after invoicing come as adjustments or credits (never taking an invoice below 0, and a 0.00 one is paid on issue), and an account whose usage cannot be rated is billed flat on the third night. Usage lines settle to the seller as `SL-U-` lines and credits reduce them through the refund rule. New screens: the buyer's Billing › Usage this month (and Dispute this usage on a line), the seller's Usage (Meters, Records, Ingest log) and the operator's Usage beside Collections; the bill prints Usage and Credits sections, and a usage report joins all three Reports screens. Demo: SUB-7783 (data) and SUB-7784 (archive storage) are metered from December 2026. Flat subscriptions bill exactly as before.
- **Escrow-style buyer protection (spec 33)** (`20261221100000`, applied 2026-12-24): in a market where the operator switches it on (Operator › Buyer protection › Terms; every market starts off at 0 days, and switching on tells that market's live sellers), a delivery from a seller is protected from the day it is delivered or activated: the buyer's money is held and the seller's settlement lines are held with nothing posted, until the buyer presses Received as described (or Working as described), the window passes (the fifteenth nightly job, `protection`, after `risk`; `financing` stays just before `settlements`), or the marketplace decides. Report a problem (not received, faulty, not activated; six words) opens a marketplace-owned case that freezes the payout; the operator decides on Buyer protection or from the Disputes desk: release, refund in full (no commission, nothing posted), refund in part (commission only on what the seller keeps) or send again (a fresh window). Shoppers and business buyers (members who can raise requisitions) see the badge on their orders; sellers see "Paid – held until" on orders and protection holds apart on Statement lines; Not yet settled leaves them out and links to the queue. A part refund stays off the commission base through the run's repricing (`commission_relief`), a delivery refunded in full is never written again, and on a reverse-charge or exempt account a protection holds the untaxed price the invoice bills. Money held under protection stays off the ledger until release.
- **The holdback and the minimum payout hold money back** (`20261219200000`, applied): a statement raised from now on keeps its holdback (sales in the last `hold_days` of the period, never more than the period has) and any payment that converts to less than the contract's minimum payout (tested in the payout currency), and carries both out; the next statement pays them, once. A debt still carries and is recovered as before, and wholesale can take a payable carry but never the holdback. Cut-over: every statement already on file is marked `carry_paid` (its holdback went out with it), so its positive carry counts as 0 and nobody is paid twice; open statements on file close on the old rule. The seller's statement, reconciliation and running-period card, and the operator's accruing card, say "Held back until <date>", "Below the minimum payout, carried to next period" and "Carried in from last period (held back or under the minimum)".
- **The demo catches up and fills in** (`20261218200000`, data only): the demo calendar brought up to December (orders, renewals, bills, deadlines, tickets, notifications), the Kenyan seller (Beacon), buyer (Harbourpoint) and shopper screens filled, order risk scores, e-invoice clearances for Sep–Dec business invoices, delivery dates and tracking on order parts, regional onboarding requirement sets published, help articles published or retired, reorder lists for SmartBuild and Meridian, stale overdue invoices settled (one kept on SmartBuild), and the test leftovers removed (422 repeated reward rows, 6 stub orders). It goes through the app's own functions with every guard on, and is all or nothing.
- **Reverse-charge and exempt sales in the ledger** (`20261220100000`, applied): a business order on account for a reverse-charge or tax-exempt account is settled at the untaxed price, the same figure the invoice bills, so the receivable (1100) clears to zero when the invoice is paid and the bank (1010) matches what arrived. The seller is owed the untaxed price less commission and fees worked out on that price, and the line's tax is 0. Lines and invoices carry a `tax_basis` (standard, reverse_charge or exempt). A line written before its invoice uses the account's flags; if a flag changes before the 1st, invoicing re-taxes the line. An unsettled line is rewritten in place. A settled one is never touched: an `SL-TB-` correcting line in the seller's open period takes back the tax, commission and fee, and the next run settles it (a statement pushed below zero carries the shortfall forward). The migration re-taxes every existing line on account, states the total per seller and currency before anything moves, tells each affected seller once (in-app) and writes one audit row. On Statement lines, the seller sees "Reverse charge — the buyer accounts for the tax" or "Exempt — no tax due", Tax shown as "—", tax corrections linked to the sale they correct, and a `tax_basis` column in the export. Retax faults appear in the operator's Not yet settled view.
- **Delete asks first**: deleting a channel, promotion, storefront banner, notification rule, ticket, role, user, warehouse, settlement statement or duplicate order — and, for shoppers, a payment method, address or stock watch — opens a confirmation naming the item.
- **Ticket action bar and requirement drawer**: the reply actions on a ticket are one aligned line; onboarding documents are Mandatory, Optional or Conditional.
- **Onboarding steps and documents by region (spec 21)** (`20261201100000`):
  - Onboarding › Requirements manages versioned requirement sets per audience (sellers, businesses, shoppers) and market, with Default as the fallback.
  - Each document carries a regulatory reference, a condition, a validity period and a sensitivity flag, and a draft is diffed and previewed before it is published.
  - A version can ask everyone already approved for a new document, with a deadline. The application form asks for the documents of the version it started on.
  - Each document is Mandatory, Optional or Conditional (the condition is asked only for Conditional).
- **Dashboards** (operator, seller, business buyer):
  - Every figure is computed from real data, and every invented one is gone.
  - Each has four key figures, money split by currency, a Needs attention list that links to the right screen, and accessible charts.
  - Seller sales count paid orders only. The commission tier uses the seller's real 12-month volume.
  - A figure that fails to load says so instead of showing zero.
- **Coming next**: the partner, enterprise and storefront screens; then GDPR masking, notification placeholders, e-invoicing authorities, reports. The full queue is in `docs/superpowers/backlog.md`.

## The journeys work end to end

These are stateful, not click-throughs. Every action mutates the shared dataset, and the change appears wherever it should — including in the other three portals, which read the same records.

**Partner onboarding — seven gates.** `partner.html → Onboarding`. The partner is mid-way through adding a second marketplace. Resolve the failing fulfilment webhook, then the sandbox order: the technical gate only closes when *both* tasks on it are done, at which point compliance review opens and the security questionnaire unlocks automatically — it is locked until then. Answer it, then publish. The partner goes live, gains the Security Marketplace, the nav badge clears, and the new marketplace becomes selectable in the listing wizard.

**Product onboarding.** `partner.html → New listing`. Six steps. Typing a price recalculates the commission split live without stealing focus from the field. Submitting creates a real product record and a real review-queue entry — open `operator.html → Catalogue` and it is waiting there. Submitting without a name or a price is refused and returns you to whichever step is incomplete.

**Catalogue governance.** `operator.html → Catalogue`. Approving publishes the listing to the live catalogue; rejecting marks it rejected and removes it from the queue. The listing that breaches content policy 7.4 has Approve disabled — reject or query only.

**Consumer purchase.** `consumer.html`. Add a handset and a streaming subscription, then check out. Two orders are created on their correct pipelines — five stages for the shipped handset, four for the instant entitlement — and a subscription starts and appears under Subscriptions. Cancel it and access runs to the paid-to date with auto-renew off; pause it and billing stops; restart it and it comes back. A failed delivery can be rebooked and re-enters the pipeline.

**Enterprise requisition.** `enterprise.html`. A basket becomes a requisition, not an order. MDR seats trigger IT sign-off; a $2,450 bundle triggers finance approval; anything under the threshold with no security in it orders immediately. Approving in `Approvals` places the order, adds seats to the existing subscription, and moves budget consumed. Declining places nothing. Seats can be assigned and licence counts changed, with the monthly charge following.

**Inviting a partner.** `operator.html → Partner onboarding → Invite a partner`. The form asks who the invitation goes to and will not submit without a company name, a named contact, a valid email and at least one marketplace. Sending it creates a real partner record at the application gate, raises a task owned by them, and the toast names the recipient. The queue row shows who it went to and when, and offers Resend rather than a generic chase.

**Operator onboarding queue.** `operator.html → Partner onboarding`. Clear Northwind Mobility's gates one at a time; clearing the last one takes the partner live and adds them to the partner directory. An invited partner can be driven the same way.

**A partner adding a second marketplace.** `partner.html → Onboarding → Add a marketplace`. Only one application runs at a time, so the dialog explains what is blocking if one is open. Once clear, applying for a new marketplace carries KYC and the verified settlement account over and opens at the agreements gate — an existing partner does not repeat due diligence.

**Settlement run.** `operator.html → Settlement runs`. Approving the run requires typing APPROVE. Statements move to approved and stay unpaid until the cycle date, because approving is not paying. Individual statements can be approved on their own.

**Renewals, and the half of them nobody here runs.** `operator → Renewals`. The run charges the cycle and moves the date for the lines Aventa sells, refuses a date in the future, refuses a subscription that ends before it renews or has auto-renew off, and finds its own charges rather than raising them twice on a second run. What it does **not** do is renew a subscription somebody bought from a seller — that seller takes the money on their own system and reports it, so the run lists those under *waiting on a vendor* with the seller named and the days late banded watch / chase / escalate. The seller's own `partner → Renewals` reports the cycle that is due, one at a time, against their own reference; the operator can record one taken by email or on a call, and the row says the marketplace filed it on their behalf. A seller sees the subscription and never the subscriber, which the database enforces rather than the screen. Nothing here takes money: a raised cycle waits for the bill covering its period.

**Reading the invoice before the money moves.** Any statement row opens the **self-billing invoice** itself: document reference on the configured numbering pattern, the period and terms actually in force for that partner, every SKU that sold with order and unit counts, the deduction stack from gross to net, and the tax treatment. The order lines reconcile to the statement gross to the cent — that is the point of the screen. Approval sits inside the document rather than beside a row, and a statement with an open dispute shows the approve button disabled with the reason, because held is a state, not an oversight. The same document is what the partner sees under their own Settlement screen.

**Product media.** *Details and media* in the listing wizard is a real media manager: several images plus a video and a datasheet, with a primary image that drives the card and search result, drag-order via move controls, and per-item alt text. Alt text is **required** — a listing nobody can read is a listing some buyers cannot buy — and a listing cannot be submitted until every item has it and there are at least three images. One video per listing, eight images maximum. Placeholders are labelled by shot rather than filled with stock photography, because a stock image pretending to be the seller's product is worse than an honest gap. Media travels with the listing on submit instead of being discarded, and every existing listing already carries a set so the gallery is never empty.

**Partner integrations.** A new screen where the seller registers the endpoints the marketplace calls. Eleven events across fulfilment, catalogue, finance and support; per-endpoint method, URL, authentication, retry policy and timeout; and a coverage table that says which events have no enabled endpoint and are therefore simply not reaching anyone. Plain HTTP is refused because order payloads carry buyer data, and an unauthenticated production endpoint is refused outright. **Send a test call** is a first-class action and its outcome follows the endpoint's real state — the failing one fails, which is the point. The call log shows every attempt with its status, latency and body, so "we never received it" has an answer. Inbound API keys are managed alongside, scoped and revocable. The listing wizard's fulfilment step then picks which endpoint an order calls, and warns before publication if that endpoint is disabled or failing.

**Cost, list and sale price.** Three numbers rather than one. Cost is the floor, list is what the listing is worth, sale is what is charged today. The wizard shows the full stack — sale, commission, fees, what settles, cost, and the margin actually left — and refuses a listing priced at or below cost. The seller also chooses how far the marketplace may discount their price, from *none* to *down to cost*, and the screen states the lowest figure a promotion could reach as a result.

**Per-component bundle discounts.** In the operator's bundle composer each component now has its own discount, hard-capped at that component's own cost. Asking for more is clipped rather than accepted. The standing bundle rule applies on top, the blended margin is shown, and an override below the cost of the parts is **raised to cost on save** rather than merely flagged.

**The discount engine.** Promotions are conditions plus an effect plus a budget, and they genuinely evaluate: time of day (with a window that may cross midnight), day of week, date range, cart value, item count, marketplace category, buyer type, first order, and contracted-enterprise-only. Six ship, including an evening content hour, a basket-over-$200 rule and an enterprise 25-seat volume rule. The screen shows what applies **and what does not, with the reason** — "runs 20:00–23:00, it is 14:20" rather than silence. Non-stacking rules compete and the largest wins; stacking rules add on top. A rule that has spent its budget stops discounting rather than overspending, and the screen points out that to a buyer this is indistinguishable from a withdrawn offer. Above all, **no promotion may sell below cost**: every rule is floored at the cost of the goods it touches, and the total is floored again at the basket's cost. A demo clock lets a time-of-day rule be shown at two in the afternoon, and a basket simulator lets you change value, category, buyer and time and watch the rules fire. Discounts reach the consumer basket and the enterprise requisition, apply to recurring lines as well as one-off ones, and come off before tax — because tax follows the price actually charged.

**The reporting period actually switches.** The 90-day / 12-month tabs were decoration. There is now a trailing 12-month series behind them, and the last three months of it sum **exactly** to the live order set — so the two views reconcile instead of contradicting each other. Switching changes the totals, the growth comparison and the monthly chart. The 12-month figure is not the 90-day one multiplied by four: the marketplace was smaller a year ago, and the shape shows it. The screen states that order-level detail is kept for 90 days and everything before that is a monthly aggregate, so the tables below stay at 90 days whatever the tab says. Growth is computed against the equivalent preceding window; over 12 months there is no preceding 12 months, so it says *No comparable prior period* rather than inventing a percentage. The seller sees its own series, reconciling to its own gross and its own order count.

**The partner's onboarding Guide.** A real document: every gate with its owner, target in working days, whether it needs two reviewers, and the evidence it asks for, with the seller's current gate marked. It ends with the five things that actually catch sellers out — including that KYC and Agreements cannot be waived, so raising it with an account manager will not help.

**The partner's own application.** Each of the seven gates on *Application to join the Security Marketplace* opens what was submitted at it: why the seller applied and the volume they projected, the beneficial ownership carried over, the reused settlement account and treaty certificate, and at the open technical gate the actual webhook URL with the HTTP 500 failure stated rather than hidden. Gates carried over from the original onboarding are labelled as such and explain that an existing partner does not repeat due diligence. A gate not yet open says so instead of showing an empty form.

**Onboarding gates open their inputs.** Every gate 1–7 on the onboarding queue is a button. Opening one shows what the partner actually submitted at it — registered name and beneficial ownership at KYC, the signed terms and DPA at Agreements, the masked settlement account and treaty certificate at Bank & tax, the webhook URL and sandbox order at Technical readiness — plus who submitted it, who reviewed it, the evidence the gate demands with each item ticked or not, and whether the gate is waivable. Documents open in a viewer that states plainly that contents are not reproduced, because they are personal data. A gate not yet reached says so rather than inventing a submission. The same history is on the partner record for partners who are already live.

**Listing policy.** `operator.html → Catalogue → Listing policy` is a real grid: every rule against every marketplace category, showing enforce / warn / off and how many listings each is holding, plus the review settings per category and a route into the per-category editor.

**Commercial models.** A plan is a **model plus its parameters**, and the model decides which parameters exist. Switching the model in the plan wizard relabels the headline rate, swaps the parameter block, and hides the tier table entirely for a flat-rate model — so a wholesale plan is never asked about cooling-off periods and an introducer plan is never asked about logistics recharge. Seven models ship; **New commercial model** lets you define an eighth with its own parameter list, and it becomes selectable in the wizard without leaving it. Tier thresholds must increase or the plan will not save. New plans are created as drafts with nobody on them, and cloning a plan actually clones it.

**The seller's own bills.** *Previous bills* on the settlement screen opens every statement the seller has ever been paid against, split into outstanding and paid. Download is real: a CSV of the order lines and the gross-to-net deduction stack, named after the document reference. All statements can be pulled in one file. The operator-only route into settlement runs is not offered to a seller.

**Partner bills.** The partner record carries a bills block — cycle and terms in force, what is outstanding, and the recent statements. **See all** opens every statement for that partner split into outstanding and paid, each openable as the self-billing invoice and downloadable. A bill download is a CSV of its order lines *and* the gross-to-net deduction stack, because a partner reconciling a payout needs the lines, not a picture of a total. All statements can be pulled in one file, and the partner directory offers **Bills** straight from the row.

**First-party products and bundles.** `operator.html → Catalogue → Create a product or bundle`. The composer pulls the operator's own BSS catalogue — 17 products across mobile postpaid, prepaid, eSIM, fixed broadband, IoT connectivity, value-added services, add-ons and equipment — so nobody retypes a tariff. Pick components and the price is **derived**: 4% off per extra component, capped at 18%. You can override it, but an override at or above the parts is called out, because a buyer can do that arithmetic. A bundle with one component is refused. What is created is a first-party listing — sold by the operator, no partner, no commission, no settlement — and it goes live without queueing, since the operator is the reviewer. The product inspector breaks the bundle into its components and states the saving against buying separately.

**Defining a marketplace.** `operator.html → Marketplaces → Define a marketplace`. It will not submit without a name and a line of storefront copy. A new marketplace starts **closed to buyers**, with a policy copied from whichever existing one you base it on, and with nobody in it — the screen says so rather than showing an encouraging zero. The toggle on each card is real: closing a live marketplace needs CLOSE typed and states what happens to live listings, to recurring orders that keep billing, and to the sellers in it.

**Catalogue policy.** Each marketplace carries its own rules — ten of them, each set to enforce, warn or off. Enforce blocks publication; warn still appears on the reviewer's checklist but does not block. The editor shows what the policy is currently holding, and the listing review inspector links straight to the policy behind the check it just failed.

**Asking the seller a question.** `operator.html → Catalogue → review a listing → Ask the partner`. It names who the query goes to, pre-fills the issue, and refuses to send a query with no actual ask in it. Sending it records a real query against the listing with a due date in working days, and offers to hold the listing so the delay is attributed to the seller rather than to your desk. The next reviewer sees the open query at the top of the inspector.

**Gate policy.** `operator.html → Partner onboarding → Gate policy`. Owner, target days and dual control are editable per gate. KYC and Agreements cannot be made waivable — the dialog explains that a waiver there is not a shortcut, it is an unsigned counterparty — and the toggles are disabled rather than merely ignored.

**Redirection that lands filtered.** Each marketplace card links through to its partners, its catalogue and its commission plans with the filter already applied, and says so. A partner sits in several marketplaces at once, so the partner directory filters on membership rather than on a field match.

**The account menu.** The avatar in the top bar was the most-clicked dead control in the prototype. It now opens a real menu: My details, change password, sign-in and security, notification preferences, and what your role may do. **My details** is a working screen in all four portals — name, job title, contact, time zone, date format, and cover while you are away. Saving refuses an empty name or a malformed email, writes to the user record, and updates the top bar rather than leaving the old name in the header. Marking yourself away without a delegate says plainly that work will simply wait; setting one routes it, and coming back clears it.

**Tax configuration.** `operator.html → Tax configuration`. Six jurisdictions, each with its own rate, registration number, place-of-supply rule and — the fact everything else follows from — whether the **marketplace or the seller is merchant of record**. A jurisdiction cannot be set active without a registration number. Brazil is deliberately left unregistered so the screen has something honest to declare. Partner withholding is driven by tax certificates: no valid treaty certificate means statutory withholding, recording one releases it from the next run, and the screen states that withholding is remitted in the partner's name rather than kept. The buyer states its own GSTIN and sees whether input credit is claimable; the seller sees the withholding on its own payouts; the consumer storefront reads tax-inclusive or tax-exclusive from the same configuration, and the basket maths no longer adds tax on top of a price that already contains it.

**Export writes a file.** Every Export button opens a dialog that names the columns, offers what-is-on-screen versus everything, and offers CSV or JSON — then generates the file in the browser and downloads it. Values come from the record rather than the rendered HTML, so a status exports as its code and not as the text inside a chip; action columns are dropped; commas, quotes and newlines are escaped properly. If the view is filtered the dialog says how many records are hidden. Screens that are charts rather than lists register their own data set, so the marketplace overview exports the figures behind the chart — and separates third-party from first-party GMV rather than reporting a 0% take rate on revenue the operator already keeps in full.

**Billing configuration.** `operator.html → Billing configuration`. Two things that are usually scattered sit together. **Bill formatting** — document title, template, numbering pattern with `{YYYY}`/`{PARTNER}`/`{SEQ}` tokens, date format, tax label, rounding, remittance wording and footer — renders a live paper-like preview as you type, and the pattern flows straight through to real statement references. **Bill cycle by partner** is the one that matters: the commission plan sets a default, but the partner record is what actually runs, and three partners here differ from their plan. Changing a cycle away from the plan default will not save without a stated reason, so an override always carries the answer to "why is this one different". Resetting puts the partner back on the plan and drops the now-meaningless note. The enterprise buyer gets the same formatting panel for its own invoices — PO requirement, split by seller, break down by cost centre — and the partner sees their cycle read-only, with the negotiated reason if theirs is an override.

**Users — in every persona.** Each portal has a user directory showing role, MFA state, password age and strength. The roles differ because the job differs: the operator separates the onboarding desk from the settlement approver; the partner separates catalogue from fulfilment from finance; the buyer's roles mirror its own approval policy, so a requester cannot approve their own requisition. On the consumer account the same screen is **household access** — members, their role and a monthly spend cap, with anything over the cap routed to the account owner.

**Roles configuration — its own screen in every persona.** The capability matrix is editable: every cell cycles none → scoped → full and writes straight to the role. Roles can be created from nothing or cloned from an existing one, and a new role immediately becomes a column in the matrix with nobody in it. Built-in roles can be edited but not deleted, because the platform routes work to them by name; a custom role that is still assigned cannot be deleted either — the dialog lists who holds it and sends you to reassign them first.

**Passwords, MFA and sessions.** Every persona has a security panel: password age and strength, an MFA toggle, an open-session count, and the policy stated in full next to it. Changing your own password refuses anything below policy, refuses a mismatched confirmation, scores strength live, and signs out other sessions. On someone else's account an admin can send a reset link or force a reset — force needs RESET typed, flags the account, and clears their sessions. Turning MFA off needs OFF typed, because it is a downgrade and should feel like one. Rotation on a schedule is deliberately not required, and the screen says why.

Inviting refuses a malformed email and will not submit without a name. The new person lands as **Invited** with no permissions in effect until they accept. Changing a role states that it takes effect at their next sign-in and warns you if you are changing your own. Removing needs REMOVE typed, and you cannot remove yourself — that action is absent, not disabled.

**Notification rules — in every persona.** Rules address a **role**, not a person, so moving someone between roles changes what they are told without anyone editing a rule. **New rule** is a working builder: pick the event (scoped to what that persona can actually see), the audience, the channels, the severity and the throttle. A rule with no channel is refused, because it would do nothing. It is created switched on, with a default message already written, and it appears in the table immediately. Existing rules open for editing, and a rule you created can be deleted with DELETE typed — the dialog points out that switching it off is usually what you meant.

**Notification message content — per rule, per channel.** Every rule has editable wording with a tab per channel, because an SMS is not a shortened email. Merge tokens are click-to-insert and the preview substitutes sample values rather than showing braces; an unrecognised token is flagged instead of being silently dropped. SMS counts characters and segments against the 160-character limit and says when it will split. Switching channel keeps what you typed. An empty message is refused. Each row records whether the wording is default or customised, by whom and when, and there is a reset.

**Notification rules — how they behave.** Rules address a **role**, not a person, so moving someone between roles changes what they are told without anyone editing a rule. Toggles are live and say who stops being alerted. SMS is reserved for urgent severity so it keeps meaning something. Quiet hours have a stated exception per persona, and the delivery log shows a bounced address being retired after two retries.

**My details — every control changes a record.** `consumer.html → My details`. Saving refuses an empty name or a malformed email. Cards validate the number, the expiry and the security code, keep only the last four digits, and enforce that exactly one method is the default — the last working method cannot be removed. Wallet top-ups credit the balance and write to a history; reward points redeem into wallet credit at a stated rate and reset to zero. Addresses have a full add / edit / set-default / delete cycle with a six-digit PIN check, and a default always survives a deletion. A data request records a reference and a 30-day due date. Closing the account is scheduled 30 days out, states what happens to subscriptions, in-flight orders, wallet balance and household members, and can be stopped from the banner it puts on the screen.

**Storefront tools are real too.** The coverage checker returns a survey for known PIN codes, says *Not surveyed* where a network has not been measured, and admits it has no data for an unknown code rather than inventing a level. Trade-in quotes by model and condition, records the credit and takes it off the basket total. The bundle builder applies a stated rule — 5% per subscription capped at 15% — refuses a fourth subscription and a bundle with none, and drops the real items into the basket.

**Order pipelines differ by fulfilment type**, because pretending otherwise is what makes a prototype feel fake. eSIM: placed → authorised → profile issued → activated. Shipped: placed → authorised → packed → in transit → delivered. Provisioned: placed → approved → provisioning → configured → live.

---

## Journey tests

```bash
node _src/journeys.js             # 271 checks — the buying, selling and governance journeys
node _src/journeys_config.js      # 204 checks — roles, passwords, export, profile, billing and tax
node _src/journeys_catalogue.js   # 193 checks — notifications, onboarding, catalogue, plans and reporting
node _src/journeys_commerce.js    # 112 checks — media, integrations, pricing and the discount engine
```

780 checks that drive each journey to its conclusion and assert the records actually changed — not that a screen rendered. They click through the confirmation dialogs exactly as a person would.

They also cover the things that make a prototype feel broken: that typing in a search box does not lose characters or focus, that the wizard keeps what you entered, that dismissing a dialog changes nothing, and that a high-risk action stays disabled until the confirmation word is typed.

Writing them found three genuine bugs worth noting:

1. **Confirmation dialogs read their own form fields after the dialog had been removed from the DOM**, so anything typed into a dialog — a licence count, a business reason, an intervention outcome — was silently discarded. Values are now captured before teardown and passed to the handler.
2. **"Invite a partner" was a dead-end toast** claiming an invitation had been sent without ever asking who to send it to. It is now a validated form that creates a real partner record and names the recipient.
3. **The gate machine reopened gates that were already cleared.** A partner adding a second marketplace carries KYC and bank verification over; advancing past the agreements gate was pushing them back into a finance gate they had already passed.
4. **Every status chip rendered as a `?` box** on machines without a symbol fallback font, because the shapes were typed as Unicode dingbats that Poppins does not carry. Now SVG, with a test that catches any regression.
5. **`pill('neutral', …)` had no entry in the status map**, so it silently fell through to the "unavailable" style — which is where several of those `?` marks were coming from.
6. **The top bar wrapped instead of truncating.** At common widths the organisation name, the environment chips and the persona's name all wrapped onto extra lines and overflowed a 52px row. It is now a strict single-line flex row where everything truncates, with a defined drop order as width runs out: environment name, then the persona's text, then the breadcrumb trail. The freshness chip also flipped to "Stale" after 45 seconds, which made a healthy header look broken during a demo; it now shows the age of the data, only marks it stale after five minutes, and is a working refresh button.
7. **The confidence chip on every AI insight rendered as a tall empty box.** It was a flex child with the default `align-items: stretch`, so a 10px label was stretched to the full height of the card and read as an unlabelled outline. It is now a proper chip pinned to the top of the insight, carrying a three-bar meter as well as the word, so the level survives monochrome. Every insight also now states which record sets it read.
8. **The basket added tax on top of a tax-inclusive price.** Shelf prices are configured as tax-inclusive, but the checkout was computing `price × 18%` and adding it, overstating every total by the tax on the tax. Tax is now derived from the configured jurisdiction and backed out of an inclusive price rather than added to it.
9. **Cached tables kept their original row array.** Tables are cached so a person's sort, search and page survive a re-render — but the cache was also holding the rows captured on first render, so a record created by any journey never appeared in the table it belonged to. Rows now refresh on every render while the view state is preserved. This one was affecting every table in every persona.

```bash
node _src/smoke.js partner.html    # render check: every screen, every control
```

Both require `npm install jsdom`.

---

## Where the design contract shows up

**Governance has consequences.** Approve is disabled on a listing that breaches content policy 7.4. A suspended seller's enterprise customer is told their 120 licences will not renew, on the screen where they manage them. A commission rate change carries a 30-day notice, a no-retrospective-application rule, and a note that partners on a signed schedule may have a termination right.

**Missing data is declared, never invented.** Cold-chain sensors show as delivered but have sent no telemetry — utilisation renders as *Not measured*, not zero, because those are different claims. Roughly a fifth of partner-channel GMV cannot be attributed to a campaign and is reported as unattributed rather than assigned by inference. One partner's adoption figure is left blank rather than shown as 0%.

**AI is confined and sourced.** Orange appears only on AI surfaces and never as a filled CTA. Every insight carries a confidence label, including *Low confidence — partial evidence* where the data genuinely does not settle the question. Every assistant answer cites which record sets it read.

**State never depends on colour alone.** Status chips carry a shape by default (the product card's badge relies on its words), meters carry a diagonal pattern above 75% and 90%, and the six marketplace category badges each carry their own icon — so a vertical is identifiable in monochrome.

**Shapes are SVG, not Unicode.** They were originally typed as dingbats — U+25C9, U+25B2, U+25D0, U+2713 and so on. Poppins carries no glyph for any of them, so on a machine without a symbol fallback font every status chip rendered as a `?` box. All of them are now inline SVG. A test walks every screen of every persona and fails if a single dingbat character reaches the DOM.

**Partner tiers are a category, not a state.** Platinum, Gold, Silver and Bronze previously borrowed the informational, warning and neutral state colours, which made Gold read as a caution and Bronze as disabled. They now have their own four-colour palette and four distinct shapes — star, diamond, hexagon, square — all clearing AA on their own tint.

**Accessibility.** Skip link, semantic landmarks, keyboard-operable sortable headers, focus trapping and restoration in dialogs, `prefers-reduced-motion` honoured, ARIA live regions on toasts, accessible names on every icon-only control. Validated at 1920, 1440, 1280 and 1024 with no overlap, clipping or horizontal overflow. Every colour pair used for text clears WCAG 2.2 AA.

---

## Branding

The app is **Aventa**. Since 2026-11-27 its colours and type follow the 6D Technologies brand (6dtechnologies.com): navy `#0A2D72` for primary actions, links and focus, deep navy `#081F52` chrome, the 6D orange call to action (`#EE743B` as a fill, `#B54A18` under white labels for AA), light orange and peach accents on dark grounds, teal `#20776D` for positive signals, `#1D1729` / `#4A4752` / `#6C6A72` text on `#F4F2F9` / `#E4E0EE` surfaces, 4px control corners, and Poppins (loaded in `index.html`). Tokens live in `src/styles/global.css`; `src/lib/contrast.test.ts` keeps every pairing at WCAG AA. The 6D mark sits beside the Aventa wordmark.

The Aventa wordmark is an SVG component (`AventaWordmark`) because there is no Aventa logo file to ship. The 6D mark is different: it renders only from the approved PNG in `assets/brand/` (`6d-logo-white.png` on dark chrome; `6d-logo.png` is available for light surfaces but nothing uses it yet) and is never redrawn in text, CSS or SVG. In the React app the public storefront header shows it beside the Aventa wordmark, the signed-in consumer storefront shows it in its navy header, and the operator, partner and enterprise consoles show it in their navy rails. Only the static `enterprise.html` prototype is neutral and carries no 6D mark, so that one demos as white-label.

The static HTML prototypes at the repository root were built to an earlier palette (`#0D1B4B`, Poppins, `--nim-*` tokens). That is not the look of the React app, and the prototypes were not restyled.

---

## Design system

> The colour values below are the original revamp's. Since 2026-11-27 the tokens carry the 6D Technologies palette (see Branding); the token names, and everything said here about how they are used, are unchanged. Live reference: the `/design-system` page.

The look is defined by tokens in `src/styles/global.css`. Existing variables were repointed rather than renamed, so the inline styles that read them changed everywhere without touching component files. Spec: [`docs/superpowers/specs/2026-11-04-ui-revamp-foundation-homepage-design.md`](docs/superpowers/specs/2026-11-04-ui-revamp-foundation-homepage-design.md).

| Token | Was | Now |
|---|---|---|
| `--brand-navy` | `#0B1F3A` | `#061B3A` |
| `--brand-navy-light` | `#142A4A` | `#0B2850` |
| `--brand-navy-dark` | `#060F1F` | `#03132B` |
| `--brand-accent` | `#00A6A6` | `#00C6B5` |
| `--brand-accent-light` | `#00C9C9` | `#12CDE0` |
| `--brand-accent-dark` | `#007575` | unchanged: the AA-safe teal for small text |
| `--bg-alt` | `#F9FAFB` | `#F4F7FC` |
| `--text` | `#111827` | `#102344` |
| `--text-secondary` | `#4B5563` | `#475569` |
| `--text-tertiary` | `#6B7280` | `#556479` |
| `--border` | `#E5E7EB` | `#E3EAF3` |

New: `--blue #0756A5`, `--electric #168BFF`, `--cyan #12CDE0`, `--teal #00C6B5`, `--grad-navy`, `--grad-cyan`, `--shadow-card`, `--shadow-lift`, `--radius-card` (16px).

### Using and guarding the design system

- **Tokens** (colour, type, spacing, radius, shadow, control and row heights) live in `src/styles/global.css`. Use `var(--...)`, not literals.
- **Shared components** are in `src/components/ui/*` and `src/components/operator/shared.tsx` (buttons, inputs, `Select`/`Dropdown`, `Table`, `StatusBadge`, `KpiCard`, `Dialog`, `Drawer`, `Tabs`, toast, `EmptyState`, `Skeleton`).
- **Reference page:** open `/design-system` (dev server or build) to see every token and component in every state. It needs no sign-in, reads no data and is not linked from any menu. The app has no URL router (`src/main.tsx` recognises the path), so a deployed build needs the host's single-page-app fallback (serve `index.html` for unknown paths) for `/design-system` to load on a direct visit.
- **Guardrail:** `src/lib/designGuardrail.test.ts` counts one-off `fontSize` literals, hex colours and non-token `borderRadius` values in `src/components/**/*.tsx` and fails if any total, or any single file, rises above `src/lib/designGuardrail.baseline.json`. When you remove literals, lower the baseline: run `UPDATE_GUARDRAIL=1 npx vitest run src/lib/designGuardrail.test.ts` (it rewrites the JSON only if no total or file count rose, and never raises anything) and commit it.
- **Standing rule: reuse before inventing.** Check `/design-system` and the shared components before adding a new style or variant.

`--text-tertiary` is `#556479`, not the `#64748B` the design brief suggested: that slate measures 4.43:1 on the new `#F4F7FC` ground, under AA. Spec 1 used `#5B6B82`; the spec 5 sweep found it at 4.44:1 on the pale status tints (a selected or flagged row), and `#556479` clears 4.93:1 on every one of them.

`--star` (`#8F5A06`) colours rating stars. The stars alone carry a rating, so they need text contrast; the old gold `#F5A623` was 2.03:1 on white and is kept only for decorative bars.

**Colour roles.** Teal, cyan and electric (and the brief's success green) are for fills, icons and large type. Small text uses the AA-safe tokens: `--brand-accent-dark` or `--blue` for accents, `--success`, `--warning`, `--danger` and `--info` for state. `src/lib/contrast.test.ts` reads `global.css` and fails if any text/surface pairing the design uses drops under AA: 4.5:1 for text, 3:1 for UI glyphs such as the `--electric` focus ring. It also scans `src/**/*.tsx` and fails if a line sets `color:` to exactly `var(--brand-accent)`, because the light teal is 2.15:1 on white.

On the enterprise catalogue, "Add to requisition" is disabled for out-of-stock listings (the shared `cardAction` rule).

**Consoles.** The operator, partner and enterprise consoles share one set of components in `src/components/operator/shared.tsx`:

- `StatCard` is the KPI card. Its coloured status dot is `aria-hidden`, so the sublabel has to say the meaning in words; never leave it to the colour.
- `SectionCard` and `Table` are the content containers.
- `StatusPill` and `PriorityPill` render through `StatusBadge`, taking their tone from `statusTone` in `src/lib/consoleTone.ts`. Unlisted statuses are neutral.
- `Btn` has the variants `primary`, `secondary`, `danger`, `success` and `accent`. `accent` is for a screen's single main action.
- Form controls are 44px tall with a `--border-strong` border.

Styles live in `src/styles/console.css` (shared components), with `console-operator.css`, `console-accounts.css` and `console-partner-enterprise.css` for each area.

The operator sidebar (`OperatorShell.tsx`) is grouped; the group holding the current screen is always open.

- Overview: Dashboard
- Partners & accounts: Onboarding, Accounts, Sellers, Catalogue Review
- Commerce: Orders, Renewals, Inventory & WMS, Numbers & SIMs, Refunds, Rewards
- Finance: Settlement Runs, Revenue Share, Credit & Exposure, Collections, Wallets, Credit & Debit Notes, General Ledger, Bill Templates, Markets & Currencies
- Service: Tickets & SLA, Enquiries, Disputes, Agreements
- Platform: Developer Portal, Promotions, Storefront Banners, Notifications, Channels
- Governance: Shelves & Rules, Reviews, Content Feedback, Roles & Users, Audit Trail, Knowledge base

On Business Accounts, the status chips filter with `inBand` and the summary cards count with `bandCounts` (both in `src/lib/accounts.ts`), so a chip and its card cannot disagree.

**Enquiries (spec 6).** A business buyer can ask before it buys: **Request a quote** and **Book a demo** on a listing, **Request a quote for this basket** in the requisition drawer, and **Contact Sales** in the header. Each becomes one `enquiries` record (`quote`, `demo` or `sales`) with its lines, demo times, a conversation and an audit trail, in `supabase/migrations/20261105100000_a_business_can_ask_before_it_buys.sql`.

- **Who answers.** A quote or demo whose lines all belong to one seller goes to that seller's Enquiries screen; a multi-seller quote, anything first-party and every Contact Sales question go to the operator desk (Service → Enquiries). The `raise_*` functions route it from the catalogue; only the operator reassigns, with a reason.
- **Quotes.** Prices are set only by `send_quote`, which prices every line, dates the quote 1–90 days ahead and tells the buyer in one transaction; re-quoting is the only way to change a price. A quote past its date is expired on read and cannot be accepted.
- **Accepting is not ordering.** Accepted lines go into the requisition at the quoted price and carry `quote_line_id`; `guard_quoted_line` holds the requisition line to the quote's product, quantity, price, currency and account, and lets a quote line back only one live requisition.
- **Demos.** Either side proposes up to three times while the demo is requested; whoever did not propose a time confirms it, with a joining link or address.
- **Notifications.** `enquiry.raised`, `enquiry.answered` and `enquiry.decided` write in-app entries to `notification_log` as the enquiry changes; other channels are logged as suppressed (no gateway).
- **Code.** The rules are mirrored as pure functions in `src/lib/enquiries.ts` (tested), data access is `src/lib/enquiryRepo.ts`, the shared list and detail are in `src/components/enquiries/`, and `src/lib/enquiries.integration.test.ts` exercises the flows against the live database, cleaning up after itself.

**Configurable bundles (spec 7).** The operator builds a bundle the buyer finishes; the buyer picks and gets one price. Migration `supabase/migrations/20261105200000_a_buyer_builds_the_bundle.sql`.

- **Templates.** In Catalogue Review (First party tab) → Configurable bundles: parts (slots) with the listings each offers, pick limits, quantity ranges, a starting option, and a discount no higher than the published bundle rule. Publishing is checked by the database (2–6 parts, options live and sold to the audience, the starting configuration priced and in stock in every market currency); a live template is frozen — pause, edit, publish again.
- **Pricing.** `price_bundle` prices from the market's price book: each part at `max(list × (1 − discount), floor)`, each line rounded, the total the sum of the lines. `priceBundle` in `src/lib/bundles.ts` is the same arithmetic for the on-screen estimate; the server's price is the one saved.
- **Selections.** `configure_bundle` saves the priced bundle for the buyer (consumer: their home currency; business: the account's currency) and holds the price for 7 days.
- **Settles as parts.** A bundle's lines go into the basket, requisition and order as ordinary lines carrying `bundle_selection_id` at their share of the price, so each seller is paid, refunded and settled for its own parts. Guards keep the lines to the selection (product, quantity, price, owner, currency, the hold, parts on sale); a bundle goes in whole, removing a part removes it all, and each part is ordered once. `place_requisition_order` copies bundle lines onto the business order.
- **Screens.** Bundle cards (marked Configurable) in both shops open `BundleConfigurator`; the basket, checkout and requisition show a bundle as one group with Edit, Re-price and Remove. The configurator hands off through `src/components/bundles/handoff.ts`; the basket and requisition sinks are registered in `App.tsx` for the persona that has one.
- **Tests.** `src/lib/bundles.test.ts` (pure rules), `bundles.migration.test.ts` (structure, including constraint-name clashes and CASE-in-IF), and `bundles.integration.test.ts` against the live database, cleaning up after itself.

**Polish (spec 8).** Component tests for `Dialog` (Escape closes only the top dialog), `AccountTabs` and the price Retry state; labelled account fields; Notify me from the public product modal; order-line pictures; the contrast checks catch more colour forms; each persona's console is lazy-loaded. Migration `20261111300000` makes the database hold an ordinary requisition line to the listed price. Never re-run it now: spec 9 replaced its check.

**Account price books and guided buying (spec 9).** A business account can buy at its own negotiated price. Migration `supabase/migrations/20261112100000_an_account_buys_at_its_own_price.sql`; it reverses channel rule CR-008 to "sold here".

- **Prices.** `account_prices` holds one price per account, listing, currency and date window, at or above the seller's floor and at or below the published price. Only the operator sets them (`set_account_price`, `end_account_price`, `promote_quote_line` from an accepted quote). Prices are never edited: a new one ends the old, and windows never overlap. The seller bears the discount, as with quotes and bundles.
- **Charging.** A requisition line is charged `least(published, greatest(account price, floor))`, and stores which price it used.
- **Guided buying.** `enterprise_buying_rules` sets what happens to an off-contract line (no account price in force): `allow`, `reason` (the buyer gives one) or `approval` (the requisition needs approval). `account_preferences` badges preferred sellers and products first on every enterprise shelf.
- **Screens.** Operator **Price books**, enterprise **Price book** with Buying rules, and a read-only Account prices block for the seller. The rules are in `src/lib/accountPrices.ts` (tested), with `accountPrices.migration.test.ts` and `accountPrices.integration.test.ts`.

**Loose ends (spec 10).** Migrations `20261112200000` and `20261112300000`.

- Demos and quotes offer an **Add to calendar** `.ics` download. Real email still needs a provider.
- Quote expiry is judged on the database's (UTC) day, on screen and on accept.
- On a multi-seller desk quote, each seller proposes its price for its own lines, privately from the buyer. A seller reads its lines only through `my_desk_quote_lines`, never the desk's quoted price.
- The requisition drawer re-checks prices on Raise.
- Approvals have tests, and the dialog Close button is 44px.

**Loose ends II (spec 11).** Migrations `20261113100000` and `20261113200000`.

- **Scheduled jobs** (`op-jobs`): the last 14 nights from `scheduled_job_log`, a health line (danger when the night has not run for 26 hours), each job's result in words and its full error when it failed.
- **Baskets are kept.** The business requisition basket lives in the database (`requisition_baskets`, `requisition_basket_lines`), one per buyer, on any device. It is written only through `save_requisition_basket`, `clear_requisition_basket` and `accept_basket_flag`, saved about 400 ms after each change, re-read when the window regains focus and before Raise, and deleted once a requisition is raised. Before the migration is applied the app keeps it in memory, as it used to.
- **Flag and cap.** When a listing is paused or its stock runs short, triggers on `products` and `operator_inventory` flag every cart and basket line holding it: "Only 3 left — we reduced this from 5" (quantity cut) or "No longer available". Checkout and Raise are blocked, on screen and in the database, until the buyer accepts or removes the line. A bundle part is never cut; the whole bundle is blocked. Only the buyer clears a flag.
- **Baskets** (`op-baskets`, Commerce group): business and shopper baskets, Pending (changed within 7 days) or Abandoned, with lines, value, stock flags and a **Send reminder** (in-app, at most once a day). Operators never edit or delete a basket.
- **A bundle is bought whole.** `settle_payment_attempt` fails a payment, charging nothing, when a bundle on it is not complete across that payment's orders or was already bought. A configured bundle may be on one live requisition only. A business buyer may configure a bundle in any currency its market takes.
- **Bundle renewals.** A monthly bundle part renews at the bundle price for 12 months (`subscriptions.bundle_price_until`), then at the published price, never below the seller's floor. Checkout and the configurator say so.
- Refunds and the operator's order views group bundle lines under the bundle's name. The bundle shelf cache is kept per signed-in user, so switching accounts never shows another buyer's prices.

**Loose ends III.** Migration `20261113300000`.

- A bundle part its seller renews (`report_renewal`) is charged as the marketplace's own run charges it: the bundle price for 12 months, then the published price, unless the seller names the amount; the seller's renewal book shows that price.
- `accept_basket_flag` says whether it changed anything (`changed`).
- The requisition basket is saved at once when the page is hidden, and sent as a `keepalive` request when it is closed.
- The operator's Baskets screen prices a shopper's bundle part at its bundle price.
- A business buyer's monthly bundle part says it renews under the account's agreement.

**Business invoices and recent trade (spec 12).** Migrations `20261113400000` and `20261113500000`.

- A business is invoiced monthly for what was delivered: one invoice per account and currency (`INV-2007-202609-INR`), a line per order line with its requisition and cost centre, net of tax, tax at the market rate or nil with the reason for reverse charge, due after the account's terms. Orders carry their invoice. The refund form groups a bundle's parts because each line names its requisition.
- Demo trade for Aug–Nov 2026: 19 business requisitions and orders (two configured bundles) invoiced by the run (Aug and Sep paid, Oct open, Nov waiting for 1 Dec), and 9 shopper orders. Every row is marked `REQ-D26…` / `ORD-D26…`; the migration header has the SQL that removes them.

**Fraud and risk scoring (spec 13).** Migration `20261113600000`.

- Seventeen rules, eleven for orders and six for accounts, each with points, an on/off switch and (where it has one) a threshold. The operator tunes them on the Risk screen; every change is logged with who and when.
- Bands are editable and start at 40 and 70: an order scoring 40 or more is Review, 70 or more is Hold; an account is Review from 40 and High from 70.
- An order is scored when its payment settles. A Hold order is held: sellers cannot see it, and it is frozen (no fulfilment, no edits) until the operator chooses Release or Cancel and refund, with a note. A cancel refunds the buyer in full.
- The buyer sees only "We're checking this order — usually within a few hours." No score and no rule is ever shown to a buyer or a seller.
- Account scores are refreshed by the nightly `risk` job and feed back into order scores (Account in review, Account high risk).

**Rule book editing (2026-11-26).** On Shelves & Rules → Rule book the operator can add a rule (it starts as a draft, applies nowhere until a shelf takes it on, then **Activate**), edit any rule, **Retire** one (it comes off every shelf first and stays in the book, because past review decisions refer to it; **Reinstate** brings it back as a draft) and delete an unused draft or retired rule. Locked rules can be edited but never retired or deleted; rules the platform checks by itself keep that method. No migration: the operator could already write `policy_rules`.

**Small UI fixes (2026-11-26).** Every dropdown has one look (thin chevron, room kept for it); console inputs use 8px corners; the Catalogue filters sit on one line; the Content feedback table uses one type size per row with right-aligned tabular figures. The full modernization (spec 16, design system v2, then waves for the shell, operator, partner/enterprise, storefront and charts) is in progress on branch `design-system-v2`.

**Subscription billing and overdue invoices (spec 14).** Migration `20261126100000`.

- Each business account is invoiced on the 1st for last month's subscriptions: one `-S` invoice per account and currency (`INV-2007-202609-INR-S`), kind recurring, a line per subscription that is active or suspended and started by month end, tax and terms as for orders. Billing starts with August 2026.
- Backfilled for August to October: August and September are paid; October is left open, so it adds to the account's credit exposure.
- The overdue sweep moves every open invoice past its due date to overdue and never back; the run is `run_invoicing`, the nightly `invoices` job.
- The Risk screen has four tabs: Held, Flagged and decided, Accounts, Rules.
- Scores, reasons, rules and bands are the operator's alone (row-level security); nobody else can read them.

**Shared components** live in `src/components/ui/`, are class-based, and are styled by `src/styles/ui.css` (imported in `src/main.tsx` after `global.css`).

| Component | Use it for |
|---|---|
| `BentoGrid` / `BentoCell` | The grid that lays out a promotional page; cells span columns and rows. |
| `BentoCard` | A cell's surface: `light`, `dark` (navy gradient) or `image` variant. |
| `SectionHeader` | A section title with optional subtitle and a link-style action. |
| `StatusBadge` | A small state label; the four state tones (success, warning, danger, info) each carry their own icon by default and neutral carries none; pass `icon={null}` where the words alone carry the state, as on the product card's badge. |
| `KpiCard` | One headline figure with its label. |
| `AventaWordmark` | The Aventa name in chrome; SVG, no logo file exists. |
| `CategoryTile` | A marketplace category as a tile with icon or artwork and a listing count. |
| `ProductCard` | A product in a grid or shelf (`badgeTone` maps its badge). |
| `NetworkGlobe` | The decorative globe on promotional surfaces. |
| `categoryIcon` | Maps a category id to its icon. |

Homepage decisions (which products are featured, which sellers appear, tile counts, per-category artwork) live in `src/lib/home.ts` (`featuredProducts`, `ecosystemSellers`, `tileCount`, `categoryVisual`, `HOME_ART`) and are tested in `src/lib/home.test.ts`.

**Shop screens (spec 2).** The product card, the listing skeleton and the market rule are shared so the retail and enterprise shops cannot drift apart.

`ProductCard` takes five optional props. The name is the open control, a button stretched over the whole card by CSS, so a click anywhere opens the product while screen readers still reach the separate buttons inside.

- `action`: the main button (`label`, `onClick`, `disabled`); without it the card shows "View details" instead.
- `compare`: a Compare checkbox (`checked`, `onToggle`, `disabled`).
- `showStock`: a stock badge under the description.
- `notify`: a "Notify me" button that replaces the action when the product is out of stock.
- `priceNote`: text beside the price, overriding the product's unit (for example "per month").

`ListingLayout` (`src/components/ui/ListingLayout.tsx`) is the one skeleton for every shop listing: title, breadcrumb, search, sort, count and filters. Filters sit in a side panel from 1024px up and in a focus-trapped bottom sheet below, where a side panel would leave the grid one card wide. `ListingGrid` lays out the cards and `EmptyListing` says when nothing matches; its `actionLabel` renames the clear button.

**The market rule.** `pricedFor` (`src/lib/storefront.ts`) hides from shop listings any product not priced in the visitor's currency, because the repricer returns such a row in its base currency and showing it under a local symbol would be a wrong price. Retail listings share `filterProducts` and `SORT_OPTIONS` (`src/lib/listing.ts`), and `cardAction` decides what a card's button says: add to basket, add to requisition on the enterprise shop, or a disabled "Out of stock".

**Form borders.** `--border-strong` (`#7A8699`) is the edge of form controls and steppers, at least 3:1 on `--bg-card` and `--bg-alt` (WCAG 1.4.11). `--border` stays for decorative dividers. `contrast.test.ts` holds both ratios.

**Per-area stylesheets.** Beside `ui.css`, `src/styles/product-detail.css`, `enterprise-storefront.css` and `checkout.css` hold the styles of those areas; `src/main.tsx` imports them after `ui.css`.

**Header search.** The public header's search opens the Retail page with the query applied (`searchTarget` in `src/lib/listing.ts`); a blank query does nothing.

**Where the futuristic treatment goes.** Navy gradients, the globe and glow belong on discovery and promotional surfaces only. Transactional and operational screens (checkout, orders, settlement, the consoles) stay light and plain, because people there are reading figures and need nothing competing with them.

**Account screens (spec 5).** Orders, Subscriptions, Rewards and My account share one shell in `src/components/account/`:

- `AccountPage`: the page's single h1, a subtitle and optional actions, on the light `--bg-alt` page at most 1200px wide.
- `AccountTabs`: My account's nine tabs. A left list from 1024px up, a row of scrolling chips below; arrow keys, Home and End move between tabs, and only the selected tab is in the Tab order.
- Cards are `BentoCard`; its `headingLevel` prop (2, 3 or 4, default 3) keeps one h1 per page with h2 card titles.
- Every control on an account page is at least 44px tall (`account-view.css`), including the shared `Pager` (tagged `.pager`).
- Below 768px the account tables stack into cards and keep explicit `role="table"`/`row`/`cell` so screen readers still read them as tables.

Styles: `src/styles/account.css` (shell, tabs, dialog), `account-screens.css` (Orders, Subscriptions, Rewards), `account-view.css` (My account).

**Dialogs.** `Dialog` (`src/components/ui/Dialog.tsx`) is the one modal: `role="dialog"`, `aria-modal`, labelled by its h2 title, focus held inside by `useFocusTrap`, Escape closes only the top dialog, and focus goes back to whatever opened it (captured before an `autoFocus` field can take it). The console `Modal` and `ConfirmDialog` render through it with their props unchanged, and the requisition drawer uses the same trap.

**When prices fail to load.** `loadPriceBookResult` / `loadCopyBookResult` (`src/lib/moneyRepo.ts`, built on `settle` in `src/lib/loaded.ts`) tell a failed read apart from an empty one, so a shop shows "We couldn't load prices just now" with Retry instead of claiming nothing is priced for the market.

**Checking contrast in the browser.** `scripts/contrast-scan.js` walks every visible text node on the open page and reports anything under AA as `{ checked, failures, unverified }`. Paste it into DevTools, or pass its text to a run-JS-in-page tool. Text on a gradient or photo has no single background and is listed as `unverified`, to check by eye. The spec 5 sweep ran it on every screen of all five experiences at 1280, 1024 and 390px.

**Header breakpoints.** The public header collapses its nav into the menu below 1024px; between 1024 and 1199px it tightens its gaps and shrinks the search. On phones the signed-in consumer header shrinks its logo and the footer stacks its columns.

**The revamp is five specs**, all merged: 1, the foundation and public homepage; 2, commerce (storefronts, product pages, cart and checkout, header search); 3 + 4, the operator, partner and enterprise consoles; 5, the account screens and a validation sweep of every experience. Specs and plans are in `docs/superpowers/`.

---

## Rebuilding

`_src/` holds the editable source.

```
_src/core.css          Design system — nim tokens, shell, tables, states, commerce components, brand themes
_src/icons.js          Lucide icon set, inlined (ISC)
_src/core.js           App shell, router, DataTable, charts, dialogs, basket, AI assistant
_src/mp_data.js        Seeded marketplace dataset shared by all four personas
_src/mp_shared.js      Product cards, order pipeline, basket, settlement split — and the state layer
_src/journeys.js       End-to-end journey tests
_src/smoke.js          Per-persona render tests
_src/views_*.js        Per-persona screens
```

```bash
python3 _src/build.py                # rebuild everything, and fail on a scope violation
python3 _src/build.py partner.html   # rebuild one
node _src/journeys.js                # 83 end-to-end journey checks
node _src/smoke.js partner.html      # render check for one persona
```

`mp_shared.js` also holds the state layer — order creation, requisitions, the onboarding gate machine, listing publication and settlement approval. Those functions are what the journey tests exercise.

---

## Earlier work

An Enterprise Self-Care prototype set — built from a different PRD before the marketplace scope was clear — is kept under `selfcare/` with its own README. It is not part of this deliverable and shares none of this dataset.

---

## Suggested companions

A **click-through demo script** mapping each screen to the marketplace vertical it evidences; a **TMF Open API mapping** binding these screens to TMF620 product catalogue, TMF632 party management, TMF637 product inventory, TMF666 account and TMF678 billing, so the prototype doubles as an integration brief; and a **competitive one-pager** positioning this against Mirakl, AppDirect and the Salesforce/ServiceNow build-your-own route, which is the comparison that actually gets asked in the room.

Sources consulted for marketplace patterns: [Netcracker on B2B2X digital marketplaces](https://www.netcracker.com/blog/view-all/digital-marketplaces-seizing-the-b2b2x-opportunity.html) · [STL Partners on B2B2X marketplaces](https://stlpartners.com/articles/enterprise/b2b2x-marketplaces-what-why-and-how/) · [Mirakl seller platform](https://www.mirakl.com/ecosystem/sellers) · [AppDirect / Deutsche Telekom Business Marketplace](https://www.appdirect.com/customers/deutsche-telekom) · [Vodafone Business Marketplace](https://marketplaceshowhome.vodafone.com/) · [CSG on profitable partner ecosystems](https://www.csgi.com/insights/profitable-partner-ecosystems-for-telecos) · [TM Forum TMF620 Product Catalogue API](https://www.tmforum.org/oda/open-apis/directory/product-catalog-management-api-TMF620/v5.0)
