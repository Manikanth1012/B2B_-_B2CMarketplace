import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
const repo = vi.hoisted(() => ({ apply: vi.fn(), acceptOffer: vi.fn(), loadApplication: vi.fn(), loadProvider: vi.fn(async () => null) }))
vi.mock('../../lib/financingRepo', () => repo)
const gw = vi.hoisted(() => ({ settle: vi.fn() }))
vi.mock('../../lib/gatewayRepo', () => gw)

import { FinancingGateway } from './FinancingGateway'
import type { RateCardRow } from '../../lib/financing'
import type { PaymentAttempt } from '../../lib/gateway'
import type { FinancingApplication } from '../../lib/financingRepo'

const term: RateCardRow = {
  id: 'sandbox-IN-12', provider_id: 'sandbox', provider: 'Aventa Sandbox Financier', sandbox: true,
  complaints_url: 'https://fin/complaints', help_phone: null, market: 'IN', currency: 'INR', term_months: 12,
  interest_rate_pct: 15.24, apr_pct: 16, upfront_fee: 199, monthly_fee: 0, funded_by: 'buyer', min_amount: 5000,
  max_amount: 200000, category_ids: ['device'], cooling_off_days: 14, representative_amount: 50000, representative_example: 'x',
}
const attempt = {
  id: 'PA-1', reference: 'PAY-1', purpose: 'order', wallet_id: null, order_ref: 'ORD-1', amount: 50000, currency: 'INR',
  method_id: 'device_plan', market_code: 'IN', provider: 'Aventa Sandbox Financier', instrument: null, state: 'initiated',
  failure_reason: null, gateway_ref: null, started_at: '2026-12-24T09:00:00Z', decided_at: null, ledger_id: null,
} as PaymentAttempt
const app = (over: Partial<FinancingApplication>): FinancingApplication => ({
  id: 'FA-1', user_id: 'u', provider_id: 'sandbox', connection_id: 'sandbox-IN', product_id: 'sandbox-IN-12', market: 'IN',
  currency: 'INR', attempt_id: 'PA-1', payment_ref: 'PAY-1', order_refs: ['ORD-1'], amount: 50000, term_months: 12,
  state: 'pending', sandbox: true, consent_at: '2026-12-24T09:00:00Z', provider_ref: 'SBX-1', redirect_url: null,
  decision_category: null, decision_reason: null, offer: null, offer_expires_at: null, decide_by: null,
  hold_until: '2026-12-25T09:00:00Z', reported_at: null, created_at: '2026-12-24T09:00:00Z', closed_reason: null, ...over,
})
const money = (n: number) => `₹${n.toFixed(2)}`

afterEach(() => { cleanup(); vi.clearAllMocks(); repo.loadProvider.mockImplementation(async () => null) })

const start = async (next: FinancingApplication) => {
  repo.apply.mockResolvedValue({ ok: true, application: 'FA-1', state: next.state })
  repo.loadApplication.mockResolvedValue(next)
  const onSettled = vi.fn(async () => {})
  render(<FinancingGateway attempt={attempt} term={term} money={money} onSettled={onSettled} />)
  fireEvent.click(screen.getByRole('checkbox'))
  fireEvent.click(screen.getByRole('button', { name: 'Continue to Aventa Sandbox Financier' }))
  return onSettled
}

describe('the financing step', () => {
  it('names the lender and what is sent, and asks for consent before anything goes', () => {
    render(<FinancingGateway attempt={attempt} term={term} money={money} onSettled={vi.fn()} />)
    expect(screen.getByText('The lender is Aventa Sandbox Financier, not Aventa.')).toBeTruthy()
    for (const f of ['Your name', 'Your email', 'Your mobile number', 'Your delivery city']) expect(screen.getByText(f)).toBeTruthy()
    expect(screen.getByText('APR (nominal)')).toBeTruthy()
    expect(screen.getByText('Sandbox: simulated financier')).toBeTruthy()
    const go = screen.getByRole('button', { name: 'Continue to Aventa Sandbox Financier' }) as HTMLButtonElement
    expect(go.disabled).toBe(true)
    fireEvent.click(screen.getByRole('checkbox'))
    expect(go.disabled).toBe(false)
    expect(repo.apply).not.toHaveBeenCalled()
  })

  it('applies with consent, and waits on the financier', async () => {
    await start(app({ state: 'pending' }))
    expect(repo.apply).toHaveBeenCalledWith('PA-1', 'sandbox-IN-12', true)
    expect(await screen.findByText("Waiting for Aventa Sandbox Financier's decision")).toBeTruthy()
  })

  it('a referral says the order is held and gives a way out', async () => {
    gw.settle.mockResolvedValue({ ok: true, state: 'cancelled' })
    const onSettled = await start(app({ state: 'referred' }))
    expect(await screen.findByText(/is reviewing your application\. Your order is held until/)).toBeTruthy()
    fireEvent.click(screen.getByRole('button', { name: 'Cancel the application and pay another way' }))
    await vi.waitFor(() => expect(gw.settle).toHaveBeenCalledWith({ attemptId: 'PA-1', outcome: 'cancelled' }))
    await vi.waitFor(() => expect(onSettled).toHaveBeenCalledWith(expect.objectContaining({ state: 'cancelled' })))
  })

  it('shows the binding offer, and accepting settles the payment on its plan', async () => {
    const offer = { term: 12, monthly: 4518.58, apr: 16, total_payable: 54421.96 }
    const onSettled = await start(app({ state: 'approved', offer, offer_expires_at: '2026-12-24T09:30:00Z' }))
    expect(await screen.findByText('Aventa Sandbox Financier approved your plan')).toBeTruthy()
    expect(screen.getByText('₹4518.58')).toBeTruthy()
    repo.acceptOffer.mockResolvedValue({ ok: true, state: 'accepted' })
    repo.loadApplication.mockResolvedValue(app({ state: 'accepted', offer }))
    fireEvent.click(screen.getByRole('button', { name: 'Accept Aventa Sandbox Financier’s offer' }))
    await vi.waitFor(() => expect(onSettled).toHaveBeenCalledWith(expect.objectContaining({
      state: 'succeeded', tenure_months: 12, instalment: 4518.58, financier: 'Aventa Sandbox Financier',
    })))
  })

  it('a decline names who decided and where to ask', async () => {
    await start(app({ state: 'declined', decision_category: 'affordability' }))
    expect(await screen.findByText(/could not approve this plan\. The decision was Aventa Sandbox Financier's, not Aventa's\. You can ask them why at https:\/\/fin\/complaints\./)).toBeTruthy()
  })

  it('an expired application says so and goes back', async () => {
    const onSettled = await start(app({ state: 'expired', closed_reason: 'The hold ended.' }))
    expect(await screen.findByText('The application expired')).toBeTruthy()
    fireEvent.click(screen.getByRole('button', { name: 'Back to checkout' }))
    await vi.waitFor(() => expect(onSettled).toHaveBeenCalledWith(expect.objectContaining({ state: 'expired' })))
    expect(gw.settle).not.toHaveBeenCalled()
  })
})

/* Spec 38 part 9: the financier's application page is offered only on its own
   host, over https. */
describe("the financier's link", () => {
  const live = { ...term, sandbox: false, complaints_url: 'https://www.lender.example/complaints' }
  const show = async (redirect_url: string) => {
    repo.apply.mockResolvedValue({ ok: true, application: 'FA-1', state: 'pending' })
    repo.loadApplication.mockResolvedValue(app({ sandbox: false, redirect_url }))
    render(<FinancingGateway attempt={attempt} term={live} money={money} onSettled={vi.fn()} />)
    fireEvent.click(screen.getByRole('checkbox'))
    fireEvent.click(screen.getByRole('button', { name: 'Continue to Aventa Sandbox Financier' }))
    await screen.findByText(/Waiting for/)
  }

  it('is shown on the provider\'s own host', async () => {
    await show('https://apply.lender.example/a/1')
    const a = screen.getByRole('link', { name: /application page/ }) as HTMLAnchorElement
    expect(a.href).toBe('https://apply.lender.example/a/1')
  })

  it.each(['javascript:alert(1)', 'http://apply.lender.example/a', 'https://evil.test/a', 'https://169.254.169.254/'])(
    'is dropped when it is %s', async (url) => {
      await show(url)
      expect(screen.queryByRole('link', { name: /application page/ })).toBeNull()
    })
})

/* M2: the provider's manage_url counts, as in the Edge Functions. */
describe("the financier's hosts from its own row", () => {
  it('keeps a link on the manage_url host when the rate card has no complaints page', async () => {
    repo.loadProvider.mockImplementation(async () => ({
      id: 'acme', name: 'Acme', kind: 'live', complaints_url: null, help_phone: null, manage_url: 'https://www.acme.example/plans',
    }) as never)
    repo.apply.mockResolvedValue({ ok: true, application: 'FA-1', state: 'pending' })
    repo.loadApplication.mockResolvedValue(app({ sandbox: false, redirect_url: 'https://apply.acme.example/x' }))
    render(<FinancingGateway attempt={attempt} term={{ ...term, sandbox: false, complaints_url: null }} money={money} onSettled={vi.fn()} />)
    fireEvent.click(screen.getByRole('checkbox'))
    fireEvent.click(screen.getByRole('button', { name: 'Continue to Aventa Sandbox Financier' }))
    expect(await screen.findByRole('link', { name: /application page/ })).toBeTruthy()
  })
})
