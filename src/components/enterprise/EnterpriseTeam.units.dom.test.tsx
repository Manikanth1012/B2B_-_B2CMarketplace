/* Team & Roles with business units (spec 31): the Unit column, the Unit
   select in Invite and Manage, the warning before a move, and the screen as
   it was before the migration. The repos are mocked. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({ fmtIn: (n: number, c: string) => `${c} ${Number(n).toFixed(2)}`, book: null }),
}))
const repo = vi.hoisted(() => ({
  admin: null as unknown, account: null as unknown,
  setUserUnit: vi.fn(async (_p: unknown, _u: unknown) => ({ ok: true, note: 'Moved' })),
  invite: vi.fn(async (_d: unknown) => ({ ok: true, note: 'Invited' })),
}))
vi.mock('../../lib/enterpriseAdminRepo', () => ({
  loadAdmin: async () => repo.admin,
  inviteMember: (d: unknown) => repo.invite(d),
  changeRole: async () => ({ ok: true }), changeStatus: async () => ({ ok: true }),
  saveRole: async () => ({ ok: true }), deleteRole: async () => ({ ok: true }),
}))
vi.mock('../../lib/enterpriseRepo', () => ({ loadAccount: async () => repo.account }))
vi.mock('../../lib/businessUnitsRepo', () => ({
  loadOrderScopes: async () => [{ cost_centre: 'CC-B', ordered_by: null }],
  setUserUnit: (p: unknown, u: unknown) => repo.setUserUnit(p, u),
  saveBusinessUnit: vi.fn(), deleteBusinessUnit: vi.fn(), moveCostCentreToUnit: vi.fn(), saveUnitRules: vi.fn(),
}))

import { EnterpriseTeam } from './EnterpriseTeam'
import { buildTree } from '../../lib/businessUnits'
import { chooseOption } from '../ui/Dropdown.testing'

const UNITS = buildTree([
  { id: 'R', account_id: 'A', parent_id: null, name: 'SmartBuild', code: null, sort_order: 0 },
  { id: 'K', account_id: 'A', parent_id: 'R', name: 'Karnataka', code: null, sort_order: 0 },
  { id: 'H', account_id: 'A', parent_id: 'K', name: 'Hubli depot', code: null, sort_order: 0 },
  { id: 'B', account_id: 'A', parent_id: 'K', name: 'Belgaum depot', code: null, sort_order: 1 },
]).units
const ROLES = [
  { id: 'lead', account_id: 'A', name: 'Procurement lead', description: '', system: true, can_raise: true, approves_finance: true, approves_it: true,
    approve_limit: null, can_view_billing: true, can_reveal_bank: true, can_manage_users: true, can_set_policy: true, mfa_required: true, sort_order: 1 },
  { id: 'buyer', account_id: 'A', name: 'Buyer', description: '', system: true, can_raise: true, approves_finance: false, approves_it: false,
    approve_limit: null, can_view_billing: false, can_reveal_bank: false, can_manage_users: false, can_set_policy: false, mfa_required: false, sort_order: 2 },
]
const person = (id: string, name: string, role: string, unit_id?: string) => ({
  id, account_id: 'A', user_id: id, name, email: `${id}@x.in`, title: '', role, can_raise: true,
  approves_finance: role === 'lead', approves_it: role === 'lead', approve_limit: null, cost_centre: null, phone: null,
  mfa: true, mfa_method: 'App', status: 'active', sort_order: 0, last_sign_in: null, joined: null, password_changed: '2026-11-01',
  must_reset: false, out_of_office: false, ...(unit_id ? { unit_id } : {}),
})
const CENTRES = [
  { id: 'CC-B', account_id: 'A', name: 'Belgaum', owner: '', quarter: 'Q', cap_quarter: 500, spent_quarter: 0, status: 'active', sort_order: 0, unit_id: 'B' },
  { id: 'CC-H', account_id: 'A', name: 'Hubli', owner: '', quarter: 'Q', cap_quarter: 900, spent_quarter: 0, status: 'active', sort_order: 1, unit_id: 'H' },
]

function setUp(withUnits: boolean) {
  const me = person('EU-1', 'Vikram', 'lead', withUnits ? 'R' : undefined)
  const anita = person('EU-4', 'Anita', 'buyer', withUnits ? 'K' : undefined)
  const people = [me, anita]
  repo.admin = { me, people, roles: ROLES, sessions: [], billing: null, onboarding: [] }
  repo.account = {
    account: { id: 'A', company: 'SmartBuild', currency: 'INR' }, me, members: people, roles: ROLES,
    centres: withUnits ? CENTRES : CENTRES.map(({ unit_id: _u, ...c }) => c),
    policy: null, requisitions: withUnits ? [
      { id: 'REQ-1', cost_centre: 'CC-B', raised_by: 'EU-9', state: 'pending' },
      { id: 'REQ-2', cost_centre: 'CC-H', raised_by: 'EU-9', state: 'pending' },
    ] : [],
    lines: [], subscriptions: [], invoices: [], invoiceLines: [], currencies: [], rates: [], credit: null, prices: [],
    rules: { account_id: 'A', off_contract: 'allow', note: null, updated_by: null, updated_on: null }, preferences: [],
    units: withUnits ? UNITS : null, unitRules: [],
  }
}

afterEach(() => { cleanup(); vi.clearAllMocks() })

describe('Team & Roles with business units', () => {
  it('shows the Unit column with the path, the Business units card and the role sentence', async () => {
    setUp(true)
    render(<EnterpriseTeam />)
    await screen.findByText('Business units')
    const people = screen.getAllByRole('table').find(t => within(t).queryByRole('columnheader', { name: 'MFA' }))!
    expect(within(people).getByRole('columnheader', { name: 'Unit' })).toBeTruthy()
    expect(screen.getByText('SmartBuild › Karnataka')).toBeTruthy()
    expect(screen.getByText(/A role applies in the holder’s unit and every unit below it\./)).toBeTruthy()
  })

  it('offers a Unit select in Invite, limited to the caller’s subtree, and sends it', async () => {
    setUp(true)
    render(<EnterpriseTeam />)
    fireEvent.click(await screen.findByRole('button', { name: /Invite a colleague/ }))
    const dialog = screen.getByRole('dialog')
    const unit = within(dialog).getByLabelText('Unit')
    chooseOption(unit, 'H')
    fireEvent.change(within(dialog).getByPlaceholderText('Rohit Menon'), { target: { value: 'Rohit Menon' } })
    fireEvent.change(within(dialog).getByPlaceholderText('rohit.menon@company.com'), { target: { value: 'rohit@x.in' } })
    fireEvent.click(within(dialog).getByRole('button', { name: 'Send invitation' }))
    await waitFor(() => expect(repo.invite).toHaveBeenCalledWith(expect.objectContaining({ unit_id: 'H' })))
  })

  it('warns before a move, naming what they would stop seeing, then moves', async () => {
    setUp(true)
    render(<EnterpriseTeam />)
    await screen.findByText('Business units')
    fireEvent.click(screen.getAllByRole('button', { name: /^Manage Anita/ })[0])
    const dialog = screen.getByRole('dialog')
    chooseOption(within(dialog).getByLabelText('Unit'), 'H')
    fireEvent.click(within(dialog).getByRole('button', { name: 'Move to this unit' }))
    const confirm = screen.getAllByRole('dialog').at(-1)!
    expect(within(confirm).getByText(
      'Anita will see Hubli depot and the units below it, and will stop seeing 1 requisition and 1 order they can see today. Their role applies there and below from now on.',
    )).toBeTruthy()
    fireEvent.click(within(confirm).getByRole('button', { name: 'Move' }))
    await waitFor(() => expect(repo.setUserUnit).toHaveBeenCalledWith(expect.objectContaining({ id: 'EU-4' }), expect.objectContaining({ id: 'H' })))
  })

  it('is the screen it was before the migration: no card, no Unit column, no Unit select', async () => {
    setUp(false)
    render(<EnterpriseTeam />)
    await screen.findByText(/People at SmartBuild/)
    expect(screen.queryByText('Business units')).toBeNull()
    expect(screen.queryByRole('columnheader', { name: 'Unit' })).toBeNull()
    expect(screen.queryByText(/A role applies in the holder’s unit/)).toBeNull()
    fireEvent.click(screen.getByRole('button', { name: /Invite a colleague/ }))
    expect(within(screen.getByRole('dialog')).queryByLabelText('Unit')).toBeNull()
  })
})
