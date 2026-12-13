/* Commission by category (spec 23): the seller accepts, the desk sees what
   keeps Agreements from clearing, and nothing shows before the migration.
   CI has no Supabase keys, so the repo is mocked. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react'

vi.mock('../lib/supabase', () => ({ supabase: {} }))
const repo = vi.hoisted(() => ({
  book: null as unknown,
  accept: vi.fn(async () => ({ ok: true, value: { id: 'PCP-2', effective_from: '2026-12-06' } })),
  propose: vi.fn(async () => ({ ok: true, value: 'PCP-9' })),
  waive: vi.fn(async () => ({ ok: true, value: { partner_id: 'PTR-1' } })),
  confirm: vi.fn(async () => ({ ok: true, value: { partner_id: 'PTR-1', confirmed: true } })),
  revoke: vi.fn(async () => ({ ok: true, value: { partner_id: 'PTR-1' } })),
  withdraw: vi.fn(async () => ({ ok: true, value: { id: 'PCP-2' } })),
}))
vi.mock('../lib/commissionRepo', () => ({
  loadCategoryPlans: async () => repo.book,
  acceptProposal: repo.accept,
  proposePlan: repo.propose,
  waiveAgreements: repo.waive,
  confirmWaiver: repo.confirm,
  revokeWaiver: repo.revoke,
  withdrawProposal: repo.withdraw,
}))

import { CategoryPlansPanel } from './CategoryPlansPanel'

afterEach(() => { cleanup(); vi.clearAllMocks() })

/** The table row for a category: its first cell names it (the buttons repeat the name for screen readers). */
async function rowOf(name: string): Promise<HTMLElement> {
  let found: HTMLElement | undefined
  await waitFor(() => {
    found = screen.getAllByRole('row').find(r => r.querySelector('td strong')?.textContent === name)
    expect(found, `no row for ${name}`).toBeTruthy()
  })
  return found!
}

const PLAN = (id: string, over: Record<string, unknown> = {}) => ({
  id, name: `Plan ${id}`, category_id: 'iot', model: 'Commission on sale', base_rate: 11,
  tiers: [{ from: 0, rate: 11 }, { from: 200000, rate: 9 }], fees: 'None', payment_fee_pct: 0, payment_fee_flat: 0,
  cycle: 'Monthly, net 30', hold: 'None', sort_order: 1, supersedes: null, retired_at: null, ...over,
})
const ROW = (over: Record<string, unknown>) => ({
  id: 'PCP-1', partner_id: 'PTR-1', category_id: 'iot', plan_id: 'A', state: 'accepted', proposed_by: 'Desk',
  proposed_at: '2026-01-01T00:00:00Z', accepted_by: 'Nimbus', accepted_at: '2026-01-02T00:00:00Z',
  accepted_on_behalf: false, accept_note: null, effective_from: '2026-01-02', ended_at: null, note: null,
  withdrawn_by: null, withdrawn_at: null, withdraw_note: null, ...over,
})

function seed(over: Record<string, unknown> = {}) {
  repo.book = {
    ok: true,
    value: {
      partnerId: 'PTR-1', ownPlanId: 'A',
      rows: [ROW({}), ROW({ id: 'PCP-2', state: 'proposed', plan_id: 'B', accepted_at: null, accepted_by: null, effective_from: '2027-01-01' })],
      requested: ['iot', 'device'],
      plans: [PLAN('A'), PLAN('B', { base_rate: 8, tiers: [{ from: 0, rate: 8 }] }), PLAN('D', { category_id: 'device' })],
      categories: [{ id: 'iot', name: 'IoT', sort_order: 1 }, { id: 'device', name: 'Devices', sort_order: 2 }],
      volume: 1000, recorded: {}, unmatched: [], waiver: null,
      ...over,
    },
  }
}

describe('CategoryPlansPanel', () => {
  it('renders nothing before the migration', async () => {
    repo.book = { ok: false, missing: true, error: 'relation does not exist' }
    const { container } = render(<CategoryPlansPanel partnerId="PTR-1" mode="seller" />)
    await waitFor(() => expect(screen.queryByText(/Loading commission/)).toBeNull())
    expect(container.textContent).toBe('')
  })

  it('shows the seller each category, its plan and rate, and lets them accept what is waiting', async () => {
    seed()
    render(<CategoryPlansPanel partnerId="PTR-1" mode="seller" />)
    expect(await screen.findByText('1 proposal waiting for you')).toBeTruthy()
    const iot = await rowOf('IoT')
    expect(within(iot).getByText('Plan A')).toBeTruthy()
    expect(within(iot).getByText('11%')).toBeTruthy()
    expect(within(iot).getByText('agreed ladder')).toBeTruthy()
    expect(within(iot).getByText('Proposal waiting')).toBeTruthy()
    /* The proposal's rate effect, at the seller's trailing gross. */
    expect(within(iot).getByText('11% now → 8% at $1,000 trailing twelve-month gross')).toBeTruthy()
    const devices = await rowOf('Devices')
    expect(within(devices).getByText('Seller\'s plan')).toBeTruthy()
    /* The seller never sees the operator's actions. */
    expect(screen.queryByRole('button', { name: /Propose/ })).toBeNull()
    fireEvent.click(within(iot).getByRole('button', { name: /Accept/ }))
    fireEvent.click(await screen.findByRole('button', { name: 'Accept plan' }))
    await waitFor(() => expect(repo.accept).toHaveBeenCalledWith('PCP-2', null))
  })

  it('tells the desk what keeps Agreements from clearing, and records a waiver with a reason', async () => {
    seed({ ownPlanId: null })
    render(<CategoryPlansPanel partnerId="PTR-1" mode="desk" />)
    expect(await screen.findByText('Agreements cannot clear yet')).toBeTruthy()
    expect(screen.getByText(/No plan is accepted for Devices/)).toBeTruthy()
    fireEvent.click(screen.getByRole('button', { name: 'Record a waiver' }))
    const confirm = await screen.findByRole('button', { name: 'Record the waiver' }) as HTMLButtonElement
    expect(confirm.disabled).toBe(true)
    fireEvent.change(screen.getByRole('textbox'), { target: { value: 'Board approved, schedule follows.' } })
    fireEvent.click(confirm)
    await waitFor(() => expect(repo.waive).toHaveBeenCalledWith('PTR-1', 'Board approved, schedule follows.'))
  })

  it('shows a carried-over category at its recorded rate, and says when its plan is for another category', async () => {
    seed({
      rows: [ROW({ id: 'PCP-S', category_id: 'device', plan_id: 'A', seeded: true })],
      recorded: { device: 9.5 },
    })
    render(<CategoryPlansPanel partnerId="PTR-1" mode="operator" />)
    const devices = await rowOf('Devices')
    expect(within(devices).getByText('9.5%')).toBeTruthy()
    expect(within(devices).getByText('as recorded')).toBeTruthy()
    expect(within(devices).getByText(/carried over; the plan is for IoT/)).toBeTruthy()
    expect(within(devices).getByText('Carried over from the seller\'s plan')).toBeTruthy()
  })

  it('names an application answer that matches no category', async () => {
    seed({ unmatched: ['Drones'] })
    render(<CategoryPlansPanel partnerId="PTR-1" mode="desk" />)
    expect(await screen.findByText('The application names a category that does not exist')).toBeTruthy()
    expect(screen.getByText(/“Drones”/)).toBeTruthy()
  })

  it('needs a second operator to confirm a waiver, and lets one be revoked', async () => {
    seed({ waiver: { reason: 'Board approved', waived_by: 'Anika', waived_at: '2026-12-10T10:00:00Z', confirmed_by: null, confirmed_at: null } })
    render(<CategoryPlansPanel partnerId="PTR-1" mode="desk" />)
    expect(await screen.findByText('A waiver is waiting for a second operator')).toBeTruthy()
    fireEvent.click(screen.getByRole('button', { name: 'Confirm the waiver' }))
    await waitFor(() => expect(repo.confirm).toHaveBeenCalledWith('PTR-1'))
    fireEvent.click(screen.getByRole('button', { name: 'Revoke the waiver' }))
    const dialog = await screen.findByRole('dialog', { name: 'Revoke the commission waiver' })
    fireEvent.change(within(dialog).getByRole('textbox'), { target: { value: 'Schedule signed after all.' } })
    fireEvent.click(within(dialog).getByRole('button', { name: 'Revoke the waiver' }))
    await waitFor(() => expect(repo.revoke).toHaveBeenCalledWith('PTR-1', 'Schedule signed after all.'))
  })

  it('lets the operator propose only plans that fit the category, showing the rate effect', async () => {
    seed()
    render(<CategoryPlansPanel partnerId="PTR-1" mode="operator" />)
    const devices = await rowOf('Devices')
    fireEvent.click(within(devices).getByRole('button', { name: /^Propose/ }))
    const drawer = await screen.findByRole('dialog', { name: 'Propose a commission plan' })
    /* Plan A is for IoT, so the only plan offered for Devices is D. */
    expect(within(drawer).getByRole('combobox', { name: /^Plan/ }).textContent).toMatch(/Plan D \(D\)/)
    expect(within(drawer).getByLabelText('Rate effect').textContent).toMatch(/\$1,000\): 11% now → 11%/)
    fireEvent.click(within(drawer).getByRole('button', { name: 'Propose' }))
    await waitFor(() => expect(repo.propose).toHaveBeenCalledWith(expect.objectContaining({ partnerId: 'PTR-1', categoryId: 'device', planId: 'D' })))
  })
})
