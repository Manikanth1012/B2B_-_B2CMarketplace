/* Disputes desk (spec 33): a case raised under buyer protection shows a
   "Buyer protection" badge, and its close opens the decision drawer rather
   than closing the case without the money. Repos mocked. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({ fmtIn: (n: number, c: string) => `${c} ${n.toFixed(2)}`, book: { rates: [], currencies: [] } }),
}))
const repo = vi.hoisted(() => ({
  book: null as unknown,
  close: vi.fn(async () => ({ ok: true })),
  items: vi.fn(async () => ({ ok: true, value: [{ item_id: 'i1', product_name: 'Sensor', quantity: 1, total: 100 }] })),
  decide: vi.fn(async () => ({ ok: true, value: {} })),
}))
vi.mock('../../lib/disputesRepo', () => ({
  loadDisputeBook: async () => repo.book, closeDispute: repo.close, reassign: vi.fn(), addDetail: vi.fn(),
}))
vi.mock('../../lib/protectionRepo', () => ({ loadScopeItems: repo.items, decideProtection: repo.decide }))

import { OperatorDisputes } from './OperatorDisputes'

afterEach(() => { cleanup(); vi.clearAllMocks() })

const today = new Date().toISOString().slice(0, 10)
const CASE = {
  id: 'DSP-2301', kind: 'order', subject_ref: 'PRT-1001', partner_id: 'PTR-1004', account_id: null, order_ref: 'ORD-1',
  product_id: 'p1', category_id: 'iot', reason: 'Not as described (buyer protection)', detail: 'Cracked screen on arrival',
  claimant: 'The shopper', raised: today, amount: 100, currency: 'INR', owner: 'marketplace', status: 'awaiting_marketplace',
  due_on: today, outcome: null, resolution: null, resolved_on: null, sort_order: 1, protection_id: 'PRT-1001',
}

describe('OperatorDisputes, buyer protection', () => {
  it('badges the case and decides it in the protection drawer', async () => {
    repo.book = { disputes: [CASE], flagged: [], subjects: [] }
    render(<OperatorDisputes />)
    const row = (await screen.findAllByText('DSP-2301')).map(e => e.closest('tr')).find(r => r && within(r).queryByRole('button', { name: /Work it/ }))!
    expect(within(row).getByText('Buyer protection')).toBeTruthy()
    fireEvent.click(within(row).getByRole('button', { name: /Work it/ }))
    expect(await screen.findByText('Raised under buyer protection')).toBeTruthy()
    expect(screen.queryByRole('button', { name: 'Decide it' })).toBeNull()
    fireEvent.click(screen.getByRole('button', { name: 'Close – decide it' }))
    expect(await screen.findByText(/Sensor × 1/)).toBeTruthy()
    fireEvent.change(screen.getByLabelText(/Why/), { target: { value: 'Photos show it arrived intact.' } })
    fireEvent.click(screen.getByRole('button', { name: 'Record the decision' }))
    await waitFor(() => expect(repo.decide).toHaveBeenCalledWith('PRT-1001', 'upheld_seller', null, 'Photos show it arrived intact.'))
    expect(repo.close).not.toHaveBeenCalled()
  })

  it('keeps the desk decision for an ordinary case', async () => {
    repo.book = { disputes: [{ ...CASE, id: 'DSP-2302', protection_id: null }], flagged: [], subjects: [] }
    render(<OperatorDisputes />)
    const row = (await screen.findAllByText('DSP-2302')).map(e => e.closest('tr')).find(r => r && within(r).queryByRole('button', { name: /Work it/ }))!
    expect(within(row).queryByText('Buyer protection')).toBeNull()
    fireEvent.click(within(row).getByRole('button', { name: /Work it/ }))
    expect(await screen.findByRole('button', { name: 'Decide it' })).toBeTruthy()
  })
})
