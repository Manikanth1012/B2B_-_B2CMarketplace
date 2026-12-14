// Spec 27 on Statutory clearance: the cards, the drawer tabs, test before live,
// pause and resume, adding a market, and the screen before the migration.
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react'
import type { AuthorityConnection } from '../../lib/taxAuthority'
import type { Regime } from '../../lib/einvoice'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({ useMarket: () => ({ fmtIn: (n: number) => String(n) }) }))

const ein = vi.hoisted(() => ({ loadClearanceBook: vi.fn(), clearDocument: vi.fn() }))
vi.mock('../../lib/einvoiceRepo', () => ein)
const repo = vi.hoisted(() => ({
  loadAuthorityBook: vi.fn(), saveRegime: vi.fn(), saveConnection: vi.fn(), testConnection: vi.fn(),
  pauseAuthority: vi.fn(), resumeAuthority: vi.fn(),
}))
vi.mock('../../lib/taxAuthorityRepo', () => ({
  ...repo, NO_AUTHORITIES: { available: false, connections: {}, revisions: [], markets: [] },
}))

import { OperatorClearance } from './OperatorClearance'

const regime = (over: Partial<Regime> = {}): Regime => ({
  market: 'IN', authority: 'Goods and Services Tax Network', scheme: 'GST e-invoice (IRP)', clearance: 'before-issue',
  covers_b2b: true, covers_b2c: false, returns_irn: true, returns_qr: true, returns_control_unit: false,
  cancel_hours: 24, effective_from: '2020-10-01', note: null, sort_order: 1, ...over,
})

const conn = (over: Partial<AuthorityConnection> = {}): AuthorityConnection => ({
  market: 'IN', endpoint: 'https://irp.example.com', auth_method: 'api_key', secret_hint: '…k3y9', mode: 'sandbox',
  status: 'untested', last_test_at: null, last_test_ok: null, last_test_note: null, last_call_at: null,
  last_error: null, last_error_at: null, paused_at: null, pause_reason: null, updated_at: '2026-12-14T00:00:00Z',
  updated_by: null, ...over,
})

const record = (id: string, status: string, over: Record<string, unknown> = {}) => ({
  id: `EI-${id}`, doc_kind: 'enterprise_invoice', doc_id: id, market: 'IN', audience: 'b2b', status,
  irn: null, ack_no: null, ack_date: null, signed_qr: null, cu_invoice_no: null, cu_serial: null, verify_url: null,
  transmission_ref: null, delivered_at: null, submitted_at: new Date().toISOString(),
  cleared_at: status === 'cleared' ? new Date().toISOString() : null, failure_code: null, failure_reason: null,
  cancelled_at: null, cancel_reason: null, attempts: 1, ...over,
})

const book = (docs = [record('INV-1', 'cleared', { irn: 'a'.repeat(64) })]) => ({
  regimes: [regime()], docs: docs.map(record => ({ record, doc: null })),
})

const authorities = (c: AuthorityConnection | null, extra: Record<string, unknown> = {}) => ({
  available: true, connections: c ? { IN: c } : {}, revisions: [],
  markets: [{ code: 'IN', name: 'India' }, { code: 'ZA', name: 'South Africa' }], ...extra,
})

afterEach(() => { cleanup(); vi.clearAllMocks() })

const open = async () => {
  fireEvent.click(await screen.findByRole('button', { name: 'Manage GST e-invoice (IRP)' }))
  return screen.findByRole('dialog')
}

describe('Statutory clearance authorities', () => {
  it('shows a card per market with the connection, the mode and the last 30 days', async () => {
    ein.loadClearanceBook.mockResolvedValue(book([
      record('INV-1', 'cleared', { irn: 'a'.repeat(64) }), record('INV-2', 'failed', { failure_reason: 'Buyer GSTIN inactive' }),
      record('INV-3', 'pending'),
    ]))
    repo.loadAuthorityBook.mockResolvedValue(authorities(conn({ last_call_at: null })))
    render(<OperatorClearance />)
    const card = await screen.findByRole('button', { name: 'Manage GST e-invoice (IRP)' })
    expect(within(card).getByText('Not tested')).toBeTruthy()
    expect(within(card).getByText(/Sandbox · Last successful call: never/)).toBeTruthy()
    expect(within(card).getByText(/1 cleared · 1 failed · 1 pending/)).toBeTruthy()
  })

  it('opens a drawer with the rules, connection and recent clearances', async () => {
    ein.loadClearanceBook.mockResolvedValue(book())
    repo.loadAuthorityBook.mockResolvedValue(authorities(conn()))
    render(<OperatorClearance />)
    const dlg = await open()
    expect(within(dlg).getByRole('tab', { name: 'Rules' })).toBeTruthy()
    fireEvent.click(within(dlg).getByRole('tab', { name: 'Recent clearances' }))
    expect(within(dlg).getByText('INV-1')).toBeTruthy()
    expect(within(dlg).getByText('a'.repeat(64))).toBeTruthy()
    fireEvent.click(within(dlg).getByRole('tab', { name: 'Connection' }))
    expect(within(dlg).getByText(/One is loaded, ending …k3y9/)).toBeTruthy()
    expect((within(dlg).getByLabelText('Credential') as HTMLInputElement).value).toBe('')
  })

  it('goes live only after a passing test', async () => {
    ein.loadClearanceBook.mockResolvedValue(book())
    repo.loadAuthorityBook.mockResolvedValue(authorities(conn()))
    render(<OperatorClearance />)
    const dlg = await open()
    fireEvent.click(within(dlg).getByRole('tab', { name: 'Connection' }))
    expect((within(dlg).getByRole('button', { name: 'Go live' }) as HTMLButtonElement).disabled).toBe(true)
    expect(within(dlg).getByText('Run a passing test before going live.')).toBeTruthy()

    repo.testConnection.mockResolvedValueOnce({ ok: true, detail: 'ok', checks: [] })
    repo.loadAuthorityBook.mockResolvedValue(authorities(conn({ status: 'test_passed', last_test_ok: true })))
    fireEvent.click(within(dlg).getByRole('button', { name: 'Test connection' }))
    await waitFor(() => expect((screen.getByRole('button', { name: 'Go live' }) as HTMLButtonElement).disabled).toBe(false))

    repo.saveConnection.mockResolvedValueOnce({ ok: true, connection: conn({ mode: 'live', status: 'connected', last_test_ok: true }) })
    repo.loadAuthorityBook.mockResolvedValue(authorities(conn({ mode: 'live', status: 'connected', last_test_ok: true })))
    fireEvent.click(screen.getByRole('button', { name: 'Go live' }))
    expect(await screen.findByRole('button', { name: 'Back to sandbox' })).toBeTruthy()
    expect(repo.saveConnection).toHaveBeenCalledWith('IN', { endpoint: 'https://irp.example.com', auth_method: 'api_key' }, '', 'live')
  })

  it('pauses with a reason after confirming, and resumes', async () => {
    ein.loadClearanceBook.mockResolvedValue(book())
    repo.loadAuthorityBook.mockResolvedValue(authorities(conn({ mode: 'live', status: 'connected', last_test_ok: true })))
    render(<OperatorClearance />)
    const dlg = await open()
    fireEvent.click(within(dlg).getByRole('tab', { name: 'Connection' }))
    fireEvent.click(within(dlg).getByRole('button', { name: 'Pause' }))
    const go = within(dlg).getByRole('button', { name: 'Pause submissions' }) as HTMLButtonElement
    expect(go.disabled).toBe(true)
    fireEvent.change(within(dlg).getByLabelText('Reason for the pause'), { target: { value: 'Portal maintenance' } })
    repo.pauseAuthority.mockResolvedValueOnce({ ok: true })
    repo.loadAuthorityBook.mockResolvedValue(authorities(conn({ mode: 'live', status: 'paused', last_test_ok: true, pause_reason: 'Portal maintenance' })))
    fireEvent.click(go)
    await screen.findByText(/Documents already cleared are not touched/)
    fireEvent.click(screen.getAllByRole('button', { name: 'Pause' }).at(-1)!)
    await waitFor(() => expect(repo.pauseAuthority).toHaveBeenCalledWith('IN', 'Portal maintenance'))

    repo.resumeAuthority.mockResolvedValueOnce({ ok: true, sent: 2 })
    repo.loadAuthorityBook.mockResolvedValue(authorities(conn({ mode: 'live', status: 'connected', last_test_ok: true })))
    fireEvent.click(await screen.findByRole('button', { name: 'Resume' }))
    await waitFor(() => expect(repo.resumeAuthority).toHaveBeenCalledWith('IN'))
  })

  it('adds an authority only for a market that has none', async () => {
    ein.loadClearanceBook.mockResolvedValue(book())
    repo.loadAuthorityBook.mockResolvedValue(authorities(conn()))
    render(<OperatorClearance />)
    fireEvent.click(await screen.findByRole('button', { name: /Add an authority/ }))
    const dlg = await screen.findByRole('dialog')
    const market = within(dlg).getByRole('combobox', { name: 'Market' })
    fireEvent.click(market)
    const list = document.getElementById(market.getAttribute('aria-controls') ?? '')
    expect(Array.from(list?.querySelectorAll<HTMLElement>('[role="option"]') ?? []).map(o => o.dataset.value)).toEqual(['ZA'])
    fireEvent.click(market)
    expect((within(dlg).getByRole('button', { name: 'Add authority' }) as HTMLButtonElement).disabled).toBe(true)
    fireEvent.change(within(dlg).getByLabelText('Authority'), { target: { value: 'South African Revenue Service' } })
    fireEvent.change(within(dlg).getByLabelText('Scheme'), { target: { value: 'SARS e-invoicing' } })
    repo.saveRegime.mockResolvedValueOnce({ ok: true, applied: true, scheduled_for: null, created: true })
    fireEvent.click(within(dlg).getByRole('button', { name: 'Add authority' }))
    await waitFor(() => expect(repo.saveRegime).toHaveBeenCalled())
    const sent = repo.saveRegime.mock.calls[0][0]
    expect(sent.market).toBe('ZA')
    expect(sent.authority).toBe('South African Revenue Service')
  })

  it('looks as it does today before the migration', async () => {
    ein.loadClearanceBook.mockResolvedValue(book())
    repo.loadAuthorityBook.mockResolvedValue({ available: false, connections: {}, revisions: [], markets: [] })
    render(<OperatorClearance />)
    expect((await screen.findAllByText('GST e-invoice (IRP)')).length).toBeGreaterThan(0)
    expect(screen.queryByRole('button', { name: 'Manage GST e-invoice (IRP)' })).toBeNull()
    expect(screen.queryByRole('button', { name: /Add an authority/ })).toBeNull()
    expect(screen.getByText('Waiting on an authority')).toBeTruthy()
  })
})
