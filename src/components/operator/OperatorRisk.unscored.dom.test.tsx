/* A scoring fault leaves a trace on the order, and the Risk screen lists it
   (20261128100000). */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({ fmtIn: (n: number, c: string) => `${c} ${n.toFixed(2)}` }),
}))
const book = vi.hoisted(() => ({ value: null as unknown }))
vi.mock('../../lib/riskRepo', () => ({
  loadRiskBook: async () => ({ ok: true, value: book.value }),
  decideHeldOrder: vi.fn(), updateRiskRule: vi.fn(), setRiskBands: vi.fn(), rescoreAccounts: vi.fn(),
}))

import { OperatorRisk } from './OperatorRisk'

const base = {
  held: [], flagged: [], accounts: [], rules: [], changes: [],
  bands: { order: { review_at: 40, hold_at: 70 }, account: { review_at: 40, hold_at: 70 } },
}

afterEach(cleanup)

describe('orders that could not be scored', () => {
  it('lists each with its fault on a "Not scored" tab', async () => {
    book.value = {
      ...base,
      unscored: [{
        order_ref: 'ORD-2001', buyer: 'Priya Raman', total: 1200, currency: 'INR', status: 'placed',
        fault: 'division by zero (22012)', at: '2026-11-27T10:00:00Z',
      }],
    }
    const user = userEvent.setup()
    render(<OperatorRisk />)
    await user.click(await screen.findByRole('tab', { name: 'Not scored (1)' }))
    const row = screen.getByText('ORD-2001').closest('tr')!
    expect(within(row).getByText(/division by zero \(22012\)/)).toBeTruthy()
    expect(within(row).getByText('INR 1200.00')).toBeTruthy()
    expect(within(row).getByText('placed')).toBeTruthy()
  })

  it('says every order was scored when none failed', async () => {
    book.value = { ...base, unscored: [] }
    const user = userEvent.setup()
    render(<OperatorRisk />)
    await user.click(await screen.findByRole('tab', { name: 'Not scored (0)' }))
    expect(screen.getByText(/Every order paid for in the last 30 days was scored/)).toBeTruthy()
  })
})
