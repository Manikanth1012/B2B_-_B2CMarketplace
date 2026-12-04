/* The Settlement plan screen reads the commission tier against the seller's
   real trailing gross, through the same helper as the dashboard, so the two
   screens quote the same rate. CI has no Supabase keys, so the reads are mocked. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({
    fmtIn: (n: number, c: string) => `${c} ${Number(n).toFixed(0)}`,
    book: { currencies: [{ code: 'USD', is_reporting: true, minor_units: 2 }], rates: [] },
  }),
}))
const data = vi.hoisted(() => ({ rec: null as unknown, book: null as unknown }))
vi.mock('../../lib/partnerRepo', () => ({ loadSellerRecord: async () => data.rec }))
vi.mock('../../lib/fulfilmentRepo', () => ({ loadSellerOrders: async () => data.book }))
vi.mock('../../lib/supportRepo', () => ({ loadSupport: vi.fn(), raiseTicket: vi.fn() }))
vi.mock('../../lib/attachmentRepo', () => ({ attachFile: vi.fn() }))

import { PartnerSettlementPlan } from './PartnerSettlementPlan'
import { PartnerDashboard } from './PartnerDashboard'

afterEach(cleanup)

const daysAgo = (n: number) => new Date(Date.now() - n * 86_400_000).toISOString()
const order = (id: string, status: string, placed = daysAgo(10)) => ({
  id, order_ref: `ORD-${id}`, status, buyer_name: 'B', placed_date: placed, created_at: placed, seller: null, vertical: 'iot',
  stage: 1, stages: ['Placed', 'Delivered'], failed: false, failed_reason: null, tracking_ref: null, carrier: null,
  total: 0, currency: 'USD', account_id: null, cost_centre: null, ordered_by: null,
})
const PLAN = {
  id: 'CP-IOT', name: 'IoT Standard', category_id: 'iot', model: 'Tiered commission', base_rate: 12,
  tiers: [{ from: 0, rate: 12 }, { from: 1000, rate: 10 }], fees: 'none', payment_fee_pct: 0, payment_fee_flat: 0,
  cycle: 'Monthly, 15th', hold: '14 days (returns)', sort_order: 1,
}

function seed() {
  data.rec = {
    partner: { id: 'PTR-1', name: 'Nimbus', tier: 'Silver', joined: '2024', rating: 4 },
    plan: PLAN, approvals: [], listings: [], evidence: [], rules: [], documents: [], matrix: [], statements: [], categories: [],
  }
  data.book = {
    orders: [order('1', 'delivered'), order('2', 'cancelled'), order('3', 'awaiting_payment'), order('4', 'delivered', daysAgo(500))],
    lines: [
      { order_id: '1', product_id: 'P', product_name: 'P', price: 1200, quantity: 1, fulfil: null },
      { order_id: '2', product_id: 'P', product_name: 'P', price: 5000, quantity: 1, fulfil: null },
      { order_id: '3', product_id: 'P', product_name: 'P', price: 5000, quantity: 1, fulfil: null },
      { order_id: '4', product_id: 'P', product_name: 'P', price: 5000, quantity: 1, fulfil: null },
    ],
    mine: new Set(['P']),
    parts: [],
  }
}

describe('PartnerSettlementPlan', () => {
  it('reads the tier against real paid volume in the last twelve months', async () => {
    seed()
    render(<PartnerSettlementPlan partnerId="PTR-1" />)
    /* 1,200 paid in the year: the 10% tier. The cancelled, unpaid and 500-day-old orders do not count. */
    expect(await screen.findByText('USD 1200')).toBeTruthy()
    const stat = (label: string) => screen.getByText(label).closest('.c-stat')!.querySelector('.c-stat__value')?.textContent
    expect(stat('Current rate')).toBe('10%')
    expect(stat('Trailing gross')).toBe('USD 1200')
  })

  it('quotes the same rate as the dashboard', async () => {
    seed()
    render(<PartnerSettlementPlan partnerId="PTR-1" />)
    await screen.findByText('USD 1200')
    cleanup()
    render(<PartnerDashboard partnerId="PTR-1" onNavigate={vi.fn()} />)
    expect(await screen.findByText('10% — $100.00')).toBeTruthy()
    expect(screen.getByText(/trailing twelve-month gross on paid orders: USD 1200/)).toBeTruthy()
  })

  it('says no plan is assigned rather than quoting one', async () => {
    seed()
    ;(data.rec as Record<string, unknown>).plan = null
    render(<PartnerSettlementPlan partnerId="PTR-1" />)
    expect(await screen.findByText('No plan is assigned yet')).toBeTruthy()
  })
})
