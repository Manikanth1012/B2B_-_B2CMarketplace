/* Operator › Settlement › Not yet settled (spec 15): held lines with their
   reason, late lines with the date they were sold, faults, the retry, and the
   state before the migration. The repo is mocked. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
const repo = vi.hoisted(() => ({
  book: null as unknown,
  retry: vi.fn(async () => ({ ok: true, value: { released: 1, faults_tried: 0, faults_cleared: 0, still_held: 0, open_faults: 0 } })),
}))
vi.mock('../../lib/settlementHoldsRepo', async () => {
  const real = await vi.importActual<typeof import('../../lib/settlementHoldsRepo')>('../../lib/settlementHoldsRepo')
  return { ...real, loadNotYetSettled: async () => repo.book, retryHolds: repo.retry }
})

import { NotYetSettled } from './NotYetSettled'

afterEach(() => { cleanup(); vi.clearAllMocks() })

const LINE = (over: Record<string, unknown>) => ({
  id: 'SL-O-1', partner_id: null, held_for: null, order_ref: 'ORD-1', product_name: 'Kestrel K7',
  source: 'order', gross: 0, net: 0, refunds: 0, orig_currency: 'INR', orig_gross: 14999,
  occurred_on: '2026-12-10', late_from: null, held_reason: null, ...over,
})

function seed(over: Record<string, unknown> = {}) {
  repo.book = {
    ok: true,
    value: {
      held: [LINE({ id: 'SL-O-H', held_for: 'PTR-1001', order_ref: 'ORD-D2612-01',
                    held_reason: 'No USD rate for INR on or before 2026-12-10. Settling would invent a conversion.' })],
      late: [LINE({ id: 'SL-O-L', partner_id: 'PTR-1002', order_ref: 'ORD-D2609-04', product_name: 'Field sensor',
                    gross: 120.5, net: 101.2, occurred_on: '2026-12-01', late_from: '2026-09-14', held_reason: null })],
      faults: [],
      partners: { 'PTR-1001': 'Kestrel Devices', 'PTR-1002': 'Greenfield IoT' },
      ...over,
    },
  }
}

describe('NotYetSettled', () => {
  it('says the migration is not applied rather than showing nothing', async () => {
    repo.book = { ok: false, missing: true, error: 'column settlement_lines.held_reason does not exist' }
    render(<NotYetSettled />)
    expect(await screen.findByText(/Sales do not reach settlement yet/)).toBeTruthy()
    expect(screen.getByText(/20261216100000/)).toBeTruthy()
  })

  it('says when the read failed for another reason', async () => {
    repo.book = { ok: false, missing: false, error: 'permission denied' }
    render(<NotYetSettled />)
    expect(await screen.findByText(/did not load/)).toBeTruthy()
    expect(screen.getByText('permission denied')).toBeTruthy()
  })

  it('lists a held line with its seller, original amount and reason', async () => {
    seed()
    render(<NotYetSettled />)
    const row = (await screen.findByText('ORD-D2612-01')).closest('tr')!
    expect(within(row).getByText('Kestrel Devices')).toBeTruthy()
    expect(within(row).getByText(/14,999.00 INR/)).toBeTruthy()
    expect(within(row).getByText(/Settling would invent a conversion/)).toBeTruthy()
    expect(within(row).getByText('held')).toBeTruthy()
  })

  it('lists a late line with the date it was sold and the period it settles in', async () => {
    seed()
    render(<NotYetSettled />)
    const row = (await screen.findByText('ORD-D2609-04')).closest('tr')!
    expect(within(row).getByText('Greenfield IoT')).toBeTruthy()
    expect(within(row).getByText('Sep 14, 2026')).toBeTruthy()
    expect(within(row).getByText('Dec 1, 2026')).toBeTruthy()
    expect(within(row).getByText('120.50')).toBeTruthy()
    expect(screen.getByText(/1 line sold in a period already settled/)).toBeTruthy()
  })

  it('shows empty states when nothing is held or late, and no fault section', async () => {
    seed({ held: [], late: [] })
    render(<NotYetSettled />)
    expect(await screen.findByText('Nothing is held')).toBeTruthy()
    expect(screen.getByText('Nothing is late')).toBeTruthy()
    expect(screen.queryByText('Could not be written')).toBeNull()
  })

  it('lists faults a sale hit on its way to settlement', async () => {
    seed({ faults: [{ id: 'part:ORD-9-1', kind: 'part', ref: 'ORD-9-1', partner_id: 'PTR-1001',
                      fault: 'No ledger mapping for order.gross', last_at: '2026-12-15T10:00:00Z' }] })
    render(<NotYetSettled />)
    expect(await screen.findByText('Could not be written')).toBeTruthy()
    const row = screen.getByText('ORD-9-1').closest('tr')!
    expect(within(row).getByText('Delivered part')).toBeTruthy()
    expect(within(row).getByText(/No ledger mapping/)).toBeTruthy()
  })

  it('names a refund kept back on an untaxed line (ledger follow-ups, I3)', async () => {
    seed({ faults: [{ id: 'refund_untaxed:RFN-9', kind: 'refund_untaxed', ref: 'RFN-9', partner_id: 'PTR-1001',
                      fault: 'Refund RFN-9 asks for 118 AED. The operator decides.', last_at: '2026-12-31T10:00:00Z' }] })
    render(<NotYetSettled />)
    const row = (await screen.findByText('RFN-9')).closest('tr')!
    expect(within(row).getByText('Refund over the untaxed gross (reverse charge or exempt)')).toBeTruthy()
  })

  it('retries and reloads', async () => {
    seed()
    render(<NotYetSettled />)
    fireEvent.click(await screen.findByRole('button', { name: /Retry/ }))
    await waitFor(() => expect(repo.retry).toHaveBeenCalledTimes(1))
  })
})
