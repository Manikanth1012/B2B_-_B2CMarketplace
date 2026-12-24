/* Operator › Buyer protection (spec 33): each tab, the decision drawer for
   each outcome, terms editing with validation, the state before the
   migration, and Not yet settled leaving protection holds out. Repos mocked. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({ useMarket: () => ({ fmtIn: (n: number, c: string) => `${c} ${n.toFixed(2)}` }) }))
const repo = vi.hoisted(() => ({
  queue: null as unknown,
  terms: null as unknown,
  items: vi.fn(async () => ({ ok: true, value: [{ item_id: 'i1', product_name: 'Sensor', quantity: 1, total: 100 }] })),
  decide: vi.fn(async () => ({ ok: true, value: {} })),
  save: vi.fn(async () => ({ ok: true, value: { switched_on: true, sellers_told: 3 } })),
  holdIds: new Set<string>(),
  book: null as unknown,
}))
vi.mock('../../lib/protectionRepo', () => ({
  loadQueue: async () => repo.queue, loadTerms: async () => repo.terms, loadScopeItems: repo.items,
  decideProtection: repo.decide, saveProtectionTerms: repo.save, loadProtectionHoldIds: async () => repo.holdIds,
}))
vi.mock('../../lib/settlementHoldsRepo', async () => {
  const real = await vi.importActual<typeof import('../../lib/settlementHoldsRepo')>('../../lib/settlementHoldsRepo')
  return { ...real, loadNotYetSettled: async () => repo.book }
})

import { OperatorProtection } from './OperatorProtection'
import { NotYetSettled } from './NotYetSettled'

afterEach(() => { cleanup(); vi.clearAllMocks() })

const ROW = (over: Record<string, unknown>) => ({
  id: 'PRT-1', order_id: 'o1', order_ref: 'ORD-1', part_id: 'ORD-1-1', partner_id: 'PTR-1004', partner_name: 'Nimbus Sensors',
  account_id: null, market: 'IN', currency: 'INR', kind: 'shipped', funding: 'prepaid', amount: 100,
  fulfilled_on: '2026-12-20', protected_until: '2026-12-27', state: 'protected', dispute_id: null, dispute_due: null,
  dispute_status: null, dispute_outcome: null, reason: null, released_on: null, released_how: null,
  buyer: 'P. R.', dispute_reason: null, dispute_detail: null, ...over,
})

function seed() {
  repo.queue = { ok: true, value: [
    ROW({ id: 'PRT-1', order_ref: 'ORD-P1' }),
    ROW({ id: 'PRT-2', order_ref: 'ORD-D1', state: 'disputed', dispute_id: 'DSP-2301', dispute_due: '2026-12-24',
          dispute_reason: 'Not as described (buyer protection)', dispute_detail: 'Cracked screen on arrival' }),
    ROW({ id: 'PRT-3', order_ref: 'ORD-R1', state: 'released', released_on: '2026-12-22', released_how: 'window' }),
  ] }
  repo.terms = { ok: true, value: [
    { market: 'IN', enabled: false, shipped_days: 0, activated_days: 0, decide_days: 5, updated_by: 'Seeded by spec 33', updated_at: null },
  ] }
}

describe('OperatorProtection', () => {
  it('says the migration is not applied rather than showing nothing', async () => {
    repo.queue = { ok: false, missing: true, error: 'relation does not exist' }
    repo.terms = { ok: false, missing: true, error: 'relation does not exist' }
    render(<OperatorProtection today="2026-12-24" />)
    expect(await screen.findByText(/Buyer protection is not set up yet/)).toBeTruthy()
  })

  it('shows the KPIs and the disputed queue, and decides through the drawer', async () => {
    seed()
    render(<OperatorProtection today="2026-12-24" />)
    expect(await screen.findByText('Due to decide today')).toBeTruthy()
    const row = screen.getByText('ORD-D1').closest('tr')!
    expect(within(row).getByText(/Cracked screen/)).toBeTruthy()
    fireEvent.click(within(row).getByRole('button', { name: 'Decide' }))
    expect(await screen.findByText(/Sensor × 1/)).toBeTruthy()
    // A note is required.
    fireEvent.click(screen.getByRole('button', { name: 'Record the decision' }))
    expect(await screen.findByText(/Say why/)).toBeTruthy()
    // Refund in part: the default is the full amount, never more than the item.
    fireEvent.click(screen.getByLabelText('Refund in part'))
    fireEvent.change(screen.getByLabelText('Refund for Sensor'), { target: { value: '120' } })
    expect(screen.getByText(/a refund cannot be more/)).toBeTruthy()
    fireEvent.change(screen.getByLabelText('Refund for Sensor'), { target: { value: '40' } })
    fireEvent.change(screen.getByLabelText(/Why/), { target: { value: 'A cable was missing.' } })
    fireEvent.click(screen.getByRole('button', { name: 'Record the decision' }))
    await waitFor(() => expect(repo.decide).toHaveBeenCalledWith('PRT-2', 'partial', [{ item: 'i1', amount: 40 }], 'A cable was missing.'))
  })

  it('records a part refund of every item in full as a refund in full', async () => {
    seed()
    render(<OperatorProtection today="2026-12-24" />)
    fireEvent.click(within((await screen.findByText('ORD-D1')).closest('tr')!).getByRole('button', { name: 'Decide' }))
    await screen.findByText(/Sensor × 1/)
    fireEvent.click(screen.getByLabelText('Refund in part'))
    expect(screen.getByText(/recorded as a refund in full/)).toBeTruthy()
    fireEvent.change(screen.getByLabelText(/Why/), { target: { value: 'All back.' } })
    fireEvent.click(screen.getByRole('button', { name: 'Record the decision' }))
    await waitFor(() => expect(repo.decide).toHaveBeenCalledWith('PRT-2', 'refunded', null, 'All back.'))
  })

  it('sends the other outcomes without amounts', async () => {
    seed()
    render(<OperatorProtection today="2026-12-24" />)
    for (const [label, outcome] of [['Release to the seller', 'upheld_seller'], ['Refund in full', 'refunded'], ['Send again', 'redelivered']] as const) {
      fireEvent.click(within((await screen.findByText('ORD-D1')).closest('tr')!).getByRole('button', { name: 'Decide' }))
      await screen.findByText(/Sensor × 1/)
      fireEvent.click(screen.getByLabelText(label))
      fireEvent.change(screen.getByLabelText(/Why/), { target: { value: 'Decided.' } })
      fireEvent.click(screen.getByRole('button', { name: 'Record the decision' }))
      await waitFor(() => expect(repo.decide).toHaveBeenLastCalledWith('PRT-2', outcome, null, 'Decided.'))
    }
  })

  it('lists the live windows and what was released, with how', async () => {
    seed()
    render(<OperatorProtection today="2026-12-24" />)
    fireEvent.click(await screen.findByRole('tab', { name: /Protected/ }))
    expect(screen.getByText('ORD-P1')).toBeTruthy()
    expect(screen.getByLabelText('Seller')).toBeTruthy()
    fireEvent.click(screen.getByRole('tab', { name: 'Released' }))
    expect(screen.getByText('ORD-R1')).toBeTruthy()
    expect(screen.getByText('Window passed')).toBeTruthy()
  })

  it('edits terms, refuses a bad window, and says when sellers were told', async () => {
    seed()
    render(<OperatorProtection today="2026-12-24" />)
    fireEvent.click(await screen.findByRole('tab', { name: 'Terms' }))
    fireEvent.click(screen.getByRole('switch'))
    expect((screen.getByLabelText('Shipped days for IN') as HTMLInputElement).value).toBe('7')
    fireEvent.change(screen.getByLabelText('Shipped days for IN'), { target: { value: '45' } })
    fireEvent.click(screen.getByRole('button', { name: 'Save' }))
    expect(await screen.findByText(/0 to 30 days/)).toBeTruthy()
    expect(repo.save).not.toHaveBeenCalled()
    fireEvent.change(screen.getByLabelText('Shipped days for IN'), { target: { value: '7' } })
    fireEvent.click(screen.getByRole('button', { name: 'Save' }))
    await waitFor(() => expect(repo.save).toHaveBeenCalledWith(expect.objectContaining({ market: 'IN', enabled: true, shipped_days: 7, activated_days: 2 })))
  })
})

describe('NotYetSettled with buyer protection', () => {
  it('leaves protection holds out of the held list and links to Buyer protection', async () => {
    repo.holdIds = new Set(['SL-P'])
    const base = { partner_id: null, held_for: 'PTR-1004', product_name: 'Sensor', source: 'order', gross: 0, net: 0, refunds: 0,
                   orig_currency: 'INR', orig_gross: 100, occurred_on: '2026-12-20', late_from: null }
    repo.book = { ok: true, value: {
      held: [{ ...base, id: 'SL-P', order_ref: 'ORD-PROT', held_reason: 'Held under buyer protection until 27 Dec 2026.' },
             { ...base, id: 'SL-H', order_ref: 'ORD-RATE', held_reason: 'No USD rate for INR.' }],
      late: [], faults: [], partners: {},
    } }
    const open = vi.fn()
    render(<NotYetSettled onOpenProtection={open} />)
    expect(await screen.findByText('ORD-RATE')).toBeTruthy()
    expect(screen.queryByText('ORD-PROT')).toBeNull()
    expect(screen.getByText('1 line is under buyer protection')).toBeTruthy()
    fireEvent.click(screen.getByRole('button', { name: 'See Buyer protection' }))
    expect(open).toHaveBeenCalled()
    repo.holdIds = new Set()
  })
})
