# Spec 22: risk rules the operator can add, retire and switch

The user asked for this on 2026-12-05, from a screenshot of Risk › Rules:

> "New risk rules addition/deletion or enablement/disablement option is not there for Admin/Operator"

The user has asked Claude to take the decisions, and they are recorded below.

## How it works today

- **Rules.** `risk_rules` holds 17 seeded rules: 11 for orders and 6 for accounts.
- **Scoring.** `score_order` and `score_account_on` recognise each rule by its id in a hard-coded `if … elsif` chain. That is why a new row could never fire.
- **Rules tab.** Each row has points, an "On" checkbox, a threshold and a Save button.
  - The checkbox only takes effect after Save, and nothing on screen says so. This is why the user read it as "no enable/disable".
  - Nothing on the tab adds or removes a rule.

## Decisions

### 1. Switching a rule on or off takes effect at once

- **Switch.** The checkbox becomes a switch (`role="switch"`) that saves straight away through `update_risk_rule`, with the current points and threshold.
- **Audit.** The change is audited as today.
- **Failure.** If the save fails, the switch goes back to its old position and the error is shown on the row.
- **Points and threshold.** These still save with the row's Save button.
- **Summary line.** A line above each table says "N on, M off".

### 2. The operator adds rules built from signals

A custom rule is a row in `risk_rules` with `kind = 'custom'`. Seeded rules are `kind = 'built_in'`. A custom rule holds:

- **applies:** order or account.
- **signal:** one of a fixed catalogue (below). Each signal is a fact the scoring functions already compute or can read cheaply.
- **comparator:** at least (`>=`), more than (`>`), at most (`<=`), less than (`<`), is (`=`), is one of (`in`), or is true (`true`). Which comparators are allowed depends on the signal's type: number, yes/no, or text.
- **value:** a number, or a list of text values for `in` and `=`.
- **points:** −50 to 100, as today.
- **per_each:** for count signals only. The points are given once per counted item, up to the optional cap held in `threshold`. This works like the built-in "Refunds in 90 days".
- **label:** required and unique among live rules of the same `applies`.
- **Rule id:** generated as `o-c-<slug>` or `a-c-<slug>`.

**Signal catalogue.** This is held in a new table, `risk_signals`, and seeded. The operator does not edit it; new signals arrive by migration because each one needs SQL.

| applies | signal | type | meaning |
|---|---|---|---|
| order | `order_total_usd` | number | order total in USD at the latest rate (no rate → does not fire) |
| order | `account_age_days` | number | days since the buyer signed up (guest → does not fire) |
| order | `earlier_orders` | number | the buyer's earlier real orders |
| order | `failed_payments_24h` | number | refused payment attempts in the last 24 h |
| order | `orders_last_hour` | number | the buyer's checkouts in the last hour |
| order | `has_sim_line` | yes/no | a SIM or eSIM line |
| order | `guest_checkout` | yes/no | no signed-in buyer |
| order | `payment_method` | text | e.g. card, wallet, carrier_billing, emi |
| order | `market` | text | the order's market (IN, AE, KE …) |
| order | `currency` | text | the order's currency |
| order | `channel` | text | the channel the order came through |
| order | `account_band` | text | the buyer's account band (low, review, high) |
| account | `refunds_90d` | number (count) | refunds requested in 90 days |
| account | `disputes_180d` | number (count) | disputes raised in 180 days |
| account | `failed_payments_30d` | number (count) | refused payments in 30 days |
| account | `overdue_invoices` | number (count) | business invoices overdue (shoppers → 0) |
| account | `over_credit_limit` | yes/no | business exposure above its credit limit |
| account | `orders_30d` | number (count) | real orders in 30 days |

**Scoring.** The built-in `if … elsif` chain stays as it is. A new final branch handles `kind = 'custom'`:

- it reads the signal's value from a jsonb of the facts already gathered;
- it applies the comparator;
- it adds the points (per each, capped, when `per_each`).

A signal whose value is unknown (null) never fires. This is the existing rule that missing data is a rule that did not fire.

### 3. Rules are retired, never deleted

- **Why not delete.** Order and account reasons store the rule id and label, and the audit trail references them. A hard delete would orphan that history.
- **Retire.** "Retire" sets `retired_at`. A retired rule is switched off, hidden from the tables and never scored. It appears in a "Retired rules" list with "Restore".
- **Built-in rules** can be retired and restored too. Their logic stays in the function.
- **Audit.** Retire and restore are both audited in `risk_rule_changes` (field `retired`).
- **Confirmation.** Retiring asks for confirmation in the shared confirm dialog, naming the rule.

### 4. Editing a custom rule

- **Drawer.** "Add rule" opens a drawer, built with `Drawer`, `FieldRow` and the shared inputs. It has:
  - applies, label, signal, comparator, value, points, per each with an optional cap, and on/off;
  - a plain-words preview, e.g. "Adds 20 points when the order total in USD is at least 500".
- **Editing.** A custom rule's row menu (`RowActions`) has Edit, Retire and History.
- **Built-in rules.** Their row menu has Retire and History only. They keep inline points and threshold editing as today.
- **One RPC.** Saves go through `save_risk_rule(p jsonb)`. It is security definer and operator only (`42501` otherwise). It validates the signal, the comparator against the signal's type, the value and the points, and it audits every field it changes.
- **Other RPCs:** `retire_risk_rule(id, note)` and `restore_risk_rule(id)`.

### 5. Scope guard

- **No free-text SQL.** There are no AND/OR groups of conditions in one rule, because several rules add up, which covers that.
- **No per-market bands.** These can follow later if asked.
- **Unchanged.** Rescoring, holds, bands and the other tabs do not change.

## Migration (for the user to apply)

`20261205100000_risk_rules_the_operator_manages.sql`. It is one transaction, idempotent, with a self-check last.

- **`risk_rules` gains:**
  - `kind` (default `'built_in'`);
  - `signal`, `comparator`, `value jsonb`, `per_each boolean`;
  - `retired_at`, `retired_by`, `created_at`, `created_by`.
- **Check constraints:**
  - a custom rule has a signal and a comparator;
  - a built-in rule has neither.
- **`risk_signals`** is seeded with the catalogue above.
- **Latest copies of `score_order` and `score_account_on`:**
  - they skip retired rules;
  - they gather the facts into a jsonb;
  - they add the custom branch.
- **Latest copy of `update_risk_rule`:** it refuses a retired rule.
- **New functions:** `save_risk_rule`, `retire_risk_rule`, `restore_risk_rule`, with explicit grants.
- **Self-check, all rolled back:**
  - add a custom order rule `order_total_usd >= 1` and confirm that scoring an existing order includes it;
  - retire it and confirm it no longer scores;
  - restore it;
  - a non-operator is refused;
  - a bad comparator for the signal type is refused;
  - the built-in scores are unchanged for a sample order.
  - If seed data is missing, it raises a NOTICE and skips; it never aborts.

## Tests

- **Unit:** comparator choices per signal type, the preview sentence, and value parsing.
- **DOM:**
  - the switch saves at once and rolls back on error;
  - Add rule saves through `save_risk_rule`;
  - Retire confirms and moves the rule to Retired;
  - Restore;
  - before the migration the tab still works, with no Add or Retire controls.
- **Migration test:** text checks on the file (functions, grants, no label-qualified loop variables).

## Order

This goes on its own branch, `risk-rules-editor`, alongside the partner UI wave (they touch different files). The migration is for the user to apply.
