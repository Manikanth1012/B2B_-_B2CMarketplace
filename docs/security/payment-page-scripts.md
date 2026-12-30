# Payment page scripts (PCI DSS 6.4.3)

The inventory of every script that runs on the payment pages: checkout's
payment step (`PaymentGateway`, reached from `Checkout`) and the wallet top-up
(`WalletCard`, which opens the same `PaymentGateway`). Spec 38 part 9 (SEC-18).

**Keep this up to date.** Update it in the same commit whenever the bundle's
entry chunks change (`vite.config.ts` `manualChunks`, a new dependency in the
payment path, or a new `<script>` in `index.html`), and when the PSP's hosted
fields are added. Check the list against `dist/index.html` and the chunks the
payment step loads after `npm run build:prod`.

## How scripts are controlled

- **CSP** (`src/lib/securityHeaders.ts`, written to `dist/_headers` at build
  time; report-only in `vercel.json`): `script-src 'self'`. No inline script,
  no `eval`, no third-party script. The PSP's origin is added when one is chosen.
- **Integrity:** every first-party file is content-hashed by Vite
  (`/assets/<name>-<hash>.js`) and served from our own origin; a changed file
  has a new name. `npm ci` installs from `package-lock.json` with integrity
  hashes, and CI gates on `npm audit --omit=dev` and publishes an SBOM.
- **No card data in first-party code.** The live card form is the PSP's
  hosted fields (an iframe on the PSP's origin) or its hosted page
  (`src/lib/payments/cardEntry.ts`); `SandboxCardForm` renders only in sandbox
  mode and sends nothing typed (spec 38 part 2).
- **The demo logins are not in a production bundle** (`npm run build:prod`
  fails if they are).

## Inventory

| Script | Origin | Loaded by | Why it is needed |
|---|---|---|---|
| `assets/index-<hash>.js` | self | `index.html` (entry) | The app shell: routing between surfaces, session, market and basket state. |
| `assets/vendor-react-<hash>.js` | self | modulepreload from the entry | React and React DOM, which render every screen. |
| `assets/vendor-supabase-<hash>.js` | self | modulepreload from the entry | Supabase client: sign-in session, `start_payment`, reading the attempt's outcome. |
| `assets/vendor-icons-<hash>.js` | self | modulepreload from the entry | lucide-react icons. No network, no DOM access beyond its SVGs. |
| `assets/Checkout-<hash>.js` | self | dynamic import from the entry | The checkout screen, which writes the orders and starts the payment. |
| `assets/PaymentGateway-<hash>.js` | self | dynamic import from Checkout or WalletCard | The payment step: the method list, the PSP container (live) or `SandboxCardForm` (sandbox), and the wait for the server's outcome. |
| `assets/gateway-<hash>.js`, `gatewayRepo-<hash>.js`, `payments-<hash>.js`, `paymentsRepo-<hash>.js` | self | dynamic imports from PaymentGateway | The payment rules (pure) and the calls to `start_payment`, `payment_sandbox_simulate` and the attempt read. |
| Other shared chunks Vite splits out of the above | self | dynamic imports | Shared UI pieces (buttons, callouts, status badges). Same origin, hashed. |
| PSP hosted fields | the PSP's origin | the PSP adapter, live mode only | Takes the card number in the PSP's own iframe so it never reaches our scripts. **Not added yet**: no PSP is chosen. Record its URL, version and integrity method here when it is. |

No analytics, tag manager, chat widget, A/B tool or font loader script runs
on these pages. Google Fonts is a stylesheet, not a script, and goes when the
fonts are self-hosted (deferred).

## Change log

| Date | Change | By |
|---|---|---|
| 2026-12-30 | First inventory (spec 38 part 9). | spec 38 part 9 |
