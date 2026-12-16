# Spec 29: reorder lists for business buyers

The user asked for "reorder lists + buyer spend analytics" (backlog, 2026-11-26) and left the decisions to Claude. They are recorded below.

Spend analytics comes in the business-buyer report set of spec 28 part 2: spend by category, cost centre and seller against budget. This spec covers only the reorder lists.

## Decisions

### 1. What a reorder list is

A named list of products and quantities that a business account buys again and again, for example "Monthly site consumables" or "New starter kit".

- **Ownership:** it belongs to the account, not to one user, so colleagues share it.
- **Who can change it:** users who can raise requisitions can create, rename, edit and delete lists. Read-only users can view them.
- **Lines:** each line has a product, a quantity, an optional cost centre and an optional note.
- **Pricing:** the list keeps no prices. Prices are always the account's price for the product today (price book or list price), shown when the list is used.

### 2. Making a list

From any of these:

- an order: "Save as reorder list" on a past order;
- a requisition: the same action;
- scratch: "New list", then add products from Browse;
- an open list: "Add to list…" on a product, which goes into an existing list.

### 3. Using a list

**"Add to requisition"** puts every line into the requisition panel (the basket kept in the database by spec 11) at its saved quantity and cost centre. It goes through the panel's existing path, so the following stay exactly as they are:

- price re-check;
- stock flag and cap;
- approvals;
- budget.

A line that can no longer be bought is skipped and named in the result: the product is retired, not sold in the account's market, or the account can't buy it. Nothing is added silently in its place.

### 4. Screen

Business console › **Reorder lists**. It is built from the shared design system:

- a table of lists, with name, number of lines, last used and last changed by;
- a list drawer where lines are edited;
- row actions: Add to requisition, Rename, Duplicate and Delete. Delete asks for confirmation and names the list.

### 5. Data

- `reorder_lists` (id, account_id, name, created_by, created_at, updated_by, updated_at, last_used_at). The name is unique per account.
- `reorder_list_lines` (list_id, product_id, quantity > 0, cost_centre, note, sort_order).
- RLS: members of the account read the lists, and requisition-raisers write them. Operators read, for support.
- Writes go through definer RPCs (`save_reorder_list`, `delete_reorder_list`, `add_list_to_requisition`). Every RPC checks membership and role, so nobody can write to another account's list.
- Spec 25 is unaffected: lists hold no personal data.

## Not changing

- How requisitions, approvals, prices, budgets or the basket work.

## Migration (for the user to apply)

`20261216300000_reorder_lists.sql`. It is one transaction and idempotent. Its self-check, rolled back, covers:

- a list saved from an order;
- "Add to requisition" adding the lines through the basket path;
- a retired product being skipped and named;
- another account being refused;
- a read-only user being refused writes.

## Tests

- **Unit:** building a list from an order, and line validation.
- **DOM:** the lists screen, the drawer, Add to requisition with a skipped line, Delete confirmation, and graceful degradation before the migration.
- **Migration:** text checks.

## Order

Branch `reorder-lists`, alongside spec 28 part 2 and spec 15's review.
