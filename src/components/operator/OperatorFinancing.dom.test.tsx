import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
const repo = vi.hoisted(() => ({
  loadFinancingBook: vi.fn(), saveConnection: vi.fn(), testConnection: vi.fn(), simulateDecision: vi.fn(),
  retryEvent: vi.fn(), retryCall: vi.fn(), acceptDifference: vi.fn(), recordPayout: vi.fn(),
}))
vi.mock('../../lib/financingRepo', () => repo)

import { OperatorFinancing } from './OperatorFinancing'
import type { FinancingBook } from '../../lib/financingRepo'

const book = (): FinancingBook => ({
  available: true,
  providers: [
    { id: 'sandbox', name: 'Aventa Sandbox Financier', kind: 'sandbox', complaints_url: null, help_phone: null, manage_url: null },
    { id: 'acme', name: 'Acme Finance', kind: 'live', complaints_url: null, help_phone: null, manage_url: null },
  ],
  connections: [{ id: 'sandbox-IN', provider_id: 'sandbox', market: 'IN', mode: 'sandbox', status: 'untested', endpoint: 'sandbox://in-database',
    merchant_id: null, auth_method: 'none', secret_hint: null, webhook_secret_hint: null, funding_days: 5, last_test_at: null,
    last_test_ok: null, last_test_note: null, last_error: null, paused_at: null, pause_reason: null },
    { id: 'acme-IN', provider_id: 'acme', market: 'IN', mode: 'sandbox', status: 'untested', endpoint: 'https://acme.example',
    merchant_id: 'M1', auth_method: 'api_key', secret_hint: '••••ab12', webhook_secret_hint: null, funding_days: 5, last_test_at: null,
    last_test_ok: null, last_test_note: null, last_error: null, paused_at: null, pause_reason: null }],
  products: [
    { id: 'p12', provider_id: 'sandbox', market: 'IN', currency: 'INR', term_months: 12, interest_rate_pct: 15.24, apr_pct: 16, upfront_fee: 199,
      monthly_fee: 0, merchant_discount_pct: 2, funded_by: 'buyer', min_amount: 5000, max_amount: 200000, category_ids: ['device'],
      cooling_off_days: 14, representative_amount: 50000, representative_example: 'x', source: 'operator', updated_by: null },
    { id: 'pbad', provider_id: 'sandbox', market: 'IN', currency: 'INR', term_months: 12, interest_rate_pct: 15.24, apr_pct: 9, upfront_fee: 199,
      monthly_fee: 0, merchant_discount_pct: 2, funded_by: 'buyer', min_amount: 5000, max_amount: 200000, category_ids: ['device'],
      cooling_off_days: 14, representative_amount: 50000, representative_example: 'x', source: 'operator', updated_by: null },
  ],
  applications: [{ id: 'FA-REF', user_id: null, provider_id: 'sandbox', connection_id: 'sandbox-IN', product_id: 'p12', market: 'IN', currency: 'INR',
    attempt_id: 'PA-1', payment_ref: 'PAY-1', order_refs: ['ORD-1'], amount: 15000.77, term_months: 12, state: 'referred', sandbox: true,
    consent_at: '2026-12-23T09:00:00Z', provider_ref: 'SBX-1', redirect_url: null, decision_category: null, decision_reason: null,
    offer: null, offer_expires_at: null, decide_by: null, hold_until: '2026-12-24T09:00:00Z', reported_at: null,
    created_at: '2026-12-23T09:00:00Z', closed_reason: null }],
  plans: [{ id: 'FP-A', application_id: 'FA-A', provider_id: 'sandbox', currency: 'INR', order_refs: ['ORD-9'], principal: 20000, term_months: 6,
    apr_pct: 0, monthly_amount: 3333.33, total_payable: 20000, upfront_fee: 0, funded_by: 'marketplace', state: 'in_arrears',
    funding_state: 'funded', refunded_total: 0, activated_on: '2026-11-01', cooling_off_ends: null, paid_to_date: 3333.33, outstanding: 16666.67,
    next_due_on: null, next_due_amount: null, arrears_amount: 3333.33, arrears_due_on: '2026-12-01', payoff_amount: null,
    payoff_valid_until: null, manage_url: null, reported_at: null }],
  outbox: [{ id: 'ob-1', connection_id: 'sandbox-IN', kind: 'notify_fulfilled', application_id: 'FA-A', state: 'failed', attempts: 6,
    next_attempt_at: '2026-12-23T09:00:00Z', last_error: 'timeout', created_at: '2026-12-22T09:00:00Z' }],
  events: [{ id: 7, provider_id: 'sandbox', market: 'IN', event_id: 'ev-7', type: 'application.updated', received_at: '2026-12-23T09:00:00Z',
    application_ref: 'FA-REF', state: 'unmapped', error: null, duplicates: 0 }],
  payouts: [{ id: 'FPO-1', provider_id: 'sandbox', market: 'IN', currency: 'INR', paid_on: '2026-12-20', bank_ref: 'STMT-1', gross: 20000,
    discount: 1200, clawbacks: 0, fees: 0, net: 18790, source: 'manual' }],
  lines: [{ id: 'FPO-1-1', payout_id: 'FPO-1', application_id: 'FA-A', provider_application_ref: 'FA-A', kind: 'funding', amount: 18790,
    discount: 1200, expected: 18800, match_state: 'short' }],
})

afterEach(() => { cleanup(); vi.clearAllMocks() })

describe('Operator › Financing', () => {
  it('Connections: Go live waits for a passing test, the sandbox never goes live, Test calls the database', async () => {
    repo.loadFinancingBook.mockResolvedValue(book())
    repo.testConnection.mockResolvedValue({ ok: true })
    render(<OperatorFinancing />)
    expect((await screen.findAllByText('Not tested')).length).toBe(2)
    const goLive = screen.getAllByRole('button', { name: 'Go live' })
    expect(goLive).toHaveLength(1)
    expect((goLive[0] as HTMLButtonElement).disabled).toBe(true)
    fireEvent.click(screen.getAllByRole('button', { name: 'Test' })[0])
    await vi.waitFor(() => expect(repo.testConnection).toHaveBeenCalledWith('sandbox-IN'))
  })

  it('Reconciliation: records a payout a financier sent by statement, with a reference and a memo', async () => {
    repo.loadFinancingBook.mockResolvedValue(book())
    repo.recordPayout.mockResolvedValue({ ok: true })
    render(<OperatorFinancing />)
    fireEvent.click(await screen.findByRole('tab', { name: /Reconciliation/ }))
    fireEvent.click(screen.getByRole('button', { name: 'Record payout' }))
    const record = screen.getByRole('button', { name: 'Record' }) as HTMLButtonElement
    expect(record.disabled).toBe(true)
    fireEvent.change(screen.getByLabelText(/Bank reference/), { target: { value: 'STMT-77' } })
    fireEvent.change(screen.getByLabelText(/Memo/), { target: { value: 'December statement' } })
    fireEvent.change(screen.getByLabelText(/Line 1: application/), { target: { value: 'FA-A' } })
    fireEvent.change(screen.getByLabelText(/^Amount/), { target: { value: '18800' } })
    fireEvent.change(screen.getByLabelText(/^Discount/), { target: { value: '1200' } })
    expect(record.disabled).toBe(false)
    fireEvent.click(record)
    await vi.waitFor(() => expect(repo.recordPayout).toHaveBeenCalledWith(expect.objectContaining({
      provider_id: 'sandbox', market: 'IN', bank_ref: 'STMT-77', memo: 'December statement',
      lines: [{ application_ref: 'FA-A', kind: 'funding', amount: 18800, discount: 1200 }],
    })))
  })

  it('Rate card: shows the APR check, and a row that does not match is not offered', async () => {
    repo.loadFinancingBook.mockResolvedValue(book())
    render(<OperatorFinancing />)
    fireEvent.click(await screen.findByRole('tab', { name: /Rate card/ }))
    expect(screen.getByText('Matches its figures')).toBeTruthy()
    expect(screen.getByText('Does not match: not offered')).toBeTruthy()
  })

  it('Applications: a referral waits on the financier; a sandbox one can be decided here', async () => {
    repo.loadFinancingBook.mockResolvedValue(book())
    repo.simulateDecision.mockResolvedValue({ ok: true })
    render(<OperatorFinancing />)
    fireEvent.click(await screen.findByRole('tab', { name: /Applications/ }))
    expect(screen.getByText('Waiting on Aventa Sandbox Financier')).toBeTruthy()
    fireEvent.click(screen.getByRole('button', { name: 'Simulate approve' }))
    await vi.waitFor(() => expect(repo.simulateDecision).toHaveBeenCalledWith('FA-REF', 'approve'))
  })

  it('Plans in arrears, for information', async () => {
    repo.loadFinancingBook.mockResolvedValue(book())
    render(<OperatorFinancing />)
    fireEvent.click(await screen.findByRole('tab', { name: /Plans in arrears/ }))
    expect(screen.getByText(/Collections are the financier's/)).toBeTruthy()
    expect(screen.getByText('FP-A')).toBeTruthy()
  })

  it('Integration health: retry an unmapped event, drop a failed call with a reason', async () => {
    repo.loadFinancingBook.mockResolvedValue(book())
    repo.retryEvent.mockResolvedValue({ ok: true })
    repo.retryCall.mockResolvedValue({ ok: true })
    render(<OperatorFinancing />)
    fireEvent.click(await screen.findByRole('tab', { name: /Integration health/ }))
    fireEvent.click(screen.getAllByRole('button', { name: 'Retry' })[0])
    await vi.waitFor(() => expect(repo.retryEvent).toHaveBeenCalledWith(7, 'retry'))
    fireEvent.click(screen.getByRole('button', { name: 'Drop' }))
    fireEvent.change(screen.getByRole('textbox'), { target: { value: 'Financier withdrew' } })
    fireEvent.click(screen.getByRole('button', { name: 'Confirm' }))
    await vi.waitFor(() => expect(repo.retryCall).toHaveBeenCalledWith('ob-1', 'drop', 'Financier withdrew'))
  })

  it('Reconciliation: a short line waits for Accept difference, with a reason', async () => {
    repo.loadFinancingBook.mockResolvedValue(book())
    repo.acceptDifference.mockResolvedValue({ ok: true })
    render(<OperatorFinancing />)
    fireEvent.click(await screen.findByRole('tab', { name: /Reconciliation/ }))
    expect(screen.getByText('short')).toBeTruthy()
    fireEvent.click(screen.getByRole('button', { name: 'Accept difference' }))
    fireEvent.change(screen.getByRole('textbox'), { target: { value: 'Bank charge on the transfer' } })
    fireEvent.click(screen.getByRole('button', { name: 'Confirm' }))
    await vi.waitFor(() => expect(repo.acceptDifference).toHaveBeenCalledWith('FPO-1-1', 'Bank charge on the transfer'))
  })

  it('says it is not set up before the migration', async () => {
    repo.loadFinancingBook.mockResolvedValue({ available: false, providers: [], connections: [], products: [], applications: [], plans: [], outbox: [], events: [], payouts: [], lines: [] })
    render(<OperatorFinancing />)
    expect(await screen.findByText(/The device financing migration has not been applied/)).toBeTruthy()
  })
})
