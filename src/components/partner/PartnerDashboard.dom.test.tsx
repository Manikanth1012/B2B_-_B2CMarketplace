/* The seller's home dashboard (spec 18): figures from the seller's own record
   and orders, a prioritised "needs attention" list, and charts that are
   figures with data tables. CI has no Supabase keys, so the reads are mocked. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({
    fmtIn: (n: number, c: string) => `${c} ${Number(n).toFixed(0)}`,
    book: { currencies: [{ code: 'USD', is_reporting: true }], rates: [] },
  }),
}))
const data = vi.hoisted(() => ({ rec: null as unknown, book: null as unknown }))
vi.mock('../../lib/partnerRepo', () => ({ loadSellerRecord: async () => data.rec }))
vi.mock('../../lib/fulfilmentRepo', () => ({ loadSellerOrders: async () => data.book }))

import { PartnerDashboard } from './PartnerDashboard'

afterEach(cleanup)

const daysAgo = (n: number) => new Date(Date.now() - n * 86_400_000).toISOString()
const STAGES = ['Placed', 'Packed', 'In transit', 'Delivered']
const order = (id: string, currency: string, stage: number, failed = false, placed = daysAgo(5), status = 'placed') => ({
  id, order_ref: `ORD-${id}`, status, buyer_name: `Buyer ${id}`, placed_date: placed, created_at: placed,
  seller: null, vertical: 'iot', stage, stages: STAGES, failed, failed_reason: null, tracking_ref: null, carrier: null,
  total: 0, currency, account_id: null, cost_centre: null, ordered_by: null,
})

function seed() {
  data.rec = {
    partner: { id: 'PTR-1004', name: 'Nimbus Sensors', tier: 'Silver', joined: 'Sep 2024', rating: 4.6 },
    plan: null,
    approvals: [
      { partner_id: 'PTR-1004', category_id: 'iot', approved_at: '2024-09-01', approved_by: 'ops' },
      { partner_id: 'PTR-1004', category_id: 'security', approved_at: null, approved_by: null },
    ],
    listings: [
      { id: 'P1', name: 'Air Sensor', category_id: 'iot', status: 'live', price: 1, stock: 'in', listed: null },
      { id: 'P2', name: 'Occupancy Sensor', category_id: 'iot', status: 'live', price: 1, stock: 'in', listed: null },
      { id: 'P3', name: 'VPN', category_id: 'security', status: 'rejected', price: 1, stock: 'in', listed: null },
      { id: 'P4', name: 'MDR', category_id: 'security', status: 'pending', price: 1, stock: 'in', listed: null },
    ],
    evidence: [], rules: [], documents: [], matrix: [],
    statements: [
      { id: 'S2', period: 'Oct 2026', net: 5000, currency: 'USD', status: 'pending', disputed: false },
      { id: 'S1', period: 'Sep 2026', net: 300000, currency: 'INR', status: 'pending', disputed: false },
      { id: 'S0', period: 'Aug 2026', net: 4000, currency: 'USD', status: 'paid', disputed: false },
    ],
    categories: [{ id: 'iot', name: 'IoT Marketplace' }, { id: 'security', name: 'Security Marketplace' }],
  }
  data.book = {
    orders: [
      order('1', 'USD', 1), order('2', 'INR', 3), order('3', 'USD', 0, true), order('4', 'USD', 3, false, daysAgo(200)),
      /* Not sales: nothing was paid for these, so they neither count nor wait to be fulfilled. */
      order('6', 'USD', 0, false, daysAgo(2), 'cancelled'), order('7', 'USD', 0, false, daysAgo(2), 'awaiting_payment'),
    ],
    lines: [
      { order_id: '1', product_id: 'P1', product_name: 'Air Sensor', price: 100, quantity: 3, fulfil: null },
      { order_id: '1', product_id: 'OTHER', product_name: 'Co-seller item', price: 999, quantity: 1, fulfil: null },
      { order_id: '2', product_id: 'P2', product_name: 'Occupancy Sensor', price: 50000, quantity: 1, fulfil: null },
      { order_id: '3', product_id: 'P1', product_name: 'Air Sensor', price: 100, quantity: 9, fulfil: null },
      { order_id: '4', product_id: 'P2', product_name: 'Occupancy Sensor', price: 200, quantity: 1, fulfil: null },
      { order_id: '6', product_id: 'P1', product_name: 'Air Sensor', price: 7000, quantity: 1, fulfil: null },
      { order_id: '7', product_id: 'P1', product_name: 'Air Sensor', price: 9000, quantity: 1, fulfil: null },
    ],
    mine: new Set(['P1', 'P2']),
    parts: [],
  }
}

describe('PartnerDashboard', () => {
  it('shows sales and payouts by currency, the rest listed under the headline, never added together', async () => {
    seed()
    render(<PartnerDashboard partnerId="PTR-1004" onNavigate={vi.fn()} />)
    const row = await screen.findByRole('group', { name: 'Seller summary' })
    const cards = [...row.querySelectorAll('.kpi-card')]
    expect(cards).toHaveLength(4)
    const card = (label: string) => cards.find(c => c.querySelector('.kpi-card__label')?.textContent === label)!

    /* Own lines only (the co-seller's 999 is not counted), failed order excluded. */
    const sales = card('Sales')
    expect(sales.querySelector('.kpi-card__value')?.textContent).toBe('INR 50000')
    const sb = sales.querySelector('.kpi-card__breakdown') as HTMLElement
    expect(within(sb).getByText('USD 500')).toBeTruthy()

    const payouts = card('Payouts due')
    expect(payouts.querySelector('.kpi-card__value')?.textContent).toBe('INR 300000')
    expect(within(payouts.querySelector('.kpi-card__breakdown') as HTMLElement).getByText('USD 5000')).toBeTruthy()

    expect(card('Orders to fulfil').querySelector('.kpi-card__value')?.textContent).toBe('1')
    expect(card('Listings needing action').querySelector('.kpi-card__value')?.textContent).toBe('1')
  })

  it('narrows sales to the period chosen, with no invented delta', async () => {
    seed()
    render(<PartnerDashboard partnerId="PTR-1004" onNavigate={vi.fn()} />)
    const row = await screen.findByRole('group', { name: 'Seller summary' })
    fireEvent.click(screen.getByRole('button', { name: '30 days' }))
    const sales = [...row.querySelectorAll('.kpi-card')].find(c => c.querySelector('.kpi-card__label')?.textContent === 'Sales')!
    /* The 200-day-old order drops out: USD is 300 now, not 500. */
    expect(within(sales.querySelector('.kpi-card__breakdown') as HTMLElement).getByText('USD 300')).toBeTruthy()
    /* Nothing in the 30 days before, so no comparison is drawn. */
    expect(sales.querySelector('.kpi-card__delta')).toBeNull()
  })

  it('compares with the previous period only when there was one, in the headline currency', async () => {
    seed()
    const book = data.book as { orders: unknown[]; lines: unknown[] }
    book.orders.push(order('5', 'INR', 3, false, daysAgo(40)))
    book.lines.push({ order_id: '5', product_id: 'P2', product_name: 'Occupancy Sensor', price: 25000, quantity: 1, fulfil: null })
    render(<PartnerDashboard partnerId="PTR-1004" onNavigate={vi.fn()} />)
    const row = await screen.findByRole('group', { name: 'Seller summary' })
    fireEvent.click(screen.getByRole('button', { name: '30 days' }))
    expect(screen.getByRole('button', { name: '30 days' }).getAttribute('aria-pressed')).toBe('true')
    const sales = [...row.querySelectorAll('.kpi-card')].find(c => c.querySelector('.kpi-card__label')?.textContent === 'Sales')!
    expect(sales.querySelector('.kpi-card__delta')?.textContent).toMatch(/\+100% vs the previous 30 days, in INR/)
    /* All time has nothing to compare with. */
    fireEvent.click(screen.getByRole('button', { name: 'All time' }))
    expect(sales.querySelector('.kpi-card__delta')).toBeNull()
  })

  it('lists what needs attention, most urgent first, and each line navigates', async () => {
    seed()
    const go = vi.fn()
    render(<PartnerDashboard partnerId="PTR-1004" onNavigate={go} />)
    const list = await screen.findByRole('list', { name: 'Needs attention' })
    const titles = within(list).getAllByRole('listitem').map(li => li.querySelector('.attn__title')?.textContent ?? '')
    expect(titles[0]).toMatch(/1 order has failed/)
    expect(titles[1]).toMatch(/1 listing was not approved/)
    expect(titles.some(t => /marketplace application is awaiting a decision/.test(t))).toBe(true)
    fireEvent.click(within(list).getByRole('button', { name: /Resolve in Orders/ }))
    expect(go).toHaveBeenLastCalledWith('pt-orders')
    fireEvent.click(within(list).getByRole('button', { name: /Open Onboarding/ }))
    expect(go).toHaveBeenLastCalledWith('pt-onboarding')
  })

  it('draws sales by listing and payouts by period as figures with data tables', async () => {
    seed()
    render(<PartnerDashboard partnerId="PTR-1004" onNavigate={vi.fn()} />)
    await screen.findByRole('group', { name: 'Seller summary' })
    const figures = [...document.querySelectorAll('figure.ui-chart')]
    const named = (name: string) => figures.find(f => f.querySelector('table caption')?.textContent === name)
    const byListing = named('Sales by listing, in INR, ranked')!
    const payouts = named('Net payout by statement period, in USD')!
    for (const f of [byListing, payouts]) {
      expect(f.querySelector('figcaption')).toBeTruthy()
      expect(f.querySelector('table.sr-only tbody tr')).toBeTruthy()
      expect(f.querySelectorAll('[tabindex="0"]')).toHaveLength(1)
    }
    /* Oldest first. */
    expect([...payouts.querySelectorAll('tbody th')].map(t => t.textContent)).toEqual(['Aug 2026', 'Oct 2026'])
  })

  it('no longer shows the invented rating distribution or service figures', async () => {
    seed()
    render(<PartnerDashboard partnerId="PTR-1004" onNavigate={vi.fn()} />)
    await screen.findByRole('group', { name: 'Seller summary' })
    expect(screen.queryByText('Dispatch on time')).toBeNull()
    expect(screen.queryByText(/verified purchases/)).toBeNull()
    expect(screen.getByText('4.6')).toBeTruthy()
  })

  it('counts only paid orders: a cancelled and an awaiting-payment order are neither sales nor work', async () => {
    seed()
    render(<PartnerDashboard partnerId="PTR-1004" onNavigate={vi.fn()} />)
    const row = await screen.findByRole('group', { name: 'Seller summary' })
    const card = (label: string) => [...row.querySelectorAll('.kpi-card')].find(c => c.querySelector('.kpi-card__label')?.textContent === label)!
    expect(card('Sales').textContent).not.toMatch(/7000|9000|7500|16500/)
    expect(card('Sales').querySelector('.kpi-card__status')?.textContent).toMatch(/^3 orders/)
    expect(card('Orders to fulfil').querySelector('.kpi-card__value')?.textContent).toBe('1')
    const list = screen.getByRole('list', { name: 'Needs attention' })
    expect(within(list).getByText(/1 order is waiting for you to fulfil/, { selector: '.attn__title' })).toBeTruthy()
    const byListing = [...document.querySelectorAll('figure.ui-chart')].find(f => f.querySelector('table caption')?.textContent?.startsWith('Sales by listing'))!
    expect(byListing.textContent).not.toMatch(/7000|9000/)
    expect(screen.queryByText('ORD-6')).toBeNull()
    expect(screen.queryByText('ORD-7')).toBeNull()
  })

  it('reads the commission tier against real trailing volume, and says what it left out', async () => {
    seed()
    ;(data.rec as Record<string, unknown>).plan = {
      id: 'CP-IOT', name: 'IoT Standard', category_id: 'iot', model: 'Tiered', base_rate: 12,
      tiers: [{ from: 0, rate: 12 }, { from: 400, rate: 10 }], fees: 'none', payment_fee_pct: 0, payment_fee_flat: 0,
      cycle: 'Monthly', hold: '14 days', sort_order: 1,
    }
    render(<PartnerDashboard partnerId="PTR-1004" onNavigate={vi.fn()} />)
    await screen.findByRole('group', { name: 'Seller summary' })
    /* USD 300 + USD 200 on paid orders in twelve months = 500: the 10% tier. INR has no rate loaded. */
    expect(screen.getByText('10% — $100.00')).toBeTruthy()
    expect(screen.getByText(/trailing twelve-month gross on paid orders: USD 500/)).toBeTruthy()
    expect(screen.getByText(/excludes sales in INR/)).toBeTruthy()
  })

  it('says there is no commission plan rather than quoting a demo plan', async () => {
    seed()
    render(<PartnerDashboard partnerId="PTR-1004" onNavigate={vi.fn()} />)
    await screen.findByRole('group', { name: 'Seller summary' })
    expect(screen.getAllByText(/No commission plan on file/).length).toBeGreaterThan(0)
    expect(screen.queryByText(/IoT Marketplace Standard/)).toBeNull()
  })

  it('says when the orders did not load', async () => {
    seed()
    data.book = { orders: [], lines: [], mine: new Set(), parts: [], loadError: 'Your orders did not load (timeout).' }
    render(<PartnerDashboard partnerId="PTR-1004" onNavigate={vi.fn()} />)
    expect(await screen.findByText('Some of your record did not load')).toBeTruthy()
    expect(screen.getByText(/Your orders did not load \(timeout\)/)).toBeTruthy()
    const row = screen.getByRole('group', { name: 'Seller summary' })
    const card = (label: string) => [...row.querySelectorAll('.kpi-card')].find(c => c.querySelector('.kpi-card__label')?.textContent === label)!
    expect(card('Sales').querySelector('.kpi-card__value')?.textContent).toBe("Couldn't load")
    expect(card('Orders to fulfil').querySelector('.kpi-card__value')?.textContent).toBe("Couldn't load")
    expect(card('Orders to fulfil').textContent).not.toMatch(/Nothing failed/)
  })
})
