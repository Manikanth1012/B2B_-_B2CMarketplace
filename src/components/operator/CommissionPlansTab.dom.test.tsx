/* Operator › Partners › Commission plans (spec 23): plans by category with
   their ladder and seller count; a new plan from the drawer; a plan in use is
   saved as a new version; retire asks why. The repo is mocked. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
const repo = vi.hoisted(() => ({
  book: null as unknown,
  save: vi.fn(async (): Promise<{ ok: true; value: { id: string; versioned: boolean; proposed: number; from?: string } }> =>
    ({ ok: true, value: { id: 'CP-IOT-v2', versioned: true, from: 'CP-IOT', proposed: 2 } })),
  retire: vi.fn(async () => ({ ok: true, value: { id: 'CP-IOT', withdrawn: 0 } })),
  /* The database's in-use rule, statements included (M8). */
  inUse: vi.fn(async (id: string) => ({ ok: true, value: id !== 'CP-FRESH' })),
}))
vi.mock('../../lib/commissionRepo', () => ({
  loadPlansBook: async () => repo.book,
  savePlan: repo.save,
  retirePlan: repo.retire,
  planInUse: repo.inUse,
}))

import { CommissionPlansTab } from './CommissionPlansTab'

afterEach(() => { cleanup(); vi.clearAllMocks() })

const PLAN = (id: string, over: Record<string, unknown> = {}) => ({
  id, name: `Plan ${id}`, category_id: 'iot', model: 'Commission on sale', base_rate: 11,
  tiers: [{ from: 0, rate: 11 }, { from: 200000, rate: 9 }], fees: 'None', payment_fee_pct: 0, payment_fee_flat: 0,
  cycle: 'Monthly, net 30', hold: 'None', sort_order: 1, supersedes: null, retired_at: null, ...over,
})

function seed() {
  repo.book = {
    ok: true,
    value: {
      plans: [PLAN('CP-IOT'), PLAN('CP-OLD', { retired_at: '2026-11-01T00:00:00Z' }), PLAN('CP-ALL', { category_id: null, sort_order: 2 }),
        PLAN('CP-FRESH', { sort_order: 3 })],
      categories: [{ id: 'iot', name: 'IoT', sort_order: 1 }],
      rows: [{ partner_id: 'P1', plan_id: 'CP-IOT', state: 'accepted' }, { partner_id: 'P2', plan_id: 'CP-IOT', state: 'accepted' }],
      partners: [{ id: 'P1', plan_id: 'CP-IOT' }, { id: 'P3', plan_id: 'CP-ALL' }],
    },
  }
}

const rowOf = (name: string) => screen.getAllByRole('row').find(r => r.querySelector('td strong')?.textContent === name)!

describe('CommissionPlansTab', () => {
  it('says the migration is not applied rather than showing nothing', async () => {
    repo.book = { ok: false, missing: true, error: 'relation does not exist' }
    render(<CommissionPlansTab />)
    expect(await screen.findByText('Commission plans are not managed here yet')).toBeTruthy()
  })

  it('lists the offered plans with their ladder and sellers, hiding retired ones until asked', async () => {
    seed()
    render(<CommissionPlansTab />)
    await screen.findByRole('button', { name: 'New plan' })
    const iot = rowOf('Plan CP-IOT')
    expect(within(iot).getByText('11% from the first sale · 9% from $200,000')).toBeTruthy()
    expect(within(iot).getByText('2')).toBeTruthy()
    expect(within(rowOf('Plan CP-ALL')).getByText('Every category')).toBeTruthy()
    expect(screen.queryByText('Plan CP-OLD')).toBeNull()
    fireEvent.click(screen.getByRole('button', { name: 'Show retired and old versions' }))
    expect(within(rowOf('Plan CP-OLD')).getByText('Retired')).toBeTruthy()
  })

  it('saves a plan in use as a new version, with the first step as the base rate', async () => {
    seed()
    render(<CommissionPlansTab />)
    await screen.findByRole('button', { name: 'New plan' })
    fireEvent.click(within(rowOf('Plan CP-IOT')).getByRole('button', { name: /Edit/ }))
    const drawer = await screen.findByRole('dialog', { name: 'Edit Plan CP-IOT' })
    expect(within(drawer).getByText(/This plan is in use/)).toBeTruthy()
    expect(repo.inUse).toHaveBeenCalledWith('CP-IOT')
    /* Two decimals, as the database keeps it. */
    fireEvent.change(within(drawer).getByLabelText('Base rate %'), { target: { value: '12.345' } })
    fireEvent.click(within(drawer).getByRole('button', { name: 'Save as new version' }))
    await waitFor(() => expect(repo.save).toHaveBeenCalledWith(expect.objectContaining({
      id: 'CP-IOT', base_rate: 12.35, tiers: [{ from: 0, rate: 12.35 }, { from: 200000, rate: 9 }],
    })))
  })

  it('changes a plan in use in place when the rate does not move', async () => {
    seed()
    repo.save.mockResolvedValueOnce({ ok: true, value: { id: 'CP-IOT', versioned: false, proposed: 0 } })
    render(<CommissionPlansTab />)
    await screen.findByRole('button', { name: 'New plan' })
    fireEvent.click(within(rowOf('Plan CP-IOT')).getByRole('button', { name: /Edit/ }))
    const drawer = await screen.findByRole('dialog', { name: 'Edit Plan CP-IOT' })
    /* In use, so its category is fixed, and the drawer says why. */
    expect((within(drawer).getByRole('combobox', { name: /^Category/ }) as HTMLButtonElement).disabled).toBe(true)
    expect(within(drawer).getByText(/Fixed while the plan is in use/)).toBeTruthy()
    fireEvent.change(within(drawer).getByLabelText(/^Cycle/), { target: { value: 'Quarterly, net 30' } })
    expect(within(drawer).queryByRole('button', { name: 'Save as new version' })).toBeNull()
    fireEvent.click(within(drawer).getByRole('button', { name: 'Save plan' }))
    await waitFor(() => expect(repo.save).toHaveBeenCalledWith(expect.objectContaining({ id: 'CP-IOT', cycle: 'Quarterly, net 30' })))
  })

  it('asks the database whether a plan is in use, and says so only when it is', async () => {
    seed()
    render(<CommissionPlansTab />)
    await screen.findByRole('button', { name: 'New plan' })
    fireEvent.click(within(rowOf('Plan CP-FRESH')).getByRole('button', { name: /Edit/ }))
    const drawer = await screen.findByRole('dialog', { name: 'Edit Plan CP-FRESH' })
    await waitFor(() => expect(within(drawer).queryByText(/This plan is in use/)).toBeNull())
    fireEvent.change(within(drawer).getByLabelText('Base rate %'), { target: { value: '12' } })
    expect(within(drawer).getByRole('button', { name: 'Save plan' })).toBeTruthy()
  })

  it('refuses a ladder that does not ascend before sending it', async () => {
    seed()
    render(<CommissionPlansTab />)
    await screen.findByRole('button', { name: 'New plan' })
    fireEvent.click(screen.getByRole('button', { name: 'New plan' }))
    const drawer = await screen.findByRole('dialog', { name: 'New commission plan' })
    fireEvent.change(within(drawer).getByLabelText(/^Name/), { target: { value: 'IoT special' } })
    fireEvent.change(within(drawer).getByLabelText('Base rate %'), { target: { value: '10' } })
    fireEvent.click(within(drawer).getByRole('button', { name: 'Add a step' }))
    fireEvent.change(within(drawer).getByLabelText('From (step 2)'), { target: { value: '0' } })
    fireEvent.change(within(drawer).getByLabelText('Rate %'), { target: { value: '8' } })
    fireEvent.click(within(drawer).getByRole('button', { name: 'Add plan' }))
    expect(await within(drawer).findByText('Each step starts above the one before.')).toBeTruthy()
    expect(repo.save).not.toHaveBeenCalled()
  })

  it('retires a plan only with a reason', async () => {
    seed()
    render(<CommissionPlansTab />)
    await screen.findByRole('button', { name: 'New plan' })
    fireEvent.click(within(rowOf('Plan CP-IOT')).getByRole('button', { name: /Retire/ }))
    const confirm = await screen.findByRole('button', { name: 'Retire plan' }) as HTMLButtonElement
    expect(confirm.disabled).toBe(true)
    fireEvent.change(screen.getByRole('textbox'), { target: { value: 'Replaced by the 2027 ladder.' } })
    fireEvent.click(confirm)
    await waitFor(() => expect(repo.retire).toHaveBeenCalledWith('CP-IOT', 'Replaced by the 2027 ladder.'))
  })
})
