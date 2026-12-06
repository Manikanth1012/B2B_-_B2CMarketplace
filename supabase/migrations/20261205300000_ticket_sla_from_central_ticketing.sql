/*
 * Spec 24: ticket SLAs and escalations, pulled from the central ticketing system.
 *
 * docs/superpowers/specs/2026-12-05-ticket-sla-from-central-ticketing-design.md
 *
 *   1. `ticketing_connection` — one row: the central system's name, base URL,
 *      auth method and a secret HINT (the secret itself is never stored here),
 *      mode (sandbox or live), status, last successful sync and last error.
 *      It goes live only after a passing test: `save_ticketing_connection`,
 *      `test_ticketing_connection`.
 *
 *   2. `ticket_sla` — one row per ticket: targets, due times, elapsed and
 *      paused time, state, escalation level and the next escalation, and where
 *      the figures came from (`central` or `local_estimate`).
 *      `ticket_escalations` is the history; `ticket_escalation_matrix` the
 *      per-priority ladder (seeded as a local default, replaced by the central
 *      system's); `ticketing_outbox` holds escalation requests for the central
 *      system.
 *
 *   3. `ingest_ticket_sla(jsonb)` — the one way central figures get in, pushed
 *      or polled. Operator, scheduler or service role only. Idempotent on
 *      (external_key, updated_at); an older payload never overwrites a newer.
 *
 *   4. With no central figures, the local estimate: `estimate_ticket_sla`,
 *      `refresh_local_ticket_sla`, and a trigger keeping each ticket's row
 *      current as the ticket changes. A central row is never overwritten by an
 *      estimate.
 *
 *   5. `request_ticket_escalation` — with a live connection it writes an
 *      outbox row and waits for the next sync to confirm it; without one it
 *      escalates locally, as before.
 *
 *   6. `ticket_sla_requester` — the narrow view a seller, business or shopper
 *      reads: due times and the state of their own tickets, no names.
 *
 *   7. `demo_ticket_sla_sync` — sandbox only: feeds a sample central payload
 *      for one ticket through `ingest_ticket_sla`.
 *
 * Idempotent, one transaction, self-check last (rolled back with ZZ999).
 */

begin;

/* ============================================================ 1. tables === */

create table if not exists public.ticketing_connection (
  id              integer primary key default 1 check (id = 1),
  system_name     text,
  base_url        text,
  auth_method     text not null default 'api_key'
                  check (auth_method in ('none', 'api_key', 'basic', 'oauth2')),
  /* The last characters of the credential, so a person can tell which one is
     loaded. The credential lives with the integration, never in this table. */
  secret_hint     text,
  mode            text not null default 'sandbox' check (mode in ('sandbox', 'live')),
  status          text not null default 'not_configured'
                  check (status in ('not_configured', 'untested', 'test_passed', 'test_failed', 'connected', 'sync_failed')),
  last_test_at    timestamptz,
  last_test_ok    boolean,
  last_test_note  text,
  last_sync_at    timestamptz,
  last_error      text,
  last_error_at   timestamptz,
  updated_at      timestamptz not null default now(),
  updated_by      text
);

create table if not exists public.ticket_escalation_matrix (
  priority     text not null references public.support_sla(priority) on delete cascade,
  level        integer not null check (level between 1 and 3),
  /* Share of the resolution target after which this level fires. */
  share_pct    integer not null check (share_pct > 0),
  escalate_to  text not null,
  source       text not null default 'local_default' check (source in ('local_default', 'central')),
  synced_at    timestamptz,
  primary key (priority, level)
);

create table if not exists public.ticket_sla (
  ticket_id            text primary key references public.support_tickets(id) on delete cascade,
  external_key         text,
  policy               text,
  respond_target_mins  integer,
  respond_due_at       timestamptz,
  responded_at         timestamptz,
  resolve_target_mins  integer,
  resolve_due_at       timestamptz,
  elapsed_mins         integer not null default 0,
  paused_mins          integer not null default 0,
  paused_since         timestamptz,
  state                text not null default 'on_track'
                       check (state in ('on_track', 'at_risk', 'breached', 'paused', 'met')),
  escalation_level     integer not null default 0 check (escalation_level between 0 and 3),
  escalated_to         text,
  next_escalation_at   timestamptz,
  next_escalation_to   text,
  source               text not null default 'local_estimate' check (source in ('central', 'local_estimate')),
  synced_at            timestamptz not null default now(),
  /* The central system's own updated_at for the payload this row came from. */
  central_updated_at   timestamptz
);

create unique index if not exists ticket_sla_external_key_idx
  on public.ticket_sla (external_key) where external_key is not null;

create table if not exists public.ticket_escalations (
  id            bigint generated by default as identity primary key,
  ticket_id     text not null references public.support_tickets(id) on delete cascade,
  level         integer not null check (level between 1 and 3),
  at            timestamptz not null,
  escalated_to  text,
  reason        text,
  by_kind       text not null check (by_kind in ('auto', 'manual')),
  by_name       text,
  source        text not null check (source in ('central', 'local_estimate'))
);

create unique index if not exists ticket_escalations_once_idx
  on public.ticket_escalations (ticket_id, source, level, at);

create table if not exists public.ticketing_outbox (
  id            bigint generated by default as identity primary key,
  ticket_id     text not null references public.support_tickets(id) on delete cascade,
  kind          text not null check (kind in ('escalate')),
  payload       jsonb not null default '{}'::jsonb,
  state         text not null default 'pending' check (state in ('pending', 'sent', 'confirmed', 'failed')),
  requested_by  text,
  requested_at  timestamptz not null default now(),
  confirmed_at  timestamptz,
  note          text
);

create index if not exists ticketing_outbox_pending_idx
  on public.ticketing_outbox (ticket_id) where state in ('pending', 'sent');

/* ================================================================ RLS === */

alter table public.ticketing_connection     enable row level security;
alter table public.ticket_escalation_matrix enable row level security;
alter table public.ticket_sla               enable row level security;
alter table public.ticket_escalations       enable row level security;
alter table public.ticketing_outbox         enable row level security;

drop policy if exists "operator_read_ticketing_connection" on public.ticketing_connection;
drop policy if exists "operator_read_ticket_escalation_matrix" on public.ticket_escalation_matrix;
drop policy if exists "operator_read_ticket_sla" on public.ticket_sla;
drop policy if exists "operator_read_ticket_escalations" on public.ticket_escalations;
drop policy if exists "operator_read_ticketing_outbox" on public.ticketing_outbox;

/* The desk reads everything. Every write goes through the functions below. */
create policy "operator_read_ticketing_connection" on public.ticketing_connection
  for select to authenticated using (public.current_persona() = 'operator');
create policy "operator_read_ticket_escalation_matrix" on public.ticket_escalation_matrix
  for select to authenticated using (public.current_persona() = 'operator');
create policy "operator_read_ticket_sla" on public.ticket_sla
  for select to authenticated using (public.current_persona() = 'operator');
create policy "operator_read_ticket_escalations" on public.ticket_escalations
  for select to authenticated using (public.current_persona() = 'operator');
create policy "operator_read_ticketing_outbox" on public.ticketing_outbox
  for select to authenticated using (public.current_persona() = 'operator');

revoke all on public.ticketing_connection, public.ticket_escalation_matrix, public.ticket_sla,
              public.ticket_escalations, public.ticketing_outbox from public, anon;
revoke insert, update, delete, truncate, references, trigger
    on public.ticketing_connection, public.ticket_escalation_matrix, public.ticket_sla,
       public.ticket_escalations, public.ticketing_outbox from authenticated;
grant select on public.ticketing_connection, public.ticket_escalation_matrix, public.ticket_sla,
                public.ticket_escalations, public.ticketing_outbox to authenticated;

/* ===================================================== 2. who may write === */

create or replace function public.ticketing_writer()
returns boolean language sql stable security definer set search_path = public as $$
  select public.is_scheduler()
      or coalesce(public.current_persona(), '') = 'operator'
      or coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '') = 'service_role'
$$;

revoke all on function public.ticketing_writer() from public, anon, authenticated;

/* Whether escalations go to the central system rather than being made here. */
create or replace function public.ticketing_is_live()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.ticketing_connection c where c.id = 1 and c.mode = 'live')
$$;

revoke all on function public.ticketing_is_live() from public, anon;
grant execute on function public.ticketing_is_live() to authenticated;

/* ===================================================== 3. the estimate === */

/**
 * The local estimate for one ticket at `p_now`, from today's fields: the
 * `support_sla` targets, opened_at, the waiting clock and the priority-queue
 * multiplier (Business Plus and above, by the account's organisation tier).
 * The clock is the policy's own: 24 hours a day, less time spent waiting on the
 * requester. `p_floor` keeps an escalation level somebody already made.
 * Writes nothing.
 */
create or replace function public.ticket_sla_estimate_core(p_ticket text, p_now timestamptz, p_floor integer default 0)
returns public.ticket_sla language plpgsql stable security definer set search_path = public as $fn$
<<est>>
declare
  t           record;
  s           record;
  m           record;
  r           public.ticket_sla;
  mult        numeric := 1;
  paused_now  integer := 0;
  v_opened    timestamptz;
  v_end       timestamptz;
  v_level     integer := 0;
begin
  select * into t from public.support_tickets st where st.id = p_ticket;
  if not found then return null; end if;
  select * into s from public.support_sla sl where sl.priority = t.priority;
  if not found then return null; end if;

  if t.account_id is not null and exists (
       select 1 from public.loyalty_members lm
         join public.loyalty_tiers lt on lt.id = lm.tier
        where lm.account_id = t.account_id and lt.kind = 'enterprise' and lt.sort_order >= 3) then
    mult := coalesce(s.priority_queue_multiplier, 1);
  end if;

  v_opened := coalesce(t.opened_at, p_now);
  r.ticket_id := t.id;
  r.policy := s.priority || ' ' || s.label;
  r.respond_target_mins := greatest(1, round(s.respond_mins * mult))::integer;
  r.respond_due_at := v_opened + make_interval(mins => r.respond_target_mins);
  if t.first_response_mins is not null then
    r.responded_at := v_opened + make_interval(mins => t.first_response_mins);
  end if;
  r.resolve_target_mins := s.resolve_mins;

  if t.waiting_on_customer and t.waiting_since is not null then
    paused_now := greatest(0, floor(extract(epoch from (p_now - t.waiting_since)) / 60))::integer;
    r.paused_since := t.waiting_since;
  end if;
  r.paused_mins := coalesce(t.waiting_minutes, 0) + paused_now;

  v_end := p_now;
  if t.status in ('resolved', 'closed') then
    v_end := coalesce(t.resolved_at, p_now);
  end if;
  r.elapsed_mins := greatest(0, floor(extract(epoch from (v_end - v_opened)) / 60)::integer - r.paused_mins);
  r.resolve_due_at := v_opened + make_interval(mins => r.resolve_target_mins + r.paused_mins);

  if t.status in ('resolved', 'closed') then
    if r.elapsed_mins > r.resolve_target_mins then r.state := 'breached'; else r.state := 'met'; end if;
  elsif r.paused_since is not null then
    r.state := 'paused';
  elsif r.elapsed_mins > r.resolve_target_mins then
    r.state := 'breached';
  elsif r.elapsed_mins * 100 >= 75 * r.resolve_target_mins then
    r.state := 'at_risk';
  else
    r.state := 'on_track';
  end if;

  select coalesce(max(em.level), 0) into v_level
    from public.ticket_escalation_matrix em
   where em.priority = t.priority and em.share_pct * r.resolve_target_mins <= r.elapsed_mins * 100;
  if t.escalated then v_level := greatest(v_level, 1); end if;
  v_level := least(3, greatest(v_level, coalesce(p_floor, 0)));
  r.escalation_level := v_level;
  if v_level > 0 then
    select em.escalate_to into r.escalated_to
      from public.ticket_escalation_matrix em where em.priority = t.priority and em.level = v_level;
  end if;

  if t.status not in ('resolved', 'closed') and r.paused_since is null then
    select em.level, em.share_pct, em.escalate_to into m
      from public.ticket_escalation_matrix em where em.priority = t.priority and em.level = v_level + 1;
    if found then
      r.next_escalation_at := v_opened
        + make_interval(mins => r.paused_mins + ceil(r.resolve_target_mins * m.share_pct / 100.0)::integer);
      r.next_escalation_to := m.escalate_to;
    end if;
  end if;

  r.elapsed_mins := coalesce(r.elapsed_mins, 0);
  r.source := 'local_estimate';
  r.synced_at := p_now;
  return r;
end $fn$;

revoke all on function public.ticket_sla_estimate_core(text, timestamptz, integer) from public, anon, authenticated;

/**
 * Writes the estimate for one ticket, unless its row came from a live central
 * system — an estimate never overwrites the official clock. An escalation level
 * the clock reaches is written to the history as automatic.
 */
create or replace function public.ticket_sla_apply_estimate(p_ticket text, p_now timestamptz)
returns boolean language plpgsql security definer set search_path = public as $fn$
<<ap>>
declare
  cur      public.ticket_sla;
  e        public.ticket_sla;
  v_old    integer := 0;
  v_opened timestamptz;
  v_prio   text;
begin
  select * into cur from public.ticket_sla x where x.ticket_id = p_ticket for update;
  if cur.ticket_id is not null then
    /* Central figures are the official clock only while the connection is
       live. Without one (sandbox, or a connection taken back), a central row —
       a demo sync, or an abandoned system's — goes back to the estimate. */
    if cur.source = 'central' and public.ticketing_is_live()
       and not exists (select 1 from public.ticketing_connection c where c.id = 1 and c.status = 'sync_failed') then
      return false;
    end if;
    v_old := cur.escalation_level;
  end if;

  e := public.ticket_sla_estimate_core(p_ticket, p_now, v_old);
  if e.ticket_id is null then return false; end if;

  insert into public.ticket_sla (ticket_id, external_key, policy, respond_target_mins, respond_due_at, responded_at,
                                 resolve_target_mins, resolve_due_at, elapsed_mins, paused_mins, paused_since, state,
                                 escalation_level, escalated_to, next_escalation_at, next_escalation_to, source,
                                 synced_at, central_updated_at)
  values (e.ticket_id, null, e.policy, e.respond_target_mins, e.respond_due_at, e.responded_at,
          e.resolve_target_mins, e.resolve_due_at, e.elapsed_mins, e.paused_mins, e.paused_since, e.state,
          e.escalation_level, e.escalated_to, e.next_escalation_at, e.next_escalation_to, 'local_estimate',
          p_now, null)
  on conflict (ticket_id) do update set
    policy = excluded.policy, respond_target_mins = excluded.respond_target_mins,
    respond_due_at = excluded.respond_due_at, responded_at = excluded.responded_at,
    resolve_target_mins = excluded.resolve_target_mins, resolve_due_at = excluded.resolve_due_at,
    elapsed_mins = excluded.elapsed_mins, paused_mins = excluded.paused_mins,
    paused_since = excluded.paused_since, state = excluded.state,
    escalation_level = excluded.escalation_level, escalated_to = excluded.escalated_to,
    next_escalation_at = excluded.next_escalation_at, next_escalation_to = excluded.next_escalation_to,
    source = 'local_estimate', synced_at = excluded.synced_at;

  if e.escalation_level > v_old then
    select st.opened_at, st.priority into v_opened, v_prio from public.support_tickets st where st.id = p_ticket;
    insert into public.ticket_escalations (ticket_id, level, at, escalated_to, reason, by_kind, by_name, source)
    select p_ticket, em.level,
           least(p_now, coalesce(v_opened, p_now)
                 + make_interval(mins => e.paused_mins + ceil(e.resolve_target_mins * em.share_pct / 100.0)::integer)),
           em.escalate_to,
           em.share_pct || '% of the ' || e.resolve_target_mins || '-minute resolution target used',
           'auto', null, 'local_estimate'
      from public.ticket_escalation_matrix em
     where em.priority = v_prio and em.level > v_old and em.level <= e.escalation_level
       and em.share_pct * e.resolve_target_mins <= e.elapsed_mins * 100
    on conflict do nothing;
  end if;
  return true;
end $fn$;

revoke all on function public.ticket_sla_apply_estimate(text, timestamptz) from public, anon, authenticated;

/** The estimate for one ticket, as JSON. Writes nothing. */
create or replace function public.estimate_ticket_sla(p_ticket text)
returns jsonb language plpgsql stable security definer set search_path = public as $fn$
<<es>>
declare
  e public.ticket_sla;
begin
  if not public.ticketing_writer() then
    raise exception using errcode = '42501', message = 'Only the marketplace desk or the scheduler estimates ticket SLAs.';
  end if;
  e := public.ticket_sla_estimate_core(p_ticket, now(), 0);
  if e.ticket_id is null then return null; end if;
  return to_jsonb(e);
end $fn$;

revoke all on function public.estimate_ticket_sla(text) from public, anon;
grant execute on function public.estimate_ticket_sla(text) to authenticated;

/** Refreshes the local estimate for every service ticket (or one), skipping any
    whose figures came from the central system. Returns how many it wrote. */
create or replace function public.refresh_local_ticket_sla(p_ticket text default null)
returns integer language plpgsql security definer set search_path = public as $fn$
<<rl>>
declare
  v_id text;
  n    integer := 0;
begin
  if not public.ticketing_writer() then
    raise exception using errcode = '42501', message = 'Only the marketplace desk or the scheduler refreshes ticket SLAs.';
  end if;
  for v_id in
    select st.id from public.support_tickets st
     where (p_ticket is null or st.id = p_ticket)
       and st.category is distinct from 'Content feedback'
     order by st.id
  loop
    if public.ticket_sla_apply_estimate(v_id, now()) then n := n + 1; end if;
  end loop;
  return n;
end $fn$;

revoke all on function public.refresh_local_ticket_sla(text) from public, anon;
grant execute on function public.refresh_local_ticket_sla(text) to authenticated;

/* Keeps a ticket's estimate current as the ticket changes. Never blocks the
   ticket's own write: a failure here is a warning, not a refused reply. */
create or replace function public.support_tickets_refresh_sla()
returns trigger language plpgsql security definer set search_path = public as $fn$
<<tr>>
begin
  if new.category is distinct from 'Content feedback'
     and coalesce(current_setting('aventa.sla_ingesting', true), '') <> 'on' then
    begin
      perform public.ticket_sla_apply_estimate(new.id, now());
    exception when others then
      raise warning 'ticket SLA estimate for % not refreshed: %', new.id, sqlerrm;
    end;
  end if;
  return null;
end $fn$;

revoke all on function public.support_tickets_refresh_sla() from public, anon, authenticated;

drop trigger if exists support_tickets_sla_estimate on public.support_tickets;
create trigger support_tickets_sla_estimate
  after insert or update on public.support_tickets
  for each row execute function public.support_tickets_refresh_sla();

/* =================================================== 4. central figures === */

/**
 * The one way central SLA figures get in, whether the central system pushed
 * them or a poll pulled them. Vendor-neutral payload, one ticket per call:
 *
 *   { "ticket_id": "SUP-9001",          -- or found by external_key
 *     "external_key": "INC0012345",     -- required
 *     "updated_at": "2026-12-05T10:00:00Z", -- required, the central system's
 *     "system": "ServiceNow", "policy": "P1 Critical",
 *     "respond_target_mins": 30, "respond_due_at": "...", "responded_at": "...",
 *     "resolve_target_mins": 240, "resolve_due_at": "...",
 *     "elapsed_mins": 95, "paused_mins": 0, "paused_since": null,
 *     "state": "on_track|at_risk|breached|paused|met",
 *     "escalation_level": 1, "escalated_to": "Team lead",
 *     "next_escalation_at": "...", "next_escalation_to": "Service manager",
 *     "escalations": [{ "level": 1, "at": "...", "to": "Team lead",
 *                       "reason": "...", "by": "auto|manual", "by_name": null }],
 *     "matrix": [{ "priority": "P1", "level": 1, "share_pct": 50, "to": "Team lead" }] }
 *
 * Idempotent on (external_key, updated_at); an older payload never overwrites
 * a newer one. Returns { ok, result: applied | unchanged | stale, ticket_id }.
 */
create or replace function public.ingest_ticket_sla(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $fn$
<<ing>>
declare
  v_key     text;
  v_ticket  text;
  v_updated timestamptz;
  v_state   text;
  v_level   integer;
  v_status  text;
  v_cat     text;
  cur       public.ticket_sla;
  e         jsonb;
begin
  if not public.ticketing_writer() then
    raise exception using errcode = '42501',
      message = 'Only the marketplace desk, the scheduler or the integration service ingests central SLA figures.';
  end if;
  if p is null or jsonb_typeof(p) <> 'object' then
    raise exception using errcode = '22023', message = 'The payload is not a JSON object.';
  end if;

  v_key := nullif(btrim(p ->> 'external_key'), '');
  if v_key is null then
    raise exception using errcode = '22023', message = 'The payload has no external_key.';
  end if;
  begin
    v_updated := (p ->> 'updated_at')::timestamptz;
  exception when others then
    raise exception using errcode = '22023', message = 'The payload''s updated_at is not a time.';
  end;
  if v_updated is null then
    raise exception using errcode = '22023', message = 'The payload has no updated_at.';
  end if;
  /* A time in the future would lock out every honest payload after it. */
  if v_updated > now() + interval '5 minutes' then
    raise exception using errcode = '22023',
      message = format('The payload''s updated_at (%s) is in the future. Check the central system''s clock.', v_updated);
  end if;

  v_ticket := nullif(btrim(p ->> 'ticket_id'), '');
  if v_ticket is null then
    select x.ticket_id into v_ticket from public.ticket_sla x where x.external_key = v_key;
  end if;
  select st.status, st.category into v_status, v_cat from public.support_tickets st where st.id = v_ticket;
  if not found then
    raise exception using errcode = '22023', message = format('No marketplace ticket for %s.', coalesce(v_ticket, v_key));
  end if;
  if v_cat is not distinct from 'Content feedback' then
    raise exception using errcode = '22023',
      message = format('%s is content feedback, which is outside the service SLA.', v_ticket);
  end if;
  if exists (select 1 from public.ticket_sla x where x.external_key = v_key and x.ticket_id <> v_ticket) then
    raise exception using errcode = '22023',
      message = format('%s is already linked to another marketplace ticket.', v_key);
  end if;

  v_state := coalesce(p ->> 'state', 'on_track');
  if v_state not in ('on_track', 'at_risk', 'breached', 'paused', 'met') then
    raise exception using errcode = '22023', message = format('Unknown SLA state %s.', v_state);
  end if;
  v_level := coalesce((p ->> 'escalation_level')::integer, 0);
  if v_level < 0 or v_level > 3 then
    raise exception using errcode = '22023', message = format('Escalation level %s is outside 0 to 3.', v_level);
  end if;

  select * into cur from public.ticket_sla x where x.ticket_id = v_ticket for update;
  if cur.ticket_id is not null and cur.source = 'central' and cur.central_updated_at is not null then
    if v_updated < cur.central_updated_at then
      return jsonb_build_object('ok', true, 'result', 'stale', 'ticket_id', v_ticket);
    end if;
    if v_updated = cur.central_updated_at and cur.external_key is not distinct from v_key then
      return jsonb_build_object('ok', true, 'result', 'unchanged', 'ticket_id', v_ticket);
    end if;
  end if;

  insert into public.ticket_sla (ticket_id, external_key, policy, respond_target_mins, respond_due_at, responded_at,
                                 resolve_target_mins, resolve_due_at, elapsed_mins, paused_mins, paused_since, state,
                                 escalation_level, escalated_to, next_escalation_at, next_escalation_to, source,
                                 synced_at, central_updated_at)
  values (v_ticket, v_key, p ->> 'policy',
          (p ->> 'respond_target_mins')::integer, (p ->> 'respond_due_at')::timestamptz, (p ->> 'responded_at')::timestamptz,
          (p ->> 'resolve_target_mins')::integer, (p ->> 'resolve_due_at')::timestamptz,
          coalesce((p ->> 'elapsed_mins')::integer, 0), coalesce((p ->> 'paused_mins')::integer, 0),
          (p ->> 'paused_since')::timestamptz, v_state,
          v_level, p ->> 'escalated_to', (p ->> 'next_escalation_at')::timestamptz, p ->> 'next_escalation_to',
          'central', now(), v_updated)
  on conflict (ticket_id) do update set
    external_key = excluded.external_key, policy = excluded.policy,
    respond_target_mins = excluded.respond_target_mins, respond_due_at = excluded.respond_due_at,
    responded_at = excluded.responded_at, resolve_target_mins = excluded.resolve_target_mins,
    resolve_due_at = excluded.resolve_due_at, elapsed_mins = excluded.elapsed_mins,
    paused_mins = excluded.paused_mins, paused_since = excluded.paused_since, state = excluded.state,
    escalation_level = excluded.escalation_level, escalated_to = excluded.escalated_to,
    next_escalation_at = excluded.next_escalation_at, next_escalation_to = excluded.next_escalation_to,
    source = 'central', synced_at = excluded.synced_at, central_updated_at = excluded.central_updated_at;

  if jsonb_typeof(p -> 'escalations') = 'array' then
    for e in select x.value from jsonb_array_elements(p -> 'escalations') as x(value) loop
      insert into public.ticket_escalations (ticket_id, level, at, escalated_to, reason, by_kind, by_name, source)
      values (v_ticket, (e ->> 'level')::integer, coalesce((e ->> 'at')::timestamptz, v_updated), e ->> 'to',
              e ->> 'reason', coalesce(nullif(e ->> 'by', ''), 'auto'), e ->> 'by_name', 'central')
      on conflict do nothing;
    end loop;
  end if;

  if jsonb_typeof(p -> 'matrix') = 'array' then
    for e in select x.value from jsonb_array_elements(p -> 'matrix') as x(value) loop
      insert into public.ticket_escalation_matrix (priority, level, share_pct, escalate_to, source, synced_at)
      values (e ->> 'priority', (e ->> 'level')::integer, (e ->> 'share_pct')::integer, e ->> 'to', 'central', now())
      on conflict (priority, level) do update set
        share_pct = excluded.share_pct, escalate_to = excluded.escalate_to, source = 'central', synced_at = now();
    end loop;
  end if;

  /* What the central system confirmed is no longer waiting for it. */
  update public.ticketing_outbox o set state = 'confirmed', confirmed_at = now()
   where o.ticket_id = v_ticket and o.kind = 'escalate' and o.state in ('pending', 'sent')
     and coalesce((o.payload ->> 'level')::integer, 1) <= v_level;

  /* The queue's own flags follow the official clock, one way only. A settled
     ticket is left alone: the closure rules own it. */
  if v_status not in ('resolved', 'closed') then
    /* The ticket trigger would re-estimate the row just written. */
    perform set_config('aventa.sla_ingesting', 'on', true);
    update public.support_tickets st set
      escalated = true, escalated_at = coalesce(st.escalated_at, now())
     where st.id = v_ticket and v_level > 0 and not st.escalated;
    update public.support_tickets st set breached = true
     where st.id = v_ticket and v_state = 'breached' and not st.breached;
    perform set_config('aventa.sla_ingesting', '', true);
  end if;

  /* Only a live connection's syncs count as syncs; a sandbox demo does not. */
  update public.ticketing_connection c set
    last_sync_at = now(),
    status = case when c.status = 'sync_failed' then 'connected' else c.status end
   where c.id = 1 and c.mode = 'live';

  return jsonb_build_object('ok', true, 'result', 'applied', 'ticket_id', v_ticket);
end $fn$;

revoke all on function public.ingest_ticket_sla(jsonb) from public, anon;
grant execute on function public.ingest_ticket_sla(jsonb) to authenticated, service_role;

/* A poll that failed says so, so the screen can label its figures. */
create or replace function public.record_ticketing_sync_error(p_error text)
returns void language plpgsql security definer set search_path = public as $fn$
<<se>>
begin
  if not public.ticketing_writer() then
    raise exception using errcode = '42501', message = 'Only the marketplace desk, the scheduler or the integration service records a sync error.';
  end if;
  update public.ticketing_connection c set
    last_error = left(coalesce(nullif(btrim(p_error), ''), 'The sync failed with no message.'), 500),
    last_error_at = now(),
    status = case when c.mode = 'live' then 'sync_failed' else c.status end
   where c.id = 1;
end $fn$;

revoke all on function public.record_ticketing_sync_error(text) from public, anon;
grant execute on function public.record_ticketing_sync_error(text) to authenticated, service_role;

/* ======================================================= 5. escalation === */

/**
 * The Escalate button. With a live connection it asks the central system (an
 * outbox row) and the ticket waits for the next sync to confirm it; without
 * one it escalates here, as the console always has.
 */
create or replace function public.request_ticket_escalation(p_ticket text, p_reason text default null)
returns jsonb language plpgsql security definer set search_path = public as $fn$
<<rq>>
declare
  t       record;
  cur     public.ticket_sla;
  v_level integer := 0;
  v_to    text;
  v_by    text;
  v_sys   text;
  v_id    bigint;
  v_reason text;
begin
  if not public.ticketing_writer() then
    raise exception using errcode = '42501', message = 'Only the marketplace desk escalates a ticket.';
  end if;
  select st.id, st.status, st.priority into t from public.support_tickets st where st.id = p_ticket;
  if not found then
    raise exception using errcode = '22023', message = format('No ticket %s.', p_ticket);
  end if;
  if t.status in ('resolved', 'closed') then
    raise exception using errcode = '22023', message = 'A resolved or closed ticket is not escalated.';
  end if;

  select * into cur from public.ticket_sla x where x.ticket_id = p_ticket for update;
  v_level := coalesce(cur.escalation_level, 0);
  if v_level >= 3 then
    raise exception using errcode = '22023', message = 'This ticket is already at the top escalation level.';
  end if;

  v_by := coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'email', 'The desk');
  v_reason := coalesce(nullif(btrim(p_reason), ''), 'Escalated by the desk');

  if public.ticketing_is_live() then
    select coalesce(c.system_name, 'the ticketing system') into v_sys from public.ticketing_connection c where c.id = 1;
    /* A request nobody confirmed within half an hour is not still on its way:
       it is failed, and the desk can ask again. */
    update public.ticketing_outbox o
       set state = 'failed', note = format('Not confirmed by %s within 30 minutes.', v_sys)
     where o.ticket_id = p_ticket and o.kind = 'escalate' and o.state in ('pending', 'sent')
       and o.requested_at < now() - interval '30 minutes';
    select o.id into v_id from public.ticketing_outbox o
     where o.ticket_id = p_ticket and o.kind = 'escalate' and o.state in ('pending', 'sent') limit 1;
    if v_id is null then
      insert into public.ticketing_outbox (ticket_id, kind, payload, requested_by)
      values (p_ticket, 'escalate',
              jsonb_build_object('ticket_id', p_ticket, 'external_key', cur.external_key,
                                 'level', v_level + 1, 'reason', v_reason, 'by', v_by),
              v_by)
      returning id into v_id;
    end if;
    return jsonb_build_object('ok', true, 'mode', 'outbox', 'system', v_sys, 'outbox_id', v_id, 'level', v_level + 1);
  end if;

  /* Local, as before. The clock is brought up to date first, so the level this
     raises is one above where the ticket really stands — and a central row
     left from a connection that is no longer live becomes the estimate, rather
     than having the central figures edited in place. Then the flag on the
     ticket, the history, the level. */
  perform public.ticket_sla_apply_estimate(p_ticket, now());
  select * into cur from public.ticket_sla x where x.ticket_id = p_ticket for update;
  v_level := coalesce(cur.escalation_level, 0);
  if v_level >= 3 then
    raise exception using errcode = '22023', message = 'This ticket is already at the top escalation level.';
  end if;
  update public.support_tickets st set escalated = true, escalated_at = coalesce(st.escalated_at, now())
   where st.id = p_ticket;
  select em.escalate_to into v_to from public.ticket_escalation_matrix em
   where em.priority = t.priority and em.level = v_level + 1;

  insert into public.ticket_escalations (ticket_id, level, at, escalated_to, reason, by_kind, by_name, source)
  values (p_ticket, v_level + 1, now(), v_to, v_reason, 'manual', v_by, 'local_estimate')
  on conflict do nothing;

  update public.ticket_sla x set escalation_level = v_level + 1, escalated_to = v_to
   where x.ticket_id = p_ticket;
  perform public.ticket_sla_apply_estimate(p_ticket, now());

  return jsonb_build_object('ok', true, 'mode', 'local', 'level', v_level + 1, 'to', v_to);
end $fn$;

revoke all on function public.request_ticket_escalation(text, text) from public, anon;
grant execute on function public.request_ticket_escalation(text, text) to authenticated;

/**
 * The integration takes the escalation requests it has not sent yet, oldest
 * first, and marks them sent. The scheduler, the service role or the desk
 * only. A request it cannot deliver goes back with `fail_ticketing_outbox`.
 */
create or replace function public.claim_ticketing_outbox(p_limit integer default 20)
returns setof public.ticketing_outbox language plpgsql security definer set search_path = public as $fn$
<<cl>>
begin
  if not public.ticketing_writer() then
    raise exception using errcode = '42501', message = 'Only the integration service, the scheduler or the desk takes outbox requests.';
  end if;
  return query
  with taken as (
    update public.ticketing_outbox o set state = 'sent'
     where o.id in (select q.id from public.ticketing_outbox q
                     where q.state = 'pending'
                     order by q.requested_at, q.id
                     limit greatest(1, least(coalesce(p_limit, 20), 200))
                     for update skip locked)
    returning o.*)
  select * from taken order by taken.requested_at, taken.id;
end $fn$;

revoke all on function public.claim_ticketing_outbox(integer) from public, anon;
grant execute on function public.claim_ticketing_outbox(integer) to authenticated, service_role;

create or replace function public.fail_ticketing_outbox(p_id bigint, p_note text default null)
returns void language plpgsql security definer set search_path = public as $fn$
<<fl>>
begin
  if not public.ticketing_writer() then
    raise exception using errcode = '42501', message = 'Only the integration service, the scheduler or the desk fails an outbox request.';
  end if;
  update public.ticketing_outbox o
     set state = 'failed', note = left(coalesce(nullif(btrim(p_note), ''), 'The central system refused the request.'), 500)
   where o.id = p_id and o.state in ('pending', 'sent');
  if not found then
    raise exception using errcode = '22023', message = format('No outbox request %s waiting to be sent.', p_id);
  end if;
end $fn$;

revoke all on function public.fail_ticketing_outbox(bigint, text) from public, anon;
grant execute on function public.fail_ticketing_outbox(bigint, text) to authenticated, service_role;

/* ======================================================= 6. connection === */

/**
 * Saves the connection. Any change to the system, URL, auth or credential puts
 * it back to untested, and it only goes live after a passing test. The
 * credential is reduced to a hint here and never stored.
 */
create or replace function public.save_ticketing_connection(
  p_system text, p_base_url text, p_auth_method text, p_secret text default null, p_mode text default 'sandbox')
returns jsonb language plpgsql security definer set search_path = public as $fn$
<<sv>>
declare
  c        public.ticketing_connection;
  v_url    text := nullif(btrim(p_base_url), '');
  v_sys    text := nullif(btrim(p_system), '');
  v_auth   text := coalesce(nullif(btrim(p_auth_method), ''), 'api_key');
  v_mode   text := coalesce(nullif(btrim(p_mode), ''), 'sandbox');
  v_hint   text;
  v_change boolean;
  v_status text;
begin
  if not public.ticketing_writer() then
    raise exception using errcode = '42501', message = 'Only the marketplace desk changes the ticketing connection.';
  end if;
  if v_auth not in ('none', 'api_key', 'basic', 'oauth2') then
    raise exception using errcode = '22023', message = format('Unknown auth method %s.', v_auth);
  end if;
  if v_mode not in ('sandbox', 'live') then
    raise exception using errcode = '22023', message = format('Unknown mode %s.', v_mode);
  end if;
  if v_url is not null and v_url !~* '^https://[^ ]+$' then
    raise exception using errcode = '22023', message = 'The base URL must start with https://.';
  end if;
  if p_secret is not null and btrim(p_secret) <> '' then
    if length(btrim(p_secret)) < 8 then
      raise exception using errcode = '22023', message = 'A credential is at least eight characters.';
    end if;
    v_hint := '…' || right(btrim(p_secret), 4);
  end if;

  insert into public.ticketing_connection (id) values (1) on conflict (id) do nothing;
  select * into c from public.ticketing_connection x where x.id = 1 for update;

  v_change := c.system_name is distinct from v_sys or c.base_url is distinct from v_url
           or c.auth_method is distinct from v_auth or v_hint is not null;

  if v_mode = 'live' and (v_change or c.last_test_ok is distinct from true) then
    raise exception using errcode = '22023', message = 'Test the connection and get a pass before it goes live.';
  end if;

  if v_url is null then
    v_status := 'not_configured';
  elsif v_change then
    v_status := 'untested';
  elsif v_mode = 'live' then
    v_status := 'connected';
  elsif c.last_test_ok is true then
    v_status := 'test_passed';
  elsif c.last_test_ok is false then
    v_status := 'test_failed';
  else
    v_status := 'untested';
  end if;

  update public.ticketing_connection x set
    system_name = v_sys, base_url = v_url, auth_method = v_auth,
    secret_hint = coalesce(v_hint, x.secret_hint),
    mode = v_mode, status = v_status,
    last_test_ok = case when v_change then null else x.last_test_ok end,
    last_test_note = case when v_change then null else x.last_test_note end,
    updated_at = now(),
    updated_by = coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'email', 'The desk')
   where x.id = 1
  returning * into c;
  return to_jsonb(c);
end $fn$;

revoke all on function public.save_ticketing_connection(text, text, text, text, text) from public, anon;
grant execute on function public.save_ticketing_connection(text, text, text, text, text) to authenticated;

/**
 * Checks everything about the connection that would make a real sync fail and
 * names what would. Like the channel check, it opens no socket: it refuses to
 * call a half-configured connection healthy. A failing test takes a live
 * connection back to sandbox.
 */
create or replace function public.test_ticketing_connection()
returns jsonb language plpgsql security definer set search_path = public as $fn$
<<tc>>
declare
  c       public.ticketing_connection;
  checks  text[] := '{}';
  v_ok    boolean;
  v_note  text;
begin
  if not public.ticketing_writer() then
    raise exception using errcode = '42501', message = 'Only the marketplace desk tests the ticketing connection.';
  end if;
  insert into public.ticketing_connection (id) values (1) on conflict (id) do nothing;
  select * into c from public.ticketing_connection x where x.id = 1 for update;

  if coalesce(c.system_name, '') = '' then checks := checks || 'Name the central system.'::text; end if;
  if coalesce(c.base_url, '') = '' then
    checks := checks || 'There is no base URL.'::text;
  elsif c.base_url !~* '^https://[^ ]+$' then
    checks := checks || 'The base URL is not https.'::text;
  end if;
  if c.auth_method <> 'none' and coalesce(c.secret_hint, '') = '' then
    checks := checks || format('Auth is %s but no credential has been loaded.', c.auth_method);
  end if;

  v_ok := cardinality(checks) = 0;
  if v_ok then
    v_note := format('%s at %s is configured and ready.', c.system_name, c.base_url);
  else
    v_note := array_to_string(checks, ' ');
  end if;

  update public.ticketing_connection x set
    last_test_at = now(), last_test_ok = v_ok, last_test_note = v_note,
    mode = case when v_ok then x.mode else 'sandbox' end,
    status = case when not v_ok then 'test_failed' when x.mode = 'live' then 'connected' else 'test_passed' end
   where x.id = 1;

  return jsonb_build_object('ok', v_ok, 'detail', v_note, 'checks', to_jsonb(checks));
end $fn$;

revoke all on function public.test_ticketing_connection() from public, anon;
grant execute on function public.test_ticketing_connection() to authenticated;

/**
 * Sandbox only: feeds a sample central payload for one ticket through
 * `ingest_ticket_sla`, so the central path can be seen end to end without a
 * real system.
 */
create or replace function public.demo_ticket_sla_sync(p_ticket text)
returns jsonb language plpgsql security definer set search_path = public as $fn$
<<dm>>
declare
  c     public.ticketing_connection;
  cur   public.ticket_sla;
  e     public.ticket_sla;
  v_sys text;
  v_status text;
  v_opened timestamptz;
begin
  if coalesce(public.current_persona(), '') <> 'operator' and not public.is_scheduler() then
    raise exception using errcode = '42501', message = 'Only the marketplace desk runs the demo sync.';
  end if;
  select * into c from public.ticketing_connection x where x.id = 1;
  if c.mode = 'live' then
    raise exception using errcode = '22023', message = 'The demo sync runs in sandbox only.';
  end if;
  select st.status, st.opened_at into v_status, v_opened from public.support_tickets st where st.id = p_ticket;
  if not found then
    raise exception using errcode = '22023', message = format('No ticket %s.', p_ticket);
  end if;
  if v_status in ('resolved', 'closed') then
    raise exception using errcode = '22023', message = 'The demo sync runs on open tickets only.';
  end if;
  select * into cur from public.ticket_sla x where x.ticket_id = p_ticket;
  e := public.ticket_sla_estimate_core(p_ticket, now(), coalesce(cur.escalation_level, 0));
  if e.ticket_id is null then
    raise exception using errcode = '22023', message = format('No SLA policy for ticket %s.', p_ticket);
  end if;
  /* Never a real vendor's name on sample data. */
  v_sys := 'Demo (sandbox)';

  return public.ingest_ticket_sla(jsonb_build_object(
    'system', v_sys,
    'ticket_id', p_ticket,
    'external_key', 'DEMO-' || upper(p_ticket),
    'updated_at', now(),
    'policy', 'Sandbox: ' || e.policy,
    'respond_target_mins', e.respond_target_mins, 'respond_due_at', e.respond_due_at,
    'responded_at', e.responded_at,
    'resolve_target_mins', e.resolve_target_mins, 'resolve_due_at', e.resolve_due_at,
    'elapsed_mins', e.elapsed_mins, 'paused_mins', e.paused_mins, 'paused_since', e.paused_since,
    'state', e.state,
    'escalation_level', e.escalation_level, 'escalated_to', e.escalated_to,
    'next_escalation_at', e.next_escalation_at, 'next_escalation_to', e.next_escalation_to,
    'escalations', coalesce((
      /* Each level at the moment it fired, so a second demo sync adds no
         second copy of the history. */
      select jsonb_agg(jsonb_build_object(
               'level', em.level,
               'at', coalesce(v_opened, now())
                     + make_interval(mins => e.paused_mins + ceil(e.resolve_target_mins * em.share_pct / 100.0)::integer),
               'to', em.escalate_to, 'reason', 'Sandbox sync', 'by', 'auto'))
        from public.ticket_escalation_matrix em
        join public.support_tickets st on st.priority = em.priority
       where st.id = p_ticket and em.level <= e.escalation_level), '[]'::jsonb)));
end $fn$;

revoke all on function public.demo_ticket_sla_sync(text) from public, anon;
grant execute on function public.demo_ticket_sla_sync(text) to authenticated;

/* ================================================= 7. requester's view === */

/* Due times and the state of the caller's own tickets. No escalation names, no
   elapsed figures. Filtered here rather than by the base table's RLS, which is
   the desk's alone. */
create or replace view public.ticket_sla_requester with (security_barrier = true) as
select s.ticket_id, s.respond_due_at, (s.responded_at is not null) as responded,
       s.resolve_due_at, s.state, s.source
  from public.ticket_sla s
  join public.support_tickets t on t.id = s.ticket_id
 where (t.account_id is not null and t.account_id = public.current_account_id())
    or (t.user_id is not null and t.user_id = auth.uid() and t.account_id is null)
    or (t.partner_id is not null and t.partner_id = public.current_partner_id())
    or public.current_persona() = 'operator';

revoke all on public.ticket_sla_requester from public, anon;
grant select on public.ticket_sla_requester to authenticated;

/* ============================================================ 8. seed === */

insert into public.ticketing_connection (id, mode, status)
select 1, 'sandbox', 'not_configured'
 where not exists (select 1 from public.ticketing_connection x where x.id = 1);

insert into public.ticket_escalation_matrix (priority, level, share_pct, escalate_to, source)
select v.priority, v.level, v.share_pct, v.escalate_to, 'local_default'
  from (values ('P1', 1, 50, 'Team lead'), ('P1', 2, 100, 'Service manager'), ('P1', 3, 150, 'Head of support'),
               ('P2', 1, 50, 'Team lead'), ('P2', 2, 100, 'Service manager'), ('P2', 3, 150, 'Head of support'),
               ('P3', 1, 50, 'Team lead'), ('P3', 2, 100, 'Service manager'), ('P3', 3, 150, 'Head of support'),
               ('P4', 1, 50, 'Team lead'), ('P4', 2, 100, 'Service manager'), ('P4', 3, 150, 'Head of support'))
       as v(priority, level, share_pct, escalate_to)
 where exists (select 1 from public.support_sla s where s.priority = v.priority)
   and not exists (select 1 from public.ticket_escalation_matrix em
                    where em.priority = v.priority and em.level = v.level);

do $$
<<seed>>
declare
  v_id text;
  n    integer := 0;
begin
  for v_id in
    select st.id from public.support_tickets st
     where st.category is distinct from 'Content feedback'
     order by st.id
  loop
    if public.ticket_sla_apply_estimate(v_id, now()) then n := n + 1; end if;
  end loop;
  raise notice 'ticket SLA: % tickets carry the local estimate', n;
end $$;

/* ======================================================= 9. self-check === */

do $$
<<chk>>
declare
  v_n       integer;
  v_s       record;
  v_tk      text := 'ZZ-SELFCHECK-SLA';
  v_open    timestamptz := '2026-01-01 00:00+00';
  v_e       public.ticket_sla;
  v_res     jsonb;
  v_lvl     integer;
  v_exp     text;
  v_op      uuid;
  v_oid     bigint;
  v_other   text;
  v_p       record;
  v_seen    text[];
  s1        text;
begin
  if not public.is_scheduler() then
    raise exception 'This session (%) is not one the schedule runs as, so the checks below would be refused.', session_user;
  end if;

  /* ---- the shape ---- */
  if to_regclass('public.ticketing_connection') is null or to_regclass('public.ticket_sla') is null
     or to_regclass('public.ticket_escalations') is null or to_regclass('public.ticket_escalation_matrix') is null
     or to_regclass('public.ticketing_outbox') is null or to_regclass('public.ticket_sla_requester') is null then
    raise exception 'a ticket SLA table or the requester view is missing';
  end if;
  if exists (select 1 from information_schema.columns c
              where c.table_schema = 'public' and c.table_name = 'ticket_sla_requester'
                and c.column_name in ('escalated_to', 'next_escalation_to', 'escalation_level', 'elapsed_mins', 'external_key')) then
    raise exception 'the requester view shows internal escalation or clock fields';
  end if;
  if has_function_privilege('anon', 'public.ingest_ticket_sla(jsonb)', 'execute')
     or has_function_privilege('anon', 'public.request_ticket_escalation(text,text)', 'execute')
     or has_function_privilege('anon', 'public.save_ticketing_connection(text,text,text,text,text)', 'execute')
     or has_function_privilege('anon', 'public.claim_ticketing_outbox(integer)', 'execute')
     or has_function_privilege('anon', 'public.fail_ticketing_outbox(bigint,text)', 'execute')
     or has_function_privilege('authenticated', 'public.ticket_sla_estimate_core(text,timestamptz,integer)', 'execute')
     or has_function_privilege('authenticated', 'public.ticket_sla_apply_estimate(text,timestamptz)', 'execute')
     or has_function_privilege('authenticated', 'public.ticketing_writer()', 'execute') then
    raise exception 'an anonymous caller can write ticket SLAs, or a client can call an internal function';
  end if;
  if has_table_privilege('authenticated', 'public.ticket_sla', 'insert')
     or has_table_privilege('authenticated', 'public.ticketing_connection', 'update') then
    raise exception 'a client can write the SLA tables directly';
  end if;
  if exists (select 1 from information_schema.columns c
              where c.table_schema = 'public' and c.table_name = 'ticketing_connection'
                and c.column_name in ('secret', 'api_key', 'password', 'token')) then
    raise exception 'the connection stores a secret';
  end if;
  select string_agg(x.proname || ' x' || x.n, ', ') into s1 from (
    select p.proname, count(*) as n
      from pg_proc p join pg_namespace ns on ns.oid = p.pronamespace
     where ns.nspname = 'public'
       and p.proname in ('ingest_ticket_sla', 'estimate_ticket_sla', 'refresh_local_ticket_sla',
                         'request_ticket_escalation', 'save_ticketing_connection', 'test_ticketing_connection',
                         'demo_ticket_sla_sync', 'ticket_sla_estimate_core', 'ticket_sla_apply_estimate',
                         'claim_ticketing_outbox', 'fail_ticketing_outbox')
     group by p.proname having count(*) > 1) x;
  if s1 is not null then raise exception 'these functions have more than one signature: %', s1; end if;

  /* ---- the seed ---- */
  select count(*) into v_n from public.ticket_escalation_matrix em
    join public.support_sla s on s.priority = em.priority;
  if v_n < (select count(*) * 3 from public.support_sla) then
    raise exception 'the escalation matrix does not cover three levels for every priority';
  end if;
  if exists (select 1 from public.ticketing_connection c where c.mode = 'live') then
    raise notice 'TICKET SLA SELF-CHECK: the connection is live, which the operator chose; nothing seeds it so.';
  end if;
  select count(*) into v_n from public.support_tickets st
   where st.category is distinct from 'Content feedback'
     and exists (select 1 from public.support_sla s where s.priority = st.priority)
     and not exists (select 1 from public.ticket_sla x where x.ticket_id = st.id);
  if v_n > 0 then raise exception '% service tickets have no SLA row', v_n; end if;

  /* ---- rolled back, all of it ---- */
  begin
    perform set_config('request.jwt.claims', null, true);
    select * into v_s from public.support_sla s where s.priority = 'P2';
    if not found then
      raise notice 'TICKET SLA SELF-CHECK SKIPPED: no P2 policy, so the estimate and ingest checks did not run.';
      raise exception using errcode = 'ZZ999', message = 'nothing to check';
    end if;

    insert into public.support_tickets (id, subject, category, priority, status, opened_by, org, owner, opened_at,
                                        sla_mins, response_mins, first_response_mins, resolution_mins, breached,
                                        escalated, escalated_at, waiting_on_customer, waiting_minutes, waiting_since,
                                        messages, sort_order, persona, channel)
    values (v_tk, 'Self-check ticket', 'service', 'P2', 'open', 'Self Check', 'Self-check', null, v_open,
            v_s.resolve_mins, null, null, null, false, false, null, false, 30, null,
            '[]'::jsonb, 9999, 'operator', 'Operator console');

    /* 1: the estimate matches the known targets (no account, so no multiplier). */
    v_e := public.ticket_sla_estimate_core(v_tk, v_open + interval '300 minutes', 0);
    if v_e.respond_target_mins <> v_s.respond_mins or v_e.resolve_target_mins <> v_s.resolve_mins
       or v_e.respond_due_at <> v_open + make_interval(mins => v_s.respond_mins)
       or v_e.resolve_due_at <> v_open + make_interval(mins => v_s.resolve_mins + 30)
       or v_e.elapsed_mins <> 270 or v_e.paused_mins <> 30 or v_e.source <> 'local_estimate' then
      raise exception 'the estimate does not match the P2 targets (%)', to_jsonb(v_e);
    end if;
    if 270 > v_s.resolve_mins then v_exp := 'breached';
    elsif 270 * 100 >= 75 * v_s.resolve_mins then v_exp := 'at_risk';
    else v_exp := 'on_track';
    end if;
    if v_e.state <> v_exp then
      raise exception 'the estimate says % where the thresholds say %', v_e.state, v_exp;
    end if;
    select coalesce(max(em.level), 0) into v_lvl from public.ticket_escalation_matrix em
     where em.priority = 'P2' and em.share_pct * v_s.resolve_mins <= 270 * 100;
    if v_e.escalation_level <> v_lvl then
      raise exception 'the estimate is at escalation level % where the matrix says %', v_e.escalation_level, v_lvl;
    end if;
    /* Waiting on the requester pauses the clock and says so. */
    update public.support_tickets st set waiting_on_customer = true, waiting_since = v_open + interval '200 minutes'
     where st.id = v_tk;
    v_e := public.ticket_sla_estimate_core(v_tk, v_open + interval '300 minutes', 0);
    if v_e.state <> 'paused' or v_e.paused_mins <> 130 or v_e.elapsed_mins <> 170 or v_e.next_escalation_at is not null then
      raise exception 'a paused ticket is not paused in the estimate (%)', to_jsonb(v_e);
    end if;
    update public.support_tickets st set waiting_on_customer = false, waiting_since = null where st.id = v_tk;

    /* Central figures are the official clock while the connection is live. */
    update public.ticketing_connection c set mode = 'live', status = 'connected', system_name = 'Self-check desk' where c.id = 1;

    /* 2: ingesting the same payload twice changes nothing the second time. */
    v_res := public.ingest_ticket_sla(jsonb_build_object(
      'ticket_id', v_tk, 'external_key', 'ZZ-SELFCHECK-1', 'updated_at', '2026-01-02T00:00:00Z',
      'system', 'Self-check desk', 'policy', 'P2 central', 'resolve_target_mins', 480, 'elapsed_mins', 100,
      'state', 'at_risk', 'escalation_level', 1, 'escalated_to', 'Team lead',
      'escalations', jsonb_build_array(jsonb_build_object('level', 1, 'at', '2026-01-01T04:00:00Z', 'to', 'Team lead', 'by', 'auto'))));
    if v_res ->> 'result' <> 'applied' then raise exception 'the first ingest was not applied (%)', v_res; end if;
    v_res := public.ingest_ticket_sla(jsonb_build_object(
      'ticket_id', v_tk, 'external_key', 'ZZ-SELFCHECK-1', 'updated_at', '2026-01-02T00:00:00Z',
      'system', 'Self-check desk', 'policy', 'P2 central', 'resolve_target_mins', 480, 'elapsed_mins', 100,
      'state', 'at_risk', 'escalation_level', 1, 'escalated_to', 'Team lead',
      'escalations', jsonb_build_array(jsonb_build_object('level', 1, 'at', '2026-01-01T04:00:00Z', 'to', 'Team lead', 'by', 'auto'))));
    if v_res ->> 'result' <> 'unchanged' then raise exception 'the same payload twice was not idempotent (%)', v_res; end if;
    select count(*) into v_n from public.ticket_escalations x where x.ticket_id = v_tk and x.source = 'central';
    if v_n <> 1 then raise exception 'the same payload twice wrote % central escalations', v_n; end if;
    if (select x.source from public.ticket_sla x where x.ticket_id = v_tk) <> 'central' then
      raise exception 'an ingested ticket is not marked central';
    end if;

    /* 3: an older payload never overwrites a newer one. */
    v_res := public.ingest_ticket_sla(jsonb_build_object(
      'ticket_id', v_tk, 'external_key', 'ZZ-SELFCHECK-1', 'updated_at', '2026-01-01T12:00:00Z',
      'state', 'breached', 'escalation_level', 2));
    if v_res ->> 'result' <> 'stale'
       or (select x.state from public.ticket_sla x where x.ticket_id = v_tk) <> 'at_risk' then
      raise exception 'an older payload overwrote a newer one (%)', v_res;
    end if;
    /* While live, an estimate never overwrites a central row — a ticket write
       (here: the clock paused since it opened) leaves it alone. */
    update public.support_tickets st set waiting_on_customer = true, waiting_since = v_open where st.id = v_tk;
    perform public.ticket_sla_apply_estimate(v_tk, v_open + interval '10 minutes');
    if (select x.source from public.ticket_sla x where x.ticket_id = v_tk) <> 'central' then
      raise exception 'the local estimate overwrote live central figures';
    end if;
    /* Live but its last sync failed: not the official clock either, so the
       requester sees the estimate whenever the desk does. */
    update public.ticketing_connection c set status = 'sync_failed' where c.id = 1;
    perform public.ticket_sla_apply_estimate(v_tk, v_open + interval '10 minutes');
    if (select x.source from public.ticket_sla x where x.ticket_id = v_tk) <> 'local_estimate' then
      raise exception 'a central row stayed central after its sync failed';
    end if;
    /* Not live, the central row goes back to the labelled estimate, keeping
       its key and the level it reached. */
    update public.ticketing_connection c set mode = 'sandbox', status = 'test_passed' where c.id = 1;
    perform public.ticket_sla_apply_estimate(v_tk, v_open + interval '10 minutes');
    select x.escalation_level into v_lvl from public.ticket_sla x where x.ticket_id = v_tk;
    if (select x.source from public.ticket_sla x where x.ticket_id = v_tk) <> 'local_estimate'
       or (select x.external_key from public.ticket_sla x where x.ticket_id = v_tk) is distinct from 'ZZ-SELFCHECK-1'
       or v_lvl <> 1 then
      raise exception 'a central row did not go back to the estimate once the connection was not live (level %)', v_lvl;
    end if;

    /* 4: escalation — locally without a connection, through the outbox with one. */
    v_res := public.request_ticket_escalation(v_tk, 'Self-check');
    if v_res ->> 'mode' <> 'local' or (v_res ->> 'level')::integer <> v_lvl + 1
       or (select x.source from public.ticket_sla x where x.ticket_id = v_tk) <> 'local_estimate'
       or not exists (select 1 from public.ticket_escalations x
                       where x.ticket_id = v_tk and x.by_kind = 'manual' and x.level = v_lvl + 1) then
      raise exception 'a local escalation did not escalate (%)', v_res;
    end if;
    v_lvl := v_lvl + 1;
    update public.ticketing_connection c set mode = 'live', status = 'connected' where c.id = 1;
    v_res := public.request_ticket_escalation(v_tk, 'Self-check');
    v_oid := (v_res ->> 'outbox_id')::bigint;
    if v_res ->> 'mode' <> 'outbox'
       or (select x.escalation_level from public.ticket_sla x where x.ticket_id = v_tk) <> v_lvl
       or (select o.state from public.ticketing_outbox o where o.id = v_oid) <> 'pending' then
      raise exception 'a live escalation did not go to the outbox (%)', v_res;
    end if;
    /* The integration takes it, then reports it could not deliver it. Made the
       oldest request first, so a live queue of older pending rows cannot keep
       it out of the one row claimed. */
    update public.ticketing_outbox o set requested_at = '-infinity' where o.id = v_oid;
    perform public.claim_ticketing_outbox(1);
    if (select o.state from public.ticketing_outbox o where o.id = v_oid) <> 'sent' then
      raise exception 'claiming the outbox did not take the pending request';
    end if;
    perform public.fail_ticketing_outbox(v_oid, 'Self-check');
    if (select o.state from public.ticketing_outbox o where o.id = v_oid) <> 'failed' then
      raise exception 'failing an outbox request did not mark it failed';
    end if;
    /* Asked again; and a request nobody confirmed for half an hour expires. */
    v_res := public.request_ticket_escalation(v_tk, 'Self-check');
    if (v_res ->> 'outbox_id')::bigint = v_oid then raise exception 'a failed request blocked a new one'; end if;
    v_oid := (v_res ->> 'outbox_id')::bigint;
    update public.ticketing_outbox o set requested_at = v_open where o.id = v_oid;
    v_res := public.request_ticket_escalation(v_tk, 'Self-check');
    if (v_res ->> 'outbox_id')::bigint = v_oid
       or (select o.state from public.ticketing_outbox o where o.id = v_oid) <> 'failed'
       or (select o.note from public.ticketing_outbox o where o.id = v_oid) not like 'Not confirmed by %' then
      raise exception 'an unconfirmed request did not expire (%)', v_res;
    end if;
    perform public.ingest_ticket_sla(jsonb_build_object(
      'ticket_id', v_tk, 'external_key', 'ZZ-SELFCHECK-1', 'updated_at', '2026-01-03T00:00:00Z',
      'state', 'breached', 'escalation_level', 3, 'escalated_to', 'Head of support'));
    if exists (select 1 from public.ticketing_outbox o where o.ticket_id = v_tk and o.state in ('pending', 'sent')) then
      raise exception 'a sync confirming the escalation left the request pending';
    end if;

    /* Ingest refuses a key another ticket uses, a time in the future, and
       content feedback. */
    begin
      perform public.ingest_ticket_sla(jsonb_build_object(
        'ticket_id', v_tk, 'external_key', 'ZZ-SELFCHECK-1', 'updated_at', '2999-01-01T00:00:00Z'));
      raise exception 'a payload from the future was accepted';
    exception when invalid_parameter_value then
      null;
    end;
    select st.id into v_other from public.support_tickets st
     where st.id <> v_tk and st.category is distinct from 'Content feedback' order by st.id limit 1;
    if v_other is not null then
      begin
        perform public.ingest_ticket_sla(jsonb_build_object(
          'ticket_id', v_other, 'external_key', 'ZZ-SELFCHECK-1', 'updated_at', '2026-01-03T00:00:00Z'));
        raise exception 'an external key already linked to another ticket was accepted';
      exception when invalid_parameter_value then
        null;
      end;
    end if;

    /* 5: the connection goes live only after a passing test. */
    update public.ticketing_connection c set mode = 'sandbox', status = 'not_configured', last_test_ok = null where c.id = 1;
    perform public.save_ticketing_connection('Self-check desk', 'https://desk.example.com', 'api_key', 'selfcheck-credential', 'sandbox');
    if (select c.status from public.ticketing_connection c where c.id = 1) <> 'untested'
       or (select c.secret_hint from public.ticketing_connection c where c.id = 1) <> '…tial' then
      raise exception 'saving a connection did not leave it untested with a hint';
    end if;
    begin
      perform public.save_ticketing_connection('Self-check desk', 'https://desk.example.com', 'api_key', null, 'live');
      raise exception 'an untested connection went live';
    exception when invalid_parameter_value then
      null;
    end;
    v_res := public.test_ticketing_connection();
    if (v_res ->> 'ok')::boolean is distinct from true then raise exception 'a complete connection failed its test (%)', v_res; end if;
    perform public.save_ticketing_connection('Self-check desk', 'https://desk.example.com', 'api_key', null, 'live');
    if (select c.mode from public.ticketing_connection c where c.id = 1) <> 'live' then
      raise exception 'a tested connection did not go live';
    end if;

    /* 6: only the operator or the scheduler ingests; a requester reads only
          their own ticket's narrow fields. */
    select pr.id into v_op from public.profiles pr where pr.persona = 'operator' order by pr.id limit 1;
    if v_op is null then
      raise notice 'TICKET SLA SELF-CHECK: no operator profile, so the operator ingest check did not run.';
    else
      perform set_config('request.jwt.claims', json_build_object('sub', v_op, 'role', 'authenticated')::text, true);
      v_res := public.ingest_ticket_sla(jsonb_build_object(
        'ticket_id', v_tk, 'external_key', 'ZZ-SELFCHECK-1', 'updated_at', '2026-01-04T00:00:00Z', 'state', 'breached',
        'escalation_level', 3));
      if v_res ->> 'result' <> 'applied' then raise exception 'the operator could not ingest (%)', v_res; end if;
      perform set_config('request.jwt.claims', null, true);
    end if;

    /* A shopper, a business and a seller: each reads its own ticket's due
       times and nothing else, and none of them can ingest or take the outbox.
       Whichever has no profile with a service ticket is skipped, by name. */
    v_seen := '{}';
    for v_p in
      select 'shopper'::text as who, x.uid, x.tk from (
        select st.user_id as uid, st.id as tk
          from public.support_tickets st join public.profiles pr on pr.id = st.user_id
         where st.account_id is null and pr.persona = 'consumer'
           and exists (select 1 from public.ticket_sla x2 where x2.ticket_id = st.id)
         order by st.id limit 1) x
      union all
      select 'business'::text, y.uid, y.tk from (
        select pr.id as uid, st.id as tk
          from public.support_tickets st join public.profiles pr on pr.account_id = st.account_id
         where pr.persona = 'enterprise'
           and exists (select 1 from public.ticket_sla x2 where x2.ticket_id = st.id)
         order by st.id, pr.id limit 1) y
      union all
      select 'seller'::text, z.uid, z.tk from (
        select pr.id as uid, st.id as tk
          from public.support_tickets st join public.profiles pr on pr.partner_id = st.partner_id
         where pr.persona = 'partner'
           and exists (select 1 from public.ticket_sla x2 where x2.ticket_id = st.id)
         order by st.id, pr.id limit 1) z
    loop
      v_seen := v_seen || v_p.who;
      perform set_config('request.jwt.claims', json_build_object('sub', v_p.uid, 'role', 'authenticated')::text, true);
      set local role authenticated;
      if (select count(*) from public.ticket_sla_requester r where r.ticket_id = v_p.tk) <> 1 then
        reset role;
        raise exception 'a % cannot read the due times of their own ticket %', v_p.who, v_p.tk;
      end if;
      if exists (select 1 from public.ticket_sla_requester r where r.ticket_id = v_tk) then
        reset role;
        raise exception 'a % can read the SLA of a ticket that is not theirs', v_p.who;
      end if;
      if exists (select 1 from public.ticket_sla x) then
        reset role;
        raise exception 'a % can read the internal SLA table', v_p.who;
      end if;
      begin
        perform public.ingest_ticket_sla(jsonb_build_object(
          'ticket_id', v_p.tk, 'external_key', 'ZZ-SELFCHECK-2', 'updated_at', '2026-01-05T00:00:00Z'));
        reset role;
        raise exception 'a % ingested central SLA figures', v_p.who;
      exception when insufficient_privilege then
        reset role;
      end;
      set local role authenticated;
      begin
        perform public.claim_ticketing_outbox(1);
        reset role;
        raise exception 'a % took escalation requests from the outbox', v_p.who;
      exception when insufficient_privilege then
        reset role;
      end;
      reset role;
      perform set_config('request.jwt.claims', null, true);
    end loop;
    if not ('shopper' = any (v_seen)) then
      raise notice 'TICKET SLA SELF-CHECK: no shopper with a service ticket, so the shopper scoping check did not run.';
    end if;
    if not ('business' = any (v_seen)) then
      raise notice 'TICKET SLA SELF-CHECK: no business user with a service ticket, so the business scoping check did not run.';
    end if;
    if not ('seller' = any (v_seen)) then
      raise notice 'TICKET SLA SELF-CHECK: no seller user with a service ticket, so the seller scoping check did not run.';
    end if;

    raise exception using errcode = 'ZZ999', message = 'rolling the ticket SLA check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', null, true);
end $$;

notify pgrst, 'reload schema';

commit;
