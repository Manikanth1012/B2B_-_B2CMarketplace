/* Seller › Orders (spec 33): "the seller knows the buyer has paid". Each order
   under protection carries the seller's chip; another seller's protection on a
   shared order is not shown; nothing before the migration. Repos mocked. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({ fmtIn: (n: number, c: string) => `${c} ${n.toFixed(2)}`, book: { rates: [], currencies: [] } }),
}))
const repo = vi.hoisted(() => ({ prot: null as unknown }))
vi.mock('../../lib/fulfilmentRepo', () => ({
  loadSellerOrders: async () => ({
    orders: [{ id: 'o1', order_ref: 'ORD-1', status: 'delivered', buyer_name: 'P. R.', placed_date: '20 Dec 2026',
               created_at: '2026-12-20T10:00:00Z', seller: 'Nimbus Sensors', vertical: 'iot', stage: 4,
               stages: ['Ordered', 'Confirmed', 'Dispatched', 'In transit', 'Delivered'], failed: false, failed_reason: null,
               tracking_ref: null, carrier: null, total: 1200, currency: 'INR', account_id: null, cost_centre: null, ordered_by: null }],
    lines: [], mine: new Set(), parts: [],
  }),
  advance: vi.fn(), markFailed: vi.fn(), applyDispatch: vi.fn(),
}))
vi.mock('../../lib/protectionRepo', async () => {
  const real = await vi.importActual<typeof import('../../lib/protectionRepo')>('../../lib/protectionRepo')
  return { ...real, loadProtections: async () => repo.prot }
})

import { PartnerOrders } from './PartnerOrders'

afterEach(() => { cleanup() })

const P = (over: Record<string, unknown>) => ({
  id: 'PRT-1', order_id: 'o1', order_ref: 'ORD-1', part_id: 'ORD-1-1', partner_id: 'PTR-1004', partner_name: 'Nimbus Sensors',
  account_id: null, market: 'IN', currency: 'INR', kind: 'shipped', funding: 'prepaid', amount: 1200,
  fulfilled_on: '2026-12-20', protected_until: '2027-01-05', state: 'protected', dispute_id: null, dispute_due: null,
  dispute_status: null, dispute_outcome: null, reason: null, released_on: null, released_how: null, ...over,
})

describe('PartnerOrders, buyer protection', () => {
  it('says the buyer has paid and when the money is released', async () => {
    repo.prot = { ok: true, value: [P({}), P({ id: 'PRT-2', partner_id: 'PTR-9999', state: 'disputed' })] }
    render(<PartnerOrders partnerId="PTR-1004" />)
    expect(await screen.findByText('Paid – held until 5 Jan')).toBeTruthy()
    expect(screen.queryByText(/Disputed – frozen/)).toBeNull()
  })

  it('shows nothing before the migration', async () => {
    repo.prot = { ok: false, missing: true, error: 'function protection_list does not exist' }
    render(<PartnerOrders partnerId="PTR-1004" />)
    expect((await screen.findAllByText('ORD-1')).length).toBeGreaterThan(0)
    expect(screen.queryByText(/held until/)).toBeNull()
  })
})
