/* A payment the provider took whose orders did not come to what was charged
   is failed and marked for a refund at the provider (20261128100000); the
   operator's Orders screen lists it until somebody refunds it. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, within } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({ fmtIn: (n: number, c: string) => `${c} ${n.toFixed(2)}`, book: { currencies: [], rates: [] } }),
}))
const due = vi.hoisted(() => ({ rows: [] as unknown[] }))
vi.mock('../../lib/refundDueRepo', () => ({ loadRefundsDue: async () => ({ rows: due.rows, error: null }), markProviderRefundDone: vi.fn() }))
vi.mock('../../lib/riskRepo', () => ({ orderScores: async () => new Map() }))

import { RefundsDue } from './OperatorOrders'

afterEach(cleanup)

describe('payments to refund at the provider', () => {
  it('lists each with its reference, amount, the provider\u2019s reference and why', async () => {
    due.rows = [{
      id: 'PA-1', reference: 'PAY-0001', amount: 10, currency: 'INR', provider: 'Razorpay',
      gateway_ref: 'GW-77', instrument: 'card 4242',
      reason: "Paid amount 10.00 INR differs from the orders' total 25.00 INR. Nothing was placed; the payment is to be refunded at the provider.",
      decided_at: '2026-11-28T10:00:00Z',
    }]
    render(<RefundsDue />)
    expect(await screen.findByText('Refund at the provider (1)')).toBeTruthy()
    const row = screen.getByText('PAY-0001', { selector: 'div.c-mono' }).closest('tr')!
    expect(within(row).getByText('INR 10.00')).toBeTruthy()
    expect(within(row).getByText('GW-77')).toBeTruthy()
    expect(within(row).getByText(/differs from the orders' total 25.00 INR/)).toBeTruthy()
    expect(within(row).getByText('Refund due')).toBeTruthy()
  })

  it('shows nothing when no payment is owed back', async () => {
    due.rows = []
    const { container } = render(<RefundsDue />)
    await new Promise(r => setTimeout(r, 0))
    expect(container.textContent).toBe('')
  })
})
