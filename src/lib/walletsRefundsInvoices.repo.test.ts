/* Spec 38 part 3: the moved call sites. Each write is one RPC with the
   server's arguments only (no balance, amount cap, state or owner from the
   browser), and no table write remains. */
import { afterEach, describe, expect, it, vi } from 'vitest'

const db = vi.hoisted(() => ({
  rpc: vi.fn(),
  from: vi.fn(),
}))
vi.mock('./supabase', () => ({ supabase: { rpc: db.rpc, from: db.from } }))

import { spendFromWallet, payWithWallet, creditWalletFromRewards, cancelWalletReturn, markReturnPaid } from './walletRepo'
import { requestRefund } from './refundRepo'
import { disputeInvoice, startInvoicePayment } from './enterpriseRepo'
import type { Invoice } from './enterprise'

afterEach(() => { db.rpc.mockReset(); db.from.mockReset() })

const ok = (data: unknown) => Promise.resolve({ data, error: null })
const no = (message: string) => Promise.resolve({ data: null, error: { message } })

describe('wallet writes go through the database', () => {
  it('spends with spend_from_wallet and reports the split the server made', async () => {
    db.rpc.mockReturnValue(ok({ from_promo: 2, from_cash: 3, amount: 5, currency: 'INR', already: false }))
    const r = await spendFromWallet({ walletId: 'WAL-1', amount: 5, what: 'A charger', ref: 'ORD-1' })
    expect(db.rpc).toHaveBeenCalledWith('spend_from_wallet', { p_wallet: 'WAL-1', p_amount: 5, p_ref: 'ORD-1', p_purpose: 'A charger' })
    expect(r).toMatchObject({ ok: true, fromPromo: 2, fromCash: 3 })
    expect(db.from).not.toHaveBeenCalled()
  })

  it('passes the server refusal through, in its own words', async () => {
    db.rpc.mockReturnValue(no('ERROR: P0001: Not enough in the wallet.'))
    const r = await spendFromWallet({ walletId: 'WAL-1', amount: 500, what: 'A phone', ref: 'ORD-2' })
    expect(r).toEqual({ ok: false, reason: 'Not enough in the wallet.' })
  })

  it('says the migration is missing rather than failing obscurely', async () => {
    db.rpc.mockReturnValue(no('Could not find the function public.spend_from_wallet in the schema cache'))
    const r = await spendFromWallet({ walletId: 'WAL-1', amount: 5, what: 'A charger', ref: 'ORD-1' })
    expect(r.ok).toBe(false)
    if (!r.ok) expect(r.reason).toMatch(/20261229300000/)
  })

  it('pays a basket from the wallet by attempt only', async () => {
    db.rpc.mockReturnValue(ok({ state: 'succeeded' }))
    const r = await payWithWallet('PA-9')
    expect(db.rpc).toHaveBeenCalledWith('pay_with_wallet', { p_attempt: 'PA-9' })
    expect(r).toMatchObject({ ok: true, state: 'succeeded' })
  })

  it('credits a redemption by its loyalty row, never by a figure from the browser', async () => {
    db.rpc.mockReturnValue(ok({ amount: 12, already: false }))
    const r = await creditWalletFromRewards({ ledgerId: 'LTX-1' })
    expect(db.rpc).toHaveBeenCalledWith('credit_wallet_from_redemption', { p_ledger: 'LTX-1' })
    expect(r).toMatchObject({ ok: true, credit: 12 })
  })

  it('reopens and marks a return paid through their functions', async () => {
    db.rpc.mockReturnValue(ok({ cash_returned: 30.6, currency: 'USD', instrument: 'Visa ending 4419' }))
    expect((await cancelWalletReturn('WAL-1')).ok).toBe(true)
    expect(db.rpc).toHaveBeenLastCalledWith('cancel_wallet_return', { p_wallet: 'WAL-1' })
    const r = await markReturnPaid({ closureId: 'WCL-1' })
    expect(db.rpc).toHaveBeenLastCalledWith('mark_wallet_return_paid', { p_closure: 'WCL-1' })
    expect(r.ok && r.note).toMatch(/30.60 returned to Visa ending 4419/)
    expect(db.from).not.toHaveBeenCalled()
  })

  it('a refused operator hears the capability sentence', async () => {
    db.rpc.mockReturnValue(no('Your role does not allow this (needs billing at full)'))
    expect(await markReturnPaid({ closureId: 'WCL-1' })).toEqual({ ok: false, reason: 'Your role does not allow this (needs billing at full)' })
  })
})

describe('a refund is raised by request_refund', () => {
  const order = {
    line_id: '7d3c2d1e-0000-4000-8000-000000000001', order_ref: 'ORD-1', product_id: 'SKU-1', item: 'Charger',
    category_id: null, partner_id: 'PTR-1', seller: 'Kestrel', first_party: false, customer: 'Priya', amount: 49, currency: 'INR',
  }
  it('names the line and the reason only: the seller, amount, state and decider are the server’s', async () => {
    db.rpc.mockReturnValue(ok({ id: 'RFN-1', state: 'requested', amount: 49, currency: 'INR', seller: 'Kestrel', first_party: false, sla_due: '2027-01-02' }))
    const r = await requestRefund({ order, reason: 'faulty', detail: 'It stopped charging after one day of use', evidence: '' })
    expect(db.rpc).toHaveBeenCalledWith('request_refund', {
      p_order_item: order.line_id, p_reason: 'faulty', p_detail: 'It stopped charging after one day of use',
      p_amount: null, p_evidence: null,
    })
    expect(r).toMatchObject({ ok: true, refund_id: 'RFN-1' })
    if (r.ok) expect(r.note).toMatch(/Kestrel owes you an answer by 2027-01-02/)
    expect(db.from).not.toHaveBeenCalled()
  })

  it('still asks for a sentence before it calls', async () => {
    const r = await requestRefund({ order, reason: 'faulty', detail: 'broken', evidence: '' })
    expect(r.ok).toBe(false)
    expect(db.rpc).not.toHaveBeenCalled()
  })

  it('shows the cap the server enforced', async () => {
    db.rpc.mockReturnValue(no('ERROR: P0001: That is more than is left to refund on this line: ₹20.00 at most.'))
    const r = await requestRefund({ order, reason: 'faulty', detail: 'It stopped charging after one day of use', evidence: '' })
    expect(r).toEqual({ ok: false, reason: 'That was not raised: That is more than is left to refund on this line: ₹20.00 at most.' })
  })
})

describe('a business invoice is paid by a payment and queried by a function', () => {
  const inv = { id: 'INV-1', status: 'open', total: 118, paid_on: null } as unknown as Invoice
  it('starts a payment for the invoice at the amount the buyer saw', async () => {
    db.rpc.mockReturnValue(ok({ id: 'PA-1', amount: '118.00', reference: 'PAY-1' }))
    const r = await startInvoicePayment(inv, 'card')
    expect(db.rpc).toHaveBeenCalledWith('start_payment', { p_purpose: 'invoice', p_ref: 'INV-1', p_method: 'card', p_expected_amount: 118 })
    expect(r.ok && r.value.amount).toBe(118)
  })
  it('refuses a paid invoice before it asks', async () => {
    const r = await startInvoicePayment({ ...inv, status: 'paid', paid_on: '2026-12-01' } as Invoice, 'card')
    expect(r.ok).toBe(false)
    expect(db.rpc).not.toHaveBeenCalled()
  })
  it('queries through dispute_enterprise_invoice', async () => {
    db.rpc.mockReturnValue(ok({ id: 'INV-1', status: 'disputed' }))
    const r = await disputeInvoice(inv, 'The June line bills 250 endpoints')
    expect(db.rpc).toHaveBeenCalledWith('dispute_enterprise_invoice', { p_invoice: 'INV-1', p_note: 'The June line bills 250 endpoints' })
    expect(r.ok).toBe(true)
    expect(db.from).not.toHaveBeenCalled()
  })
})
