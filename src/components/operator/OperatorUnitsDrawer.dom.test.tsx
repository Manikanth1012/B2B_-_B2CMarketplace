/* Operator › Accounts › Units (spec 31): the read-only tree, each unit's
   rules and who set them, and the warning for units only the root decides. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, within } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({ fmtIn: (n: number, c: string) => `${c} ${Number(n).toFixed(2)}`, book: null }),
}))
const repo = vi.hoisted(() => ({ book: null as unknown }))
vi.mock('../../lib/businessUnitsRepo', () => ({ loadOperatorUnits: async () => repo.book }))

import { OperatorUnitsDrawer } from './OperatorUnitsDrawer'
import { buildTree } from '../../lib/businessUnits'

const UNITS = buildTree([
  { id: 'R', account_id: 'A', parent_id: null, name: 'SmartBuild', code: null, sort_order: 0 },
  { id: 'S', account_id: 'A', parent_id: 'R', name: 'South', code: null, sort_order: 0 },
  { id: 'N', account_id: 'A', parent_id: 'R', name: 'North', code: null, sort_order: 1 },
]).units
const POLICY = { account_id: 'A', threshold: 2000, security_signoff: false, self_approve: false }
const ACCOUNT = { id: 'A', company: 'SmartBuild', currency: 'INR' }

afterEach(cleanup)

describe('OperatorUnitsDrawer', () => {
  it('shows the tree, each unit’s rules with who set them, and warns where only the root decides', async () => {
    repo.book = {
      units: UNITS, policy: POLICY, offContract: 'allow',
      rules: [{ unit_id: 'S', account_id: 'A', threshold: 500, security_signoff: null, self_approve: null, off_contract: null, note: null }],
      centres: [
        { id: 'CC-S', unit_id: 'S', cap_quarter: 1000, spent_quarter: 0 },
        { id: 'CC-N', unit_id: 'N', cap_quarter: 300, spent_quarter: 0 },
      ],
      people: [
        { id: 'P', unit_id: 'R', status: 'active', approves_finance: true, approves_it: true },
        { id: 'Q', unit_id: 'S', status: 'active', approves_finance: true, approves_it: false },
      ],
    }
    render(<OperatorUnitsDrawer account={ACCOUNT} onClose={() => {}} />)
    const warn = await screen.findByText('Root approvers decide these')
    expect(warn.parentElement?.textContent).toMatch(/North holds cost centres but no active approver of its own/)
    expect(warn.parentElement?.textContent).not.toMatch(/South/)
    const south = screen.getAllByRole('row').find(r => within(r).queryByText('South'))!
    expect(within(south).getByText(/Threshold INR 500.00/)).toBeTruthy()
    expect(within(south).getAllByText(/· South/).length).toBeGreaterThan(0)
    expect(within(south).getByText('INR 1000.00')).toBeTruthy()
    expect(screen.getAllByRole('row')[2].querySelector('td')?.getAttribute('data-depth')).toBe('1')
  })

  it('says when units are not set up yet', async () => {
    repo.book = { units: null, rules: [], centres: [], people: [], policy: null, offContract: 'allow' }
    render(<OperatorUnitsDrawer account={ACCOUNT} onClose={() => {}} />)
    expect(await screen.findByText(/not set up on this database yet/)).toBeTruthy()
  })
})
