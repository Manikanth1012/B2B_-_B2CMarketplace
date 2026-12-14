# Spec 27: e-invoicing authorities the operator manages

On 2026-11-27 the user sent a screenshot of the Operator › Clearance cards. It showed two problems: the integrations with the authorities aren't visible, and there is no way to add an agency. The user asked Claude to take the decisions; they are recorded below.

## Today

- **Tax regimes.** `tax_regime` (from 20260807440000) holds one row per market, with:
  - the authority and the scheme;
  - when clearance happens (`before-issue`, `at-issue`, `after-issue` or `none`);
  - whether it covers B2B and B2C;
  - what the authority returns (IRN, QR code, control unit number);
  - the cancellation window (`cancel_hours`);
  - the date it takes effect, and a note.
- **Clearances.** `einvoice_clearance` holds one row per document that has gone to an authority.
- **The Clearance screen** shows one card per regime, read-only. Nothing records how the marketplace connects to each authority, and a market without a regime can't be given one from the screen.

## Decisions

### 1. The authority's connection, kept beside its rules

- **New table.** `tax_authority_connection` holds one row per market, with:
  - the endpoint;
  - the auth method (`none`, `api_key`, `basic`, `oauth2` or `certificate`);
  - a secret hint: the last 4 characters only, never the secret itself;
  - the mode, `sandbox` or `live`;
  - the status: `not_configured`, `untested`, `test_passed`, `test_failed`, `connected`, `failing` or `paused`;
  - the last test (when, whether it passed, and a note);
  - the last call and the last error;
  - who changed it last, and when.
- **Same pattern as the ticketing connection (spec 24) and Channels:**
  - "Test connection" checks everything that would make a real call fail and names what would. It opens no socket.
  - A connection goes live only after a passing test.
  - Any change to the endpoint, auth or secret puts it back to untested.
  - A failing test takes a live connection back to sandbox.

### 2. Managing regimes

Everything below is done through functions, by the operator only, and every change is audited.

- **Edit.** `save_tax_regime(p jsonb)` edits a regime's rules (all the fields listed under Today).
  - A change to when clearance happens, or to what is covered, takes effect from a future date, today or later.
  - It never applies to documents already issued. Each clearance row keeps the rules it was cleared under, because the market and the document date already identify them.
- **Add.** "Add an authority" covers a market that has none yet.
  - The new regime starts with its connection in sandbox.
  - Its documents are cleared as `not-required` until the connection is live. This is the same behaviour as a market with no regime today, so nothing is blocked by a half-configured authority.
- **Pause, never delete.** `pause_tax_authority(market, reason)` stops new submissions:
  - new documents queue as `pending` with the reason, and nothing is sent;
  - `resume_tax_authority` restarts them;
  - clearances are evidence, so they are never deleted.
- **Edit the connection.** `save_tax_authority_connection` and `test_tax_authority_connection`, as in section 1.

### 3. The screen: Finance › Clearance

- **Cards.** One card per market, now showing:
  - the authority;
  - a connection status badge;
  - the mode;
  - the last successful call;
  - clearances in the last 30 days, split into cleared, failed and pending.
- **Detail drawer.** Opening a card shows:
  - **Rules:** editable, with the effective date.
  - **Connection:** the endpoint, the auth method, the secret hint, and a field to enter a new secret. The secret is reduced to its hint as soon as it is saved. Test, Go live and Pause are here.
  - **Recent clearances:** the last 20, with their status and the IRN or control number, linking to the document.
- **Add an authority.** Lists only the markets that have no regime.
- **Design.** Shared design system only.

## Not changing

- How documents are cleared today.
- What a clearance row stores.
- The bill and invoice renderers.

## Migration (for the user to apply)

`20261214300000_tax_authorities_the_operator_manages.sql`. One transaction, idempotent.

- **Seed.** A connection row for every existing regime, in sandbox with no endpoint. That is honest: no real call is configured today, so nothing changes on the day.
- **Self-check, rolled back.** It proves that:
  - a market can be added and starts in sandbox;
  - a connection can't go live untested, and a passing test lets it;
  - a pause queues new documents;
  - a regime change takes effect only from its date;
  - only the operator can write;
  - no secret is stored.

## Tests

- **Unit:** connection status rules, and effective-date validation.
- **DOM:**
  - the cards;
  - the drawer tabs;
  - test before live;
  - pause and resume;
  - add a market;
  - the screen before the migration, which should look as it does today.
- **Migration:** text checks.

## Order

Branch `tax-authorities`. It runs alongside spec 18 task 10b and the spec 25/26 reviews.
