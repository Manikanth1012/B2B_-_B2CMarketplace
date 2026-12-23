import { describe, it, expect } from 'vitest'
import {
  allowance, applyCredits, chargeText, disputeNote, ladderProblems, monthLabel, priceText, rateLadder,
  statementLabel, usageNum, usedPct,
} from './usage'
import { IOT_TIERS, LADDER_CASES, SELF_CHECK_TIERS, SPEC_LINE } from './usageFixtures'

describe('graduated rating', () => {
  for (const c of LADDER_CASES) {
    it(c.name, () => {
      const r = rateLadder(c.used, c.included, c.tiers)
      expect(r.billable).toBeCloseTo(c.billable, 6)
      expect(r.amount).toBe(c.amount)
      expect(r.breakdown).toHaveLength(c.tiersUsed)
    })
  }

  it('prices each tier only for the units inside it', () => {
    const r = rateLadder(130, 10, SELF_CHECK_TIERS)
    expect(r.breakdown.map(t => [t.from, t.up_to, t.quantity, t.unit_price])).toEqual([[0, 100, 100, 0.5], [100, null, 20, 0.25]])
  })

  it('never lowers the amount for one more unit, so there is no cliff', () => {
    let last = -1
    for (let u = 0; u <= 1200; u += 0.5) {
      const a = rateLadder(u, 10, SELF_CHECK_TIERS).amount
      expect(a).toBeGreaterThanOrEqual(last)
      last = a
    }
  })

  it('rounds the month once, not each tier', () => {
    /* 0.333… + 0.333… per tier would round to 0.66; once, it is 0.67. */
    const r = rateLadder(2, 0, [{ up_to: 1, unit_price: 1 / 3 }, { up_to: null, unit_price: 1 / 3 }])
    expect(r.amount).toBe(0.67)
  })

  it('treats nothing used, or a negative figure, as nothing', () => {
    expect(rateLadder(-4, 0, IOT_TIERS).amount).toBe(0)
    expect(rateLadder(0, 0, IOT_TIERS).breakdown).toEqual([])
  })
})

describe('the allowance', () => {
  it('is per unit times the quantity, plus the fixed part', () => {
    expect(allowance({ included_per_unit: 2, included_fixed: 0 }, 400)).toBe(800)
    expect(allowance({ included_per_unit: 0.5, included_fixed: 25 }, 3)).toBe(26.5)
    expect(allowance({ included_per_unit: 0, included_fixed: 0 }, 10)).toBe(0)
  })
})

describe('the ladder\'s problems', () => {
  it('accepts a good ladder', () => {
    expect(ladderProblems(SELF_CHECK_TIERS)).toEqual([])
    expect(ladderProblems({ tiers: IOT_TIERS, included_per_unit: 2, included_fixed: 0 })).toEqual([])
  })
  it('names a descending ladder, a second open tier and a negative price, as the database does', () => {
    expect(ladderProblems([{ up_to: 100, unit_price: 1 }, { up_to: 50, unit_price: 1 }, { up_to: null, unit_price: 1 }]))
      .toContain('Tier 2 must end above 100, where tier 1 ends.')
    expect(ladderProblems([{ up_to: null, unit_price: 1 }, { up_to: null, unit_price: 1 }]))
      .toContain('Only the last tier may be open; tier 1 is open.')
    expect(ladderProblems([{ up_to: null, unit_price: -1 }])).toContain('Tier 1 has a negative price.')
  })
  it('wants at least one tier, an open last tier, prices and non-negative allowances', () => {
    expect(ladderProblems([])).toEqual(['There must be at least one tier.'])
    expect(ladderProblems([{ up_to: 10, unit_price: 1 }])).toEqual(['The last tier must be open: leave its "up to" empty.'])
    expect(ladderProblems([{ up_to: null } as never])).toEqual(['Tier 1 has no price.'])
    expect(ladderProblems({ tiers: SELF_CHECK_TIERS, included_per_unit: -1 })).toEqual(['The allowance (included per unit) cannot be negative.'])
    expect(ladderProblems([{ up_to: 0, unit_price: 1 }, { up_to: null, unit_price: 1 }])).toEqual(['Tier 1 must end above 0.'])
  })
})

describe('the words on the line', () => {
  it('reads as the spec words it', () => {
    const r = rateLadder(912.4, 800, IOT_TIERS)
    expect(chargeText({
      kind: 'usage', subscription: 'IoT Connect 2 GB', label: 'Data', unit: 'GB', covers_month: '2026-12-01',
      quantity: 912.4, included: 800, billable: r.billable, quantity_delta: 912.4, amount: r.amount, breakdown: r.breakdown,
    })).toBe(SPEC_LINE)
  })
  it('lists every tier, and says when usage stayed within the allowance', () => {
    const r = rateLadder(440, 10, SELF_CHECK_TIERS)
    const base = { kind: 'usage' as const, subscription: 'ZZ32 Metered', label: 'Data', unit: 'GB', covers_month: '2026-10-01', quantity_delta: 440 }
    expect(chargeText({ ...base, quantity: 440, included: 10, billable: r.billable, amount: r.amount, breakdown: r.breakdown }))
      .toBe('ZZ32 Metered — Data, Oct 2026: 440 GB used, 10 GB included, 100 GB at 0.50, 330 GB at 0.25')
    expect(chargeText({ ...base, quantity: 4, included: 10, billable: 0, amount: 0, breakdown: [] }))
      .toBe('ZZ32 Metered — Data, Oct 2026: 4 GB used, within the 10 GB included')
  })
  it('words corrections and late usage', () => {
    const base = { kind: 'adjustment' as const, subscription: 'ZZ32 Metered', unit: 'GB', covers_month: '2026-11-01', quantity: 0, included: 0, billable: 0, breakdown: [] }
    expect(chargeText({ ...base, label: 'Data', quantity_delta: -14.2, amount: -11.36 }))
      .toBe('ZZ32 Metered — Correction to Nov 2026 data usage: −14.2 GB')
    expect(chargeText({ ...base, label: 'SMS', unit: 'SMS', quantity_delta: 1000, amount: 4.5 }))
      .toBe('ZZ32 Metered — SMS usage added to Nov 2026 after it was billed: +1000 SMS')
  })
  it('prints quantities without trailing zeros and prices with at least two decimals', () => {
    expect(usageNum(800)).toBe('800')
    expect(usageNum(112.4)).toBe('112.4')
    expect(usageNum(0.000001)).toBe('0.000001')
    expect(priceText(0.8)).toBe('0.80')
    expect(priceText(0.0045)).toBe('0.0045')
    expect(priceText(3)).toBe('3.00')
    expect(monthLabel('2026-12-01')).toBe('Dec 2026')
    expect(statementLabel('Data', '2026-12-01')).toBe('Usage · Data · Dec 2026')
  })
  it('fills the dispute note with the meter, the month and the quantity', () => {
    expect(disputeNote({ description: SPEC_LINE, covers_month: '2026-12-01' }))
      .toBe(`Disputing usage for Dec 2026: ${SPEC_LINE}. Please check the quantity against the records.`)
  })
})

describe('the floor on credits', () => {
  it('applies a credit only down to 0 and carries the rest', () => {
    expect(applyCredits(24.5, [-112.5])).toEqual({ applied: [24.5], carried: [88], net: 0 })
  })
  it('applies credits in turn, and none once the net is 0', () => {
    expect(applyCredits(30, [-10, -25, -5])).toEqual({ applied: [10, 20, 0], carried: [0, 5, 5], net: 0 })
    expect(applyCredits(100, [-12.34])).toEqual({ applied: [12.34], carried: [0], net: 87.66 })
  })
  it('measures the allowance used', () => {
    expect(usedPct(400, 800)).toBe(50)
    expect(usedPct(912.4, 800)).toBe(114)
    expect(usedPct(5, 0)).toBeNull()
  })
})
