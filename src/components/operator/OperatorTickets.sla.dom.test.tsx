import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react'

/* A stand-in for the Supabase client: each table answers from `db`, and every
   query method returns the same chainable builder. */
type Answer = { data: unknown; error: { code?: string; message?: string } | null }
const db = vi.hoisted(() => ({} as Record<string, Answer>))
const rpc = vi.hoisted(() => vi.fn())
const updates = vi.hoisted(() => [] as { table: string; v: unknown }[])
vi.mock('../../lib/supabase', () => {
  const builder = (table: string) => {
    const answer = (): Answer => db[table] ?? { data: [], error: null }
    const b: Record<string, unknown> = {}
    for (const m of ['select', 'order', 'eq', 'in', 'gte', 'limit', 'delete', 'insert']) b[m] = () => b
    b.update = (v: unknown) => { updates.push({ table, v }); return b }
    b.maybeSingle = () => {
      const a = answer()
      return Promise.resolve({ data: Array.isArray(a.data) ? a.data[0] ?? null : a.data, error: a.error })
    }
    b.then = (ok: (v: Answer) => unknown, bad?: (e: unknown) => unknown) => Promise.resolve(answer()).then(ok, bad)
    return b
  }
  return { supabase: { from: (t: string) => builder(t), rpc } }
})
vi.mock('../../lib/attachmentRepo', () => ({ loadAttachments: () => Promise.resolve([]) }))

import { OperatorTickets } from './OperatorTickets'

const NOW = new Date('2026-12-05T06:00:00Z')
const iso = (h: number) => new Date(NOW.getTime() + h * 3600000).toISOString()

const ticket = (id: string, subject: string, openedHoursAgo: number, over: Record<string, unknown> = {}) => ({
  id, subject, category: 'service', priority: 'P2', status: 'open', opened_by: 'Vikram Shah', org: 'SmartBuild',
  owner: null, opened_at: iso(-openedHoursAgo), sla_mins: 480, response_mins: null, first_response_mins: null,
  resolution_mins: null, breached: false, escalated: false, escalated_at: null, waiting_on_customer: false,
  waiting_minutes: 0, waiting_since: null, resolved_at: null, messages: [], resolution_note: null, confirm_due: null,
  confirmed_by: null, confirmed_at: null, closed_how: null, reopened: 0, sort_order: 1, ...over,
})

const MATRIX = [
  { priority: 'P2', level: 1, share_pct: 50, escalate_to: 'Team lead' },
  { priority: 'P2', level: 2, share_pct: 100, escalate_to: 'Service manager' },
  { priority: 'P2', level: 3, share_pct: 150, escalate_to: 'Head of support' },
]
/* Live and syncing: central figures are the clock. */
const CONN = {
  id: 1, system_name: 'ServiceNow', base_url: 'https://acme.service-now.com', auth_method: 'api_key', secret_hint: '…k3y9',
  mode: 'live', status: 'connected', last_test_at: iso(-50), last_test_ok: true, last_test_note: null,
  last_sync_at: iso(-0.05), last_error: null, last_error_at: null, updated_at: iso(-100), updated_by: null,
}
const SANDBOX = { ...CONN, mode: 'sandbox', status: 'test_passed', last_sync_at: null }
const CENTRAL = {
  ticket_id: 'T-C', external_key: 'INC0012345', policy: 'P2 High (ServiceNow)', respond_target_mins: 120,
  respond_due_at: iso(-3), responded_at: iso(-4.5), resolve_target_mins: 480, resolve_due_at: iso(1.5),
  elapsed_mins: 390, paused_mins: 0, paused_since: null, state: 'at_risk', escalation_level: 1,
  escalated_to: 'Team lead', next_escalation_at: iso(1.5), next_escalation_to: 'Service manager',
  source: 'central', synced_at: new Date(NOW.getTime() - 3 * 60000).toISOString(), central_updated_at: iso(-0.05),
}

function seed() {
  db.support_tickets = { data: [
    ticket('T-A', 'Sensors will not pair', 6, { sort_order: 1 }),
    ticket('T-B', 'Tenant identifier rejected', 30, { sort_order: 2 }),
    ticket('T-C', 'Invoice needs a transfer', 5, { sort_order: 3 }),
  ], error: null }
  db.ticket_sla = { data: [CENTRAL], error: null }
  db.ticket_escalations = { data: [], error: null }
  db.ticket_escalation_matrix = { data: MATRIX, error: null }
  db.ticketing_connection = { data: [CONN], error: null }
  db.ticketing_outbox = { data: [], error: null }
  db.support_sla = { data: [{ priority: 'P2', label: 'High', respond_mins: 120, resolve_mins: 480 }], error: null }
}

beforeEach(() => { vi.useFakeTimers({ toFake: ['Date'] }); vi.setSystemTime(NOW); seed() })
afterEach(() => { cleanup(); vi.useRealTimers(); rpc.mockReset(); updates.length = 0; for (const k of Object.keys(db)) delete db[k] })

const bodyRows = () => screen.getAllByRole('row').slice(1)

describe('OperatorTickets with SLA figures', () => {
  it('shows the KPI row and a Time left column in due order, overdue first and negative', async () => {
    render(<OperatorTickets />)
    expect(await screen.findByText('75% or more of the target used')).toBeTruthy()
    expect(screen.getByText('Past the resolution target')).toBeTruthy()
    expect(screen.getByText('Time left')).toBeTruthy()
    await screen.findByText('-22 h')
    const subjects = bodyRows().map(r => r.textContent ?? '')
    expect(subjects[0]).toContain('Tenant identifier rejected')
    expect(subjects[0]).toContain('-22 h')
    expect(subjects[0]).toContain('Breached')
    expect(subjects[1]).toContain('Invoice needs a transfer')
    expect(subjects[1]).toContain('1 h 30 min')
    expect(subjects[2]).toContain('Sensors will not pair')
    expect(subjects[2]).toContain('At risk')
    /* Level chip from the clock: the breached one is past 150% of 480 minutes. */
    expect(within(bodyRows()[0]).getByText('L3')).toBeTruthy()
  })

  it('flips the sort when the header is pressed', async () => {
    render(<OperatorTickets />)
    await screen.findByText('-22 h')
    fireEvent.click(screen.getByText('Time left'))
    expect(bodyRows()[0].textContent).toContain('Sensors will not pair')
  })

  it('shows the SLA panel with central provenance', async () => {
    render(<OperatorTickets />)
    fireEvent.click(await screen.findByText('Invoice needs a transfer'))
    const panel = await screen.findByRole('region', { name: 'SLA' })
    expect(within(panel).getByText('From ServiceNow · synced 3 min ago · INC0012345')).toBeTruthy()
    expect(within(panel).getByText(/Met in 30 min of 2 h/)).toBeTruthy()
    expect(within(panel).getByText(/6 h 30 min of 8 h · 1 h 30 min left/)).toBeTruthy()
    expect(within(panel).getByText(/Level 1 — with Team lead/)).toBeTruthy()
    expect(within(panel).getByText(/Next: level 2 in 1 h 30 min to Service manager/)).toBeTruthy()
  })

  it('shows the local estimate, labelled as such', async () => {
    render(<OperatorTickets />)
    fireEvent.click(await screen.findByText('Sensors will not pair'))
    const panel = await screen.findByRole('region', { name: 'SLA' })
    expect(within(panel).getByText('Estimated here: not yet synced from ServiceNow')).toBeTruthy()
    expect(within(panel).getByText(/6 h of 8 h · 2 h left/)).toBeTruthy()
    expect(within(panel).getAllByRole('meter')).toHaveLength(2)
    /* Live: no demo button. */
    expect(within(panel).queryByRole('button', { name: 'Demo sync' })).toBeNull()
  })

  it('shows the estimate instead of central figures when the last sync failed', async () => {
    db.ticketing_connection = { data: [{ ...CONN, status: 'sync_failed', last_error: 'timeout', last_error_at: iso(-0.01) }], error: null }
    render(<OperatorTickets />)
    fireEvent.click(await screen.findByText('Invoice needs a transfer'))
    const panel = await screen.findByRole('region', { name: 'SLA' })
    expect(within(panel).getByText(/^Estimated here: last sync failed at /)).toBeTruthy()
    expect(within(panel).queryByText(/INC0012345/)).toBeNull()
    expect(within(panel).getByText(/5 h of 8 h · 3 h left/)).toBeTruthy()
  })

  it('without a live connection, shows the estimate and offers a demo sync on open tickets', async () => {
    db.ticketing_connection = { data: [SANDBOX], error: null }
    rpc.mockResolvedValue({ data: { ok: true, result: 'applied' }, error: null })
    render(<OperatorTickets />)
    fireEvent.click(await screen.findByText('Invoice needs a transfer'))
    const panel = await screen.findByRole('region', { name: 'SLA' })
    expect(within(panel).getByText('Estimated here: no ticketing system connected')).toBeTruthy()
    fireEvent.click(within(panel).getByRole('button', { name: 'Demo sync' }))
    await vi.waitFor(() => expect(rpc).toHaveBeenCalledWith('demo_ticket_sla_sync', { p_ticket: 'T-C' }))
    expect(screen.queryAllByRole('button', { name: 'Demo sync' })).toHaveLength(1)
  })

  it('a request the central system never confirmed says so, and Escalate comes back', async () => {
    db.ticketing_outbox = { data: [{ id: 7, ticket_id: 'T-A', kind: 'escalate', payload: { level: 1 }, state: 'sent',
      requested_by: 'op', requested_at: iso(-1), confirmed_at: null }], error: null }
    render(<OperatorTickets />)
    fireEvent.click(await screen.findByText('Sensors will not pair'))
    expect(await screen.findByText('Escalation not confirmed — retry')).toBeTruthy()
    expect(screen.getByRole('button', { name: 'Escalate' })).toBeTruthy()
  })

  it('Escalate asks the central system and the ticket says it is waiting for it', async () => {
    rpc.mockImplementation(async (name: string) => {
      if (name !== 'request_ticket_escalation') return { data: null, error: null }
      db.ticketing_connection = { data: [{ ...CONN, mode: 'live', status: 'connected' }], error: null }
      db.ticketing_outbox = { data: [{ id: 1, ticket_id: 'T-A', kind: 'escalate', payload: { level: 1 }, state: 'pending', requested_by: 'op', requested_at: iso(0), confirmed_at: null }], error: null }
      return { data: { ok: true, mode: 'outbox', system: 'ServiceNow', level: 1 }, error: null }
    })
    render(<OperatorTickets />)
    fireEvent.click(await screen.findByText('Sensors will not pair'))
    fireEvent.click(await screen.findByRole('button', { name: 'Escalate' }))
    expect(await screen.findByText('Escalation requested, waiting for ServiceNow', { selector: '.c-sla__pending' })).toBeTruthy()
    expect(rpc).toHaveBeenCalledWith('request_ticket_escalation', { p_ticket: 'T-A', p_reason: null })
    expect(screen.queryByRole('button', { name: 'Escalate' })).toBeNull()
  })
})

describe('OperatorTickets before the migration', () => {
  it('looks and works as it did: no KPI row, no Time left, no SLA panel', async () => {
    db.ticket_sla = { data: null, error: { code: 'PGRST205', message: 'Could not find the table public.ticket_sla' } }
    render(<OperatorTickets />)
    fireEvent.click(await screen.findByText('Sensors will not pair'))
    expect(screen.queryByText('Time left')).toBeNull()
    expect(screen.queryByText('First response')).toBeNull()
    expect(screen.queryByRole('region', { name: 'SLA' })).toBeNull()
    expect(screen.queryByRole('button', { name: 'Demo sync' })).toBeNull()
    expect(screen.getByRole('button', { name: 'Escalate' })).toBeTruthy()
  })

  it('escalates by setting the flag when the function is not there', async () => {
    db.ticket_sla = { data: null, error: { code: 'PGRST205', message: 'missing' } }
    rpc.mockResolvedValue({ data: null, error: { code: 'PGRST202', message: 'Could not find the function' } })
    render(<OperatorTickets />)
    fireEvent.click(await screen.findByText('Sensors will not pair'))
    fireEvent.click(screen.getByRole('button', { name: 'Escalate' }))
    await vi.waitFor(() => expect(updates.some(u => u.table === 'support_tickets'
      && (u.v as { escalated?: boolean }).escalated === true)).toBe(true))
  })
})
