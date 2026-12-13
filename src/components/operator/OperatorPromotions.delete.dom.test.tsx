import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

const h = vi.hoisted(() => ({ del: vi.fn() }))
const promo = {
  id: 'p1', name: 'Diwali devices', description: 'Ten percent off',
  effect_type: 'percentage', effect_value: 10, conditions: {}, stacking: false, priority: 50, budget: 1000, spent: 100,
  currency: 'INR', status: 'active', starts_at: null, ends_at: null, sort_order: 0,
}
vi.mock('../../lib/supabase', () => ({
  supabase: {
    from: () => ({
      select: () => ({ order: () => Promise.resolve({ data: [promo] }) }),
      delete: () => ({ eq: (...a: unknown[]) => { h.del(...a); return Promise.resolve({ error: null }) } }),
    }),
  },
}))

import { OperatorPromotions } from './OperatorPromotions'

afterEach(() => { cleanup(); vi.clearAllMocks() })

describe('OperatorPromotions delete', () => {
  it('asks first, naming the promotion, and Cancel deletes nothing', async () => {
    const user = userEvent.setup()
    render(<OperatorPromotions />)
    await user.click(await screen.findByRole('button', { name: 'More actions for Diwali devices' }))
    await user.click(screen.getByRole('menuitem', { name: /Delete/ }))
    const dialog = await screen.findByRole('dialog')
    expect(within(dialog).getByText('Delete promotion?')).toBeTruthy()
    expect(within(dialog).getByText(/Diwali devices will be removed/)).toBeTruthy()
    await user.click(within(dialog).getByRole('button', { name: 'Cancel' }))
    expect(h.del).not.toHaveBeenCalled()
  })

  it('deletes only after Confirm', async () => {
    const user = userEvent.setup()
    render(<OperatorPromotions />)
    await user.click(await screen.findByRole('button', { name: 'More actions for Diwali devices' }))
    await user.click(screen.getByRole('menuitem', { name: /Delete/ }))
    const dialog = await screen.findByRole('dialog')
    expect(h.del).not.toHaveBeenCalled()
    await user.click(within(dialog).getByRole('button', { name: 'Delete promotion' }))
    await waitFor(() => expect(h.del).toHaveBeenCalledWith('id', 'p1'))
  })
})
