import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen } from '@testing-library/react'

/* No database here: CI has no Supabase keys, and supabase.ts throws without them. */
const promo = {
  id: 'p1', name: 'Diwali devices: ten percent off every gateway and sensor bundle', description: 'A long description that the table clamps to two lines',
  effect_type: 'percentage', effect_value: 10, conditions: {}, stacking: false, priority: 50, budget: 1000, spent: 100,
  currency: 'INR', status: 'active', starts_at: null, ends_at: null, sort_order: 0,
}
vi.mock('../../lib/supabase', () => ({
  supabase: { from: () => ({ select: () => ({ order: () => Promise.resolve({ data: [promo] }) }) }) },
}))

import { OperatorPromotions } from './OperatorPromotions'

afterEach(() => cleanup())

describe('OperatorPromotions', () => {
  it('a clamped name keeps its full text as the hover title', async () => {
    render(<OperatorPromotions />)
    /* The name also appears, screen-reader only, in the row's buttons; the cell is found by its title. */
    const cell = await screen.findByTitle(promo.name)
    expect(cell.tagName).toBe('TD')
    expect(screen.getByTitle(promo.description).tagName).toBe('TD')
  })
})
