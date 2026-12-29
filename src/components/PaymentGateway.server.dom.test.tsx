/* Spec 38 part 2 (SEC-01, SEC-13): the payment page never decides a payment.
   Sandbox mode shows SandboxCardForm under its banner and asks the sandbox;
   live mode shows the provider's hosted container and no card input of ours;
   either way the page shows only the server's outcome. */
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

const rpc = vi.hoisted(() => vi.fn())
vi.mock('../lib/supabase', () => ({ supabase: { rpc } }))

import { PaymentGateway } from './PaymentGateway'
import { SANDBOX_BANNER } from './payments/SandboxCardForm'
import { oneTimeCode, settledAs } from '../lib/gateway'
import type { PaymentAttempt, PaymentMethod } from '../lib/gateway'
import type { CardEntry } from '../lib/payments/cardEntry'
import { chooseOption } from './ui/Dropdown.testing'

const card: PaymentMethod = {
  id: 'card', label: 'Card', kind: 'card', blurb: '', redirects: true, asks_for: 'card details', typical: '', sort_order: 1,
}
const netbanking: PaymentMethod = { ...card, id: 'netbanking', label: 'Net banking', kind: 'netbanking', asks_for: 'your bank' }
const attempt: PaymentAttempt = {
  id: 'PA-000123', reference: 'PAY-TEST-1', purpose: 'order', wallet_id: null,
  order_ref: 'ORD-1', amount: 1200, currency: 'INR', method_id: 'card', market_code: 'IN',
  provider: 'Razorpay', instrument: null, state: 'initiated', failure_reason: null, gateway_ref: null,
  started_at: '2026-11-13T00:00:00Z', decided_at: null, ledger_id: null,
}
const money = (n: number) => `₹${n}`

function deferred<T>() {
  let resolve!: (v: T) => void
  const promise = new Promise<T>(r => { resolve = r })
  return { promise, resolve }
}

const field = (k: string) => document.querySelector(`[data-sandbox-field="${k}"]`) as HTMLInputElement | null

async function payByCard(user: ReturnType<typeof userEvent.setup>) {
  await user.type(field('number')!, '4111 1111 1111 1111')
  await user.type(field('expiry')!, '12/30')
  await user.type(field('cvv')!, '123')
  await user.type(field('name')!, 'Test Shopper')
  await user.click(screen.getByRole('button', { name: 'Continue' }))
  await user.type(field('otp')!, oneTimeCode(attempt.reference))
  await user.click(screen.getByRole('button', { name: 'Confirm payment' }))
}

beforeEach(() => { rpc.mockReset() })
afterEach(cleanup)

describe('PaymentGateway in sandbox mode', () => {
  it('shows SandboxCardForm inside the sandbox banner, and no hosted container', () => {
    render(<PaymentGateway attempt={attempt} method={card} savedLabel={null} merchant="Aventa" money={money}
      onSettled={vi.fn()} mode="sandbox" waitForOutcome={vi.fn()} />)
    expect(screen.getByText(SANDBOX_BANNER)).toBeTruthy()
    expect(SANDBOX_BANNER).toBe('Sandbox: this is not a real card form. Do not type a real card number.')
    expect(field('number')).not.toBeNull()
    expect(field('number')!.getAttribute('autocomplete')).toBe('off')
    expect(field('number')!.getAttribute('name')).toBeNull()
    expect(screen.queryByTestId('hosted-fields')).toBeNull()
  })

  it('asks the sandbox, never sends what was typed, and shows success only once the server says so', async () => {
    rpc.mockResolvedValue({ data: { state: 'succeeded' }, error: null })
    const server = deferred<PaymentAttempt | null>()
    const waitForOutcome = vi.fn().mockReturnValue(server.promise)
    const onSettled = vi.fn().mockResolvedValue(undefined)
    const user = userEvent.setup()
    render(<PaymentGateway attempt={attempt} method={card} savedLabel={null} merchant="Aventa" money={money}
      onSettled={onSettled} mode="sandbox" waitForOutcome={waitForOutcome} />)
    await payByCard(user)

    await waitFor(() => expect(waitForOutcome).toHaveBeenCalledWith('PA-000123'))
    expect(rpc).toHaveBeenCalledWith('payment_sandbox_simulate', { p_attempt: 'PA-000123', p_outcome: 'succeeded', p_tenure: null })
    /* Nothing typed went anywhere: no call carries the card number, expiry or CVV. */
    const sent = JSON.stringify(rpc.mock.calls)
    expect(sent).not.toMatch(/4111|12\/30|"123"|Test Shopper/)
    /* The sandbox answered "succeeded", but the page waits for the attempt. */
    expect(onSettled).not.toHaveBeenCalled()
    expect(screen.getByText('Waiting for the provider')).toBeTruthy()

    server.resolve({ ...attempt, state: 'succeeded', instrument: 'card ending 4242', decided_at: '2026-11-13T00:01:00Z' })
    await waitFor(() => expect(onSettled).toHaveBeenCalledTimes(1))
    expect((onSettled.mock.calls[0][0] as PaymentAttempt).state).toBe('succeeded')
    expect((onSettled.mock.calls[0][0] as PaymentAttempt).instrument).toBe('card ending 4242')
  })

  it('reports what the server decided, even when it refused a success', async () => {
    const WHY = 'A bundle was not bought whole, so nothing was charged.'
    rpc.mockResolvedValue({ data: { state: 'failed' }, error: null })
    const onSettled = vi.fn().mockResolvedValue(undefined)
    const user = userEvent.setup()
    render(<PaymentGateway attempt={attempt} method={card} savedLabel={null} merchant="Aventa" money={money}
      onSettled={onSettled} mode="sandbox"
      waitForOutcome={vi.fn().mockResolvedValue({ ...attempt, state: 'failed', failure_reason: WHY })} />)
    await payByCard(user)
    await waitFor(() => expect(onSettled).toHaveBeenCalledTimes(1))
    expect((onSettled.mock.calls[0][0] as PaymentAttempt).state).toBe('failed')
    expect((onSettled.mock.calls[0][0] as PaymentAttempt).failure_reason).toBe(WHY)
  })

  it('never shows an outcome the server has not given: still initiated is "No answer yet"', async () => {
    rpc.mockResolvedValue({ data: { state: 'succeeded' }, error: null })
    const onSettled = vi.fn().mockResolvedValue(undefined)
    const user = userEvent.setup()
    render(<PaymentGateway attempt={attempt} method={card} savedLabel={null} merchant="Aventa" money={money}
      onSettled={onSettled} mode="sandbox" waitForOutcome={vi.fn().mockResolvedValue({ ...attempt })} />)
    await payByCard(user)
    expect(await screen.findByText('No answer yet')).toBeTruthy()
    expect(onSettled).not.toHaveBeenCalled()
  })

  it('cancels through the wrapper, which is the only outcome the browser may send', async () => {
    rpc.mockResolvedValue({ data: { state: 'cancelled', already: false }, error: null })
    const onSettled = vi.fn().mockResolvedValue(undefined)
    const user = userEvent.setup()
    render(<PaymentGateway attempt={attempt} method={card} savedLabel={null} merchant="Aventa" money={money}
      onSettled={onSettled} mode="sandbox" waitForOutcome={vi.fn()} />)
    await user.click(screen.getByRole('button', { name: 'Cancel and go back' }))
    await waitFor(() => expect(onSettled).toHaveBeenCalledTimes(1))
    expect(rpc).toHaveBeenCalledWith('settle_payment_attempt', { p_attempt: 'PA-000123', p_outcome: 'cancelled' })
    for (const [fn, args] of rpc.mock.calls) {
      if (fn === 'settle_payment_attempt') expect((args as { p_outcome: string }).p_outcome).toBe('cancelled')
    }
  })

  it('has no customer ID or password field for net banking, only the redirect', async () => {
    const user = userEvent.setup()
    render(<PaymentGateway attempt={attempt} method={netbanking} savedLabel={null} merchant="Aventa" money={money}
      onSettled={vi.fn()} mode="sandbox" waitForOutcome={vi.fn()} />)
    expect(document.querySelector('input[type="password"]')).toBeNull()
    chooseOption(screen.getByRole('combobox'), 'HDFC Bank')
    await user.click(screen.getByRole('button', { name: 'Continue' }))
    expect(screen.getByText(/You would now be redirected to your bank/)).toBeTruthy()
    expect(document.querySelector('input[type="password"]')).toBeNull()
    expect(document.querySelectorAll('input').length).toBe(0)
    expect(screen.queryByLabelText(/customer id|password/i)).toBeNull()
  })
})

describe('PaymentGateway in live mode', () => {
  const entry = (): CardEntry & { mount: ReturnType<typeof vi.fn> } => ({
    mount: vi.fn((_el, o: { onReady: () => void }) => o.onReady()),
    confirm: vi.fn().mockResolvedValue({ status: 'submitted' }),
    unmount: vi.fn(),
  })

  it('shows the hosted container, no banner, and no number or cvv input of its own', () => {
    const e = entry()
    render(<PaymentGateway attempt={attempt} method={card} savedLabel={null} merchant="Aventa" money={money}
      onSettled={vi.fn()} mode="live" waitForOutcome={vi.fn()} entry={e} />)
    expect(screen.getByTestId('hosted-fields')).toBeTruthy()
    expect(e.mount).toHaveBeenCalledTimes(1)
    expect(screen.queryByText(SANDBOX_BANNER)).toBeNull()
    expect(document.querySelector('input[name="number"], input[name="cvv"], [data-sandbox-field]')).toBeNull()
    expect(document.querySelectorAll('input').length).toBe(0)
  })

  it('confirms through the provider and waits for the server, never asking the sandbox', async () => {
    const e = entry()
    const server = deferred<PaymentAttempt | null>()
    const onSettled = vi.fn().mockResolvedValue(undefined)
    const user = userEvent.setup()
    render(<PaymentGateway attempt={attempt} method={card} savedLabel={null} merchant="Aventa" money={money}
      onSettled={onSettled} mode="live" waitForOutcome={vi.fn().mockReturnValue(server.promise)} entry={e} />)
    await user.click(screen.getByRole('button', { name: 'Pay ₹1200' }))
    await waitFor(() => expect(e.confirm).toHaveBeenCalledTimes(1))
    expect(onSettled).not.toHaveBeenCalled()
    expect(rpc).not.toHaveBeenCalled()
    server.resolve({ ...attempt, state: 'succeeded' })
    await waitFor(() => expect(onSettled).toHaveBeenCalledTimes(1))
  })

  it('says no provider is connected when there is no adapter', () => {
    render(<PaymentGateway attempt={attempt} method={card} savedLabel={null} merchant="Aventa" money={money}
      onSettled={vi.fn()} mode="live" waitForOutcome={vi.fn()} />)
    expect(screen.getByText(/No payment provider is connected yet/)).toBeTruthy()
    expect((screen.getByRole('button', { name: 'Pay ₹1200' }) as HTMLButtonElement).disabled).toBe(true)
  })
})

describe('settledAs', () => {
  const WHY = 'A bundle was not bought whole, so nothing was charged.'
  it("takes the database's state over the one asked for", () => {
    expect(settledAs('succeeded', { state: 'failed', note: WHY, failure: WHY })).toEqual({ state: 'failed', failure_reason: WHY })
    expect(settledAs('succeeded', { state: 'succeeded' })).toEqual({ state: 'succeeded', failure_reason: null })
  })
  it('falls back to what was asked when the answer has no state', () => {
    expect(settledAs('cancelled', {})).toEqual({ state: 'cancelled', failure_reason: null })
  })
})
