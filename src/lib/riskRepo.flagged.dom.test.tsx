/* The Flagged list's 30 days run from the decision for a decided hold, and
   from the score only for an undecided review (20261128100000). */
import { describe, expect, it, vi } from 'vitest'

vi.mock('./supabase', () => ({ supabase: {} }))

import { flaggedFilter } from './riskRepo'

describe('the Flagged window', () => {
  it('reads review orders by when they were scored, and decided ones by when they were decided', () => {
    const f = flaggedFilter('2026-10-29T00:00:00.000Z')
    expect(f).toBe(
      'and(band.eq.review,decision.is.null,scored_at.gte."2026-10-29T00:00:00.000Z"),'
      + 'and(decision.not.is.null,decided_at.gte."2026-10-29T00:00:00.000Z")')
    expect(f).not.toMatch(/band\.eq\.hold,decision\.not\.is\.null\)/)
  })
})
