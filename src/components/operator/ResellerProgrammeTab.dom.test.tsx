/* Operator › Partners › Reseller programme (spec 35): Assign and End with a
   note, the dispute decision drawer, and before the migration. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
const repo = vi.hoisted(() => ({ programme: [] as unknown[] | null, calls: [] as unknown[][] }))
vi.mock('../../lib/resellerRepo', () => ({
  loadProgramme: async () => repo.programme,
  loadRoleSteps: async () => [{ id: 'S1', role_id: 'ROLE-1', step_key: 'programme-review', name: 'Programme review', owner: 'marketplace', status: 'pending', dual_control: false, waivable: false, first_by: null, note: null, sort_order: 3 }],
  loadOperatorCustomers: async () => [{ id: 'RC-1', reseller_id: 'PTR-1009', reseller: 'Beacon Reseller Co', customer: 'Nairobi Logistics Ltd', customer_kind: 'business', account_id: 'ENT-1001', basis: 'operator', starts_on: '2026-12-01', ends_on: '2027-12-01', state: 'active', note: 'Brought offline' }],
  loadOperatorDisputes: async () => [{ id: 'RAD-1', claimant_id: 'PTR-2', claimant: 'Other Co', holder_id: 'PTR-1009', holder: 'Beacon Reseller Co', customer: 'Shopper 3FA9C2', order_refs: ['ORD-9001'], reason: 'Ours first', evidence_note: null, state: 'open', raised_at: '2026-12-22', decided_at: null, decision_note: null, history: { referrals: [{ reseller: 'Beacon Reseller Co', state: 'converted', first_seen: '2026-12-01', expires: '2026-12-31' }], assignments: [] } }],
  assignCustomer: async (...a: unknown[]) => { repo.calls.push(['assign', ...a]); return { ok: true } },
  endCustomer: async (...a: unknown[]) => { repo.calls.push(['end', ...a]); return { ok: true } },
  decideDispute: async (...a: unknown[]) => { repo.calls.push(['decide', ...a]); return { ok: true } },
  decideStep: async (...a: unknown[]) => { repo.calls.push(['step', ...a]); return { ok: true } },
  activateRole: async () => ({ ok: true }), suspendRole: async () => ({ ok: true }), endRole: async () => ({ ok: true }),
  loadPayoutPlans: async () => [
    { id: 'CP-CHAN-STD', name: 'Channel — standard', category_id: null, retired_at: null, supersedes: null, recurring_months: 12 },
    { id: 'CP-CHAN-DEVICE', name: 'Channel — devices', category_id: 'device', retired_at: null, supersedes: null, recurring_months: 12 },
  ],
  proposeResellerPlan: async (...a: unknown[]) => { repo.calls.push(['propose', ...a]); return { ok: true } },
}))

import { ResellerProgrammeTab } from './ResellerProgrammeTab'
import { chooseOption } from '../ui/Dropdown.testing'

afterEach(() => { cleanup(); repo.calls = [] })
const ROWS = [{ role_id: 'ROLE-1', partner_id: 'PTR-1009', partner: 'Beacon Reseller Co', state: 'active', plan_id: 'CP-CHAN-STD', customers: 1, value_12m: 1000, payable: 40, applied_at: '2026-12-23', approved_at: '2026-12-23', steps_open: 0 }]

describe('the operator reseller programme', () => {
  it('lists resellers with their plan and payable', async () => {
    repo.programme = ROWS
    render(<ResellerProgrammeTab />)
    expect(await screen.findByText('CP-CHAN-STD')).toBeTruthy()
    expect(screen.getByRole('button', { name: 'Suspend' })).toBeTruthy()
  })

  it('proposes a payout plan to a reseller, all categories first, then a category plan', async () => {
    repo.programme = ROWS
    render(<ResellerProgrammeTab />)
    fireEvent.click(await screen.findByRole('button', { name: 'Propose plan' }))
    let drawer = await screen.findByRole('dialog')
    expect(await within(drawer).findByText(/For all categories · 12 recurring months/)).toBeTruthy()
    fireEvent.click(within(drawer).getByRole('button', { name: 'Propose' }))
    await vi.waitFor(() => expect(repo.calls[0]).toEqual(['propose', 'PTR-1009', null, 'CP-CHAN-STD', '']))
    fireEvent.click(await screen.findByRole('button', { name: 'Propose plan' }))
    drawer = await screen.findByRole('dialog')
    await within(drawer).findByText(/For all categories/)
    chooseOption(within(drawer).getByRole('combobox', { name: 'Payout plan' }), 'CP-CHAN-DEVICE')
    fireEvent.change(within(drawer).getByLabelText('Note (optional)'), { target: { value: 'Devices too' } })
    fireEvent.click(within(drawer).getByRole('button', { name: 'Propose' }))
    await vi.waitFor(() => expect(repo.calls[1]).toEqual(['propose', 'PTR-1009', 'device', 'CP-CHAN-DEVICE', 'Devices too']))
  })

  it('assigns a business and ends an assignment, each with a note', async () => {
    repo.programme = ROWS
    render(<ResellerProgrammeTab />)
    fireEvent.click(await screen.findByRole('tab', { name: /Customers/ }))
    fireEvent.click(screen.getByRole('button', { name: 'Assign a business' }))
    let drawer = await screen.findByRole('dialog')
    fireEvent.change(within(drawer).getByLabelText('Business account'), { target: { value: 'ENT-2002' } })
    expect((within(drawer).getByRole('button', { name: 'Assign' }) as HTMLButtonElement).disabled).toBe(true)
    fireEvent.change(within(drawer).getByLabelText('Note'), { target: { value: 'Brought at the expo' } })
    fireEvent.click(within(drawer).getByRole('button', { name: 'Assign' }))
    await vi.waitFor(() => expect(repo.calls[0]).toEqual(['assign', 'PTR-1009', 'ENT-2002', 'Brought at the expo']))
    fireEvent.click(await screen.findByRole('button', { name: 'End' }))
    drawer = await screen.findByRole('dialog')
    fireEvent.change(within(drawer).getByLabelText('Note'), { target: { value: 'Customer asked' } })
    fireEvent.click(within(drawer).getByRole('button', { name: 'End assignment' }))
    await vi.waitFor(() => expect(repo.calls).toContainEqual(['end', 'RC-1', 'Customer asked']))
  })

  it('decides a dispute in its drawer, showing the history', async () => {
    repo.programme = ROWS
    render(<ResellerProgrammeTab />)
    fireEvent.click(await screen.findByRole('tab', { name: /Disputes/ }))
    fireEvent.click(screen.getByRole('button', { name: 'Decide' }))
    const drawer = await screen.findByRole('dialog')
    expect(within(drawer).getByText('converted')).toBeTruthy()
    fireEvent.change(within(drawer).getByLabelText('Decision note'), { target: { value: 'Referral came first' } })
    fireEvent.click(within(drawer).getByRole('button', { name: 'Uphold' }))
    await vi.waitFor(() => expect(repo.calls[0]).toEqual(['decide', 'RAD-1', 'upheld', 'Referral came first']))
  })

  it("says it couldn't load before the migration", async () => {
    repo.programme = null
    render(<ResellerProgrammeTab />)
    expect(await screen.findByText("Couldn't load the reseller programme")).toBeTruthy()
  })
})
