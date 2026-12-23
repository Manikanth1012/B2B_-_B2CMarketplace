import { describe, it, expect } from 'vitest'
import {
  windowEnd, windowDays, longDate, buyerBadge, sellerChip, confirmLabel, reasonsFor, detailProblem,
  canReport, defaultRefunds, refundProblem, refundPayload, termsProblem, isProtectionHold, effectiveOutcome,
} from './protection'
import { summarise } from './jobLog'

describe('buyer protection, pure', () => {
  it('ends the window across month and year ends, and not at all at 0 days', () => {
    expect(windowEnd('2026-12-29', 7)).toBe('2027-01-05')
    expect(windowEnd('2027-01-30', 2)).toBe('2027-02-01')
    expect(windowEnd('2028-02-28', 1)).toBe('2028-02-29')
    expect(windowEnd('2026-12-29', 0)).toBeNull()
    expect(longDate('2027-01-05')).toBe('5 Jan 2027')
    expect(windowDays({ enabled: false, shipped_days: 7, activated_days: 2 }, 'shipped')).toBe(0)
    expect(windowDays({ enabled: true, shipped_days: 7, activated_days: 2 }, 'activated')).toBe(2)
  })

  it('words the badge per state and funding', () => {
    const base = { protected_until: '2027-01-05', dispute_due: '2027-01-08', dispute_outcome: null }
    expect(buyerBadge({ ...base, state: 'protected', funding: 'prepaid' }))
      .toEqual({ tone: 'info', label: 'Protected until 5 Jan', line: 'Your payment is held by the marketplace until 5 Jan' })
    expect(buyerBadge({ ...base, state: 'protected', funding: 'on_account' }).line)
      .toBe('The seller is paid once you confirm, or on 5 Jan')
    expect(buyerBadge({ ...base, state: 'disputed', funding: 'prepaid' }).label).toBe('Disputed – the marketplace decides by 8 Jan')
    expect(buyerBadge({ ...base, state: 'released', funding: 'prepaid' }).label).toBe('Released to the seller')
    const s = { protected_until: '2027-01-05', released_on: '2027-01-03' }
    expect(sellerChip({ ...s, state: 'protected', funding: 'prepaid' }).label).toBe('Paid – held until 5 Jan')
    expect(sellerChip({ ...s, state: 'protected', funding: 'on_account' }).label).toBe('On account – paid to you once accepted, or on 5 Jan')
    expect(sellerChip({ ...s, state: 'disputed', funding: 'prepaid' }).label).toBe('Disputed – frozen until the marketplace decides')
    expect(sellerChip({ ...s, state: 'released', funding: 'prepaid' }).label).toBe('Released 3 Jan')
    expect(confirmLabel('shipped')).toBe('Received as described')
    expect(confirmLabel('activated')).toBe('Working as described')
  })

  it('offers the as-described reasons per kind, and asks for six words', () => {
    expect(reasonsFor('shipped')).toEqual(['not-received', 'faulty'])
    expect(reasonsFor('activated')).toEqual(['not-activated', 'faulty'])
    expect(detailProblem('It broke')).not.toBeNull()
    expect(detailProblem('The screen arrived cracked and dark')).toBeNull()
    expect(canReport({ state: 'protected', protected_until: '2027-01-05', dispute_id: null }, '2027-01-05')).toBe(true)
    expect(canReport({ state: 'protected', protected_until: '2027-01-05', dispute_id: null }, '2027-01-06')).toBe(false)
    expect(canReport({ state: 'protected', protected_until: '2027-01-05', dispute_id: 'DSP-1' }, '2027-01-01')).toBe(false)
  })

  it('starts refunds in full, never above an item, at least one for a part refund', () => {
    const items = [{ item_id: 'a', product_name: 'Sensor', quantity: 1, total: 100 }, { item_id: 'b', product_name: 'Cable', quantity: 2, total: 20 }]
    expect(defaultRefunds(items)).toEqual({ a: 100, b: 20 })
    expect(refundProblem('partial', items, { a: 101, b: 0 })).toMatch(/cannot be more/)
    expect(refundProblem('partial', items, { a: 0, b: 0 })).toMatch(/at least one item/)
    expect(refundProblem('partial', items, { a: -1 })).toMatch(/0 or more/)
    expect(refundProblem('partial', items, { a: 40 })).toBeNull()
    expect(refundProblem('refunded', items, {})).toBeNull()
    expect(refundPayload(items, { a: 40.004, b: 0 })).toEqual([{ item: 'a', amount: 40 }])
    // Every item in full is a refund in full.
    expect(effectiveOutcome('partial', items, { a: 100, b: 20 })).toBe('refunded')
    expect(effectiveOutcome('partial', items, { a: 100, b: 10 })).toBe('partial')
    expect(effectiveOutcome('upheld_seller', items, { a: 100, b: 20 })).toBe('upheld_seller')
  })

  it('checks terms as the database does', () => {
    expect(termsProblem({ enabled: true, shipped_days: 0, activated_days: 0, decide_days: 5 })).toMatch(/nothing is protected/)
    expect(termsProblem({ enabled: true, shipped_days: 31, activated_days: 2, decide_days: 5 })).toMatch(/0 to 30/)
    expect(termsProblem({ enabled: true, shipped_days: 7, activated_days: 15, decide_days: 5 })).toMatch(/0 to 14/)
    expect(termsProblem({ enabled: true, shipped_days: 7, activated_days: 2, decide_days: 0 })).toMatch(/1 to 30/)
    expect(termsProblem({ enabled: false, shipped_days: 0, activated_days: 0, decide_days: 5 })).toBeNull()
    expect(isProtectionHold({ protection_id: 'PRT-1001' })).toBe(true)
    expect(isProtectionHold({ protection_id: null })).toBe(false)
  })

  it('summarises the nightly job', () => {
    expect(summarise('protection', { released: 3, closed: 1, reminded: 0, faults: 0 })).toBe('3 protections released, 1 closed')
  })
})
