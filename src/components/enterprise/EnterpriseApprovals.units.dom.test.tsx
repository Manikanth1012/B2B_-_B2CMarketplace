/* Approvals and business units (spec 31): a sibling unit's requisition is
   refused in a sentence, and below the root the budget is the unit's quarter. */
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
import { buildTree } from '../../lib/businessUnits'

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

const UNITS = buildTree([
  { id: 'R', account_id: 'ENT-1', parent_id: null, name: 'Acme', code: null, sort_order: 0 },
  { id: 'S', account_id: 'ENT-1', parent_id: 'R', name: 'South', code: null, sort_order: 0 },
  { id: 'H', account_id: 'ENT-1', parent_id: 'S', name: 'Hubli depot', code: null, sort_order: 0 },
  { id: 'B', account_id: 'ENT-1', parent_id: 'S', name: 'Belgaum depot', code: null, sort_order: 1 },
]).units
const CENTRES = [
  { id: 'CC-H', account_id: 'ENT-1', name: 'Hubli', owner: '', quarter: '2026-Q4', cap_quarter: 1000, spent_quarter: 250, status: 'active', sort_order: 0, unit_id: 'H' },
  { id: 'CC-B', account_id: 'ENT-1', name: 'Belgaum', owner: '', quarter: '2026-Q4', cap_quarter: 600, spent_quarter: 100, status: 'active', sort_order: 1, unit_id: 'B' },
]

afterEach(cleanup)

describe('EnterpriseApprovals: business units', () => {
  it('refuses an approver in a sibling unit, naming both units', async () => {
    repo.book = {
      ...bookWith({ cost_centre: 'CC-H' }), me: member('EU-1', { unit_id: 'B' }),
      members: [member('EU-1', { unit_id: 'B' }), member('EU-2', { unit_id: 'H', approves_finance: false })],
      centres: CENTRES, units: UNITS, unitRules: [],
    }
    render(<EnterpriseApprovals />)
    expect(await screen.findByText(/REQ-1 is for Hubli depot, which is outside Belgaum depot — your approvals cover Belgaum depot and the units below it\./)).toBeTruthy()
    expect((screen.getByRole('button', { name: /Approve and order/ }) as HTMLButtonElement).disabled).toBe(true)
  })

  it('shows the unit’s quarter budget below the root', async () => {
    repo.book = {
      ...bookWith({ cost_centre: 'CC-H' }), me: member('EU-1', { unit_id: 'S' }),
      members: [member('EU-1', { unit_id: 'S' })], centres: CENTRES, units: UNITS, unitRules: [],
    }
    render(<EnterpriseApprovals />)
    expect(await screen.findByText('Budget this quarter for South')).toBeTruthy()
    expect(screen.getByText(/committed of .*1,?600/)).toBeTruthy()
    expect(screen.queryByText('Budget used')).toBeNull()
  })

  it('is as before without units', async () => {
    repo.book = bookWith({ cost_centre: null })
    render(<EnterpriseApprovals />)
    expect(await screen.findByText('Budget used')).toBeTruthy()
    expect(screen.queryByText(/your approvals cover/)).toBeNull()
  })
})
