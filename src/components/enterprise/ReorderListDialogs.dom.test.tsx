/* Save as reorder list, and Add to list… (spec 29). */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
const h = vi.hoisted(() => ({ load: vi.fn(), save: vi.fn() }))
vi.mock('../../lib/reorderListsRepo', async orig => ({
  ...(await orig<object>()),
  loadReorderLists: () => h.load(),
  saveReorderList: (...a: unknown[]) => h.save(...a),
}))

import { SaveAsListButton, AddToListDialog } from './ReorderListDialogs'

afterEach(() => { cleanup(); vi.clearAllMocks() })
const lines = [{ product_id: 'P1', quantity: 4, cost_centre: 'CC-1', note: null }]

describe('SaveAsListButton', () => {
  it('is not shown to somebody who cannot raise requisitions', () => {
    render(<SaveAsListButton canWrite={false} suggested="x" lines={lines} />)
    expect(screen.queryByRole('button')).toBeNull()
  })

  it('saves the order\'s lines as a new list under the name chosen', async () => {
    h.load.mockResolvedValue({ ok: true, value: [] })
    h.save.mockResolvedValue({ ok: true, value: { id: 'L1' } })
    const user = userEvent.setup()
    render(<SaveAsListButton canWrite suggested="Reorder of ORD-9" lines={lines} />)
    await user.click(screen.getByRole('button', { name: 'Save as reorder list' }))
    const dialog = await screen.findByRole('dialog')
    expect((within(dialog).getByLabelText(/List name/) as HTMLInputElement).value).toBe('Reorder of ORD-9')
    await user.click(within(dialog).getByRole('button', { name: 'Save list' }))
    await waitFor(() => expect(h.save).toHaveBeenCalledWith(null, 'Reorder of ORD-9', lines))
  })

  it('refuses a name the account already uses', async () => {
    h.load.mockResolvedValue({ ok: true, value: [{ id: 'L0', name: 'Reorder of ORD-9', lines: [] }] })
    const user = userEvent.setup()
    render(<SaveAsListButton canWrite suggested="Reorder of ORD-9" lines={lines} />)
    await user.click(screen.getByRole('button', { name: 'Save as reorder list' }))
    const dialog = await screen.findByRole('dialog')
    await user.click(within(dialog).getByRole('button', { name: 'Save list' }))
    expect(await within(dialog).findByText(/already have a list called Reorder of ORD-9/)).toBeTruthy()
    expect(h.save).not.toHaveBeenCalled()
  })
})

describe('AddToListDialog', () => {
  it('puts a product on an existing list, adding to its lines', async () => {
    h.load.mockResolvedValue({ ok: true, value: [{ id: 'L1', name: 'Monthly', updated_at: '2026-12-10T09:00:00Z', lines: [{ product_id: 'P1', quantity: 4, cost_centre: null, note: null }] }] })
    h.save.mockResolvedValue({ ok: true, value: { id: 'L1' } })
    const user = userEvent.setup()
    render(<AddToListDialog product={{ id: 'P2', name: 'Hard hats' }} onClose={() => {}} />)
    const dialog = await screen.findByRole('dialog')
    await user.clear(await within(dialog).findByLabelText(/Quantity/))
    await user.type(within(dialog).getByLabelText(/Quantity/), '6')
    await user.click(within(dialog).getByRole('button', { name: 'Add to list' }))
    await waitFor(() => expect(h.save).toHaveBeenCalledWith('L1', 'Monthly', [
      { product_id: 'P1', quantity: 4, cost_centre: null, note: null },
      { product_id: 'P2', quantity: 6, cost_centre: null, note: null },
    ], '2026-12-10T09:00:00Z'))
  })

  it('says reorder lists are not set up yet before the migration', async () => {
    h.load.mockResolvedValue({ ok: false, missing: true, error: 'does not exist' })
    render(<AddToListDialog product={{ id: 'P2', name: 'Hard hats' }} onClose={() => {}} />)
    expect(await screen.findByText(/not set up yet/)).toBeTruthy()
  })
})
