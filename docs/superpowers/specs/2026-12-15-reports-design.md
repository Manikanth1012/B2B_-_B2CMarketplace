# Spec 28: a Reports section

On 2026-11-27 the user asked for a Reports section: a finance and operations set of reports, each with filters, a table, a chart and CSV export, plus smaller sets for sellers and business buyers. The user asked Claude to take the decisions, which are recorded below.

## Decisions

### 1. One report framework, many reports

- **Definition.** A report is a definition in `src/lib/reports/`. It has:
  - an id, a title and one line saying what it answers;
  - the personas that may run it;
  - its filters (date range, market, currency, seller, account, category, status);
  - a loader that returns rows;
  - a column list (label, kind and format);
  - an optional chart: one of the shared `ui/charts` types, with the field to plot.
- **The shared report page renders:**
  - a PageHeader;
  - a FilterBar built from the definition;
  - a KpiRow of totals, grouped by currency (no total ever adds amounts in different currencies);
  - the chart;
  - a sortable table with paging;
  - a CSV button.
- **CSV export.** It exports exactly the filtered rows, with ISO dates and raw numbers, plus a currency column wherever amounts appear.
- **Loading the data.** Loaders read through existing repos or protected views. Where a report needs aggregation over many rows, it gets a `report_<id>(filters jsonb)` SQL function. These functions are SECURITY INVOKER, so RLS and the spec 25 masking still apply. The rows come back grouped in the database rather than in the browser.
- **Limits.** The date range is at most 24 months. Row-level reports return at most 5,000 rows, and the screen says when the cap was hit.

### 2. The operator set (Operator › Reports)

**Finance**
1. **Revenue by market and month.** Gross, commission and fees per currency.
2. **Commission by seller and category.** Uses the spec 23 agreed plans.
3. **Settlement statements and payouts.** By period and status, including withholding.
4. **Accounts receivable ageing.** Business invoices by age band (0–30, 31–60, 61–90, 90+), per currency.
5. **Refunds and disputes.** Count and value by reason and outcome.
6. **Tax and e-invoicing clearance.** Documents by market and clearance status (spec 27).

**Operations**
7. **Orders by status and stage.** Includes time to fulfil.
8. **Ticket SLA.** Met, breached and at-risk by priority and month, plus median first response (spec 24).
9. **Onboarding funnel.** Applications by gate and market, and days in each gate.
10. **Risk.** Held and flagged orders, and account bands over time (specs 13 and 22).

### 3. The seller set (seller console › Reports)

Every seller report covers only the seller's own data, enforced by RLS:

- my sales and commission by category and month;
- my settlements and payouts;
- my refunds and disputes;
- my orders' fulfilment times.

### 4. The business-buyer set (business console › Reports)

- spend by category, cost centre and seller against budget, in the account's currencies (this partly covers the "buyer spend analytics" backlog item);
- invoices and ageing;
- requisition approval times.

### 5. Saved views

- **Saving.** A user can save the current filters of a report under a name. Saved views are stored per user in `report_views`; RLS limits each user to their own.
- **Sharing.** Out of scope; a later item.

## Not changing

- Existing dashboards.
- Existing data. Reports only read.

## Migration (for the user to apply)

`20261215200000_reports.sql`:

- **Contents:**
  - the `report_*` aggregation functions, all invoker, with explicit grants;
  - `report_views`, with RLS restricted to the owner.
- **Self-check (rolled back):**
  - each function runs for each permitted persona;
  - a seller sees only their own rows;
  - totals per currency are never mixed.

## Tests

- **Unit:**
  - the framework: CSV formatting, currency grouping, filter serialisation;
  - each report's column and format definitions.
- **DOM:**
  - the report page: filters, table, CSV and the empty state;
  - one report per console;
  - graceful degradation before the migration: reports whose function is missing show "Not available yet".
- **Migration:** text checks.

## Order

Branch `reports`. Built in two tasks:

1. The framework, the operator Finance reports and the migration.
2. The operations reports, plus the seller and business sets.
