/* Seller › Settlement (20261219200000): the current statement and the card
   for the running period say what was held back and until when, what was
   kept under the minimum (that amount only), and what came in from last
   period, as carried in (held back or under the minimum). The repos are
   mocked. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({
    fmtIn: (n: number, c: string) => `${c} ${Number(n).toFixed(2)}`,
    book: { currencies: [{ code: 'USD', is_reporting: true, minor_units: 2 }], rates: [], markets: [] },
  }),
}))
const data = vi.hoisted(() => ({ snap: null as unknown, accrual: null as unknown, terms: null as unknown }))
vi.mock('../../lib/ledgerRepo', () => ({ loadSellerStatements: async () => data.snap }))
vi.mock('../../lib/partnerRepo', () => ({
  loadSellerRecord: async () => ({ partner: { id: 'PTR-1001', name: 'Kestrel', market: 'AE' }, plan: null }),
}))
vi.mock('../../lib/documentRepo', () => ({
  loadDocumentSetup: async () => ({ issuer: null, template: null, ids: [], sections: [] }),
}))
vi.mock('../../lib/settlementCycleRepo', () => ({
  loadMyTerms: async () => data.terms,
  loadMyAccrual: async () => data.accrual,
  loadMyWithholding: async () => ({ rules: [], certificates: [] }),
}))
vi.mock('../../lib/wholesaleRepo', () => ({ accruing: async () => null }))
vi.mock('../../lib/creditNotesRepo', () => ({
  loadMyNotes: async () => ({ notes: [], reasons: [], policy: null }), disputeNote: vi.fn(),
}))

import { PartnerSettlement } from './PartnerSettlement'

afterEach(cleanup)

const TERMS = {
  partner_id: 'PTR-1001', frequency: 'monthly', align: 'calendar', starts_on: '2026-01-01',
  closes_on_day: 0, pay_within_days: 30, hold_days: 14, hold_reason: 'Returns window',
  minimum_payout: 0, payout_currency: 'USD', agreed_on: '2026-01-01', agreed_by: 'x', contract_ref: null,
}
const LINE = {
  id: 'SL-1', statement_id: 'ss-1001-202701', partner_id: 'PTR-1001', order_ref: 'ORD-1',
  product_id: 'p1', product_name: 'Kestrel K7', category_id: 'devices', quantity: 1,
  gross: 1000, tax: 0, commission_rate: 10, commission: 100, fees: 0, refunds: 0, net: 900,
  occurred_on: '2027-01-29', sort_order: 1,
}
const statement = (over: Record<string, unknown>) => ({
  id: 'ss-1001-202701', partner_id: 'PTR-1001', partner_name: 'Kestrel', period: 'Jan 2027',
  gross: 1000, commission: 100, commission_rate: 10, fees: 0, withholding: 0, refunds: 0, net: 900,
  adjustments: 0, status: 'pending', order_count: 1, currency: 'USD', payout_currency: 'USD',
  payout_net: 0, fx_rate: 1, fx_as_of: '2027-01-31', closed_on: '2027-01-31', period_end: '2027-01-31',
  reserve_withheld: 0, reserve_released: 0, ...over,
})
const accrual = (over: Record<string, unknown>) => ({
  partner_id: 'PTR-1001', partner_name: 'Kestrel', frequency: 'monthly',
  period_start: '2027-02-01', period_end: '2027-02-28', closed_on: '2027-02-28', due_on: '2027-03-30',
  hold_days: 14, hold_reason: 'Returns window', minimum_payout: 0, payout_currency: 'USD',
  gross: 1000, commission: 100, fees: 0, refunds: 0, net: 900, lines: 3, held_back: 200, carried_in: 0,
  market: 'AE', tax_residence: 'AE', treaty_on_file: false, reserve_pct: 0, reserve_matured: 0, reserve_held: 0,
  ...over,
})
const rowValue = (label: string | RegExp) => {
  const el = screen.getAllByText(label)[0]
  return el.parentElement!.lastElementChild!.textContent
}

describe('PartnerSettlement, the holdback and the minimum', () => {
  it('shows the statement’s holdback, until when, and the carry it paid', async () => {
    data.terms = TERMS
    data.accrual = null
    data.snap = {
      statements: [statement({ carry_paid: false, carried_in: 50, held_back: 200, carried_out: 200, payout_net: 750 })],
      lines: [LINE],
    }
    render(<PartnerSettlement partnerId="PTR-1001" />)
    expect(await screen.findByText('Held back until 2027-02-28')).toBeTruthy()
    expect(rowValue('Held back until 2027-02-28')).toBe('less USD 200.00')
    expect(rowValue('Carried in from last period (held back or under the minimum), paid with this statement'))
      .toBe('plus USD 50.00')
    expect(screen.queryByText('Below the minimum payout, carried to next period')).toBeNull()
  })

  it('says a carry is carried again when the statement is itself under the minimum', async () => {
    data.terms = TERMS
    data.accrual = null
    data.snap = {
      statements: [statement({ carry_paid: false, carried_in: 50, held_back: 200, carried_out: 950, payout_net: 0 })],
      lines: [LINE],
    }
    render(<PartnerSettlement partnerId="PTR-1001" />)
    expect(await screen.findByText(/carried again/)).toBeTruthy()
    expect(screen.queryByText(/paid with this statement/)).toBeNull()
    expect(rowValue('Below the minimum payout, carried to next period')).toBe('less USD 750.00')
  })

  it('on the running period shows the capped hold and only what the minimum keeps', async () => {
    data.terms = { ...TERMS, minimum_payout: 1000 }
    data.snap = { statements: [], lines: [] }
    // 900 earned, 200 held: 700 left, under the 1,000 minimum.
    data.accrual = accrual({ minimum_payout: 1000, carried_in: 50 })
    render(<PartnerSettlement partnerId="PTR-1001" />)
    expect(await screen.findByText('Held back until 2027-03-31')).toBeTruthy()
    expect(rowValue('Held back until 2027-03-31')).toBe('− USD 200.00')
    expect(rowValue(/^Carried in from last period .*carried again$/)).toBe('+ USD 50.00')
    // 900 + 50 − 200 = 750 kept under the minimum; the holdback is not in it.
    expect(rowValue('Below the minimum payout, carried to next period')).toBe('USD 750.00')
  })

  it('caps the running period’s hold at what the period has', async () => {
    data.terms = TERMS
    data.snap = { statements: [], lines: [] }
    data.accrual = accrual({ net: 100, held_back: 300 })
    render(<PartnerSettlement partnerId="PTR-1001" />)
    expect(await screen.findByText('Held back until 2027-03-31')).toBeTruthy()
    expect(rowValue('Held back until 2027-03-31')).toBe('− USD 100.00')
    expect(rowValue('Payable if it closed today')).toBe('USD 0.00')
  })
})
