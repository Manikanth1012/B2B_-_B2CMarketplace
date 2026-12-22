/* Business units on the Team screen (spec 31): the card, the drawer and
   Delete. The repo is mocked; nothing reaches the network. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
const repo = vi.hoisted(() => ({
  save: vi.fn(async () => ({ ok: true, note: 'Saved' })),
  del: vi.fn(async () => ({ ok: true, note: 'Deleted' })),
  moveCc: vi.fn(async () => ({ ok: true, note: 'Moved' })),
  rules: vi.fn(async () => ({ ok: true, note: 'Rules saved' })),
}))
vi.mock('../../lib/businessUnitsRepo', () => ({
  saveBusinessUnit: repo.save, deleteBusinessUnit: repo.del,
  moveCostCentreToUnit: repo.moveCc, saveUnitRules: repo.rules,
}))

import { BusinessUnitsCard } from './EnterpriseBusinessUnits'
import { buildTree } from '../../lib/businessUnits'
import { chooseOption } from '../ui/Dropdown.testing'

const units = buildTree([
  { id: 'R', account_id: 'A', parent_id: null, name: 'SmartBuild', code: null, sort_order: 0 },
  { id: 'S', account_id: 'A', parent_id: 'R', name: 'South', code: null, sort_order: 0 },
  { id: 'K', account_id: 'A', parent_id: 'S', name: 'Karnataka', code: null, sort_order: 0 },
  { id: 'H', account_id: 'A', parent_id: 'K', name: 'Hubli depot', code: null, sort_order: 0 },
  { id: 'E', account_id: 'A', parent_id: 'R', name: 'Empty office', code: null, sort_order: 1 },
]).units
const roles = [
  { id: 'lead', can_set_policy: true, can_manage_users: true, approves_finance: true, approves_it: true, can_raise: true },
  { id: 'buyer', can_set_policy: false, can_manage_users: false, approves_finance: false, approves_it: false, can_raise: true },
]
const person = (id: string, unit_id: string, role = 'buyer') => ({
  id, account_id: 'A', user_id: id, name: id, email: `${id}@x`, title: '', role, can_raise: true,
  approves_finance: role === 'lead', approves_it: false, approve_limit: null, cost_centre: null, phone: null,
  mfa: true, status: 'active', sort_order: 0, unit_id,
})
const POLICY = {
  account_id: 'A', threshold: 2000, security_signoff: false, duplicate_flag: false, auto_approve_renewals: false,
  self_approve: true, note: '', updated_by: null, updated_on: null,
}
const centres = [
  { id: 'CC-H', account_id: 'A', name: 'Hubli', owner: '', quarter: 'Q', cap_quarter: 1000, spent_quarter: 0, status: 'active', sort_order: 0, unit_id: 'H' },
  { id: 'CC-K', account_id: 'A', name: 'Karnataka office', owner: '', quarter: 'Q', cap_quarter: 500, spent_quarter: 0, status: 'active', sort_order: 0, unit_id: 'K' },
]

function ctx(meUnit = 'R', meRole = 'lead', unitRules: unknown[] = [{ unit_id: 'K', account_id: 'A', threshold: 1000, security_signoff: null, self_approve: null, off_contract: null, note: null }]) {
  const me = person('ME', meUnit, meRole)
  const people = [me, person('ANITA', 'H')]
  return {
    book: {
      account: null, me, members: people, roles, centres, policy: POLICY, requisitions: [], lines: [], subscriptions: [],
      invoices: [], invoiceLines: [], currencies: [], rates: [], credit: null, prices: [], preferences: [],
      rules: { account_id: 'A', off_contract: 'allow', note: null, updated_by: null, updated_on: null },
      units, unitRules,
    },
    units, people, roles, me, money0: (n: number) => `₹${n}`,
  } as never
}

afterEach(() => { cleanup(); vi.clearAllMocks() })

describe('Business units card', () => {
  it('lists the tree in order, indented by depth, with each unit’s rules', () => {
    render(<BusinessUnitsCard ctx={ctx()} onChanged={async () => undefined} onManagePerson={() => undefined} />)
    const rows = screen.getAllByRole('row').slice(1)
    expect(rows.map(r => within(r).getAllByRole('cell')[0].textContent)).toEqual(['SmartBuild', 'South', 'Karnataka', 'Hubli depot', 'Empty office'])
    expect(rows.map(r => within(r).getAllByRole('cell')[0].getAttribute('data-depth'))).toEqual(['0', '1', '2', '3', '1'])
    expect(within(rows[2]).getByText('threshold ₹1000')).toBeTruthy()
    expect(within(rows[3]).getByText('as account')).toBeTruthy()
    expect(within(rows[1]).getByText('₹1500')).toBeTruthy()
  })

  it('disables Delete with the reason when a unit is not empty, and for the root', () => {
    render(<BusinessUnitsCard ctx={ctx()} onChanged={async () => undefined} onManagePerson={() => undefined} />)
    fireEvent.click(screen.getByRole('button', { name: 'More actions for Hubli depot' }))
    expect(screen.getByText(/still has 1 person in it/)).toBeTruthy()
    expect(screen.getByRole('menuitem', { name: /Delete/ }).getAttribute('aria-disabled')).toBe('true')
    cleanup()
    render(<BusinessUnitsCard ctx={ctx()} onChanged={async () => undefined} onManagePerson={() => undefined} />)
    fireEvent.click(screen.getByRole('button', { name: 'More actions for SmartBuild' }))
    expect(screen.getAllByText(/top of the account/).length).toBeGreaterThan(0)
  })

  it('asks before deleting and names the unit', async () => {
    render(<BusinessUnitsCard ctx={ctx()} onChanged={async () => undefined} onManagePerson={() => undefined} />)
    fireEvent.click(screen.getByRole('button', { name: 'More actions for Empty office' }))
    fireEvent.click(screen.getByRole('menuitem', { name: /Delete/ }))
    const dialog = await screen.findByRole('dialog')
    expect(within(dialog).getByText(/Delete Empty office\? It is empty/)).toBeTruthy()
    fireEvent.click(within(dialog).getByRole('button', { name: 'Delete unit' }))
    await waitFor(() => expect(repo.del).toHaveBeenCalledWith(expect.objectContaining({ id: 'E' })))
  })

  it('refuses a user below the root changing their own unit', () => {
    render(<BusinessUnitsCard ctx={ctx('K')} onChanged={async () => undefined} onManagePerson={() => undefined} />)
    const karnataka = screen.getAllByRole('row')[3]
    expect((within(karnataka).getByRole('button', { name: /Add unit below/ }) as HTMLButtonElement).disabled).toBe(false)
    const south = screen.getAllByRole('row')[2]
    expect((within(south).getByRole('button', { name: /Add unit below/ }) as HTMLButtonElement).disabled).toBe(true)
  })
})

describe('the unit drawer', () => {
  const open = (name: string, c = ctx(), onManagePerson = vi.fn()) => {
    render(<BusinessUnitsCard ctx={c} onChanged={async () => undefined} onManagePerson={onManagePerson} />)
    const row = screen.getAllByRole('row').find(r => within(r).queryAllByRole('cell')[0]?.textContent === name)!
    fireEvent.click(within(row).getByRole('button', { name: /^Open/ }))
    return screen.getByRole('dialog')
  }

  it('shows each effective rule and who set it', () => {
    const d = open('Hubli depot')
    const rules = within(d).getByRole('list', { name: 'Rules in force here' })
    expect(within(rules).getByText('Finance approval at or above ₹1000 — set by Karnataka')).toBeTruthy()
    expect(within(rules).getByText(/Off the price book: Allowed — set by the account/)).toBeTruthy()
  })

  it('refuses a looser threshold, with the reason, and saves a tighter one', async () => {
    const d = open('Hubli depot')
    fireEvent.change(within(d).getByLabelText('Threshold for this unit'), { target: { value: '1500' } })
    expect(within(d).getByText(/above the ₹1000 this unit already inherits/)).toBeTruthy()
    expect((within(d).getByRole('button', { name: 'Save rules' }) as HTMLButtonElement).disabled).toBe(true)
    fireEvent.change(within(d).getByLabelText('Threshold for this unit'), { target: { value: '800' } })
    fireEvent.click(within(d).getByRole('button', { name: 'Save rules' }))
    await waitFor(() => expect(repo.rules).toHaveBeenCalledWith(expect.objectContaining({ id: 'H' }), expect.objectContaining({ threshold: 800 })))
  })

  it('moves a cost centre to another unit', async () => {
    const d = open('Hubli depot')
    fireEvent.click(within(d).getByRole('button', { name: /Move to unit/ }))
    const modal = screen.getAllByRole('dialog').at(-1)!
    chooseOption(within(modal).getByLabelText('To unit'), 'E')
    fireEvent.click(within(modal).getByRole('button', { name: 'Move cost centre' }))
    await waitFor(() => expect(repo.moveCc).toHaveBeenCalledWith(expect.objectContaining({ id: 'CC-H' }), expect.objectContaining({ id: 'E' })))
  })

  it('moves a person through the Manage flow', () => {
    const onManage = vi.fn()
    const d = open('Hubli depot', ctx(), onManage)
    fireEvent.click(within(d).getByRole('button', { name: /^Move ANITA/ }))
    expect(onManage).toHaveBeenCalledWith(expect.objectContaining({ id: 'ANITA' }))
  })
})
