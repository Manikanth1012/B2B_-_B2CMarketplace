/* The operator marks a refund done at the provider: a note is required, and
   the payment leaves the list once the database has recorded it
   (mark_provider_refund_done, 20261128100000). */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({ fmtIn: (n: number, c: string) => `${c} ${n.toFixed(2)}`, book: { currencies: [], rates: [] } }),
}))
const repo = vi.hoisted(() => ({ mark: vi.fn() }))
vi.mock('../../lib/refundDueRepo', () => ({
  loadRefundsDue: async () => ({ error: null, rows: [{
    id: 'PA-1', reference: 'PAY-0001', amount: 10, currency: 'INR', provider: 'Razorpay',
    gateway_ref: 'GW-77', instrument: null, reason: "Paid amount 10.00 INR differs from the orders' total 25.00 INR.",
    decided_at: '2026-11-28T10:00:00Z',
  }] }),
  markProviderRefundDone: (id: string, note: string) => repo.mark(id, note),
}))
vi.mock('../../lib/riskRepo', () => ({ orderScores: async () => new Map() }))

import { RefundsDue } from './OperatorOrders'

afterEach(() => { cleanup(); repo.mark.mockReset() })

describe('marking a refund done at the provider', () => {
  it('needs a note, then sends it and the row leaves the list', async () => {
    repo.mark.mockResolvedValue({ ok: true })
    const user = userEvent.setup()
    render(<RefundsDue />)
    await user.click(await screen.findByRole('button', { name: /Mark refunded PAY-0001/ }))
    await screen.findByRole('dialog')
    const confirm = () => user.click(screen.getAllByRole('button', { name: 'Mark refunded' }).pop()!)
    await confirm()
    expect((await screen.findByRole('alert')).textContent).toMatch(/A note is needed/)
    expect(repo.mark).not.toHaveBeenCalled()
    await user.type(screen.getByLabelText(/How it was refunded/), 'Refunded on the Razorpay dashboard, ref RF-9')
    await confirm()
    expect(repo.mark).toHaveBeenCalledWith('PA-1', 'Refunded on the Razorpay dashboard, ref RF-9')
    expect(screen.queryByText('PAY-0001')).toBeNull()
  })

  it('shows the database refusal and keeps the row', async () => {
    repo.mark.mockResolvedValue({ ok: false, reason: 'Payment PAY-0001 has no refund due at the provider.' })
    const user = userEvent.setup()
    render(<RefundsDue />)
    await user.click(await screen.findByRole('button', { name: /Mark refunded PAY-0001/ }))
    await user.type(screen.getByLabelText(/How it was refunded/), 'Done')
    await user.click(screen.getAllByRole('button', { name: 'Mark refunded' }).pop()!)
    expect((await screen.findByRole('alert')).textContent).toMatch(/has no refund due/)
    expect(screen.getAllByText('PAY-0001').length).toBeGreaterThan(0)
  })
})
