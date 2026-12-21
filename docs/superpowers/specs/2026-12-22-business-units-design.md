# Spec 31: business units

The backlog item reads: "Business-unit hierarchy with inherited roles and per-unit approval rules (M)". The user left the decisions to Claude. They are recorded below, each with its reason.

## Today

A business account is flat. Everybody on it sees everything on it, and one policy governs every purchase.

- **The account.** `enterprise_accounts` (20260801000000) holds the company, its currency, `fy_starts`, `budget_year` and `sites` (a count, not a record). `current_account_id()` reads `profiles.account_id`, and every business RLS policy is `account_id = current_account_id()`.
- **People.** `enterprise_users` has one `role` (a foreign key to `enterprise_roles` since 20260801400000), a default `cost_centre`, `status`, `delegate_id` and copies of the role's flags (`can_raise`, `approves_finance`, `approves_it`, `approve_limit`), kept in step by `guard_enterprise_user()`. That guard also stops self-promotion, self-suspension, and leaving the account with nobody who approves on value or manages people. Names, emails and phones are tagged by spec 25. The Team screen reads them through `piiSource('enterprise_users')`, that is `enterprise_users_protected`.
- **Roles.** `enterprise_roles` are per account, with flags `can_raise`, `approves_finance`, `approves_it`, `approve_limit`, `can_view_billing`, `can_reveal_bank`, `can_manage_users`, `can_set_policy` and `mfa_required`. Five system roles ship with every account. `EnterpriseTeam.tsx` shows people, roles and the "What each role may do" grid (`CAPABILITIES` in `enterpriseAdmin.ts`). Roles apply account-wide.
- **Approval policy.** `enterprise_approval_policy` has one row per account: `threshold`, `security_signoff`, `duplicate_flag`, `auto_approve_renewals` and `self_approve`. Only the procurement lead edits it (`savePolicy`, plus RLS).
- **Buying rules (spec 9).** `enterprise_buying_rules.off_contract` is `allow`, `reason` or `approval`, one row per account, set by whoever holds `can_set_policy` (`account_may_set_policy()`). `guard_requisition_line_price` (latest copy in 20261112100000) stamps the account's rule onto each line. `guard_requisition_line_contract` and `guard_requisition_off_contract` enforce it.
- **How `need` is decided.** The browser decides it. `raiseRequisition` (`enterpriseRepo.ts`) calls `needFor` and then `needWithRules`, and inserts `need` and `policy_note`. The database never recomputes `need` on insert. Only the old migrations' sanity checks compare it with the policy, and only in the account's own currency.
- **Who may decide.** `guard_requisition()` (only copy, 20260801000000) checks that the approver holds the right sign-off, is within their `approve_limit`, and did not raise the requisition unless `self_approve` is on. `canDecide` in `enterprise.ts` says the same in words. Any approver on the account may decide any requisition on it.
- **Cost centres and budgets.** `enterprise_cost_centres` has one row per cost centre: `quarter`, `cap_quarter`, `spent_quarter`, `owner` (free text) and `status`. A requisition has one `cost_centre`, which the panel requires. Orders carry `cost_centre`, `requisition_id` and `ordered_by`. Approvals shows the year's budget from `budget_year` and `fy_starts`.
- **Price books and preferred sellers (spec 9).** `account_prices` and `account_preferences` belong to the account.
- **Reorder lists (spec 29, branch `reorder-lists`, not merged).** Lists belong to the account. A line may carry a cost centre. `add_list_to_requisition` feeds the basket.
- **Pay on account (spec 30, branch `pay-on-account`, being built).** Credit limit, exposure, holds and terms are per account. `account_exposure` is security definer.
- **Business reports (spec 28).** `report_spend_against_budget` and `report_requisition_approvals` (20261216200000) are SECURITY INVOKER, so RLS decides which rows they read.
- **Operator.** `OperatorAccounts.tsx` lists business accounts with row actions. The operator reads and writes every enterprise table through `operator_all_*` policies.
- **Notifications.** `approval.pending` goes to "Finance and IT approvers" on the account. `invoice.due` reminders go to the account's finance approvers (20261127400000).

## Decisions

### 1. What a unit is

- **A tree under the account.** A new table `enterprise_units` (id, account_id, parent_id, name, code, path, depth, sort_order, created_by, created_at, updated_by, updated_at). Each account has exactly one root unit (`parent_id is null`), enforced by a unique partial index.
  - *Reason:* one root gives every user and cost centre a place to sit, which makes the migration a no-op for behaviour.
- **At most four levels: the root plus three below it** (depth 0 to 3), for example SmartBuild › South › Karnataka › Hubli depot.
  - *Reason:* that covers company, division, region and site. A fixed limit keeps the tree readable on a phone and keeps every subtree query a plain array test.
- **`path` is stored:** an array of ancestor ids, ending with the unit's own id. A trigger maintains it and recomputes it for the whole subtree when a unit moves. `depth` is the length of `path` minus one.
  - *Reason:* "is X under Y" becomes `Y = any(X.path)`, with no recursive query inside RLS.
- **Rules on the tree.** A parent must be in the same account. A move that would create a cycle or pass depth 3 is refused. Sibling names are unique, ignoring case.
- **Units own cost centres.** `enterprise_cost_centres.unit_id` is added, `not null`. Each cost centre sits in exactly one unit, and a unit may hold several cost centres or none.
  - *Reason:* cost centres already carry the money and the budgets. Hanging them on units reuses all of that instead of adding a second budget object.
- **A unit has no budget of its own.** A unit's budget for a quarter is the sum of `cap_quarter` over the cost centres in its subtree, and it is shown, never stored.
  - *Reason:* a stored unit budget would be a second figure that can disagree with its cost centres.
- **The unit of a requisition, order or subscription comes from its cost centre.** It is not stamped on the row. A row with no cost centre belongs to the root.
  - *Reason:* one fact in one place. Moving a cost centre to another unit moves its history with it, so budgets, reports and lists always agree.
- **Deleting a unit.** Only an empty unit can be deleted: no child units, people or cost centres. Its rules row goes with it. The root cannot be deleted. There is no archive state.
  - *Reason:* emptying first is explicit, and nothing is left pointing at a unit that has gone.

### 2. How users belong to units

- **One home unit per user.** `enterprise_users.unit_id` is added, `not null`.
  - *Reason:* one home unit answers "whose requisitions can I see and sign" in one way. Several memberships per user is later work if anyone asks for it.
- **Defaults.** An insert with no `unit_id` gets the inviter's home unit, or the account's root when there is no inviter (operator, migration). A cost centre inserted with no `unit_id` goes to the root.
  - *Reason:* screens built before this spec keep working.
- **Moving a user.** Moving a user clears their default `cost_centre` if it falls outside the new unit's subtree, and the result says so.
  - *Reason:* refusing the move would make it two steps, for a field that is only a default.
- **Unit changes are user management.** `guard_enterprise_user()` (replaced from its only copy, 20260801400000) treats a `unit_id` change like a role change:
  - it needs `can_manage_users`;
  - nobody moves themselves;
  - a manager may move only people whose home unit is in the manager's subtree, and only to units in that subtree.
  - *Reason:* today a user may edit their own row when role and status are unchanged. Without this, a user could move themselves to the root.

### 3. How roles inherit down the tree

- **Roles stay account-wide definitions.** `enterprise_roles` is unchanged. A user holds one role, as today.
- **A role applies in the holder's home unit and every unit below it, and nowhere else.** It never applies in the parent or in sibling units.
  - *Reason:* this is what "inherited down the tree" means, and it needs no per-unit role table. A finance approver at "South" signs for every South site. One at the root signs for everything, which is exactly what everybody can do today.
- **No per-unit role overrides.**
  - *Reason:* a second place where a role can differ is the drift that 20260801400000 removed from `enterprise_users`.
- **Changing the structure and the rules.** Two rules decide who may do what:
  - `can_set_policy` holders may create, rename, move and delete units, and edit unit rules, only on units strictly below their home unit. Root holders may also edit the root and the account policy.
    - *Reason:* nobody relaxes the rules they are bound by, and the account-level policy stays with the account-level people.
  - `can_manage_users` holders may invite, move, suspend and remove people within their own subtree.
- **The lockout guard moves to the root.** At least one active finance approver and one active user manager must remain whose home unit is the root.
  - *Reason:* a root approver can decide anything, so no unit is ever left with nobody able to sign for it. Today everybody is at the root, so nothing existing breaks.
- **Team screen.** The "What each role may do" grid is unchanged, with one sentence added under its title: "A role applies in the holder's unit and every unit below it." The People table gains a Unit column, showing the unit's name and the path in small text. The Invite and Manage modals gain a Unit select, limited to the caller's subtree.

### 4. Per-unit approval rules and how they combine

- **The table.** `enterprise_unit_rules` (unit_id primary key, account_id, threshold, security_signoff, self_approve, off_contract, note, updated_by, updated_on). Every rule column is nullable, and null means "as above".
- **Effective rules for a unit** are worked out along the path from the account down to the unit:

  | Rule | How it combines | Effect |
  |---|---|---|
  | `threshold` | the lowest of the account's and every unit's on the path | a unit can only lower it |
  | `security_signoff` | on if the account or any unit on the path has it on | a unit can only turn it on |
  | `self_approve` | on only if the account has it on and no unit on the path says `false` | a unit can only turn it off (a check refuses `true` on a unit row) |
  | `off_contract` | the strictest on the path, in the order allow, reason, approval | a unit can only tighten it |

  - *Reason:* a unit can tighten the account's controls but never loosen them. The account's policy is then a floor that an auditor can read in one place.
- **Account-only switches.** `duplicate_flag` and `auto_approve_renewals` stay on the account only.
  - *Reason:* neither has asked to vary by unit, and leaving them out keeps the table small.
- **`unit_effective_rules(p_unit)`.** A security definer, stable function that returns the effective values. For each value it also names the unit that set it, or `account`. It is granted to `authenticated`, and it refuses a unit outside the caller's account unless the caller is the operator.
- **The browser decides `need` from the effective rules.** `raiseRequisition` reads the effective rules of the chosen cost centre's unit and passes them to `needFor` and `needWithRules`, which are unchanged. `policy_note` names the unit when a unit rule tightened something, for example: "At or above the ₹1,000 threshold set for Karnataka — finance approval required".
- **The database now checks `need` on insert.** `guard_requisition()` recomputes the minimum `need` from the effective rules when the requisition is in the account's own currency, and refuses a lower one. In another currency it trusts the browser, as today, because conversion stays the application's job (20260802480000).
  - *Reason:* per-unit rules make a wrong `need` easier to send, and a control that the browser alone enforces is not a control.
- **The stored `need` stays what the rules said on the day** (20260801000000). Changing a unit's rules later does not touch pending requisitions.
- **Off-contract lines.** `guard_requisition_line_price` (latest copy, 20261112100000, only the rule lookup changed) stamps the effective `off_contract` of the requisition's unit instead of the account's.
- **Self-approval when deciding** is judged on the effective `self_approve` of the requisition's unit at decision time, as today's guard reads the policy at decision time.

### 5. Who may decide a requisition

`guard_requisition()` adds two checks to everything it checks today:

- **Raising.** The requisition's cost centre must be in the raiser's subtree. With no cost centre, the raiser must be at the root.
- **Deciding.** The requisition's unit must be in the approver's subtree. An approver in a sibling or child unit is refused: "REQ-… is for Hubli depot, which is outside South — your approvals cover South and the units below it." Root approvers can decide everything, as today.
- **`canDecide`** (`enterprise.ts`) says the same thing first, so the refusal reaches the screen as a sentence before anything is written.
- **Separation of duties, sign-off types and `approve_limit`** are unchanged.
- **Delegation** (`delegate_id`) is unchanged. A delegate decides with their own scope, not the absent person's.
  - *Reason:* borrowing scope through out-of-office would be a hidden way round decision 3.
- **`approval.pending`** is addressed to approvers whose subtree holds the requisition's unit, wherever the recipients are resolved.

### 6. What each user sees

Scope is the user's home unit and everything below it. Three helpers do the work, each security definer and stable, with `search_path = public`. Policies call them as `(select …)`, so they are evaluated once per statement:

- `my_unit_scope()`: the unit ids in the caller's subtree;
- `my_cost_centre_scope()`: the cost centres in those units;
- `my_scope_is_root()`.

If a profile is attached to an account but has no `enterprise_users` row, the helpers treat it as the root, which is today's behaviour, and the migration names every such profile in a NOTICE.

The business RLS policies are replaced as follows. The operator and seller policies do not change.

| Table | A business user reads |
|---|---|
| `enterprise_requisitions` (and its lines, through the existing `exists`) | the account's rows where `my_scope_is_root()`, or `cost_centre` is in `my_cost_centre_scope()`, or the row was raised by the caller |
| `orders`, `order_items` (business rows) | the same rule: root, cost centre in scope, or `ordered_by` is the caller |
| `enterprise_cost_centres` | rows whose `unit_id` is in `my_unit_scope()` |
| `enterprise_subscriptions` | `cost_centre` in scope, or no cost centre and the caller is at the root |
| `enterprise_units`, `enterprise_unit_rules`, `enterprise_users`, `enterprise_roles`, the approval policy and the buying rules | the whole account, as today |
| invoices, billing, credit position, price books, preferences, reorder lists | the whole account, as today |

- *Reasons:*
  - Your own requests and orders stay visible after a cost centre moves away.
  - The people directory and the tree stay whole, so a buyer can see who approves for them. Spec 25 masking is untouched, because it still applies through `enterprise_users_protected`.
  - Invoices are one document per account and currency (spec 12) and cannot be split by unit.
- **Writes.** `account_write_enterprise_requisitions` gains the same scope in its `with check`, and the guard repeats it.
- **Budgets.** Approvals and the dashboard show, for a user who is not at the root, "Budget this quarter for ⟨unit⟩": the sum of the caps of the cost centres in scope. The account's `budget_year` stays the root user's figure. `fy_starts` stays on the account.
  - *Reason:* a site buyer shown the whole company's yearly budget learns nothing about their own room to spend.
- **Requisition panel.** The cost centre select lists only cost centres in scope, which RLS now gives it. The panel's "Approval" line names the unit whose rule applied.
- **Reports (spec 28).** Both business reports stay invoker, so RLS scopes them. Each also gains:
  - an optional `unit` filter: that unit and everything below it, limited to the caller's scope;
  - a Unit column.

  `report_spend_against_budget` (latest copy) also keeps only rows whose cost centre is in the caller's scope. Without that, the caller's own orders into a cost centre that has since moved away would show against a budget row they cannot read. Totals and CSV keep their currency rules.
- **Definer functions that return account rows to a business user** must apply the same scope. The implementation lists every `security definer` function reachable by the `enterprise` persona and either scopes it or records why it is account-wide. Credit (`account_exposure`) stays account-wide by design, per decision 8.

### 7. Screens

All screens are built from the shared design system: `PageHeader`, `SectionCard`, `Table`, `Td`, `RowActions`, `Drawer`, `ConfirmDialog`, `Callout`, `StatusBadge`, `Fact`, `KpiCard`, `Toggle` and `Dropdown`. No one-off styles. Tree indentation is added once to the shared `Td` as a `depth` prop, using the spacing tokens, so every tree in the product indents the same way.

- **Business console › Team & Roles › Business units**, a new `SectionCard` on the Team screen:
  - a table of the tree in order: Unit (indented), Cost centres, People, Budget this quarter, and Rules ("as account" or a short list of what is tightened);
  - row actions: Open, Add unit below, Rename, Move and Delete. Delete asks for confirmation, names the unit, and is disabled with the reason when the unit is not empty.
  - *Reason:* units are where people sit, so they belong beside people and roles, not on a separate screen.
- **The unit drawer:**
  - facts: path, depth, created by;
  - cost centres, each with a "Move to unit" action;
  - people, each with a "Move" action that needs `can_manage_users`;
  - **Approval rules:** each rule shows its effective value and "set by ⟨unit or account⟩", plus an editor that offers only tighter values (for example, a threshold field that refuses anything above the inherited one, with the reason);
  - a "What this changes" list in the style of `policyImpact`, counted against the unit's pending requisitions.
- **Approvals policy card.** It gains one line: "N units tighten these rules", linking to Business units.
- **Price book › Buying rules.** It gains the same line for `off_contract`.

### 8. What stays at account level

- **Credit, terms and holds (spec 30):** the limit, exposure, `account_credit_position`, `guard_requisition_credit` and `release_credit_hold`.
  - *Reason:* the marketplace lends to the legal entity, not to its branches. Per-unit credit would need a credit decision per unit.
- **Price books and preferred sellers (spec 9).**
  - *Reason:* they are negotiated with the account and every unit buys under them.
- **Reorder lists (spec 29):** lists stay shared across the account. When "Add to requisition" meets a line whose cost centre is outside the caller's scope, it adds the line without that cost centre and names the line in the result, as it names skipped products.
  - *Reason:* a shared list of what the company buys is useful to every unit. The cost centre is the only part that is unit-specific.
- **Invoices, billing and `invoice.due` reminders.**

### 9. The operator view

- **Operator › Accounts › business row › "Units"** opens a `Drawer`:
  - the read-only tree with people, cost centres and quarter budget per unit;
  - each unit's effective rules and who set them;
  - a warning `Callout` for any unit whose subtree holds a cost centre but no active approver of its own, saying "Root approvers decide these".
- **The operator does not edit the structure from the screen.**
  - *Reason:* the structure is the company's own configuration, like roles. `operator_all_*` policies are still created on both new tables, as on every enterprise table, so support can repair data.

### 10. Writing, and the audit trail

- **Definer RPCs** check the caller's account, role and scope, and return a sentence on refusal:
  - `save_business_unit(p_id, p_parent, p_name, p_code)` creates, renames or moves a unit;
  - `delete_business_unit(p_id)`;
  - `move_cost_centre_to_unit(p_cost_centre, p_unit)`;
  - `set_user_unit(p_user, p_unit)`;
  - `save_unit_rules(p_unit, p_rules jsonb)`.

  Direct writes to the two new tables are not granted to `authenticated`.
- **`enterprise_unit_log`** (id, account_id, unit_id, actor, action, detail jsonb, at) is append-only and written by the RPCs. The business Audit Log reads it beside its existing sources.
  - *Reason:* a rule change that moves who signs what has to be traceable to a person.
- **Personal data (spec 25).** Nothing new is personal, and nothing is tagged. `actor` stores the `enterprise_users.id`, not a name, and names are read through `enterprise_users_protected`. The new tables' rows are read from base tables only because they hold no tagged columns.

### Recorded by the controller (2026-12-22)

- **Warn before moving a user.** Moving a user into a unit below the root narrows what they see at once. The Manage modal says so, naming how many requisitions and orders they would stop seeing, and asks for confirmation (ConfirmDialog).
- **Time the orders policy.** The implementer times the business orders list read before and after the unit scope (EXPLAIN on the policy's predicate). If it is slower, it adds an index on the ancestor path, and records the figures in its report.
- **Need on insert.** The recomputed `need` is compared at the same rounding the panel uses (two decimals, in the account's currency). A raise exactly at the threshold is decided the way the panel decides it, so the browser and the database never disagree.
- **Built after specs 29 and 30 merge.** It copies their latest definitions of `add_list_to_requisition` and the credit guard.

## Not changing

- Roles, their flags and the permission grid's columns.
- Separation of duties, sign-off types, `approve_limit`, `duplicate_flag`, `auto_approve_renewals` and delegation.
- How `need` is stored and kept as it was on the day.
- Cost centre caps, quarters, `spent_quarter`, `budget_year` and `fy_starts`.
- Price books, preferred sellers, credit, terms, holds, invoicing, dunning, settlement and the ledger.
- Spec 25 masking and who sees whose personal data.
- The operator's access to every table.
- What anybody sees on an existing account until somebody creates a unit and moves people or cost centres into it.

## Migration (for the user to apply)

`20261218100000_business_units.sql`. It applies after spec 29's and spec 30's migrations (20261216300000 and 20261217100000), is one transaction and idempotent, and copies the latest version of every function it replaces.

**Contents:**

- Tables:
  - `enterprise_units`, with its root index, path and depth trigger, and checks;
  - `enterprise_unit_rules`, with checks: `self_approve` is never `true`, `off_contract` takes the three values, `threshold >= 0`;
  - `enterprise_unit_log`.
- Columns: `enterprise_users.unit_id` and `enterprise_cost_centres.unit_id`, each with its default trigger.
- Functions:
  - `my_unit_scope`, `my_cost_centre_scope`, `my_scope_is_root` and `unit_effective_rules`;
  - the five RPCs;
  - replaced: `guard_requisition`, `guard_enterprise_user`, `guard_requisition_line_price`, `add_list_to_requisition`, `report_spend_against_budget` and `report_requisition_approvals`.
- RLS: the business policies in decision 6 replaced, and RLS with operator and account-read policies on the new tables. Grants and revokes are explicit: helpers and RPCs to `authenticated`, trigger functions revoked from `anon` and `authenticated`.
- **Backfill:**
  - one root unit per account, `BU-<account id>`, named after `company`;
  - every user and every cost centre placed in it;
  - no rules rows;
  - counts per account reported in a NOTICE and in `operator_audit_log`.

  Every effective rule then equals the account's, so behaviour is unchanged.

**Self-check, last, inside a savepoint rolled back with `ZZ999`.** Personas and `auth.uid()` are set with `set_config(…, true)` inside the savepoint.

1. Every account has exactly one root, and every user and cost centre has a unit in its own account.
2. Every root's effective rules equal the account's policy and buying rules. Recomputing `need` for every existing requisition in the account's own currency gives the stored value, and any mismatch is NOTICEd.
3. For a sample of real users, the requisitions, orders, cost centres and subscriptions they can read after the migration are the same set as before.
4. A tree built as root › division › region › site works. A fifth level, a cycle, a parent in another account and a duplicate sibling name are each refused.
5. Combining rules:
   - a unit threshold below the account's applies to the units under it, and one above is ignored;
   - `security_signoff` switched on at a unit applies below it;
   - a unit row with `self_approve = true` is refused;
   - `off_contract` takes the strictest value on the path.
6. A requisition raised into a cost centre outside the raiser's scope is refused. One sent with a `need` lower than the effective rules ask, in the account's currency, is refused. An off-contract line gets the unit's rule.
7. Deciding:
   - an approver in a sibling unit is refused;
   - one in the parent unit, and one at the root, may decide;
   - the raiser still cannot sign their own requisition when `self_approve` is off for that unit.
8. RLS:
   - a site buyer reads only their subtree's requisitions, orders, cost centres and subscriptions, plus what they raised or ordered;
   - moving a cost centre to another unit moves its rows with it.
9. The two business reports, run as a site buyer, return only that site's cost centres. The `unit` filter narrows them further and cannot widen them.
10. Guards:
    - a policy setter cannot edit their own unit's rules or those of units above it;
    - a user manager cannot move anybody outside their subtree, or move themselves;
    - removing the last root finance approver or root user manager is refused.
11. Deleting a unit with children, people or cost centres is refused, deleting the root is refused, and deleting an empty unit works and writes `enterprise_unit_log`.
12. `add_list_to_requisition`, run as a site buyer, adds a line whose cost centre is out of scope without that cost centre and names it.
13. `enterprise_users_protected` returns the same rows and the same masking to a business user before and after the user is moved.

**On live data, the self-check NOTICEs and skips, and never aborts.** These cases are reported in a NOTICE and the check goes on:

- a profile with an account but no `enterprise_users` row;
- a stored `need` that disagrees with the policy;
- an account with no finance approver or no user manager to build a case with;
- a case it cannot build because no suitable account, cost centre or product exists.

Only a defect in the migration's own objects raises.

**Init-plan rule:** no IF condition ever calls a writing function (`save_business_unit`, `delete_business_unit`, `move_cost_centre_to_unit`, `set_user_unit`, `save_unit_rules`, `add_list_to_requisition`, or any insert or update through the guards) together with subqueries that read what it wrote. Each call is made in its own statement into a variable, and the effect is read in the next statement.

## Tests

- **Unit (`src/lib/businessUnits.ts`):**
  - building the tree from rows, the depth limit and cycle detection;
  - effective rules: each of the four combinations, with "set by";
  - the subtree test and the scope list;
  - `needFor` and `policyNoteFor` with a unit-tightened threshold;
  - `canDecide` refusals for a sibling unit and for a raise outside scope;
  - the "tighter only" checks on the rules editor;
  - the unit budget as a sum of caps.
- **DOM:**
  - the Business units card: tree order and indentation, and row actions disabled with their reasons;
  - the unit drawer: effective rules with "set by", a refused looser value, moving a cost centre, moving a person;
  - Delete confirmation that names the unit;
  - the Team Unit column, and the Unit select in Invite and Manage;
  - Approvals: the sibling-unit refusal sentence and the unit's quarter budget;
  - the requisition panel's approval line naming the unit;
  - the operator Units drawer and its warning;
  - the reports' unit filter;
  - graceful degradation before the migration: no `unit_id` columns means no Units card, no Unit column, and every screen as today.
- **Migration (text checks):**
  - each replaced function is the latest copy, with only the stated changes;
  - the business policies call the helpers as `(select …)`;
  - no direct grants on the new tables;
  - the init-plan rule;
  - the self-check is wrapped in a savepoint with `ZZ999`, and its only raises are its own.
- **After apply (live, read only):** run the enterprise and reports integration tests again. Every count a demo user sees should be unchanged.

## Order

- **Branch:** `business-units`. Implement it after spec 29 and spec 30 are merged and their migrations applied. It replaces `add_list_to_requisition` from spec 29. It touches no spec 30 function, but it runs after spec 30 to keep the migrations in one line.
- **Steps:**
  1. tables, backfill, helpers and RLS;
  2. the guards and `need` on insert;
  3. the RPCs and the log;
  4. the screens;
  5. the reports and the operator drawer.
- The migration is for the user to apply.
- **On merge:** update the README ("What changed recently"; the nightly jobs do not change), `backlog.md` and memory.

### Risks to watch

- **RLS on `orders`.** `orders` is the busiest table, and its business policy gains a scope test. The helpers are called once per statement, and `orders_cost_centre_idx` already exists, but the order screens and reports should be timed before and after on live data.
- **The database now checks `need` on insert.** A raise that passes in the browser could be refused if the two disagree, for example on rounding at the threshold. The self-check recomputes every stored `need`, and the unit tests share one fixture between browser and SQL.
- **Definer functions bypass RLS.** Any `security definer` function that returns account rows to a business user ignores the new scope unless it is changed. The audit in decision 6 is part of the work, not optional.
- **Narrowing is a surprise.** A user moved into a unit stops seeing the rest of the account's requisitions and orders at once. The Manage modal should say so before the move ("Anita will see Retail estate and the units below it"), and the log records who moved whom.
- **Spec 29 is not merged.** If `add_list_to_requisition` changes before this branch starts, the copy here must be taken again.
