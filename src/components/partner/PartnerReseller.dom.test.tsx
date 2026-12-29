/* Partner › Reseller programme (spec 35): not enrolled, enrolled with each
   tab, Links create and retire, Raise dispute, and before the migration. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
const repo = vi.hoisted(() => ({
  me: null as unknown, customers: [] as unknown[] | null, sales: [] as unknown[] | null, links: [] as unknown[] | null,
  disputes: [] as unknown[] | null, calls: [] as unknown[][],
}))
vi.mock('../../lib/resellerRepo', () => ({
  loadResellerMe: async () => repo.me,
  loadMyCustomers: async () => repo.customers,
  loadMySales: async () => repo.sales,
  loadMyLinks: async () => repo.links,
  loadLinkStats: async () => [{ link_id: 'RL-1', referrals: 3, conversions: 1 }],
  loadMyDisputes: async () => repo.disputes,
  applyToResell: async () => { repo.calls.push(['apply']); return { ok: true } },
  createLink: async (...a: unknown[]) => { repo.calls.push(['create', ...a]); return { ok: true } },
  retireLink: async (id: string) => { repo.calls.push(['retire', id]); return { ok: true } },
  raiseDispute: async (...a: unknown[]) => { repo.calls.push(['dispute', ...a]); return { ok: true } },
  fileRoleDocument: async () => ({ ok: true }),
}))

import { PartnerReseller } from './PartnerReseller'
import { keepReferral, takeReferral } from '../../lib/resellerAttribution'

afterEach(() => { cleanup(); repo.calls = [] })

const ENROLLED = {
  enrolled: true,
  role: { id: 'ROLE-PTR-1009-RESELLER', state: 'active', applied_at: '2026-12-23', approved_at: '2026-12-23', suspended_reason: null, end_reason: null },
  plan_id: 'CP-CHAN-STD', plan_name: 'Channel — standard',
  tiers: [{ from: 0, rate: 4 }, { from: 100000, rate: 5 }], rate: 4, value_12m: 80000, next_from: 100000, next_rate: 5,
  earned_open: 412.5, payable_next: 400, clawed_12m: 12.5, wholesale_period: 3900, steps: [],
}
const enroll = () => {
  repo.me = ENROLLED
  repo.customers = [
    { customer_key: 'C-1', label: 'Nairobi Logistics Ltd', kind: 'business', basis: 'operator', since: '2026-12-01', ends_on: '2027-12-01', state: 'assigned', holder: null },
    { customer_key: 'C-2', label: 'Shopper 3FA9C2', kind: 'shopper', basis: 'link', since: '2026-12-20', ends_on: '2027-01-19', state: 'conflict', holder: 'Another reseller' },
  ]
  repo.sales = [{ order_ref: 'ORD-9001', sale_on: '2026-12-21', customer: 'Shopper 3FA9C2', product: 'IoT pack', category_id: 'iot', sale_value: 100, rate: 4, commission: 4, clawed_back: 0, state: 'not_yet_payable', month_no: null, capped: false }]
  repo.links = [{ id: 'RL-1', code: 'BEACON-KE', label: 'Kenya storefront', target: 'home', target_id: null, created_at: '2026-12-23', retired_at: null }]
  repo.disputes = [{ id: 'RAD-1', customer: 'Shopper 3FA9C2', order_refs: ['ORD-9001'], reason: 'Ours first', state: 'open', raised_at: '2026-12-22', decided_at: null, decision_note: null, as_claimant: true }]
}

describe('the reseller programme screen', () => {
  it('offers a live partner that has not joined the way in', async () => {
    repo.me = { enrolled: false, eligible: true }
    render(<PartnerReseller partnerId="PTR-1009" />)
    fireEvent.click(await screen.findByRole('button', { name: 'Apply to resell' }))
    await vi.waitFor(() => expect(repo.calls).toEqual([['apply']]))
  })

  it('shows the overview with the tier still to go and the wholesale picture', async () => {
    enroll()
    render(<PartnerReseller partnerId="PTR-1009" />)
    expect(await screen.findByText('Earned this period')).toBeTruthy()
    expect(screen.getByText(/to go/)).toBeTruthy()
    expect(screen.getByText(/in wholesale charges this month/)).toBeTruthy()
  })

  it('lists customers by label and raises a dispute on a conflict', async () => {
    enroll()
    render(<PartnerReseller partnerId="PTR-1009" />)
    fireEvent.click(await screen.findByRole('tab', { name: /Customers/ }))
    expect(screen.getByText('Nairobi Logistics Ltd')).toBeTruthy()
    fireEvent.click(screen.getByRole('button', { name: 'Raise dispute' }))
    const drawer = await screen.findByRole('dialog')
    const send = within(drawer).getByRole('button', { name: 'Raise dispute' }) as HTMLButtonElement
    expect(send.disabled).toBe(true)
    fireEvent.change(within(drawer).getByLabelText('Why the customer is yours'), { target: { value: 'We referred them on 1 Dec' } })
    fireEvent.change(within(drawer).getByLabelText('Orders'), { target: { value: 'ORD-9001, ORD-9002' } })
    fireEvent.click(send)
    await vi.waitFor(() => expect(repo.calls[0]).toEqual(['dispute', 'C-2', ['ORD-9001', 'ORD-9002'], 'We referred them on 1 Dec', '']))
  })

  it('lists sales and disputes', async () => {
    enroll()
    render(<PartnerReseller partnerId="PTR-1009" />)
    fireEvent.click(await screen.findByRole('tab', { name: /Sales/ }))
    expect(screen.getByText('ORD-9001')).toBeTruthy()
    expect(screen.getByText('Not yet payable')).toBeTruthy()
    fireEvent.click(screen.getByRole('tab', { name: /Disputes/ }))
    expect(screen.getByText('Ours first')).toBeTruthy()
  })

  it('creates and retires links', async () => {
    enroll()
    render(<PartnerReseller partnerId="PTR-1009" />)
    fireEvent.click(await screen.findByRole('tab', { name: /Links/ }))
    expect(screen.getByText('BEACON-KE')).toBeTruthy()
    fireEvent.click(screen.getByRole('button', { name: 'Create link' }))
    const drawer = await screen.findByRole('dialog')
    fireEvent.change(within(drawer).getByLabelText('Label'), { target: { value: 'Mombasa' } })
    fireEvent.click(within(drawer).getByRole('button', { name: 'Create link' }))
    await vi.waitFor(() => expect(repo.calls[0]).toEqual(['create', 'Mombasa', 'home', null]))
    fireEvent.click(await screen.findByRole('button', { name: 'Retire' }))
    fireEvent.click(await screen.findByRole('button', { name: 'Retire link' }))
    await vi.waitFor(() => expect(repo.calls).toContainEqual(['retire', 'RL-1']))
  })

  it("says it couldn't load before the migration, with no figures", async () => {
    repo.me = null
    render(<PartnerReseller partnerId="PTR-1009" />)
    expect(await screen.findByText("Couldn't load the reseller programme")).toBeTruthy()
    expect(screen.queryByText('Earned this period')).toBeNull()
  })
})

describe('the referral code in the browser', () => {
  it('keeps a well-formed code until it is taken once', () => {
    expect(keepReferral('?ref=beacon-ke')).toBe('BEACON-KE')
    expect(takeReferral()).toBe('BEACON-KE')
    expect(takeReferral()).toBeNull()
    expect(keepReferral('?ref=a b')).toBeNull()
  })
})
