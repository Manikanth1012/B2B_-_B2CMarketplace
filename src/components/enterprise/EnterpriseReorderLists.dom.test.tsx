/* The reorder lists screen (spec 29): the table, the drawer, Add to requisition
   with a skipped line, Delete asking first, read-only users, and the screen
   before its migration is applied. CI has no Supabase keys, so reads are mocked. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))

const h = vi.hoisted(() => ({
  load: vi.fn(), names: vi.fn(), products: vi.fn(), save: vi.fn(), del: vi.fn(), add: vi.fn(),
  account: vi.fn(), sync: vi.fn(), setOpen: vi.fn(), keeping: vi.fn(() => true), suggest: vi.fn(), order: [] as string[],
}))
vi.mock('../../lib/reorderListsRepo', async orig => ({
  ...(await orig<object>()),
  loadReorderLists: () => h.load(),
  loadProductNames: () => h.names(),
  loadBuyableProducts: () => h.products(),
  saveReorderList: (...a: unknown[]) => h.save(...a),
  deleteReorderList: (...a: unknown[]) => h.del(...a),
  addListToRequisition: (...a: unknown[]) => h.add(...a),
}))
vi.mock('../../lib/enterpriseRepo', () => ({ loadAccount: () => h.account() }))
vi.mock('../../lib/RequisitionContext', () => ({
  useRequisition: () => ({ sync: h.sync, setOpen: h.setOpen, keeping: h.keeping, suggestCostCentre: h.suggest }),
}))

import { EnterpriseReorderLists } from './EnterpriseReorderLists'

const list = (over: Record<string, unknown> = {}) => ({
  id: 'L1', account_id: 'A', name: 'Monthly site consumables', created_by_name: 'Wanjiru', updated_by_name: 'Wanjiru',
  updated_at: '2026-12-10T09:00:00Z', last_used_at: null,
  lines: [
    { product_id: 'P1', quantity: 10, cost_centre: null, note: null },
    { product_id: 'P2', quantity: 2, cost_centre: 'CC-1', note: 'Blue ones' },
  ], ...over,
})
const book = (canRaise: boolean) => ({
  account: { id: 'A', market: 'KE' },
  me: { id: 'U1', role: 'buyer' },
  roles: [{ id: 'buyer', can_raise: canRaise }],
  centres: [{ id: 'CC-1', name: 'Operations' }],
})

function seed(canRaise = true, lists: unknown[] = [list()]) {
  h.load.mockResolvedValue({ ok: true, value: lists })
  h.names.mockResolvedValue({ ok: true, value: [{ id: 'P1', name: 'Nitrile gloves', live: true }, { id: 'P2', name: 'Safety vests', live: false }] })
  h.products.mockResolvedValue({ ok: true, value: [{ id: 'P1', name: 'Nitrile gloves' }, { id: 'P3', name: 'Hard hats' }] })
  h.account.mockResolvedValue(book(canRaise))
  h.sync.mockImplementation(async () => { h.order.push('sync') })
  h.keeping.mockReturnValue(true)
  h.order.length = 0
}

afterEach(() => { cleanup(); vi.clearAllMocks() })

describe('EnterpriseReorderLists', () => {
  it('lists the account\'s lists: name, number of lines, last used, last changed by', async () => {
    seed()
    render(<EnterpriseReorderLists />)
    const row = (await screen.findByRole('button', { name: 'Monthly site consumables' })).closest('tr') as HTMLElement
    expect(within(row).getByText('2')).toBeTruthy()
    expect(within(row).getByText('Never')).toBeTruthy()
    expect(within(row).getByText('Wanjiru')).toBeTruthy()
  })

  it('adds to the requisition, reads the basket back, opens the panel and names a skipped line', async () => {
    seed()
    h.add.mockResolvedValue({ ok: true, value: {
      added: [{ product_id: 'P1', name: 'Nitrile gloves', quantity: 10 }],
      skipped: [{ product_id: 'P2', name: 'Safety vests', reason: 'It is retired.' }],
      capped: [], flagged: [], currency: 'KES', cost_centres: [{ id: 'CC-1', name: 'Operations' }, { id: 'CC-2', name: 'Admin' }], cost_centre: null,
    } })
    const user = userEvent.setup()
    render(<EnterpriseReorderLists />)
    await user.click(await screen.findByRole('button', { name: /Add to requisition/ }))
    await waitFor(() => expect(h.add).toHaveBeenCalledWith('L1'))
    expect(h.sync).toHaveBeenCalled()
    expect(h.setOpen).toHaveBeenCalledWith(true)
    const note = await screen.findByText(/Left out: Safety vests \(It is retired\)/)
    expect(note).toBeTruthy()
    expect(screen.getByText(/name Operations, Admin as cost centres/)).toBeTruthy()
    expect(h.suggest).not.toHaveBeenCalled()
  })

  it('keeps a pending basket change first, then adds, then reads the basket back', async () => {
    seed()
    h.add.mockImplementation(async () => { h.order.push('add'); return { ok: true, value: { added: [{ product_id: 'P1', name: 'Nitrile gloves', quantity: 10 }], skipped: [], capped: [], flagged: [], currency: 'KES', cost_centres: [{ id: 'CC-1', name: 'Operations' }], cost_centre: 'CC-1' } } })
    const user = userEvent.setup()
    render(<EnterpriseReorderLists />)
    await user.click(await screen.findByRole('button', { name: /Add to requisition/ }))
    await waitFor(() => expect(h.setOpen).toHaveBeenCalledWith(true))
    expect(h.order).toEqual(['sync', 'add', 'sync'])
    expect(h.suggest).toHaveBeenCalledWith('CC-1')
    expect(screen.getByText(/Operations is suggested as the requisition's cost centre/)).toBeTruthy()
  })

  it('refuses to add when the basket is not being kept, without calling the database', async () => {
    seed()
    h.keeping.mockReturnValue(false)
    const user = userEvent.setup()
    render(<EnterpriseReorderLists />)
    await user.click(await screen.findByRole('button', { name: /Add to requisition/ }))
    await waitFor(() => expect(h.keeping).toHaveBeenCalled())
    expect(h.add).not.toHaveBeenCalled()
  })

  it('does not open the panel when nothing could be added', async () => {
    seed()
    h.add.mockResolvedValue({ ok: true, value: { added: [], skipped: [{ product_id: 'P1', name: 'Nitrile gloves', reason: 'It is retired.' }], capped: [], flagged: [], currency: 'KES', cost_centres: [], cost_centre: null } })
    const user = userEvent.setup()
    render(<EnterpriseReorderLists />)
    await user.click(await screen.findByRole('button', { name: /Add to requisition/ }))
    await screen.findByText(/Nothing from Monthly site consumables could be added/)
    expect(h.setOpen).not.toHaveBeenCalled()
  })

  it('asks before deleting, naming the list, and Cancel deletes nothing', async () => {
    seed()
    h.del.mockResolvedValue({ ok: true, value: 1 })
    const user = userEvent.setup()
    render(<EnterpriseReorderLists />)
    await user.click(await screen.findByRole('button', { name: 'More actions for Monthly site consumables' }))
    await user.click(screen.getByRole('menuitem', { name: /Delete/ }))
    const dialog = await screen.findByRole('dialog')
    expect(within(dialog).getByText(/Delete Monthly site consumables\?/)).toBeTruthy()
    await user.click(within(dialog).getByRole('button', { name: 'Cancel' }))
    expect(h.del).not.toHaveBeenCalled()

    await user.click(screen.getByRole('button', { name: 'More actions for Monthly site consumables' }))
    await user.click(screen.getByRole('menuitem', { name: /Delete/ }))
    await user.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Delete list' }))
    await waitFor(() => expect(h.del).toHaveBeenCalledWith('L1'))
  })

  it('edits lines in a drawer, flags a retired product, and saves them', async () => {
    seed()
    h.save.mockResolvedValue({ ok: true, value: { id: 'L1' } })
    const user = userEvent.setup()
    render(<EnterpriseReorderLists />)
    await user.click(await screen.findByRole('button', { name: /^Edit lines/ }))
    const drawer = await screen.findByRole('dialog', { name: 'Monthly site consumables' })
    expect(within(drawer).getByText('Retired')).toBeTruthy()
    const qty = within(drawer).getByLabelText('Quantity of Nitrile gloves')
    await user.clear(qty)
    await user.type(qty, '12')
    await user.click(within(drawer).getByRole('button', { name: 'Save list' }))
    await waitFor(() => expect(h.save).toHaveBeenCalled())
    const [id, name, lines, expected] = h.save.mock.calls[0]
    expect(id).toBe('L1'); expect(name).toBe('Monthly site consumables')
    expect(expected).toBe('2026-12-10T09:00:00Z')
    expect(lines[0]).toMatchObject({ product_id: 'P1', quantity: 12 })
    expect(lines[1]).toMatchObject({ product_id: 'P2', quantity: 2, cost_centre: 'CC-1', note: 'Blue ones' })
  })

  it('says a colleague changed the list when the save finds it changed, and reloads', async () => {
    seed()
    h.save.mockResolvedValue({ ok: false, missing: false, conflict: true, error: 'A colleague changed this list since you opened it.' })
    const user = userEvent.setup()
    render(<EnterpriseReorderLists />)
    await user.click(await screen.findByRole('button', { name: /^Edit lines/ }))
    const drawer = await screen.findByRole('dialog', { name: 'Monthly site consumables' })
    await user.click(within(drawer).getByRole('button', { name: 'Save list' }))
    await waitFor(() => expect(h.load.mock.calls.length).toBeGreaterThan(1))
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull())
  })

  it('renames without sending the stale lines', async () => {
    seed()
    h.save.mockResolvedValue({ ok: true, value: { id: 'L1', updated_at: null } })
    const user = userEvent.setup()
    render(<EnterpriseReorderLists />)
    await user.click(await screen.findByRole('button', { name: 'More actions for Monthly site consumables' }))
    await user.click(screen.getByRole('menuitem', { name: /Rename/ }))
    const dialog = await screen.findByRole('dialog')
    const input = within(dialog).getByLabelText(/List name/)
    await user.clear(input)
    await user.type(input, 'Site consumables')
    await user.click(within(dialog).getByRole('button', { name: 'Rename' }))
    await waitFor(() => expect(h.save).toHaveBeenCalledWith('L1', 'Site consumables', null))
  })

  it('refuses a bad quantity in the drawer without calling the database', async () => {
    seed()
    const user = userEvent.setup()
    render(<EnterpriseReorderLists />)
    await user.click(await screen.findByRole('button', { name: /^Edit lines/ }))
    const drawer = await screen.findByRole('dialog', { name: 'Monthly site consumables' })
    const qty = within(drawer).getByLabelText('Quantity of Nitrile gloves')
    await user.clear(qty)
    await user.type(qty, '0')
    await user.click(within(drawer).getByRole('button', { name: 'Save list' }))
    expect(await within(drawer).findByText(/Ask for a whole number of Nitrile gloves/)).toBeTruthy()
    expect(h.save).not.toHaveBeenCalled()
  })

  it('shows a read-only user the lists and the lines but no way to change or use them', async () => {
    seed(false)
    const user = userEvent.setup()
    render(<EnterpriseReorderLists />)
    await screen.findByRole('button', { name: 'Monthly site consumables' })
    expect(screen.queryByRole('button', { name: 'New list' })).toBeNull()
    expect(screen.queryByRole('button', { name: /Add to requisition/ })).toBeNull()
    expect(screen.getByText(/Only a user who can raise requisitions/)).toBeTruthy()
    await user.click(screen.getByRole('button', { name: /^View lines/ }))
    const drawer = await screen.findByRole('dialog', { name: 'Monthly site consumables' })
    expect(within(drawer).queryByRole('button', { name: 'Save list' })).toBeNull()
    expect(within(drawer).getByText('Nitrile gloves')).toBeTruthy()
  })

  it('creates a list from New list', async () => {
    seed(true, [])
    h.save.mockResolvedValue({ ok: true, value: { id: 'L9' } })
    const user = userEvent.setup()
    render(<EnterpriseReorderLists />)
    await user.click(await screen.findByRole('button', { name: 'New list' }))
    const dialog = await screen.findByRole('dialog')
    await user.type(within(dialog).getByLabelText(/List name/), 'New starter kit')
    await user.click(within(dialog).getByRole('button', { name: 'Create list' }))
    await waitFor(() => expect(h.save).toHaveBeenCalledWith(null, 'New starter kit', []))
  })

  it('says it is not set up yet before the migration, instead of failing', async () => {
    h.load.mockResolvedValue({ ok: false, missing: true, error: 'relation "reorder_lists" does not exist' })
    h.account.mockResolvedValue(book(true))
    render(<EnterpriseReorderLists />)
    expect(await screen.findByText('Reorder lists are not set up yet')).toBeTruthy()
    expect(screen.queryByRole('button', { name: 'New list' })).toBeNull()
    expect(screen.queryByRole('alert')?.textContent ?? '').not.toMatch(/did not load/)
  })
})
