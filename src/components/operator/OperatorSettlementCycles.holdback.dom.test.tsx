/* Operator › Settlement cycles (20261219200000): the period still accruing
   shows the holdback kept back until the next close, a payment under the
   minimum (converted to the payout currency) carried to next period, and a
   holdback carried in from the last period added. The repo is mocked. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, within } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({
    fmtIn: (n: number, c: string) => `${c} ${Number(n).toFixed(2)}`,
    book: {
      currencies: [{ code: 'USD', is_reporting: true, minor_units: 2 }],
      rates: [{ base: 'USD', quote: 'KES', rate: 129, as_of: '2026-12-01', pegged: false }],
    },
  }),
}))
const data = vi.hoisted(() => ({ book: null as unknown }))
vi.mock('../../lib/settlementCycleRepo', () => ({
  loadCycleBook: async () => data.book,
  saveTerms: vi.fn(), runSettlements: vi.fn(), loadWithholdingPositions: vi.fn(),
}))

import { SettlementCycles } from './OperatorSettlementCycles'

afterEach(cleanup)

const terms = (over: Record<string, unknown>) => ({
  partner_id: 'PTR-1', frequency: 'monthly', align: 'calendar', starts_on: '2026-01-01',
  closes_on_day: 0, pay_within_days: 30, hold_days: 14, hold_reason: 'Returns window',
  minimum_payout: 0, payout_currency: 'USD', agreed_on: '2026-01-01', agreed_by: 'x', contract_ref: null,
  ...over,
})
const accruing = (over: Record<string, unknown>) => ({
  partner_id: 'PTR-1', partner_name: 'Nimbus', frequency: 'monthly',
  period_start: '2026-12-01', period_end: '2026-12-31', closed_on: '2026-12-31', due_on: '2027-01-30',
  hold_days: 14, hold_reason: 'Returns window', minimum_payout: 0, payout_currency: 'USD',
  gross: 1000, commission: 100, fees: 0, refunds: 0, net: 900, lines: 3, held_back: 200, carried_in: 0,
  market: 'IN', tax_residence: 'IN', treaty_on_file: false, reserve_pct: 0, reserve_matured: 0, reserve_held: 0,
  ...over,
})

describe('SettlementCycles, accruing with the holdback and the minimum enforced', () => {
  it('keeps the holdback back until the next close and adds the one carried in', async () => {
    data.book = { terms: [terms({})], due: [], accruing: [accruing({ carried_in: 50 })], runs: [] }
    render(<SettlementCycles />)
    const row = (await screen.findByText('Nimbus')).closest('tr')!
    expect(within(row).getByText('Held back until 2027-01-31')).toBeTruthy()
    // 900 + 50 carried in − 200 held back.
    expect(within(row).getByText('USD 750.00')).toBeTruthy()
  })

  it('carries a payment under the minimum, compared in the payout currency', async () => {
    data.book = {
      terms: [terms({ hold_days: 0, minimum_payout: 250, payout_currency: 'KES' })], due: [],
      accruing: [accruing({ hold_days: 0, held_back: 0, net: 1.5, minimum_payout: 250, payout_currency: 'KES' })],
      runs: [],
    }
    render(<SettlementCycles />)
    const row = (await screen.findByText('Nimbus')).closest('tr')!
    expect(within(row).getByText(/Below the minimum payout, carried to next period/)).toBeTruthy()
  })

  it('pays a sum that clears the minimum once converted', async () => {
    data.book = {
      terms: [terms({ hold_days: 0, minimum_payout: 250, payout_currency: 'KES' })], due: [],
      accruing: [accruing({ hold_days: 0, held_back: 0, net: 90, minimum_payout: 250, payout_currency: 'KES' })],
      runs: [],
    }
    render(<SettlementCycles />)
    const row = (await screen.findByText('Nimbus')).closest('tr')!
    expect(within(row).queryByText(/Below the minimum payout/)).toBeNull()
    // Net so far and payable are both 90.00: nothing held, nothing kept.
    expect(within(row).getAllByText('USD 90.00')).toHaveLength(2)
  })
})
