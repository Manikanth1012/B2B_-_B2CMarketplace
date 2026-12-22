/* Credit › Held gains a Reason column and Who owes us gains Overdue and Terms
   (spec 30) — and before 20261217100000, with no such columns, it is as it was. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, within } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({ fmtIn: (n: number, c: string) => `${c} ${n.toFixed(2)}`, book: { currencies: [], rates: [] } }),
}))
vi.mock('../../lib/riskRepo', () => ({ accountBands: async () => new Map() }))

const state = vi.hoisted(() => ({ book: null as unknown }))
vi.mock('../../lib/creditRepo', () => ({
  loadCreditBook: async () => state.book,
  releaseHold: vi.fn(),
}))

import { OperatorCredit } from './OperatorCredit'

const base = {
  account_id: 'ENT-1', company: 'Acme Logistics', currency: 'INR', credit_limit: 100000, deposit_held: 0,
  owed: 1000, committed: 0, exposure: 1000, headroom: 99000, over_limit: false, band: null, next_review: null,
}
const heldRow = {
  id: 'REQ-1', account_id: 'ENT-1', title: 'Gateways', amount: 5000, currency: 'INR', raised_on: '2026-12-01',
  credit_note: 'Held on credit. INV-9 was due on 01 Oct 2026 and is overdue.',
}

afterEach(cleanup)

describe('Credit and pay on account', () => {
  it('shows the hold reason, overdue invoices and terms', async () => {
    state.book = {
      positions: [{ ...base, overdue_count: 2, oldest_overdue_due: '2026-10-01', net_days: 45, on_account: 'hold', on_account_reason: 'overdue' }],
      assessments: [], security: [], sellers: [],
      held: [{ ...heldRow, credit_hold_reason: 'overdue' }],
    }
    render(<OperatorCredit />)
    const held = (await screen.findAllByText('REQ-1'))[0].closest('tr')!
    expect(screen.getByRole('columnheader', { name: 'Reason' })).toBeTruthy()
    expect(within(held).getByText('Overdue invoice')).toBeTruthy()
    expect(screen.getByRole('columnheader', { name: 'Overdue' })).toBeTruthy()
    expect(screen.getByRole('columnheader', { name: 'Terms' })).toBeTruthy()
    const acct = screen.getAllByText('Acme Logistics').map(e => e.closest('tr')!).find(r => within(r).queryByText('Net 45'))!
    expect(within(acct).getByText('2 overdue')).toBeTruthy()
    expect(within(acct).getByText(/oldest due/)).toBeTruthy()
  })

  it('names each reason', async () => {
    state.book = {
      positions: [{ ...base, overdue_count: 0, oldest_overdue_due: null, net_days: 30, on_account: 'ok', on_account_reason: null }],
      assessments: [], security: [], sellers: [],
      held: [
        { ...heldRow, id: 'REQ-1', credit_hold_reason: 'over_limit' },
        { ...heldRow, id: 'REQ-2', credit_hold_reason: 'refused_band' },
      ],
    }
    render(<OperatorCredit />)
    expect(within((await screen.findAllByText('REQ-1'))[0].closest('tr')!).getByText('Over limit')).toBeTruthy()
    expect(within(screen.getAllByText('REQ-2')[0].closest('tr')!).getByText('Credit refused')).toBeTruthy()
    expect(screen.getByText('none')).toBeTruthy()
  })

  it('is as it was before the migration', async () => {
    state.book = { positions: [base], assessments: [], security: [], sellers: [], held: [heldRow] }
    render(<OperatorCredit />)
    await screen.findAllByText('REQ-1')
    expect(screen.queryByRole('columnheader', { name: 'Reason' })).toBeNull()
    expect(screen.queryByRole('columnheader', { name: 'Overdue' })).toBeNull()
    expect(screen.queryByRole('columnheader', { name: 'Terms' })).toBeNull()
  })
})
