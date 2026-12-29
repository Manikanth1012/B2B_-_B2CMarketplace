/* Spec 35: attribution precedence and expiry, the commission arithmetic, the
   shopper's label and the statement split by source. */
import { describe, expect, it } from 'vitest'
import {
  assignmentEnds, attributionFor, md5ForTest, referralExpires, shopperLabel,
} from './resellerAttribution'
import {
  clawback, commissionAmount, monthEarns, monthNo, nextStep, rateAt, saleValue, splitBySource, withinClawbackWindow,
} from './resellerCommission'

const STD = [{ from: 0, rate: 4 }, { from: 100000, rate: 5 }, { from: 300000, rate: 6 }]

describe('attribution', () => {
  const asg = (o: Partial<Parameters<typeof attributionFor>[1][number]> = {}) =>
    ({ reseller: 'R1', startsOn: '2026-12-01', endsOn: '2027-12-01', ended: false, resellerActive: true, ...o })
  const ref = (o: Partial<Parameters<typeof attributionFor>[2][number]> = {}) =>
    ({ reseller: 'R2', firstSeen: '2026-12-10T09:00:00Z', expires: '2027-01-09T09:00:00Z', state: 'open' as const, resellerActive: true, ...o })

  it('an assignment beats a link', () => {
    expect(attributionFor('2026-12-20', [asg()], [ref()])).toEqual({ reseller: 'R1', basis: 'assigned' })
  })
  it('the first open referral beats a later one; a conflict attributes nothing', () => {
    const r = attributionFor('2026-12-20', [], [ref({ reseller: 'R3', firstSeen: '2026-12-15T00:00:00Z' }), ref(), ref({ reseller: 'R4', state: 'conflict' })])
    expect(r).toEqual({ reseller: 'R2', basis: 'link' })
  })
  it('a referral 31 days old, an ended assignment and a suspended reseller attribute nothing', () => {
    expect(attributionFor('2027-01-10', [], [ref()])).toBeNull()
    expect(attributionFor('2026-12-20', [asg({ ended: true })], [])).toBeNull()
    expect(attributionFor('2026-12-20', [asg({ resellerActive: false })], [ref({ resellerActive: false })])).toBeNull()
  })
  it('a referral lasts 30 days; an order moves an assignment to 12 months from it', () => {
    expect(referralExpires('2026-12-10')).toBe('2027-01-09')
    expect(assignmentEnds('2026-12-29')).toBe('2027-12-29')
    expect(assignmentEnds('2028-02-29')).toBe('2029-02-28')
  })
})

describe('the shopper label', () => {
  it('is md5 as the database makes it, per reseller, never the id', () => {
    expect(md5ForTest('')).toBe('d41d8cd98f00b204e9800998ecf8427e')
    expect(md5ForTest('abc')).toBe('900150983cd24fb0d6963f7d28e17f72')
    const user = '6b3f9e2a-0000-4000-8000-000000000001'
    const a = shopperLabel('PTR-1009', user)
    expect(a).toMatch(/^Shopper [0-9A-F]{6}$/)
    expect(a).toBe(`Shopper ${md5ForTest(`${user}:PTR-1009`).slice(0, 6).toUpperCase()}`)
    expect(shopperLabel('PTR-2000', user)).not.toBe(a)
    expect(a).not.toContain(user.slice(0, 6))
  })
})

describe('commission', () => {
  it('is on the sale value without tax, at the tier for the trailing value, to two decimals', () => {
    expect(saleValue(118, 18)).toBe(100)
    expect(rateAt(4, STD, 99999.99)).toBe(4)
    expect(rateAt(4, STD, 100000)).toBe(5)
    expect(rateAt(4, STD, 450000)).toBe(6)
    expect(commissionAmount(123.45, 4, null)).toEqual({ amount: 4.94, capped: false })
    expect(nextStep(STD, 80000)).toEqual({ from: 100000, rate: 5, toGo: 20000 })
    expect(nextStep(STD, 300000)).toBeNull()
  })
  it('is capped at the marketplace commission on a third-party line, never on its own items', () => {
    expect(commissionAmount(100, 95, 12)).toEqual({ amount: 12, capped: true })
    expect(commissionAmount(100, 95, null)).toEqual({ amount: 95, capped: false })
  })
  it('claws back in proportion, never more than is left, within 180 days', () => {
    expect(clawback(4, 50, 100)).toBe(2)
    expect(clawback(4, 150, 100)).toBe(4)
    expect(clawback(4, 50, 100, 3)).toBe(1)
    expect(withinClawbackWindow('2026-06-01', '2026-11-28')).toBe(true)
    expect(withinClawbackWindow('2026-06-01', '2026-11-29')).toBe(false)
  })
  it('earns for the recurring months, counted from the first billed month', () => {
    expect(monthNo('2026-10-01', '2026-10-01')).toBe(1)
    expect(monthNo('2026-10-01', '2027-01-01')).toBe(4)
    expect(monthEarns(12, 12)).toBe(true)
    expect(monthEarns(13, 12)).toBe(false)
  })
  it('splits a statement into sales and channel commission', () => {
    expect(splitBySource([{ source: 'order', net: 90 }, { source: 'reseller_commission', net: 4 }, { source: 'refund', net: -10 }, { source: 'reseller_commission', net: -1 }]))
      .toEqual({ sales: 80, channel: 3 })
  })
})
