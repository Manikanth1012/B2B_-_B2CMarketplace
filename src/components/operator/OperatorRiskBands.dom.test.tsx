/* Accounts and Credit show an account's risk band in words ("High risk"),
   never the raw value ("high") (spec 17, decision 6; 20261128100000), and a
   shopper row shows its own band. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({
    fmtIn: (n: number, c: string) => `${c} ${n.toFixed(2)}`,
    book: { currencies: [], rates: [] },
  }),
}))
vi.mock('../../lib/riskRepo', () => ({
  accountBands: async (kind: string) => (kind === 'shopper'
    ? new Map([['U-1', { score: 10, band: 'low' }]])
    : new Map([['ENT-1', { score: 75, band: 'high' }]])),
}))
vi.mock('../../lib/accountsRepo', () => ({
  loadAccountBook: async () => ({
    accounts: [{
      id: 'ENT-1', company: 'Acme Logistics', market: 'IN', segment: 'Mid-market', industry: null,
      status: 'active', terms: 'Net 30', currency: 'INR',
    }],
    steps: [], credit: [], waiting: 0, waitingApps: [],
    shoppers: [
      { id: 'CP-1', user_id: 'U-1', name: 'Asha Menon', email: null, market: 'IN', currency: 'INR', tier: null, points: 0, joined: null },
      { id: 'CP-2', user_id: null, name: 'Ravi Kumar', email: null, market: 'IN', currency: 'INR', tier: null, points: 0, joined: null },
    ],
  }),
}))
vi.mock('../../lib/creditRepo', () => ({
  loadCreditBook: async () => ({
    positions: [{
      account_id: 'ENT-1', company: 'Acme Logistics', currency: 'INR', credit_limit: 100000, deposit_held: 0,
      owed: 1000, committed: 0, exposure: 1000, headroom: 99000, over_limit: false, band: null, next_review: null,
    }],
    assessments: [], security: [], sellers: [], held: [],
  }),
  releaseHold: vi.fn(),
}))

import { OperatorAccounts } from './OperatorAccounts'
import { OperatorCredit } from './OperatorCredit'

afterEach(cleanup)

describe('an account risk band, in words', () => {
  it('reads "High risk" on Accounts', async () => {
    render(<OperatorAccounts />)
    expect(await screen.findByText('High risk')).toBeTruthy()
    expect(screen.queryByText(/^high$/)).toBeNull()
  })

  it('reads "High risk" on Credit', async () => {
    render(<OperatorCredit />)
    expect(await screen.findByText('High risk')).toBeTruthy()
    expect(screen.queryByText(/^high$/)).toBeNull()
  })

  it('shows a shopper row its band, and "Not scored" for one with none', async () => {
    const user = userEvent.setup()
    render(<OperatorAccounts />)
    await user.click(await screen.findByRole('tab', { name: /Retail/ }))
    const asha = (await screen.findByText('Asha Menon')).closest('tr')!
    expect(within(asha).getByText('Low risk')).toBeTruthy()
    const ravi = screen.getByText('Ravi Kumar').closest('tr')!
    expect(within(ravi).getByText('Not scored')).toBeTruthy()
  })
})
