/* Operator › Commission plans (spec 35): the Kind filter, and Recurring
   months on a payout plan. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react'
import { chooseOption } from '../ui/Dropdown.testing'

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
  id, name: `Plan ${id}`, category_id: null, model: 'Commission on sale', base_rate: 11,
  tiers: [{ from: 0, rate: 11 }], fees: 'None', payment_fee_pct: 0, payment_fee_flat: 0,
  cycle: 'Monthly, net 30', hold: 'None', sort_order: 1, supersedes: null, retired_at: null, kind: 'take', recurring_months: null, ...over,
})

describe('commission plans by kind', () => {
  it('filters take and payout plans, and saves a payout plan with its recurring months', async () => {
    repo.book = { ok: true, value: {
      plans: [PLAN('CP-TAKE'), PLAN('CP-CHAN-STD', { name: 'Channel — standard', kind: 'payout', recurring_months: 12, base_rate: 4, tiers: [{ from: 0, rate: 4 }] })],
      categories: [], rows: [], partners: [] } }
    render(<CommissionPlansTab />)
    expect((await screen.findAllByText('Channel — standard')).length).toBeGreaterThan(0)
    expect(screen.getByText('Payout · 12 months')).toBeTruthy()
    chooseOption(screen.getByRole('combobox', { name: 'Kind' }), 'payout')
    expect(screen.queryByText('Plan CP-TAKE')).toBeNull()
    chooseOption(screen.getByRole('combobox', { name: 'Kind' }), 'take')
    expect(screen.queryAllByText('Channel — standard')).toHaveLength(0)

    fireEvent.click(screen.getByRole('button', { name: 'New plan' }))
    const drawer = await screen.findByRole('dialog')
    chooseOption(within(drawer).getByRole('combobox', { name: 'Kind' }), 'payout')
    fireEvent.change(within(drawer).getByLabelText('Recurring months'), { target: { value: '6' } })
    const inputs = within(drawer).getAllByRole('textbox')
    fireEvent.change(inputs[0], { target: { value: 'Channel — six months' } })
    fireEvent.change(within(drawer).getByLabelText('Base rate %'), { target: { value: '3' } })
    fireEvent.click(within(drawer).getByRole('button', { name: 'Add plan' }))
    await waitFor(() => expect(repo.save).toHaveBeenCalled())
    expect((repo.save.mock.calls[0] as unknown[])[0]).toEqual(expect.objectContaining({ kind: 'payout', recurring_months: 6, base_rate: 3 }))
  })
})
