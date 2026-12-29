/* Seller › Orders (spec 35): a Channel column and filter, and the callout
   that a reseller costs the seller nothing; plain before the migration. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen } from '@testing-library/react'
import { chooseOption } from '../ui/Dropdown.testing'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({ fmtIn: (n: number, c: string) => `${c} ${n.toFixed(2)}`, book: { rates: [], currencies: [] } }),
}))
const repo = vi.hoisted(() => ({ prot: { ok: true, value: [] } as unknown, channels: null as unknown }))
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

vi.mock('../../lib/resellerRepo', () => ({ loadOrderChannels: async () => repo.channels }))

import { PartnerOrders } from './PartnerOrders'

afterEach(() => { cleanup() })

describe('PartnerOrders, the channel', () => {
  it('names the reseller, filters by channel and says the seller pays nothing', async () => {
    repo.channels = new Map([['ORD-1', { order_ref: 'ORD-1', channel: 'reseller', reseller: 'Beacon Reseller Co' }]])
    render(<PartnerOrders partnerId="PTR-1004" />)
    expect(await screen.findByText('Reseller · Beacon Reseller Co')).toBeTruthy()
    expect(screen.getByText(/Sales through a reseller cost you nothing; the marketplace pays the reseller\./)).toBeTruthy()
    chooseOption(screen.getByRole('combobox', { name: 'Channel' }), 'direct')
    expect(screen.queryByText('Reseller · Beacon Reseller Co')).toBeNull()
  })

  it('shows no channel filter before the migration', async () => {
    repo.channels = null
    render(<PartnerOrders partnerId="PTR-1004" />)
    expect((await screen.findAllByText('ORD-1')).length).toBeGreaterThan(0)
    expect(screen.queryByRole('combobox', { name: 'Channel' })).toBeNull()
    expect(screen.queryByText(/through a reseller/)).toBeNull()
  })
})
