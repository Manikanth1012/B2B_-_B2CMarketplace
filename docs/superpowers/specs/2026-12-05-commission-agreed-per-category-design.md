# Spec 23: commission agreed per category, at onboarding and after

On 2026-12-05 the user asked:

> "Where is the commission model agreed for Partner/Seller for the different categories they are getting onboarded, I cannot see that ??"

The user has asked Claude to take the decisions. They are recorded below.

## Today

- **Plans.** `commission_plans` holds the plans. Each plan has:
  - a name;
  - one optional `category_id`;
  - a model;
  - a base rate;
  - tiers;
  - fees, cycle and hold.

  The plans were seeded by a migration. There is no screen to create or change one.
- **One plan per seller.** `partners.plan_id` gives each seller exactly one plan, even when the seller is approved for several categories (`partner_categories`).
  - The only place it is ever set is the seed (`20260730200000`).
  - No function, desk action or onboarding step assigns it.
- **Agreements gate.** The gate (`agree`) lists "Commission schedule acknowledged" as a checklist line, but it records nothing: no plan, no category, no acceptance.
- **Where it shows.** Operator › Partners › a seller › "Commission model" shows the single plan, read-only. The seller's Settlement plan page shows the same.

So nothing captures which commission applies to which category, or who agreed it and when.

## Decisions

### 1. Plans are managed by the operator

- **New screen.** A Commission plans tab in Operator › Partners lists plans by category, with each plan's rate ladder and the number of sellers on it.
- **Adding and changing.** "New plan" and "Edit" open a drawer with:
  - name;
  - category (or every category);
  - model;
  - base rate;
  - tiers, edited as an ascending ladder;
  - fees;
  - cycle;
  - hold.
- **Changes are versioned.** Settled statements already keep their own `commission_rate`, but agreements point at a plan. Saving a change to a plan that is in use creates a new version: a new id with a `-v2` suffix and `supersedes`. Sellers stay on the version they agreed until they accept the new one (section 3).
- **Retire, never delete.** A retired plan cannot be offered again. Sellers already on it keep it.
- **Rules enforced in the database.**
  - Only the operator writes.
  - Rates are between 0 and 100.
  - Tiers ascend strictly.
  - Every change is audited.

### 2. A seller has one agreed plan per approved category

- **New table** `partner_category_plans`. Each row holds:
  - partner, category and plan;
  - `state`: `proposed`, `accepted`, `superseded` or `withdrawn`;
  - proposed by and when;
  - accepted by and when;
  - effective from;
  - ended at.
- **One at a time.** There is at most one accepted row per partner and category, and at most one proposed row.
- **Which plans fit.** A plan fits a category when its `category_id` is that category or is null.
- **Fallback.** `partners.plan_id` stays as the plan for any category without a row of its own. Settlement, statements and screens that read it keep working.

### 3. Where it is agreed

- **At onboarding (the Agreements gate):**
  1. For each category the applicant asked for, the desk proposes a plan. It chooses from the plans that fit and sees each plan's rate ladder.
  2. The applicant sees the proposed plans in their onboarding view, under "Commission by category". They accept each one, and the acceptance is stamped with who and when.
  3. The gate cannot be cleared until every requested category has an accepted plan. A waiver is possible as today, with a reason, audited.
  4. When the gate clears, the accepted plans become effective. They are effective from the day of approval.
- **After approval:**
  - The operator can propose a new plan for any category on a seller, with an effective date that is today or later.
  - The seller is notified and accepts in Settlement plan.
  - Until the seller accepts, the current plan carries on. The operator can withdraw a proposal.
- **Granting a new category later.** The grant asks for the plan to propose. The seller can list in that category once they accept, or once the operator confirms it on their behalf, with a note, audited (for agreements made offline).

### 4. Settlement uses the category's plan

- **The rate.** Each statement line's commission rate comes from the accepted plan for that seller and the line's product category on the order date. Without such a plan, the seller's `plan_id` applies.
- **Tiers.** These still count the seller's trailing 12-month volume across all categories, as today.
- **No change to past results.** The migration seeds an accepted row for every approved category of every seller, on that seller's current plan, effective from the approval date. Every existing seller therefore settles exactly as before. The self-check proves this on a sample.

### 5. Where it shows

- **Operator.** Partners › a seller › a "Commission by category" table showing:
  - category;
  - plan;
  - rate now;
  - state;
  - agreed on and by whom;
  - a pending proposal, if any.

  It has row actions to propose, withdraw and view history.
- **Seller.**
  - The Settlement plan page has the same table, with Accept on pending proposals.
  - The onboarding view shows "Commission by category" at the Agreements step.
- **Partner applications.** On the desk's application view, the Agreements gate shows the proposals and their state.
- **Design.** Shared design system only.

## Not changing

- How tiers count volume.
- Statement layout.
- Settlement cycles and holds, which still come from the plan.
- Existing agreed rates. The seed reproduces them exactly.

## Migration (for the user to apply)

`20261213100000_commission_agreed_per_category.sql` (renamed from 20261205200000 so it runs after spec 24's 20261205300000):

- **Pricing basis (fix round 1).** A line governed by an agreement made after the migration settles on that plan's ladder at the seller's trailing twelve-month gross, to two decimals, even when the plan is the seller's own `plan_id`. Lines under the carried-over (seeded) rows or the `plan_id` fallback keep the rate they were recorded at. The open period is repriced when an agreement is accepted and nightly within `settle_to_date`. Only a change to a plan's base rate, ladder or model makes a new version; other edits are in place. A commission waiver needs a second operator to confirm it and can be revoked.

- **Structure.** Plan versioning columns (`supersedes`, `retired_at`) and the `partner_category_plans` table, with RLS:
  - the operator reads all rows;
  - a seller reads their own;
  - writes go through functions only.
- **Functions:**
  - `save_commission_plan`;
  - `retire_commission_plan`;
  - `propose_category_plan`;
  - `withdraw_category_plan`;
  - `accept_category_plan` (seller, or operator with a note);
  - `category_plan_for(partner, category, on)`.
- **Gate rule.** The Agreements gate's clear check refuses while a requested category lacks an accepted plan. This uses the latest copy of the gate-clearing function.
- **Settlement.** The latest copy of the settlement run reads `category_plan_for` per line.
- **Seed.** As in section 4: a re-runnable seed (`where not exists`).
- **Self-check, rolled back:**
  - seeded rates equal the old rates on a sample of statements;
  - a proposal followed by an acceptance changes the rate from its effective date;
  - the gate refuses until every category is accepted;
  - only the operator proposes, and only the seller (or the operator with a note) accepts.

## Order

Spec 23 is built on its own branch, `commission-per-category`. It starts once spec 22 (risk rules) is merged, because both need a migration from the user. The partner UI wave continues alongside it.
