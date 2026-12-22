/* Performance, Team and Audit for a second seller (Beacon, PTR-1009): each
   shows that seller's own records and never Nimbus Sensors'. CI has no
   Supabase keys, so the reads are mocked. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({
    fmtIn: (n: number, c: string) => `${c} ${Number(n).toFixed(0)}`,
    book: { currencies: [{ code: 'USD', is_reporting: true }], rates: [] },
  }),
}))
const data = vi.hoisted(() => ({ rec: null as unknown, book: null as unknown, detail: null as unknown, mine: null as unknown }))
vi.mock('../../lib/partnerRepo', () => ({
  loadSellerRecord: async () => data.rec,
  loadPartnerDetail: async () => data.detail,
}))
vi.mock('../../lib/fulfilmentRepo', () => ({ loadSellerOrders: async () => data.book }))
vi.mock('../../lib/partnerDetailsRepo', () => ({
  loadMyDetails: async () => data.mine,
  inviteColleague: vi.fn(), removeColleague: vi.fn(), restoreColleague: vi.fn(),
}))

vi.mock('../KnowledgeBase', () => ({
  KnowledgeBase: ({ feedbackAs }: { feedbackAs?: { actor: string; org: string } }) =>
    <div>{feedbackAs ? `Feedback as ${feedbackAs.actor} of ${feedbackAs.org}` : 'No feedback'}</div>,
}))

import { PartnerPerformance } from './PartnerPerformance'
import { PartnerTeam, PartnerAudit, PartnerKnowledgeBase } from './PartnerMisc'

afterEach(cleanup)

const BEACON = { id: 'PTR-1009', name: 'Beacon Telematics', tier: 'Bronze', joined: 'Mar 2025', rating: 4.2 }
const STAGES = ['Placed', 'Packed', 'In transit', 'Delivered']
const placed = new Date(Date.now() - 5 * 86_400_000).toISOString()

function seed(withTrade: boolean) {
  data.rec = {
    partner: BEACON, plan: null, approvals: [], evidence: [], rules: [], documents: [], matrix: [], statements: [],
    categories: [{ id: 'iot', name: 'IoT Marketplace' }],
    listings: withTrade
      ? [{ id: 'SKU-7009', name: 'Beacon Fleet Tracker', category_id: 'iot', status: 'live', price: 1, stock: 'in', listed: null }]
      : [],
  }
  data.book = withTrade
    ? {
        orders: [{
          id: 'O1', order_ref: 'ORD-1', status: 'placed', buyer_name: 'Harbourpoint', placed_date: placed, created_at: placed,
          seller: null, vertical: 'iot', stage: 1, stages: STAGES, failed: false, failed_reason: null, tracking_ref: null,
          carrier: null, total: 0, currency: 'KES', account_id: null, cost_centre: null, ordered_by: null,
        }],
        lines: [{ order_id: 'O1', product_id: 'SKU-7009', product_name: 'Beacon Fleet Tracker', price: 5000, quantity: 2, fulfil: null }],
        mine: new Set(['SKU-7009']), parts: [],
      }
    : { orders: [], lines: [], mine: new Set(), parts: [] }
  data.detail = {
    partner: BEACON, plan: null, approvals: [], listings: [], evidence: [], rules: [], documents: [], statements: [], matrix: [],
    history: withTrade
      ? [{ id: 'E1', partner_id: 'PTR-1009', from_status: 'onboarding', to_status: 'live', reason: 'Go-live approved', actor: 'Marketplace desk', at: '2025-03-10T09:00:00Z' }]
      : [],
  }
  data.mine = {
    me: {
      id: 'U1', partner_id: 'PTR-1009', name: 'Wanjiru Kamau', email: 'wanjiru@beacon.example', job_title: 'Owner',
      role: 'admin', status: 'active', mfa: true, last_active: null, joined: '2025-03-01', pwd_changed: null,
      sessions: 1, timezone: 'Africa/Nairobi', must_reset: false,
    },
    colleagues: [], contacts: [], bank: null, golive: [], authEmail: 'wanjiru@beacon.example',
  }
}

const noNimbus = () => expect(document.body.textContent ?? '').not.toMatch(/Nimbus|Rajesh|ORD-880/)

describe("a second seller's own screens", () => {
  it('Performance shows Beacon’s listing and sales', async () => {
    seed(true)
    render(<PartnerPerformance partnerId="PTR-1009" />)
    expect((await screen.findAllByText('Beacon Fleet Tracker')).length).toBeGreaterThan(0)
    expect(screen.getByText(/Beacon Telematics's listings sell/)).toBeTruthy()
    expect(screen.getAllByText('KES 10000').length).toBeGreaterThan(0)
    noNimbus()
  })

  it('Performance with no listings or orders is an empty state', async () => {
    seed(false)
    render(<PartnerPerformance partnerId="PTR-1009" />)
    expect(await screen.findByText('Nothing to show yet')).toBeTruthy()
    noNimbus()
  })

  it('Team names the signed-in seller’s company', async () => {
    seed(true)
    render(<PartnerTeam partnerId="PTR-1009" />)
    expect(await screen.findByText(/People at Beacon Telematics/)).toBeTruthy()
    expect(screen.getByText('Wanjiru Kamau')).toBeTruthy()
    noNimbus()
  })

  it('Audit reads the seller’s own account history', async () => {
    seed(true)
    render(<PartnerAudit partnerId="PTR-1009" />)
    expect(await screen.findByText('Go-live approved')).toBeTruthy()
    expect(screen.getByText('onboarding to live')).toBeTruthy()
    noNimbus()
  })

  it('Audit with nothing recorded is an honest empty state, not invented rows', async () => {
    seed(false)
    render(<PartnerAudit partnerId="PTR-1009" />)
    expect(await screen.findByText(/Nothing has been recorded against your account yet/)).toBeTruthy()
    noNimbus()
  })

  it('Knowledge base feedback is raised as the signed-in person at their own company', async () => {
    seed(true)
    render(<PartnerKnowledgeBase partnerId="PTR-1009" />)
    expect(await screen.findByText('Feedback as Wanjiru Kamau of Beacon Telematics')).toBeTruthy()
    noNimbus()
  })
})
