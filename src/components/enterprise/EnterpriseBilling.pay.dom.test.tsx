/* Business › Billing › Pay (spec 38 part 3, SEC-08): the buyer picks a way to
   pay the invoice's market offers; the server starts the payment at the
   invoice's open amount and the payment page decides it. The screen never
   sets `paid`; financed, on-account and wallet methods are not offered. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({ fmtIn: (n: number, c: string) => `${c} ${Number(n).toFixed(2)}`, book: { rates: [], markets: [] } }),
}))
vi.mock('./money', () => ({ useAccountMoney: () => ({ money: (n: number) => Number(n).toFixed(2), money0: (n: number) => String(Math.round(n)) }) }))

const calls = vi.hoisted(() => ({ start: vi.fn() }))
vi.mock('../../lib/enterpriseRepo', () => ({
  loadAccount: async () => null, startInvoicePayment: calls.start, disputeInvoice: async () => ({ ok: true }), invoiceCsv: () => '',
}))
const method = (id: string, kind: string, extra: Record<string, unknown> = {}) =>
  ({ id, label: id, kind, blurb: `${id} blurb`, redirects: true, asks_for: '', typical: 'a minute', sort_order: 1, ...extra })
vi.mock('../../lib/gatewayRepo', () => ({
  loadPaymentCatalogue: async () => ({
    methods: [method('card', 'card'), method('emi', 'emi', { financed: true }), method('on_account', 'account'),
      method('aventa_wallet', 'stored_value'), method('upi', 'upi')],
    links: ['card', 'emi', 'on_account', 'aventa_wallet', 'upi'].map((m, i) => ({ method_id: m, market_code: 'IN', provider: 'Razorpay', sort_order: i })),
  }),
}))
vi.mock('../PaymentGateway', () => ({
  PaymentGateway: ({ attempt }: { attempt: { reference: string } }) => <div>Payment page for {attempt.reference}</div>,
}))

import { PayModal } from './EnterpriseBilling'
import type { Invoice } from '../../lib/enterprise'

afterEach(() => { cleanup(); calls.start.mockReset() })

const INV = {
  id: 'INV-1', account_id: 'ENT-2007', market: 'IN', period: 'Dec 2026', kind: 'oneoff', issued: '2026-12-01',
  due: '2026-12-31', recurring: 0, oneoff: 100, tax_rate: 18, tax: 18, total: 118, status: 'open',
  paid_on: null, po_ref: null, note: null, currency: 'INR',
} as unknown as Invoice

describe('paying a business invoice', () => {
  it('offers only methods that are not credit, on account or the shopper wallet', async () => {
    render(<PayModal invoice={INV} onClose={() => {}} onDone={async () => {}} />)
    expect(await screen.findByText('card')).toBeTruthy()
    expect(screen.getByText('upi')).toBeTruthy()
    expect(screen.queryByText('emi')).toBeNull()
    expect(screen.queryByText('on_account')).toBeNull()
    expect(screen.queryByText('aventa_wallet')).toBeNull()
    /* Nothing to press until a way to pay is chosen. */
    expect((screen.getByRole('button', { name: 'Pay 118.00' }) as HTMLButtonElement).disabled).toBe(true)
  })

  it('starts the payment on the server and opens the payment page, never marking it paid itself', async () => {
    calls.start.mockResolvedValue({ ok: true, value: { id: 'PA-1', reference: 'PAY-1', amount: 118, currency: 'INR', state: 'initiated' } })
    render(<PayModal invoice={INV} onClose={() => {}} onDone={async () => {}} />)
    fireEvent.click(await screen.findByText('card'))
    fireEvent.click(screen.getByRole('button', { name: 'Pay 118.00' }))
    expect(await screen.findByText('Payment page for PAY-1')).toBeTruthy()
    expect(calls.start).toHaveBeenCalledWith(INV, 'card')
  })

  it('shows the server refusal and stays on the form', async () => {
    calls.start.mockResolvedValue({ ok: false, reason: 'A payment for invoice INV-1 is already under way.' })
    render(<PayModal invoice={INV} onClose={() => {}} onDone={async () => {}} />)
    fireEvent.click(await screen.findByText('card'))
    fireEvent.click(screen.getByRole('button', { name: 'Pay 118.00' }))
    await new Promise(r => setTimeout(r, 0))
    expect(screen.queryByText(/Payment page for/)).toBeNull()
    expect(screen.getByRole('button', { name: 'Pay 118.00' })).toBeTruthy()
  })
})
