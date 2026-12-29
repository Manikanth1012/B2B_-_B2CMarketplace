// The browser's side of spec 38 part 2: it asks, waits and may cancel. The
// amount it sends is what the shopper saw; the outcome it shows is the
// server's, polled until the attempt is decided.
import { describe, it, expect, vi, beforeEach } from 'vitest'

const rpc = vi.hoisted(() => vi.fn())
vi.mock('../supabase', () => ({ supabase: { rpc } }))

import { startOrderPayment, startTopUp, simulateSandbox, tokeniseSandboxCard, waitForOutcome, reasonOf } from './paymentsRepo'
import { liveCardEntry, NO_PROVIDER } from './cardEntry'
import { newReference } from '../gatewayRepo'
import type { PaymentAttempt } from '../gateway'

const attempt = (state: PaymentAttempt['state']): PaymentAttempt => ({
  id: 'PA-1', reference: 'PAY-1', wallet_id: null, amount: 10, currency: 'INR', method_id: 'card', market_code: 'IN',
  provider: 'P', instrument: null, state, failure_reason: null, gateway_ref: null, started_at: '', decided_at: null, ledger_id: null,
})

beforeEach(() => rpc.mockReset())

describe('starting a payment', () => {
  it('sends the reference, the method and what the shopper saw, never an amount to charge', async () => {
    rpc.mockResolvedValue({ data: { ...attempt('initiated'), amount: '549.00' }, error: null })
    const r = await startOrderPayment({ reference: 'PAY-261229-AB12', methodId: 'card', expected: 549 })
    expect(rpc).toHaveBeenCalledWith('start_payment', { p_purpose: 'order', p_ref: 'PAY-261229-AB12', p_method: 'card', p_expected_amount: 549 })
    expect(r.ok && r.value.amount).toBe(549)
  })

  it('tops a wallet up by the amount asked, and says why the server refused', async () => {
    rpc.mockResolvedValue({ data: null, error: { message: 'ERROR: P0001: The price changed. Refresh the basket and check the new total.' } })
    const r = await startTopUp({ walletId: 'W-1', methodId: 'upi', amount: 500 })
    expect(rpc).toHaveBeenCalledWith('start_payment', { p_purpose: 'topup', p_ref: 'W-1', p_method: 'upi', p_expected_amount: 500, p_topup_amount: 500 })
    expect(r).toEqual({ ok: false, reason: 'The price changed. Refresh the basket and check the new total.' })
    expect(reasonOf(null)).toBe('Something went wrong.')
  })

  it('asks the sandbox with the outcome alone, and saves a card with no number', async () => {
    rpc.mockResolvedValue({ data: { state: 'failed' }, error: null })
    await simulateSandbox({ attemptId: 'PA-1', outcome: 'failed' })
    expect(rpc).toHaveBeenLastCalledWith('payment_sandbox_simulate', { p_attempt: 'PA-1', p_outcome: 'failed', p_tenure: null })
    rpc.mockResolvedValue({ data: { id: 'PM-1' }, error: null })
    await tokeniseSandboxCard({ brand: 'Visa', last4: '4242', expMonth: 12, expYear: 2030 })
    expect(rpc).toHaveBeenLastCalledWith('payment_sandbox_tokenise', { p_brand: 'Visa', p_last4: '4242', p_exp_month: 12, p_exp_year: 2030 })
  })
})

describe('waiting for the outcome', () => {
  it('polls until the server has decided, and returns what it decided', async () => {
    const load = vi.fn()
      .mockResolvedValueOnce(attempt('initiated'))
      .mockResolvedValueOnce(attempt('initiated'))
      .mockResolvedValueOnce(attempt('succeeded'))
    const sleep = vi.fn().mockResolvedValue(undefined)
    const out = await waitForOutcome('PA-1', { load, sleep, pollMs: 10, timeoutMs: 1000 })
    expect(out?.state).toBe('succeeded')
    expect(load).toHaveBeenCalledTimes(3)
  })

  it('gives up after the timeout with the attempt still open, rather than guessing', async () => {
    const load = vi.fn().mockResolvedValue(attempt('initiated'))
    const out = await waitForOutcome('PA-1', { load, sleep: vi.fn().mockResolvedValue(undefined), pollMs: 10, timeoutMs: 30 })
    expect(out?.state).toBe('initiated')
    expect(load).toHaveBeenCalledTimes(4)
  })
})

describe('the live card entry', () => {
  it('says no provider is connected and never confirms a payment', async () => {
    const onError = vi.fn()
    const e = liveCardEntry(null)
    e.mount({} as HTMLElement, { attempt: null, purpose: 'save_card', onReady: vi.fn(), onError })
    expect(onError).toHaveBeenCalledWith(NO_PROVIDER)
    expect(await e.confirm()).toEqual({ status: 'cancelled' })
  })
})

describe('the checkout reference', () => {
  it('carries twelve random characters after the date (M1)', () => {
    const r = newReference(new Date('2026-12-29T10:00:00Z'))
    expect(r).toMatch(/^PAY-261229-[0-9A-Z]{12}$/)
    expect(newReference(new Date('2026-12-29T10:00:00Z'))).not.toBe(r)
    expect(newReference(new Date('2026-12-29T10:00:00Z'), n => new Uint8Array(n).fill(35))).toBe('PAY-261229-ZZZZZZZZZZZZ')
    /* start_payment's pattern and length. */
    expect(r).toMatch(/^[A-Za-z0-9_-]{3,64}$/)
  })
})
