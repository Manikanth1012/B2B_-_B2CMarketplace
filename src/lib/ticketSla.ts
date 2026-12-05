/* Ticket SLAs and escalations (spec 24). No React and no Supabase.

   When a central ticketing system is connected it is the source of truth: the
   marketplace shows what it says (`source: 'central'`). Without one, the
   figures are the local estimate, worked out here and in
   `ticket_sla_estimate_core` the same way, and labelled as an estimate so
   nobody mistakes it for the official clock.

   The local clock is the policy's own: 24 hours a day (`support_sla` defines no
   business hours), less the time spent waiting on the requester. */

import { duration } from './support'

export type SlaState = 'on_track' | 'at_risk' | 'breached' | 'paused' | 'met'
export type SlaSource = 'central' | 'local_estimate'

export interface TicketSla {
  ticket_id: string
  external_key: string | null
  policy: string | null
  respond_target_mins: number | null
  respond_due_at: string | null
  responded_at: string | null
  resolve_target_mins: number | null
  resolve_due_at: string | null
  elapsed_mins: number
  paused_mins: number
  paused_since: string | null
  state: SlaState
  escalation_level: number
  escalated_to: string | null
  next_escalation_at: string | null
  next_escalation_to: string | null
  source: SlaSource
  synced_at: string
  central_updated_at: string | null
}

export interface EscalationStep {
  priority: string
  level: number
  share_pct: number
  escalate_to: string
  source?: 'local_default' | 'central'
}

export interface EscalationEvent {
  id: number
  ticket_id: string
  level: number
  at: string
  escalated_to: string | null
  reason: string | null
  by_kind: 'auto' | 'manual'
  by_name: string | null
  source: SlaSource
}

export type ConnectionStatus =
  | 'not_configured' | 'untested' | 'test_passed' | 'test_failed' | 'connected' | 'sync_failed'
export type AuthMethod = 'none' | 'api_key' | 'basic' | 'oauth2'

export interface TicketingConnection {
  id: number
  system_name: string | null
  base_url: string | null
  auth_method: AuthMethod
  secret_hint: string | null
  mode: 'sandbox' | 'live'
  status: ConnectionStatus
  last_test_at: string | null
  last_test_ok: boolean | null
  last_test_note: string | null
  last_sync_at: string | null
  last_error: string | null
  last_error_at: string | null
  updated_at: string
  updated_by: string | null
}

export interface OutboxRow {
  id: number
  ticket_id: string
  kind: 'escalate'
  payload: Record<string, unknown>
  state: 'pending' | 'sent' | 'confirmed' | 'failed'
  requested_by: string | null
  requested_at: string
  confirmed_at: string | null
}

/** The policy row the estimate reads (`support_sla`). */
export interface SlaPolicy {
  priority: string
  label: string
  respond_mins: number
  resolve_mins: number
}

/** The least of a ticket the estimate needs. */
export interface SlaTicket {
  id: string
  priority: string
  status: string
  opened_at: string
  first_response_mins?: number | null
  waiting_on_customer: boolean
  waiting_minutes?: number | null
  waiting_since?: string | null
  resolved_at?: string | null
  escalated: boolean
}

const MIN = 60000
const SETTLED = ['resolved', 'closed']

const mins = (a: number, b: number) => Math.floor((a - b) / MIN)
const iso = (ms: number) => new Date(ms).toISOString()

/* ------------------------------------------------------------- the state -- */

/** The resolution clock's state. "At risk" locally means 75% or more of the
    target used; a central system sets its own flag. */
export function slaState(
  { settled, paused, elapsed, target }: { settled: boolean; paused: boolean; elapsed: number; target: number },
): SlaState {
  if (settled) return elapsed > target ? 'breached' : 'met'
  if (paused) return 'paused'
  if (elapsed > target) return 'breached'
  if (elapsed * 100 >= 75 * target) return 'at_risk'
  return 'on_track'
}

export const STATE_TEXT: Record<SlaState, string> = {
  on_track: 'On track',
  at_risk: 'At risk',
  breached: 'Breached',
  paused: 'Paused',
  met: 'Met',
}

export function stateTone(s: SlaState): 'success' | 'warning' | 'danger' | 'info' | 'neutral' {
  if (s === 'breached') return 'danger'
  if (s === 'at_risk') return 'warning'
  if (s === 'paused') return 'info'
  if (s === 'met') return 'success'
  return 'neutral'
}

/* ---------------------------------------------------------- the estimate -- */

/**
 * The local estimate for one ticket — the same arithmetic as
 * `ticket_sla_estimate_core`. `respondTarget` carries any priority-queue
 * multiplier already applied (the server knows the account's tier; the screen
 * passes the target it stored). `floor` keeps a level somebody already made.
 */
export function estimateSla(
  t: SlaTicket,
  targets: { respond: number; resolve: number; policy: string },
  matrix: readonly EscalationStep[],
  now: Date,
  floor = 0,
): TicketSla {
  const opened = Number.isNaN(Date.parse(t.opened_at)) ? now.getTime() : Date.parse(t.opened_at)
  const settled = SETTLED.includes(t.status)
  const pausedSince = t.waiting_on_customer && t.waiting_since ? t.waiting_since : null
  const pausedNow = pausedSince ? Math.max(0, mins(now.getTime(), Date.parse(pausedSince))) : 0
  const paused = (t.waiting_minutes ?? 0) + pausedNow
  const end = settled && t.resolved_at ? Date.parse(t.resolved_at) : now.getTime()
  const elapsed = Math.max(0, mins(end, opened) - paused)
  const target = targets.resolve

  const steps = matrix.filter(m => m.priority === t.priority).sort((a, b) => a.level - b.level)
  let level = steps.filter(m => m.share_pct * target <= elapsed * 100).reduce((n, m) => Math.max(n, m.level), 0)
  if (t.escalated) level = Math.max(level, 1)
  level = Math.min(3, Math.max(level, floor))
  const here = steps.find(m => m.level === level)
  const next = !settled && !pausedSince ? steps.find(m => m.level === level + 1) : undefined

  return {
    ticket_id: t.id,
    external_key: null,
    policy: targets.policy,
    respond_target_mins: targets.respond,
    respond_due_at: iso(opened + targets.respond * MIN),
    responded_at: t.first_response_mins != null ? iso(opened + t.first_response_mins * MIN) : null,
    resolve_target_mins: target,
    resolve_due_at: iso(opened + (target + paused) * MIN),
    elapsed_mins: elapsed,
    paused_mins: paused,
    paused_since: pausedSince,
    state: slaState({ settled, paused: !!pausedSince, elapsed, target }),
    escalation_level: level,
    escalated_to: level > 0 ? here?.escalate_to ?? null : null,
    next_escalation_at: next ? iso(opened + (paused + Math.ceil((target * next.share_pct) / 100)) * MIN) : null,
    next_escalation_to: next?.escalate_to ?? null,
    source: 'local_estimate',
    synced_at: now.toISOString(),
    central_updated_at: null,
  }
}

/** A row a sandbox demo sync wrote, not a real system. */
export function isDemo(s: TicketSla | undefined): boolean {
  return !!s?.external_key?.startsWith('DEMO-')
}

/**
 * Whether a stored central row is the clock to show: only while the connection
 * is live and its last sync did not fail. Otherwise the spec's labelled local
 * estimate. A sandbox demo row shows while the connection is in sandbox (the
 * next write to the ticket turns it back into the estimate).
 */
export function showCentral(stored: TicketSla | undefined, c: TicketingConnection | null): boolean {
  if (stored?.source !== 'central') return false
  if (isDemo(stored)) return !isLive(c)
  return isLive(c) && !syncFailing(c)
}

/**
 * What the screen shows for a ticket: a central row as it came when it is the
 * official clock; otherwise the estimate worked out now, so the clock moves
 * while the screen is open. An estimate row's targets carry the tier multiplier
 * the server applied; a central row's are the central system's, so the
 * estimate then takes the policy's.
 */
export function effectiveSla(
  t: SlaTicket,
  stored: TicketSla | undefined,
  policies: readonly SlaPolicy[],
  matrix: readonly EscalationStep[],
  now: Date,
  connection: TicketingConnection | null = null,
): TicketSla | null {
  if (showCentral(stored, connection)) return stored ?? null
  const local = stored?.source === 'local_estimate' ? stored : undefined
  const p = policies.find(x => x.priority === t.priority)
  const respond = local?.respond_target_mins ?? p?.respond_mins
  const resolve = local?.resolve_target_mins ?? p?.resolve_mins
  if (respond == null || resolve == null) return local ?? null
  return estimateSla(t, {
    respond, resolve, policy: local?.policy ?? (p ? `${p.priority} ${p.label}` : t.priority),
  }, matrix, now, stored?.escalation_level ?? 0)
}

/* ------------------------------------------------------------ time left -- */

/** Minutes left on the resolution target; negative once overdue. While paused
    the clock is frozen, so it is the target less the time used. Null once the
    ticket is settled or when there is no due time — a settled ticket's clock
    has stopped, so it is never "overdue by" a growing amount. */
export function minutesLeft(s: TicketSla, now: Date, settled = false): number | null {
  if (settled || s.state === 'met') return null
  if (s.state === 'paused' && s.resolve_target_mins != null) return s.resolve_target_mins - s.elapsed_mins
  if (!s.resolve_due_at) return null
  return mins(Date.parse(s.resolve_due_at), now.getTime())
}

/** "3 h 20 min left", or "overdue by 2 h". */
export function fmtLeft(m: number): string {
  return m >= 0 ? `${duration(m)} left` : `overdue by ${duration(-m)}`
}

/** For the queue column: a signed figure, negative when overdue. */
export function fmtSigned(m: number | null): string {
  if (m === null) return '—'
  return m < 0 ? `-${duration(-m)}` : duration(m)
}

/** "in 40 min" / "40 min ago". */
export function fmtRelative(at: string, now: Date): string {
  const m = mins(Date.parse(at), now.getTime())
  return m >= 0 ? `in ${duration(m)}` : `${duration(-m)} ago`
}

/** Elapsed against target as a share, for a meter (0–100, capped). */
export function meterPct(used: number, target: number | null): number {
  if (!target || target <= 0) return 0
  return Math.max(0, Math.min(100, Math.round((used / target) * 100)))
}

/** The first-response side: met (and how long it took) or due. */
export function responseStanding(s: TicketSla, openedAt: string, now: Date): {
  met: boolean; used: number; target: number | null; late: boolean
} {
  const opened = Date.parse(openedAt)
  const target = s.respond_target_mins
  if (s.responded_at) {
    const used = Math.max(0, mins(Date.parse(s.responded_at), opened))
    return { met: true, used, target, late: target != null && used > target }
  }
  const used = Math.max(0, mins(now.getTime(), opened))
  return { met: false, used, target, late: !!s.respond_due_at && Date.parse(s.respond_due_at) < now.getTime() }
}

/* ----------------------------------------------------------- provenance -- */

export function isLive(c: TicketingConnection | null): boolean {
  return !!c && c.mode === 'live'
}

/** The last sync failed, and nothing has succeeded since. */
export function syncFailing(c: TicketingConnection | null): boolean {
  if (!c?.last_error_at) return false
  return !c.last_sync_at || Date.parse(c.last_error_at) > Date.parse(c.last_sync_at)
}

/**
 * "From ServiceNow · synced 3 min ago · INC0012345", "Demo (sandbox) · …", or
 * the estimate label. `fmt` is the screen's own date formatter, so there is one.
 */
export function provenance(s: TicketSla, c: TicketingConnection | null, now: Date, fmt: (iso: string) => string): string {
  if (s.source === 'central') {
    const parts = [isDemo(s) ? 'Demo (sandbox)' : `From ${c?.system_name || 'the ticketing system'}`]
    parts.push(`synced ${fmtRelative(s.synced_at, now)}`)
    if (s.external_key) parts.push(s.external_key)
    return parts.join(' · ')
  }
  if (c && syncFailing(c) && c.last_error_at) return `Estimated here: last sync failed at ${fmt(c.last_error_at)}`
  if (isLive(c)) return `Estimated here: not yet synced from ${c?.system_name || 'the ticketing system'}`
  return 'Estimated here: no ticketing system connected'
}

/* ------------------------------------------------- escalation requests -- */

/** How long a request may wait for the central system before it is treated
    as not confirmed (the database expires it on the next request). */
export const OUTBOX_EXPIRY_MINS = 30

/** Where the ticket's latest escalation request stands: still waiting for the
    central system, not confirmed (failed or expired), or none outstanding. */
export function outboxStatus(rows: readonly OutboxRow[], ticketId: string, now: Date): 'pending' | 'failed' | null {
  const mine = rows.filter(r => r.ticket_id === ticketId && r.kind === 'escalate')
    .sort((a, b) => Date.parse(b.requested_at) - Date.parse(a.requested_at) || b.id - a.id)
  const last = mine[0]
  if (!last || last.state === 'confirmed') return null
  if (last.state === 'failed') return 'failed'
  return mins(now.getTime(), Date.parse(last.requested_at)) > OUTBOX_EXPIRY_MINS ? 'failed' : 'pending'
}

/* -------------------------------------------------------------- figures -- */

/** Median minutes to first response for tickets opened in the last 7 days. */
export function medianFirstResponse(
  tickets: readonly (SlaTicket & { first_response_mins?: number | null })[],
  rows: Record<string, TicketSla | undefined>,
  now: Date,
): number | null {
  const since = now.getTime() - 7 * 1440 * MIN
  const v: number[] = []
  for (const t of tickets) {
    const opened = Date.parse(t.opened_at)
    if (Number.isNaN(opened) || opened < since) continue
    const r = rows[t.id]
    const m = r?.source === 'central' && r.responded_at
      ? mins(Date.parse(r.responded_at), opened)
      : t.first_response_mins ?? null
    if (m != null && m >= 0) v.push(m)
  }
  if (!v.length) return null
  v.sort((a, b) => a - b)
  const mid = Math.floor(v.length / 2)
  return v.length % 2 ? v[mid] : Math.round((v[mid - 1] + v[mid]) / 2)
}

/* --------------------------------------------------------- the payload -- */

export interface CentralPayload {
  ticket_id: string | null
  external_key: string
  updated_at: string
  state: SlaState
  escalation_level: number
  [k: string]: unknown
}

const STATES: SlaState[] = ['on_track', 'at_risk', 'breached', 'paused', 'met']

/** The checks `ingest_ticket_sla` makes, so a payload can be refused before it
    is sent and the reason read in the same words. */
export function parsePayload(input: unknown): { ok: true; payload: CentralPayload } | { ok: false; reason: string } {
  let p: unknown = input
  if (typeof input === 'string') {
    try { p = JSON.parse(input) } catch { return { ok: false, reason: 'The payload is not JSON.' } }
  }
  if (!p || typeof p !== 'object' || Array.isArray(p)) return { ok: false, reason: 'The payload is not a JSON object.' }
  const o = p as Record<string, unknown>
  const key = typeof o.external_key === 'string' ? o.external_key.trim() : ''
  if (!key) return { ok: false, reason: 'The payload has no external_key.' }
  if (typeof o.updated_at !== 'string' || !o.updated_at.trim()) return { ok: false, reason: 'The payload has no updated_at.' }
  if (Number.isNaN(Date.parse(o.updated_at))) return { ok: false, reason: 'The payload\'s updated_at is not a time.' }
  const state = (o.state ?? 'on_track') as SlaState
  if (!STATES.includes(state)) return { ok: false, reason: `Unknown SLA state ${String(o.state)}.` }
  const level = o.escalation_level == null ? 0 : Number(o.escalation_level)
  if (!Number.isInteger(level) || level < 0 || level > 3) {
    return { ok: false, reason: `Escalation level ${String(o.escalation_level)} is outside 0 to 3.` }
  }
  const ticket = typeof o.ticket_id === 'string' && o.ticket_id.trim() ? o.ticket_id.trim() : null
  return { ok: true, payload: { ...o, ticket_id: ticket, external_key: key, updated_at: o.updated_at, state, escalation_level: level } }
}

/** Whether a payload would replace what is stored (the idempotency rule). */
export function payloadVerdict(stored: TicketSla | undefined, p: CentralPayload): 'applied' | 'unchanged' | 'stale' {
  if (!stored || stored.source !== 'central' || !stored.central_updated_at) return 'applied'
  const a = Date.parse(p.updated_at)
  const b = Date.parse(stored.central_updated_at)
  if (a < b) return 'stale'
  if (a === b && stored.external_key === p.external_key) return 'unchanged'
  return 'applied'
}

/* ----------------------------------------------------------- connection -- */

export const CONNECTION_STATUS_TEXT: Record<ConnectionStatus, string> = {
  not_configured: 'Not configured',
  untested: 'Not tested',
  test_passed: 'Test passed',
  test_failed: 'Test failed',
  connected: 'Live',
  sync_failed: 'Live — last sync failed',
}

export function connectionTone(s: ConnectionStatus): 'success' | 'warning' | 'danger' | 'info' | 'neutral' {
  if (s === 'connected' || s === 'test_passed') return 'success'
  if (s === 'test_failed' || s === 'sync_failed') return 'danger'
  if (s === 'untested') return 'warning'
  return 'neutral'
}

/** A connection goes live only after a passing test of exactly what is saved. */
export function canGoLive(c: TicketingConnection | null, dirty: boolean): boolean {
  return !!c && !dirty && c.last_test_ok === true && !!c.base_url
}
