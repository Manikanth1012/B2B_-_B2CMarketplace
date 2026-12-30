import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
const repo = vi.hoisted(() => ({ loadMyPlans: vi.fn(), requestPayoff: vi.fn(), acceptOffer: vi.fn(), cancelApplication: vi.fn() }))
vi.mock('../../lib/financingRepo', () => repo)

import { FinancingPlans } from './FinancingPlans'
import type { PlanBook, FinancingPlan } from '../../lib/financingRepo'

const plan = (over: Partial<FinancingPlan> = {}): FinancingPlan => ({
  id: 'FP-1', application_id: 'FA-1', provider_id: 'sandbox', currency: 'INR', order_refs: ['ORD-1'], principal: 50000,
  term_months: 12, apr_pct: 16, monthly_amount: 4518.58, total_payable: 54421.96, upfront_fee: 199, funded_by: 'buyer',
  state: 'active', funding_state: 'funded', refunded_total: 0, activated_on: '2026-12-01', cooling_off_ends: '2026-12-15',
  paid_to_date: 4717.58, outstanding: 49703.38, next_due_on: '2027-02-01', next_due_amount: 4518.58,
  arrears_amount: null, arrears_due_on: null, payoff_amount: null, payoff_valid_until: null, manage_url: 'https://fin/plans',
  reported_at: '2026-12-23T09:00:00Z', ...over,
})
const book = (plans: FinancingPlan[]): PlanBook => ({
  available: true, plans,
  instalments: [
    { plan_id: 'FP-1', seq: 1, due_on: '2027-01-01', amount: 4518.58, state: 'paid', paid_on: '2027-01-01' },
    { plan_id: 'FP-1', seq: 2, due_on: '2027-02-01', amount: 4518.58, state: 'missed', paid_on: null },
  ],
  providers: [{ id: 'sandbox', name: 'Aventa Sandbox Financier', kind: 'sandbox', complaints_url: null, help_phone: null, manage_url: 'https://fin/home' }],
})

afterEach(() => { cleanup(); vi.clearAllMocks() })

describe('Account › Plans', () => {
  it('lists each plan, and the drawer shows the schedule, the KPIs, whose figures they are and the arrears callout', async () => {
    repo.loadMyPlans.mockResolvedValue(book([plan({ state: 'in_arrears', arrears_amount: 4518.58, arrears_due_on: '2027-02-01' })]))
    render(<FinancingPlans />)
    expect(await screen.findByText('ORD-1')).toBeTruthy()
    expect(screen.getByText('Missed payment')).toBeTruthy()
    fireEvent.click(screen.getByText('ORD-1'))
    const d = screen.getByRole('dialog')
    expect(within(d).getByText(/As reported by Aventa Sandbox Financier at/)).toBeTruthy()
    expect(within(d).getByText('Sandbox: simulated financier')).toBeTruthy()
    expect(within(d).getByText(/reports a missed payment of INR 4,518.58 due .*Contact Aventa Sandbox Financier to arrange it\./)).toBeTruthy()
    expect(within(d).getByText('Paid so far')).toBeTruthy()
    expect(within(d).getByText('Left to pay')).toBeTruthy()
    expect(within(d).getAllByText('Next payment').length).toBeGreaterThan(0)
    expect(within(d).getByText('missed')).toBeTruthy()
    expect(within(d).getByRole('link', { name: 'Manage with Aventa Sandbox Financier' })).toBeTruthy()
  })

  it('asks the financier for a pay-off figure', async () => {
    repo.loadMyPlans.mockResolvedValue(book([plan()]))
    repo.requestPayoff.mockResolvedValue({ ok: true, amount: 45000, validUntil: '2026-12-30' })
    render(<FinancingPlans />)
    fireEvent.click(await screen.findByText('ORD-1'))
    fireEvent.click(screen.getByRole('button', { name: 'Pay off early' }))
    await vi.waitFor(() => expect(repo.requestPayoff).toHaveBeenCalledWith('FP-1'))
  })

  it('shows an open application, and accepts the approved offer from here', async () => {
    const accept = vi.fn(async () => ({ ok: true as const, state: 'accepted' }))
    repo.loadMyPlans.mockResolvedValue({ ...book([]), open: [{
      id: 'FA-9', user_id: 'u', provider_id: 'sandbox', connection_id: 'sandbox-IN', product_id: 'p', market: 'IN', currency: 'INR',
      attempt_id: 'PA-9', payment_ref: 'PAY-9', order_refs: ['ORD-9'], amount: 15000, term_months: 12, state: 'approved', sandbox: true,
      consent_at: '2026-12-24T09:00:00Z', provider_ref: null, redirect_url: null, decision_category: null, decision_reason: null,
      offer: { monthly: 1355.75, apr: 16, total_payable: 16468 }, offer_expires_at: '2026-12-25T09:00:00Z', decide_by: null,
      hold_until: '2026-12-25T09:00:00Z', reported_at: null, created_at: '2026-12-24T09:00:00Z', closed_reason: null }] })
    render(<FinancingPlans accept={accept} />)
    expect(await screen.findByText('Aventa Sandbox Financier approved your plan')).toBeTruthy()
    fireEvent.click(screen.getByRole('button', { name: 'Accept Aventa Sandbox Financier’s offer' }))
    await vi.waitFor(() => expect(accept).toHaveBeenCalledWith('FA-9'))
    expect(screen.getByRole('button', { name: 'Cancel the application' })).toBeTruthy()
  })

  it('says device plans are not set up before the migration', async () => {
    repo.loadMyPlans.mockResolvedValue({ available: false, plans: [], instalments: [], providers: [] })
    render(<FinancingPlans />)
    expect(await screen.findByText('Device plans are not set up on this site yet.')).toBeTruthy()
  })
})
