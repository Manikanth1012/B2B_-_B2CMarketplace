/* Approvals: a requisition held on credit names why (spec 30). The repo is
   mocked; nothing reaches the network. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))

const repo = vi.hoisted(() => ({ book: null as unknown }))
vi.mock('../../lib/enterpriseRepo', () => ({
  loadAccount: async () => repo.book,
  decideRequisition: async () => ({ ok: true }),
  savePolicy: async () => ({ ok: true }),
}))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({ fmtIn: (n: number, c: string) => `${c} ${Number(n).toFixed(2)}`, book: null }),
}))

import { EnterpriseApprovals } from './EnterpriseApprovals'

const ACCOUNT = {
  id: 'ENT-1', company: 'Acme', legal_name: 'Acme Ltd', segment: 'mid', industry: 'x', sites: 1, staff: 1,
  terms: 'net 30', currency: 'INR', market: 'IN', fy_starts: '2026-04-01', budget_year: 1e7,
  reg_type: 'x', registration: null, place_of_supply: 'x', po_required: false, reverse_charge: false,
  cost_centre_on_invoice: false, tax_exempt: false, exempt_cert: null, status: 'active',
}
const POLICY = {
  account_id: 'ENT-1', threshold: 400000, security_signoff: true, duplicate_flag: false,
  auto_approve_renewals: false, self_approve: false, note: '', updated_by: null, updated_on: null,
}
const member = (id: string, over: Record<string, unknown> = {}) => ({
  id, account_id: 'ENT-1', user_id: null, name: id === 'EU-1' ? 'Vera' : 'Raj', email: `${id}@x`, title: 'Lead',
  role: 'procurement-lead', can_raise: true, approves_finance: true, approves_it: false, approve_limit: null,
  cost_centre: null, phone: null, mfa: false, status: 'active', sort_order: 0, ...over,
})
const REQ = {
  id: 'REQ-1', account_id: 'ENT-1', raised_by: 'EU-2', raised_on: '2026-11-10', raised_at: '2 days ago',
  title: 'Depot gateways', vertical: 'iot', cost_centre: null, amount: 3700, currency: 'INR', model: 'oneoff',
  reason: 'Depot 4 opens', need: 'finance', policy_note: 'Below the threshold', state: 'pending',
  decided_by: null, decided_on: null, decision_note: null, order_ref: null, po_ref: null, sort_order: 0,
}

function bookWith(req: Record<string, unknown>) {
  return {
    account: ACCOUNT, me: member('EU-1'), members: [member('EU-1'), member('EU-2')], roles: [], centres: [],
    policy: POLICY, requisitions: [{ ...REQ, ...req }], lines: [], subscriptions: [], invoices: [], invoiceLines: [],
    currencies: ['INR'], rates: [], credit: null, prices: [],
    rules: { account_id: 'ENT-1', off_contract: 'allow', note: null, updated_by: null, updated_on: null },
    preferences: [],
  }
}

const HELD = { state: 'approved', decided_by: 'EU-1', decided_on: '2026-11-11', credit_hold: true }

afterEach(cleanup)

describe('EnterpriseApprovals: held on credit', () => {
  it('names the reason on the held line', async () => {
    repo.book = bookWith({ ...HELD, credit_hold_reason: 'overdue' })
    render(<EnterpriseApprovals />)
    expect(await screen.findByText('Held on credit (Overdue invoice) — not yet with the seller')).toBeTruthy()
  })

  it('says over limit and credit refused in words', async () => {
    repo.book = bookWith({ ...HELD, credit_hold_reason: 'over_limit' })
    render(<EnterpriseApprovals />)
    expect(await screen.findByText('Held on credit (Over limit) — not yet with the seller')).toBeTruthy()
    cleanup()
    repo.book = bookWith({ ...HELD, credit_hold_reason: 'refused_band' })
    render(<EnterpriseApprovals />)
    expect(await screen.findByText('Held on credit (Credit refused) — not yet with the seller')).toBeTruthy()
  })

  it('reads as before when no reason is recorded (before 20261217100000)', async () => {
    repo.book = bookWith(HELD)
    render(<EnterpriseApprovals />)
    expect(await screen.findByText('Held on credit — not yet with the seller')).toBeTruthy()
  })
})
