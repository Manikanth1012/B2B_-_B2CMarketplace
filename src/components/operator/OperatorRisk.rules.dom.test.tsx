/* Risk › Rules (spec 22): the switch saves at once, rules are added in a
   drawer, retired with a confirmation and restored; before 20261205100000 the
   tab tunes the built-in rules with no Add or Retire. */
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { chooseOption } from '../ui/Dropdown.testing'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({ fmtIn: (n: number, c: string) => `${c} ${n.toFixed(2)}` }),
}))
const repo = vi.hoisted(() => ({
  load: vi.fn(), update: vi.fn(), save: vi.fn(), retire: vi.fn(), restore: vi.fn(), history: vi.fn(),
}))
vi.mock('../../lib/riskRepo', () => ({
  loadRiskBook: () => repo.load(),
  decideHeldOrder: vi.fn(),
  updateRiskRule: (id: string, e: unknown) => repo.update(id, e),
  setRiskBands: vi.fn(),
  rescoreAccounts: vi.fn(),
  saveRiskRule: (d: unknown) => repo.save(d),
  retireRiskRule: (id: string, n: string | null) => repo.retire(id, n),
  restoreRiskRule: (id: string) => repo.restore(id),
  ruleHistory: (id: string) => repo.history(id),
}))

import { OperatorRisk } from './OperatorRisk'

const SIGNALS = [
  { id: 'order_total_usd', applies: 'order', type: 'number', counts: false, label: 'the order total in USD', meaning: 'Total in dollars.', hint: null, sort_order: 1 },
  { id: 'has_sim_line', applies: 'order', type: 'boolean', counts: false, label: 'the order has a SIM or eSIM line', meaning: '', hint: null, sort_order: 6 },
  { id: 'channel', applies: 'order', type: 'text', counts: false, label: 'the channel', meaning: '', hint: null, sort_order: 11, available: false },
  { id: 'refunds_90d', applies: 'account', type: 'number', counts: true, label: 'refunds requested in 90 days', meaning: '', hint: null, sort_order: 21 },
]
const rule = (over: Record<string, unknown>) => ({
  id: 'o-new-account', applies: 'order', label: 'New account', points: 20, enabled: true, threshold: 7, unit: 'days',
  sort_order: 3, kind: 'built_in', signal: null, comparator: null, value: null, per_each: false, retired_at: null, retired_by: null,
  ...over,
})
const BOOK = (over: Record<string, unknown> = {}) => ({
  held: [], flagged: [], unscored: [], accounts: [],
  rules: [
    rule({}),
    rule({ id: 'o-guest', label: 'Guest checkout', points: 15, enabled: false, threshold: null, unit: null, sort_order: 8 }),
    rule({
      id: 'o-c-big-total', label: 'Big total', points: 25, threshold: null, unit: null, sort_order: 12, kind: 'custom',
      signal: 'order_total_usd', comparator: '>=', value: 500,
    }),
    rule({ id: 'a-disputes', applies: 'account', label: 'Disputes in 180 days', points: 25, threshold: null, unit: null, sort_order: 22 }),
  ],
  bands: { order: { review_at: 40, hold_at: 70 }, account: { review_at: 40, hold_at: 70 } },
  changes: [],
  signals: SIGNALS,
  editor: true,
  ...over,
})

beforeEach(() => { Object.values(repo).forEach(f => f.mockReset()) })
afterEach(cleanup)

const openRules = async () => {
  const user = userEvent.setup()
  render(<OperatorRisk />)
  await user.click(await screen.findByRole('tab', { name: /Rules/ }))
  return user
}
const orderRules = () => screen.getByRole('region', { name: 'Order rules' })

describe('Risk › Rules', () => {
  it('says how many rules are on and off above each table, and shows a custom rule in words', async () => {
    repo.load.mockResolvedValue({ ok: true, value: BOOK() })
    await openRules()
    expect(within(orderRules()).getByText('2 on, 1 off')).toBeTruthy()
    expect(within(screen.getByRole('region', { name: 'Account rules' })).getByText('1 on, 0 off')).toBeTruthy()
    const big = within(orderRules()).getByText('Big total', { selector: 'strong' }).closest('tr')!
    expect(within(big).getByText('Adds 25 points when the order total in USD is at least 500')).toBeTruthy()
    expect(within(big).queryByLabelText(/Points for/)).toBeNull()
  })

  it('switches a rule off at once, with its saved points and threshold', async () => {
    repo.load.mockResolvedValue({ ok: true, value: BOOK() })
    repo.update.mockResolvedValue({ ok: true, value: {} })
    const user = await openRules()
    const sw = screen.getByRole('switch', { name: /for New account/ })
    expect(sw.getAttribute('aria-checked')).toBe('true')
    /* An unsaved points edit is not sent with the switch. */
    const points = screen.getByLabelText('Points for New account')
    await user.clear(points)
    await user.type(points, '40')
    await user.click(sw)
    expect(repo.update).toHaveBeenCalledWith('o-new-account', { points: 20, enabled: false, threshold: 7 })
    expect(sw.getAttribute('aria-checked')).toBe('false')
    expect((await screen.findByText('Switched off.')).getAttribute('role')).toBe('status')
    await waitFor(() => expect(repo.load).toHaveBeenCalledTimes(2))
  })

  it('puts the switch back and says why when the save is refused', async () => {
    repo.load.mockResolvedValue({ ok: true, value: BOOK() })
    repo.update.mockResolvedValue({ ok: false, missing: false, error: 'Only the marketplace tunes the risk rules.' })
    const user = await openRules()
    const sw = screen.getByRole('switch', { name: /for Guest checkout/ })
    await user.click(sw)
    expect(repo.update).toHaveBeenCalledWith('o-guest', { points: 15, enabled: true, threshold: null })
    const row = within(orderRules()).getByText('Guest checkout', { selector: 'strong' }).closest('tr')!
    expect((await within(row).findByRole('alert')).textContent)
      .toBe('Guest checkout was not switched on: Only the marketplace tunes the risk rules.')
    expect(sw.getAttribute('aria-checked')).toBe('false')
  })

  it('adds a rule through save_risk_rule, with a plain-words preview', async () => {
    repo.load.mockResolvedValue({ ok: true, value: BOOK() })
    repo.save.mockResolvedValue({ ok: true, value: { id: 'o-c-sim-order', created: true } })
    const user = await openRules()
    await user.click(screen.getByRole('button', { name: 'Add rule' }))
    const drawer = screen.getByRole('dialog', { name: 'Add rule' })
    await user.type(within(drawer).getByLabelText(/Label/), 'Large total')
    chooseOption(within(drawer).getByRole('combobox', { name: /Signal/ }), 'order_total_usd')
    expect(await within(drawer).findByText('Total in dollars.')).toBeTruthy()
    expect(within(drawer).getByRole('combobox', { name: 'Comparison' }).textContent).toMatch(/is at least/)
    await user.type(within(drawer).getByLabelText('Value'), '750')
    const points = within(drawer).getByLabelText(/Points/)
    await user.clear(points)
    await user.type(points, '20')
    expect(within(drawer).getByText('Adds 20 points when the order total in USD is at least 750')).toBeTruthy()
    await user.click(within(drawer).getByRole('button', { name: 'Add rule' }))
    expect(repo.save).toHaveBeenCalledWith({
      applies: 'order', label: 'Large total', signal: 'order_total_usd', comparator: '>=', value: 750,
      points: 20, per_each: false, threshold: null, enabled: true,
    })
    expect((await screen.findByText('Large total was added.')).getAttribute('role')).toBe('status')
    expect(screen.queryByRole('dialog', { name: 'Add rule' })).toBeNull()
  })

  it('refuses a label another live rule has, before calling the database, and shows a database refusal', async () => {
    repo.load.mockResolvedValue({ ok: true, value: BOOK() })
    repo.save.mockResolvedValue({ ok: false, missing: false, error: 'There is no signal order_total_usd.' })
    const user = await openRules()
    await user.click(screen.getByRole('button', { name: 'Add rule' }))
    const drawer = screen.getByRole('dialog', { name: 'Add rule' })
    await user.type(within(drawer).getByLabelText(/Label/), 'guest CHECKOUT')
    chooseOption(within(drawer).getByRole('combobox', { name: /Signal/ }), 'has_sim_line')
    await user.click(within(drawer).getByRole('button', { name: 'Add rule' }))
    expect(within(drawer).getByRole('alert').textContent).toMatch(/Another order rule is already called guest CHECKOUT\./)
    expect(repo.save).not.toHaveBeenCalled()

    const label = within(drawer).getByLabelText(/Label/)
    await user.clear(label)
    await user.type(label, 'SIM order')
    await user.click(within(drawer).getByRole('button', { name: 'Add rule' }))
    expect(repo.save).toHaveBeenCalledWith(expect.objectContaining({ signal: 'has_sim_line', comparator: 'true', value: null }))
    expect((await within(drawer).findByRole('alert')).textContent).toMatch(/There is no signal order_total_usd\./)
  })

  it('edits a custom rule in the drawer, keeping its id', async () => {
    repo.load.mockResolvedValue({ ok: true, value: BOOK() })
    repo.save.mockResolvedValue({ ok: true, value: { id: 'o-c-big-total', created: false } })
    const user = await openRules()
    await user.click(screen.getByRole('button', { name: 'Edit Big total' }))
    const drawer = screen.getByRole('dialog', { name: 'Edit Big total' })
    expect((within(drawer).getByRole('combobox', { name: /Applies to/ }) as HTMLButtonElement).disabled).toBe(true)
    const value = within(drawer).getByLabelText('Value')
    await user.clear(value)
    await user.type(value, '900')
    await user.click(within(drawer).getByRole('button', { name: 'Save rule' }))
    expect(repo.save).toHaveBeenCalledWith(expect.objectContaining({ id: 'o-c-big-total', value: 900, points: 25 }))
  })

  it('retires a rule after a confirmation naming it, and it moves to Retired rules', async () => {
    const retired = BOOK({
      rules: BOOK().rules.map(r => (r.id === 'o-guest' ? { ...r, retired_at: '2026-12-05T10:00:00Z', retired_by: 'Anika Sharma' } : r)),
    })
    repo.load.mockResolvedValueOnce({ ok: true, value: BOOK() }).mockResolvedValue({ ok: true, value: retired })
    repo.retire.mockResolvedValue({ ok: true, value: {} })
    const user = await openRules()
    expect(screen.queryByRole('region', { name: 'Retired rules' })).toBeNull()
    await user.click(screen.getByRole('button', { name: 'Retire Guest checkout' }))
    const confirm = screen.getByRole('dialog', { name: 'Retire Guest checkout?' })
    expect(within(confirm).getByText(/Guest checkout is switched off and no longer scores/)).toBeTruthy()
    expect(repo.retire).not.toHaveBeenCalled()
    await user.click(within(confirm).getByRole('button', { name: 'Retire rule' }))
    expect(repo.retire).toHaveBeenCalledWith('o-guest', null)
    const section = await screen.findByRole('region', { name: 'Retired rules' })
    expect(within(section).getByText('Guest checkout', { selector: 'strong' })).toBeTruthy()
    expect(within(orderRules()).queryByText('Guest checkout', { selector: 'strong' })).toBeNull()
    expect(within(orderRules()).getByText('2 on, 0 off')).toBeTruthy()
  })

  it('restores a retired rule, switched off', async () => {
    const retired = BOOK({
      rules: BOOK().rules.map(r => (r.id === 'o-guest' ? { ...r, retired_at: '2026-12-05T10:00:00Z', retired_by: 'Anika Sharma' } : r)),
    })
    repo.load.mockResolvedValueOnce({ ok: true, value: retired }).mockResolvedValue({ ok: true, value: BOOK() })
    repo.restore.mockResolvedValue({ ok: true, value: { retired: false, enabled: false } })
    const user = await openRules()
    const section = screen.getByRole('region', { name: 'Retired rules' })
    await user.click(within(section).getByRole('button', { name: 'Restore Guest checkout' }))
    expect(repo.restore).toHaveBeenCalledWith('o-guest')
    expect((await screen.findByText(/Guest checkout was restored, switched off\./)).getAttribute('role')).toBe('status')
    await waitFor(() => expect(screen.queryByRole('region', { name: 'Retired rules' })).toBeNull())
    expect(within(orderRules()).getByText('Guest checkout', { selector: 'strong' })).toBeTruthy()
  })

  it('shows a rule\'s history in a drawer', async () => {
    repo.load.mockResolvedValue({ ok: true, value: BOOK() })
    repo.history.mockResolvedValue({ ok: true, value: [
      { id: 2, rule_id: 'o-c-big-total', field: 'points', was: '20', now: '25', by_name: 'Anika', at: '2026-12-05T10:00:00Z' },
      { id: 1, rule_id: 'o-c-big-total', field: 'created', was: null, now: 'Big total', by_name: 'Anika', at: '2026-12-04T10:00:00Z' },
    ] })
    const user = await openRules()
    await user.click(screen.getByRole('button', { name: 'More actions for Big total' }))
    await user.click(screen.getByRole('menuitem', { name: /History/ }))
    const drawer = screen.getByRole('dialog', { name: 'History of Big total' })
    expect(repo.history).toHaveBeenCalledWith('o-c-big-total')
    expect(await within(drawer).findByText(/Anika added Big total/)).toBeTruthy()
    expect(within(drawer).getByText(/Anika changed Big total points from 20 to 25/)).toBeTruthy()
  })

  it('before the migration, still tunes and switches the rules, with no Add, Retire or History', async () => {
    const old = BOOK({ signals: [], editor: false })
    old.rules = old.rules.filter(r => r.kind === 'built_in').map(r => {
      const { kind: _k, signal: _s, comparator: _c, value: _v, per_each: _p, retired_at: _r, retired_by: _b, ...rest } = r
      return rest as typeof r
    })
    repo.load.mockResolvedValue({ ok: true, value: old })
    repo.update.mockResolvedValue({ ok: true, value: {} })
    const user = await openRules()
    expect(screen.queryByRole('button', { name: 'Add rule' })).toBeNull()
    expect(screen.queryByRole('button', { name: /^Retire/ })).toBeNull()
    expect(screen.queryByRole('button', { name: /More actions/ })).toBeNull()
    expect(within(orderRules()).getByText('1 on, 1 off')).toBeTruthy()
    await user.click(screen.getByRole('switch', { name: /for Guest checkout/ }))
    expect(repo.update).toHaveBeenCalledWith('o-guest', { points: 15, enabled: true, threshold: null })
    await user.click(screen.getByRole('button', { name: 'Save New account' }))
    expect(repo.update).toHaveBeenCalledWith('o-new-account', { points: 20, enabled: true, threshold: 7 })
  })

  it('offers a signal not recorded yet as disabled, marked "(not recorded yet)"', async () => {
    repo.load.mockResolvedValue({ ok: true, value: BOOK() })
    const user = await openRules()
    await user.click(screen.getByRole('button', { name: 'Add rule' }))
    const drawer = screen.getByRole('dialog', { name: 'Add rule' })
    await user.click(within(drawer).getByRole('combobox', { name: /Signal/ }))
    const channel = screen.getByRole('option', { name: 'The channel (not recorded yet)' })
    expect(channel.getAttribute('aria-disabled')).toBe('true')
    expect(screen.getByRole('option', { name: 'The order total in USD' }).getAttribute('aria-disabled')).toBeNull()
  })

  it('offers no Edit on a custom rule when the catalogue could not be read', async () => {
    repo.load.mockResolvedValue({ ok: true, value: BOOK({ signals: [], editor: false }) })
    await openRules()
    expect(within(orderRules()).getByText('Big total', { selector: 'strong' })).toBeTruthy()
    expect(screen.queryByRole('button', { name: 'Edit Big total' })).toBeNull()
  })
})
