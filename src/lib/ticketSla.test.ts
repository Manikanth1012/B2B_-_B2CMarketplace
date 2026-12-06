import { describe, it, expect } from 'vitest'
import {
  estimateSla, effectiveSla, slaState, minutesLeft, fmtLeft, fmtSigned, parsePayload, payloadVerdict,
  provenance, medianFirstResponse, canGoLive, syncFailing, showCentral, outboxStatus,
} from './ticketSla'
import type { EscalationStep, SlaTicket, TicketSla, TicketingConnection, OutboxRow } from './ticketSla'

const fmt = (iso: string) => iso

const OPEN = '2026-12-01T00:00:00Z'
const at = (m: number) => new Date(Date.parse(OPEN) + m * 60000)
const MATRIX: EscalationStep[] = [
  { priority: 'P2', level: 1, share_pct: 50, escalate_to: 'Team lead' },
  { priority: 'P2', level: 2, share_pct: 100, escalate_to: 'Service manager' },
  { priority: 'P2', level: 3, share_pct: 150, escalate_to: 'Head of support' },
]
const ticket = (over: Partial<SlaTicket> = {}): SlaTicket => ({
  id: 'T1', priority: 'P2', status: 'open', opened_at: OPEN, waiting_on_customer: false,
  waiting_minutes: 0, waiting_since: null, escalated: false, ...over,
})
const T = { respond: 120, resolve: 480, policy: 'P2 High' }

const conn = (over: Partial<TicketingConnection> = {}): TicketingConnection => ({
  id: 1, system_name: 'ServiceNow', base_url: 'https://x.example.com', auth_method: 'api_key', secret_hint: '…abcd',
  mode: 'sandbox', status: 'test_passed', last_test_at: null, last_test_ok: true, last_test_note: null,
  last_sync_at: null, last_error: null, last_error_at: null, updated_at: OPEN, updated_by: null, ...over,
})

describe('the local estimate', () => {
  it('counts the clock less paused time and sets due times from the targets', () => {
    const e = estimateSla(ticket({ waiting_minutes: 30 }), T, MATRIX, at(300))
    expect(e.elapsed_mins).toBe(270)
    expect(e.paused_mins).toBe(30)
    expect(e.respond_due_at).toBe(at(120).toISOString())
    expect(e.resolve_due_at).toBe(at(510).toISOString())
    expect(e.state).toBe('on_track')
    expect(e.escalation_level).toBe(1)
    expect(e.escalated_to).toBe('Team lead')
    expect(e.next_escalation_to).toBe('Service manager')
    expect(e.next_escalation_at).toBe(at(30 + 480).toISOString())
    expect(e.source).toBe('local_estimate')
  })

  it('pauses while waiting on the requester, with no next escalation', () => {
    const e = estimateSla(ticket({ waiting_on_customer: true, waiting_since: at(200).toISOString(), waiting_minutes: 30 }), T, MATRIX, at(300))
    expect(e.state).toBe('paused')
    expect(e.paused_mins).toBe(130)
    expect(e.elapsed_mins).toBe(170)
    expect(e.next_escalation_at).toBeNull()
  })

  it('takes the multiplier through the respond target it is given', () => {
    const e = estimateSla(ticket(), { ...T, respond: 60 }, MATRIX, at(10))
    expect(e.respond_due_at).toBe(at(60).toISOString())
  })

  it('keeps a manual level and treats the escalated flag as level one', () => {
    expect(estimateSla(ticket({ escalated: true }), T, MATRIX, at(10)).escalation_level).toBe(1)
    expect(estimateSla(ticket(), T, MATRIX, at(10), 2).escalation_level).toBe(2)
  })

  it('records a met first response', () => {
    const e = estimateSla(ticket({ first_response_mins: 45 }), T, MATRIX, at(100))
    expect(e.responded_at).toBe(at(45).toISOString())
  })

  it('settles a resolved ticket as met or breached', () => {
    expect(estimateSla(ticket({ status: 'resolved', resolved_at: at(400).toISOString() }), T, MATRIX, at(900)).state).toBe('met')
    expect(estimateSla(ticket({ status: 'closed', resolved_at: at(600).toISOString() }), T, MATRIX, at(900)).state).toBe('breached')
  })

  it('uses a central row only while live and syncing; otherwise the estimate', () => {
    const P2 = [{ priority: 'P2', label: 'High', respond_mins: 120, resolve_mins: 480 }]
    const central = { ...estimateSla(ticket(), T, MATRIX, at(10)), source: 'central' as const, state: 'breached' as const, external_key: 'INC1' }
    expect(effectiveSla(ticket(), central, P2, MATRIX, at(10), conn({ mode: 'live', status: 'connected' }))).toBe(central)
    for (const c of [null, conn(), conn({ mode: 'live', last_error_at: at(5).toISOString() })]) {
      const e = effectiveSla(ticket(), central, P2, MATRIX, at(10), c)
      expect(e?.source).toBe('local_estimate')
      expect(e?.state).toBe('on_track')
    }
    /* A sandbox demo row shows in sandbox, and never once live. */
    const demo = { ...central, external_key: 'DEMO-T1' }
    expect(showCentral(demo, conn())).toBe(true)
    expect(showCentral(demo, conn({ mode: 'live' }))).toBe(false)
  })

  it('takes the policy when nothing is stored', () => {
    const e = effectiveSla(ticket(), undefined, [{ priority: 'P2', label: 'High', respond_mins: 120, resolve_mins: 480 }], MATRIX, at(10))
    expect(e?.policy).toBe('P2 High')
    expect(e?.resolve_target_mins).toBe(480)
  })
})

describe('the state thresholds', () => {
  it('is on track below 75%, at risk from 75%, breached past the target', () => {
    expect(slaState({ settled: false, paused: false, elapsed: 359, target: 480 })).toBe('on_track')
    expect(slaState({ settled: false, paused: false, elapsed: 360, target: 480 })).toBe('at_risk')
    expect(slaState({ settled: false, paused: false, elapsed: 480, target: 480 })).toBe('at_risk')
    expect(slaState({ settled: false, paused: false, elapsed: 481, target: 480 })).toBe('breached')
    expect(slaState({ settled: false, paused: true, elapsed: 900, target: 480 })).toBe('paused')
  })
})

describe('time left', () => {
  it('counts down to the due time and goes negative when overdue', () => {
    const e = estimateSla(ticket(), T, MATRIX, at(100))
    expect(minutesLeft(e, at(100))).toBe(380)
    expect(minutesLeft(e, at(500))).toBe(-20)
  })

  it('freezes while paused and is nothing once met', () => {
    const p = estimateSla(ticket({ waiting_on_customer: true, waiting_since: at(100).toISOString() }), T, MATRIX, at(300))
    expect(minutesLeft(p, at(300))).toBe(380)
    const m = estimateSla(ticket({ status: 'resolved', resolved_at: at(50).toISOString() }), T, MATRIX, at(300))
    expect(minutesLeft(m, at(300))).toBeNull()
    /* A settled ticket that breached is not "overdue by" a growing amount. */
    const late = estimateSla(ticket({ status: 'closed', resolved_at: at(600).toISOString() }), T, MATRIX, at(900))
    expect(minutesLeft(late, at(900), true)).toBeNull()
  })

  it('formats time left and overdue by', () => {
    expect(fmtLeft(200)).toBe('3 h 20 min left')
    expect(fmtLeft(-120)).toBe('overdue by 2 h')
    expect(fmtSigned(-65)).toBe('-1 h 5 min')
    expect(fmtSigned(45)).toBe('45 min')
    expect(fmtSigned(null)).toBe('—')
  })
})

describe('the central payload', () => {
  const ok = { ticket_id: 'T1', external_key: 'INC1', updated_at: '2026-12-05T10:00:00Z', state: 'at_risk', escalation_level: 1 }

  it('accepts a complete payload, from an object or a string', () => {
    expect(parsePayload(ok)).toMatchObject({ ok: true, payload: { external_key: 'INC1', escalation_level: 1 } })
    expect(parsePayload(JSON.stringify(ok)).ok).toBe(true)
  })

  it('refuses one with no key, no time, an unknown state or a level out of range', () => {
    expect(parsePayload({ ...ok, external_key: ' ' })).toEqual({ ok: false, reason: 'The payload has no external_key.' })
    expect(parsePayload({ ...ok, updated_at: 'soon' })).toEqual({ ok: false, reason: 'The payload\'s updated_at is not a time.' })
    expect(parsePayload({ ...ok, state: 'late' })).toEqual({ ok: false, reason: 'Unknown SLA state late.' })
    expect(parsePayload({ ...ok, escalation_level: 4 }).ok).toBe(false)
    expect(parsePayload('[1]').ok).toBe(false)
    expect(parsePayload('{').ok).toBe(false)
  })

  it('is idempotent on key and time, and an older payload is stale', () => {
    const p = parsePayload(ok)
    if (!p.ok) throw new Error('parse')
    const stored = { ...estimateSla(ticket(), T, MATRIX, at(1)), source: 'central' as const, external_key: 'INC1', central_updated_at: '2026-12-05T10:00:00Z' }
    expect(payloadVerdict(undefined, p.payload)).toBe('applied')
    expect(payloadVerdict(stored, p.payload)).toBe('unchanged')
    expect(payloadVerdict({ ...stored, central_updated_at: '2026-12-05T11:00:00Z' }, p.payload)).toBe('stale')
    expect(payloadVerdict({ ...stored, central_updated_at: '2026-12-05T09:00:00Z' }, p.payload)).toBe('applied')
  })
})

describe('provenance and the connection', () => {
  const central: TicketSla = { ...estimateSla(ticket(), T, MATRIX, at(0)), source: 'central', external_key: 'INC0012345', synced_at: at(0).toISOString() }

  it('names the system, the sync and the key for central figures', () => {
    expect(provenance(central, conn(), at(3), fmt)).toBe('From ServiceNow · synced 3 min ago · INC0012345')
    expect(provenance({ ...central, external_key: 'DEMO-T1' }, conn(), at(3), fmt)).toBe('Demo (sandbox) · synced 3 min ago · DEMO-T1')
  })

  it('labels the estimate, and a failed sync', () => {
    const est = estimateSla(ticket(), T, MATRIX, at(0))
    expect(provenance(est, null, at(0), fmt)).toBe('Estimated here: no ticketing system connected')
    expect(provenance(est, conn({ last_error_at: at(5).toISOString() }), at(10), fmt))
      .toBe(`Estimated here: last sync failed at ${at(5).toISOString()}`)
    expect(provenance(est, conn({ mode: 'live' }), at(10), fmt)).toBe('Estimated here: not yet synced from ServiceNow')
    expect(syncFailing(conn({ last_error_at: at(5).toISOString(), last_sync_at: at(6).toISOString() }))).toBe(false)
  })

  it('goes live only after a passing test of what is saved', () => {
    expect(canGoLive(conn(), false)).toBe(true)
    expect(canGoLive(conn(), true)).toBe(false)
    expect(canGoLive(conn({ last_test_ok: false }), false)).toBe(false)
    expect(canGoLive(conn({ last_test_ok: null }), false)).toBe(false)
    expect(canGoLive(null, false)).toBe(false)
  })

  it('takes the median first response over the last 7 days', () => {
    const now = at(10 * 1440)
    const ts = [
      { ...ticket({ id: 'a', opened_at: at(9 * 1440).toISOString() }), first_response_mins: 10 },
      { ...ticket({ id: 'b', opened_at: at(9 * 1440).toISOString() }), first_response_mins: 30 },
      { ...ticket({ id: 'c', opened_at: at(8 * 1440).toISOString() }), first_response_mins: 50 },
      { ...ticket({ id: 'd', opened_at: at(1 * 1440).toISOString() }), first_response_mins: 999 },
    ]
    expect(medianFirstResponse(ts, {}, now)).toBe(30)
    expect(medianFirstResponse([], {}, now)).toBeNull()
  })
})

describe('escalation requests to the central system', () => {
  const row = (id: number, state: OutboxRow['state'], minsAgo: number): OutboxRow => ({
    id, ticket_id: 'T1', kind: 'escalate', payload: {}, state, requested_by: null,
    requested_at: at(100 - minsAgo).toISOString(), confirmed_at: null,
  })

  it('is pending while young, not confirmed once failed or expired, and none once confirmed', () => {
    expect(outboxStatus([], 'T1', at(100))).toBeNull()
    expect(outboxStatus([row(1, 'pending', 5)], 'T1', at(100))).toBe('pending')
    expect(outboxStatus([row(1, 'sent', 31)], 'T1', at(100))).toBe('failed')
    expect(outboxStatus([row(1, 'failed', 5)], 'T1', at(100))).toBe('failed')
    expect(outboxStatus([row(1, 'failed', 20), row(2, 'confirmed', 5)], 'T1', at(100))).toBeNull()
    expect(outboxStatus([row(1, 'pending', 5)], 'T2', at(100))).toBeNull()
  })
})
