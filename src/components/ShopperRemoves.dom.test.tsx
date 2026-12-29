import { afterAll, afterEach, beforeAll, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

/* A tiny fake table store: select returns rows, delete().eq() records the call. */
const hoisted = vi.hoisted(() => ({
  rows: {} as Record<string, unknown[]>,
  deletes: [] as { table: string; id: string }[],
  rpcs: [] as { fn: string; args: Record<string, unknown> }[],
}))
vi.mock('../lib/supabase', () => ({
  supabase: {
    from: (table: string) => ({
      select: () => ({
        order: () => Promise.resolve({ data: hoisted.rows[table] ?? [] }),
        then: (ok: (v: unknown) => unknown) => Promise.resolve({ data: hoisted.rows[table] ?? [] }).then(ok),
        in: () => Promise.resolve({ data: hoisted.rows[table === 'products' ? 'products' : table] ?? [] }),
      }),
      delete: () => ({ eq: (_c: string, id: string) => { hoisted.deletes.push({ table, id }); return Promise.resolve({ error: null }) } }),
      update: () => ({ eq: () => Promise.resolve({ error: null }), neq: () => Promise.resolve({ error: null }) }),
      insert: () => Promise.resolve({ error: null }),
    }),
    /* Spec 38: saved cards change through functions, not table writes. */
    rpc: (fn: string, args: Record<string, unknown>) => { hoisted.rpcs.push({ fn, args }); return Promise.resolve({ data: { removed: true }, error: null }) },
  },
}))

import { AddressBookCard } from './AddressBookCard'
import { StockWatchCard } from './StockWatchCard'
import { PaymentsModal } from './AccountView'

const realGetClientRects = HTMLElement.prototype.getClientRects
beforeAll(() => { HTMLElement.prototype.getClientRects = function () { return [{ width: 1, height: 1 }] as unknown as DOMRectList } })
afterAll(() => { HTMLElement.prototype.getClientRects = realGetClientRects })
afterEach(() => { cleanup(); hoisted.deletes.length = 0; hoisted.rpcs.length = 0 })

describe('AddressBookCard remove', () => {
  const setup = async () => {
    hoisted.rows.consumer_addresses = [
      { id: 'A1', label: 'Home', line1: '1 High St', city: 'Leeds', pin: 'LS1', phone: null, notes: null, is_default: true },
      { id: 'A2', label: 'Work', line1: '2 Low St', city: 'York', pin: 'YO1', phone: null, notes: null, is_default: false },
    ]
    render(<AddressBookCard showToast={() => {}} />)
    const user = userEvent.setup()
    await user.click(await screen.findByRole('button', { name: 'Remove Work' }))
    return user
  }
  it('asks first, naming the address; Cancel removes nothing', async () => {
    const user = await setup()
    const dialog = await screen.findByRole('dialog')
    expect(within(dialog).getByText(/Remove Work/)).toBeTruthy()
    await user.click(within(dialog).getByRole('button', { name: 'Cancel' }))
    expect(hoisted.deletes).toEqual([])
  })
  it('Confirm removes it', async () => {
    const user = await setup()
    const dialog = await screen.findByRole('dialog')
    await user.click(within(dialog).getByRole('button', { name: 'Remove' }))
    await waitFor(() => expect(hoisted.deletes).toEqual([{ table: 'consumer_addresses', id: 'A2' }]))
  })
})

describe('StockWatchCard cancel', () => {
  const setup = async () => {
    hoisted.rows.stock_watch = [{ id: 'W1', product_id: 'P1', channel: 'email', to_address: 'a@b.c', since: '2026-12-01', notified_at: null }]
    hoisted.rows.products = [{ id: 'P1', name: 'Widget Pro', seller: 'Acme', stock: 'out' }]
    render(<StockWatchCard showToast={() => {}} />)
    const user = userEvent.setup()
    await user.click(await screen.findByRole('button', { name: /Cancel/ }))
    return user
  }
  it('asks first, naming the product; Cancel keeps the alert', async () => {
    const user = await setup()
    const dialog = await screen.findByRole('dialog')
    expect(within(dialog).getByText(/Widget Pro/)).toBeTruthy()
    await user.click(within(dialog).getByRole('button', { name: 'Keep it' }))
    expect(hoisted.deletes).toEqual([])
  })
  it('Confirm cancels it', async () => {
    const user = await setup()
    const dialog = await screen.findByRole('dialog')
    await user.click(within(dialog).getByRole('button', { name: 'Cancel alert' }))
    await waitFor(() => expect(hoisted.deletes).toEqual([{ table: 'stock_watch', id: 'W1' }]))
  })
})

describe('AccountView payment method remove', () => {
  const setup = async () => {
    hoisted.rows.consumer_payment_methods = [
      { id: 'PM1', kind: 'Visa', detail: '•••• 4242', holder: 'Priya Raman', expires: '12/2030', is_primary: true, status: 'active', added: '01 Jan 2026' },
    ]
    render(<PaymentsModal onClose={() => {}} showToast={() => {}} />)
    const user = userEvent.setup()
    await user.click(await screen.findByRole('button', { name: /Remove Visa/ }))
    return user
  }
  it('asks first, naming the card; Cancel removes nothing', async () => {
    const user = await setup()
    const dialogs = await screen.findAllByRole('dialog')
    const confirm = dialogs[dialogs.length - 1]
    expect(within(confirm).getByText(/Remove Visa •••• 4242/)).toBeTruthy()
    await user.click(within(confirm).getByRole('button', { name: 'Cancel' }))
    expect(hoisted.deletes).toEqual([])
  })
  it('Confirm removes it', async () => {
    const user = await setup()
    const dialogs = await screen.findAllByRole('dialog')
    await user.click(within(dialogs[dialogs.length - 1]).getByRole('button', { name: 'Remove' }))
    await waitFor(() => expect(hoisted.rpcs).toEqual([{ fn: 'remove_payment_method', args: { p_id: 'PM1' } }]))
    expect(hoisted.deletes).toEqual([])
  })
})
