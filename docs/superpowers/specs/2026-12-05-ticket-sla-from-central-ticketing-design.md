# Spec 24: ticket SLAs and escalations, pulled from the central ticketing system

The user asked for this on 2026-12-05, from a screenshot of a ticket's detail on Operator › Tickets & SLA:

> "the view of SLAs/elapsed time for escalation and so on shold be available as this is available in the centralized ticketing from which system shall pull the information and publish."

The user asked Claude to take the decisions; they are recorded below. The alignment of the ticket's action bar was fixed and merged separately on 2026-12-05.

## Today

- **Ticket fields.** `support_tickets` holds:
  - `sla_mins`, `first_response_mins`, `resolution_mins`;
  - the waiting clock (`waiting_minutes`, `waiting_since`);
  - `breached`, `escalated` and `escalated_at`.
- **SLA targets.** `support_sla` holds one row per priority, with respond/resolve minutes and a priority-queue multiplier.
- **What the screen shows.** Only a "SLA breached" line and two warning icons in the queue. Nobody can see:
  - elapsed time against target;
  - time left;
  - paused time;
  - the escalation level, or when the next escalation is due.
- **No central system.** Nothing connects to a central ticketing system. Every figure is local, and some of it is seeded.

## Decisions

### 1. The central ticketing system is the source of truth for SLA and escalation

- **Contract.** The marketplace does not compute SLAs of its own when a central system is connected. It pulls and publishes what that system says. The contract is vendor-neutral: ServiceNow, Jira Service Management, Zendesk, Freshservice or an in-house desk can fill it.
- **The connection.** `ticketing_connection` holds one row:
  - system name;
  - base URL;
  - auth method, and a secret hint only (never the secret);
  - mode: sandbox or live;
  - status;
  - last successful sync, and the last error.
- **The settings screen.** Operator › Platform › Ticketing connection shows and edits the row. It follows the pattern of the Channels screen:
  - "Test connection" sits beside the mode;
  - a connection only goes live after a passing test.
- **Getting data in.** The central system pushes changes, or a poll pulls them. Both end in one function, `ingest_ticket_sla(p jsonb)`:
  - it is security definer;
  - it is callable only by the scheduler/service role or the operator;
  - it is idempotent on (`external_key`, `updated_at`).

  The nightly runner gains no new job. Ingestion is event-driven, and a poll job can be added when a real system is chosen.
- **No connection, or a failing one.** The screen shows the **local estimate**, computed from today's fields: the `support_sla` targets, opened_at, the waiting clock and the priority-queue multiplier. It is labelled "Estimated here: no ticketing system connected" (or "…: last sync failed at …"), so nobody mistakes it for the official clock.

### 2. What is stored per ticket

**`ticket_sla`** has one row per ticket:
- `ticket_id`, `external_key`;
- `policy` (name);
- **First response:** `respond_target_mins`, `respond_due_at`, `responded_at`.
- **Resolution:**
  - `resolve_target_mins`, `resolve_due_at`;
  - `elapsed_mins` (business time, as the central system counts it);
  - `paused_mins`, `paused_since`.
- **State:** `on_track`, `at_risk`, `breached`, `paused` or `met`.
  - "At risk" is the central system's flag. Locally it means 75% or more of the target has been used.
- **Escalation:**
  - `escalation_level` (0–3);
  - `escalated_to` (group or person);
  - `next_escalation_at`;
  - `next_escalation_to`.
- **Provenance:** `source` (`central` or `local_estimate`) and `synced_at`.

**`ticket_escalations`** is the history:
- ticket;
- level;
- at;
- to;
- reason;
- by `auto` (timer) or `manual` (person, named);
- source.

**`ticket_escalation_matrix`** is read-only here: it is pulled from the central system, or seeded as a local default. It holds, per priority, the level, the share of time after which it fires, and who it goes to. The marketplace shows the matrix but does not edit it while a central system is connected; edits happen there.

**Escalate button.** It writes an outbox row, `ticketing_outbox`, which goes to the central system:
- the ticket shows "Escalation requested, waiting for <system>" until the next sync confirms it;
- without a connection it escalates locally, as today.

**Access.**
- The operator reads everything.
- Sellers and business buyers read the SLA of their own tickets through a narrow view: the response and resolution due times and the state only, with no internal escalation names.

### 3. What the screens show

**Ticket detail: an "SLA" panel above the conversation.**
- **Two meters**, built with the shared chart or progress pieces:
  - First response: met or due, with elapsed against target.
  - Resolution: elapsed against target, then time left or "overdue by", plus paused time.

  A StatusBadge shows the state.
- **Escalation:**
  - the current level and who has it;
  - the next level, when it fires (a countdown) and to whom;
  - the history list.
- **Provenance line:** "From ServiceNow · synced 3 min ago · INC0012345", or the local-estimate label.

**Queue:**
- a "Time left" column, sorted by due time by default, with negative values for overdue;
- the state shown as a StatusBadge;
- an escalation level chip.

**Page head:** KpiRow with:
- open;
- at risk;
- breached;
- escalated;
- median time to first response (7 days).

**Seller and business ticket views:** "We'll reply by …" and "Target to resolve by …", taken from the same data.

All of it uses the shared design system: PageHeader, KpiRow, Table/Td kinds, StatusBadge, Drawer and tokens.

### 4. Seed and demo

- The migration fills `ticket_sla` for every existing ticket with the local estimate, as `local_estimate`.
- It seeds a default escalation matrix:
  - P1: L1 at 50% to the team lead, L2 at 100% to the service manager, L3 at 150% to the head of support;
  - P2–P4: the same shares, longer clocks.
- No connection row is seeded as live. The settings screen starts in sandbox with no endpoint, so the screens honestly show "Estimated here".
- A **demo sync** button (sandbox only, operator) feeds a sample central payload through `ingest_ticket_sla` for one ticket. This shows the central path end to end without a real system.

## Not changing

- The waiting-on-customer rule.
- Resolve and confirm flows.
- Ticket creation.
- Content-feedback tickets, which stay outside the service SLA.

## Migration (for the user to apply)

`20261205300000_ticket_sla_from_central_ticketing.sql`:
- **Contents:**
  - the tables and RLS;
  - the narrow requester view;
  - the functions `ingest_ticket_sla`, `estimate_ticket_sla(ticket)`, `refresh_local_ticket_sla()` (used when not connected), `request_ticket_escalation` and `save_ticketing_connection`;
  - the seed.
- **Self-check (rolled back):**
  - the estimate matches the known targets;
  - ingesting a payload twice is idempotent;
  - an older payload never overwrites a newer one;
  - a requester sees only their own ticket's narrow fields;
  - only the operator or the scheduler can ingest.

## Tests

- **Unit:**
  - the local estimate (business clock, pause, multiplier);
  - the state thresholds;
  - "time left" and "overdue by" formatting;
  - payload parsing.
- **DOM:**
  - the SLA panel for the central and estimated sources;
  - the queue column and sort;
  - Escalate creates an outbox request and shows "waiting for";
  - the settings screen's test-before-live rule;
  - graceful degradation before the migration (today's screen).

## Order

The branch is `ticket-sla`. It can run alongside spec 22 because the files are different. It merges after spec 22, and spec 23 follows it.
