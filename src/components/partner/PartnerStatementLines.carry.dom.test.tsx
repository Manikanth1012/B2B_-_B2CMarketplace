/* Seller › Statement lines (20261219200000): a statement raised after the
   cut-over says what it held back, what it kept under the minimum and what it
   paid from the period before; one raised before says none of it, because its
   holdback went out with it. The repo is mocked. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
const data = vi.hoisted(() => ({ snap: null as unknown }))
vi.mock('../../lib/ledgerRepo', () => ({ loadSellerStatements: async () => data.snap }))

import { PartnerStatementLines } from './PartnerStatementLines'

afterEach(() => { cleanup() })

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
  reserve_withheld: 0, reserve_released: 0,
  ...over,
})

describe('PartnerStatementLines, the holdback and the minimum', () => {
  it('names the holdback kept back and the one paid from last period', async () => {
    data.snap = {
      statements: [statement({ carry_paid: false, carried_in: 50, held_back: 200, carried_out: 200, payout_net: 750 })],
      lines: [LINE],
    }
    render(<PartnerStatementLines partnerId="PTR-1001" />)
    expect(await screen.findByText(/reconciles\./)).toBeTruthy()
    const text = document.body.textContent ?? ''
    expect(text).toMatch(/plus \$50\.00 carried in from last period \(held back or under the minimum\)/)
    expect(text).toMatch(/less \$200\.00 held back until the next statement/)
    expect(text).toMatch(/\$750\.00 payable to you/)
    expect(text).not.toMatch(/below the minimum payout/)
  })

  it('says a payment under the minimum is carried to next period', async () => {
    data.snap = {
      statements: [statement({ carry_paid: false, carried_in: 0, held_back: 200, carried_out: 900, payout_net: 0 })],
      lines: [LINE],
    }
    render(<PartnerStatementLines partnerId="PTR-1001" />)
    expect(await screen.findByText(/reconciles\./)).toBeTruthy()
    const text = document.body.textContent ?? ''
    expect(text).toMatch(/less \$200\.00 held back until the next statement/)
    expect(text).toMatch(/less \$700\.00 below the minimum payout, carried to next period/)
    expect(text).toMatch(/\$0\.00 payable to you/)
  })

  it('says nothing was held on a statement raised before the cut-over', async () => {
    data.snap = {
      statements: [statement({ carry_paid: true, carried_in: 50, held_back: 200, carried_out: 200, payout_net: 900 })],
      lines: [LINE],
    }
    render(<PartnerStatementLines partnerId="PTR-1001" />)
    expect(await screen.findByText(/reconciles\./)).toBeTruthy()
    const text = document.body.textContent ?? ''
    expect(text).not.toMatch(/held back/)
    expect(text).toMatch(/\$900\.00 payable to you/)
  })
})
