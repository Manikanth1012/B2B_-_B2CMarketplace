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

  it('lists a late-captured wallet top-up and invoice payment too, saying what each paid for (spec 38 part 3, N1)', async () => {
    due.rows = [
      { id: 'PA-2', reference: 'PAY-0002', amount: 50, currency: 'INR', provider: 'Razorpay', gateway_ref: null,
        instrument: null, purpose: 'wallet_topup', decided_at: '2026-12-30T10:00:00Z',
        reason: 'The provider reported the payment succeeded after it was cancelled (late capture). Refund it at the provider.' },
      { id: 'PA-3', reference: 'PAY-0003', amount: 900, currency: 'INR', provider: 'Razorpay', gateway_ref: null,
        instrument: null, purpose: 'invoice', decided_at: '2026-12-30T11:00:00Z',
        reason: 'Invoice INV-1 was already paid on 30 Dec 2026. This payment was not applied; refund it at the provider.' },
    ]
    render(<RefundsDue />)
    expect(await screen.findByText('Refund at the provider (2)')).toBeTruthy()
    const topup = screen.getByText('PAY-0002', { selector: 'div.c-mono' }).closest('tr')!
    expect(within(topup).getByText('Wallet top-up')).toBeTruthy()
    expect(within(topup).getByText(/late capture/)).toBeTruthy()
    const inv = screen.getByText('PAY-0003', { selector: 'div.c-mono' }).closest('tr')!
    expect(within(inv).getByText('Invoice')).toBeTruthy()
  })

  it('shows nothing when no payment is owed back', async () => {
    due.rows = []
    const { container } = render(<RefundsDue />)
    await new Promise(r => setTimeout(r, 0))
    expect(container.textContent).toBe('')
  })
})
