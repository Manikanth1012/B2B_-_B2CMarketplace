# Spec 15: every sale reaches the seller's settlement and the ledger

The user split this out on 2026-11-26 and queued it, and asked Claude to take the decisions. They are recorded below.

## Today

`settlement_lines` (from 20260731210000; `statement_id` is nullable since the settlement-run migrations) is the record a seller is paid from. `gl_postings` is the ledger.

Both were filled by seed migrations only:

- **Orders:** no order placed through checkout or a requisition writes a settlement line or a ledger posting. That includes the Aug–Nov 2026 demo orders from spec 12.
- **Subscriptions:** nothing is written for the monthly subscription invoices from spec 14 either.

The settlement run (`run_settlements_core`), the per-category commission (spec 23) and the reports (spec 28) all read `settlement_lines`. So recent trade is never paid to sellers and never booked.

## Decisions

### 1. When a line is written

- **On fulfilment:** a settlement line is written when an order part is delivered or activated, not when it is paid. Money is settled for what was supplied; a cancelled or failed part never settles.
  - This happens through a trigger on the part's status, plus a definer function `write_settlement_lines(part_id)`.
  - There is one line per order item on that part. It is idempotent: there is a unique key on the order item, so a re-delivery never writes twice.
- **Subscriptions:** a seller's monthly subscription charge writes one line per seller subscription when its invoice is raised (spec 14's `-S` and `-S2` invoices). Its `occurred_on` is the first day of the billed month.
- **Business orders:** they settle to sellers like any other order. The buyer's invoice is a separate matter.

### 2. What a line holds

- **Gross:** the line's total including tax, converted to USD, which is what statements are kept in, at the USD rate on the order's date (`fx_rates`, latest on or before).
  - New columns keep the original amount: `orig_currency`, `orig_gross`, `fx_rate`, `fx_as_of`.
  - With no rate, the line is written with a `held_reason` instead of a converted figure. It is not settled until a rate exists. This follows the rule in `run_settlements_core`: never invent a conversion.
- **Tax:** the part of gross collected for the authority, from the order's `tax_rate`.
- **Commission:** priced by spec 23. The rate is that of the plan agreed for the seller and the line's category on its date, at the seller's trailing tier (`commission_rate_on(category_plan_for(...), volume)`), to two decimals.
- **Fees:** the plan's payment fee (`payment_fee_pct` and `payment_fee_flat`), applied once per order per seller, on the first line.
- **Net:** gross less commission, fees and refunds, as the table defines it.

### 3. Refunds after a line exists

- **Unsettled line:** an approved refund adds to that line's `refunds`.
- **Already settled line:** the refund writes a refund line in the seller's open period (gross 0, `refunds` = the amount, `refund_of` = the original line). A statement that has been raised is never changed.

### 4. Periods already settled (late lines and the backfill)

- **Late lines:** a line whose `occurred_on` falls in a period the seller has already been settled for is moved into the seller's current open period. `occurred_on` becomes the first day of that period, and the original date is kept in `late_from`. This way the run, unchanged, settles it next time, and nothing is lost or paid twice.
- **Backfill:** the migration backfills every delivered order part since 2026-08-01 that has no line, and every billed subscription month. It uses the same function, so late lines follow the rule above.
  - A seller with no settlement terms is skipped and named, since nothing could pay them.
  - The backfill is reported by count and value per seller in a NOTICE and in the audit log.

### 5. The ledger

Every line posts a balanced entry through `gl_mapping` (from 20260731210000), in USD:

| | Account |
|---|---|
| Debit | marketplace clearing (cash received), gross |
| Credit | seller payable, net |
| Credit | commission revenue |
| Credit | fee revenue |
| Credit | tax payable |

- **Refund lines:** the reverse entries.
- **Idempotence:** postings are idempotent per line, and every entry must balance. The function refuses an entry that doesn't.
- **Closed periods:** a line in a closed GL period (`gl_periods`) posts to the first open period, with the original date noted.

### 6. Visibility

- **Sellers:** they see their own lines on Statement lines, as today.
- **Operator:** the operator's Settlement screen gains a "Not yet settled" view. It shows held lines, with the reason, and late lines.
- **Design:** shared design system only.

## Not changing

- How the settlement run works, apart from what it reads.
- Statement layout.
- Withholding.
- How buyers are invoiced.

## Migration (for the user to apply)

`20261216100000_sales_reach_settlement_and_ledger.sql`:

- **Contents:**
  - the new columns;
  - the functions;
  - triggers on order parts, refunds and subscription invoicing (the latest copies of anything replaced);
  - the backfill.
- **Self-check (rolled back):**
  - a delivered part writes its lines once;
  - the commission comes from the agreed plan;
  - the currency conversion uses the order-date rate;
  - a refund adjusts or writes a refund line;
  - a late line moves to the open period;
  - postings balance;
  - nothing is written for a cancelled part;
  - the settlement run on today's date pays the new lines;
  - existing statements are unchanged.
- **Init-plan rule:** never call a writing function in the same IF as subqueries that read its effects.

## Tests

- **Unit:** the line arithmetic (tax, commission, fees, net, rounding), the late-period rule, and the posting balance.
- **DOM:** the "Not yet settled" view.
- **Migration:** text checks, including that the settlement run is unchanged.

## Order

Branch `sales-to-settlement`. It runs after the spec 28 review, because both touch settlement reads. The migration is for the user to apply.
