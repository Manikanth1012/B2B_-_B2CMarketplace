import { describe, it, expect } from 'vitest'
import {
  availableCreditLine, estimatedDue, estimateSentence, payingHold, holdSentence, orderPayingLine,
  hasPaying, netLabel, HOLD_REASON_LABEL,
} from './credit'
import type { Position } from './credit'
import { daysToPayProblem, validateAmendment } from './contracts'
import { localToday } from './credit'

describe('the local date', () => {
  it('is the calendar day where the reader is, not UTC', () => {
    expect(localToday(new Date(2026, 11, 22, 0, 30))).toBe('2026-12-22')
    expect(localToday(new Date(2027, 0, 1, 23, 59))).toBe('2027-01-01')
  })
})

const fmt = (n: number, c: string) => `${c} ${n.toFixed(2)}`

const pos = (over: Partial<Position> = {}): Position => ({
  account_id: 'ENT-1', company: 'Acme', currency: 'INR', credit_limit: 1000, deposit_held: 0,
  owed: 300, committed: 100, exposure: 400, headroom: 600, over_limit: false, band: 'medium',
  next_review: null, overdue_count: 0, oldest_overdue_due: null, net_days: 30, on_account: 'ok',
  on_account_reason: null, ...over,
})

describe('available credit', () => {
  it('reads "X of Y" inside the limit and "over by" past it', () => {
    expect(availableCreditLine(pos(), fmt)).toBe('Available credit INR 600.00 of INR 1000.00')
    expect(availableCreditLine(pos({ headroom: 0 }), fmt)).toBe('Available credit INR 0.00 of INR 1000.00')
    expect(availableCreditLine(pos({ headroom: -250.5 }), fmt)).toBe('Over by INR 250.50')
  })
  it('knows a position from before spec 30', () => {
    expect(hasPaying(pos())).toBe(true)
    const { on_account: _drop, ...old } = pos()
    expect(hasPaying(old as Position)).toBe(false)
    expect(hasPaying(null)).toBe(false)
    expect(netLabel(45)).toBe('Net 45')
  })
})

describe('the estimated due date', () => {
  it('is the 1st of next month plus the days to pay', () => {
    expect(estimatedDue('2026-12-22', 30)).toBe('2027-01-31')
    expect(estimatedDue('2026-01-31', 30)).toBe('2026-03-03')
    expect(estimatedDue('2026-02-28', 0)).toBe('2026-03-01')
  })
  it('handles Net 0 and Net 45 across a year end', () => {
    expect(estimatedDue('2026-12-01', 0)).toBe('2027-01-01')
    expect(estimatedDue('2026-12-31', 45)).toBe('2027-02-15')
    expect(estimatedDue('2026-11-30', 45)).toBe('2027-01-15')
  })
  it('says it is an estimate', () => {
    expect(estimateSentence('2026-12-22', 30))
      .toBe('Invoiced on the 1st of the month after delivery, due 30 days later: around 2027-01-31 if it is delivered this month.')
  })
})

describe('the hold, before raising', () => {
  const inv = [{ id: 'INV-2', due: '2026-11-10', status: 'overdue' }, { id: 'INV-1', due: '2026-10-01', status: 'overdue' },
    { id: 'INV-3', due: '2026-09-01', status: 'paid' }]
  it('is clear inside the limit', () => {
    expect(payingHold(pos(), 500, 'INR')).toBeNull()
  })
  it('names the refused band first, then the oldest overdue invoice, then the limit', () => {
    expect(payingHold(pos({ band: 'refused', overdue_count: 2 }), 5000, 'INR', inv)).toEqual({ reason: 'refused_band' })
    expect(payingHold(pos({ overdue_count: 2, on_account_reason: 'overdue' }), 5000, 'INR', inv))
      .toEqual({ reason: 'overdue', invoice: { id: 'INV-1', due: '2026-10-01' } })
    expect(payingHold(pos(), 700, 'INR')).toEqual({ reason: 'over_limit', over: 100 })
  })
  it('does not compare the limit across currencies, and says no_rate when the view does', () => {
    expect(payingHold(pos(), 700, 'USD')).toBeNull()
    expect(payingHold(pos({ on_account: 'hold', on_account_reason: 'no_rate' }), 10, 'INR')).toEqual({ reason: 'no_rate' })
  })
  it('words each reason plainly', () => {
    expect(holdSentence({ reason: 'overdue', invoice: { id: 'INV-1', due: '2026-10-01' } }, 'INR', fmt))
      .toBe('Your account has an overdue invoice (INV-1, due 2026-10-01). This will be held until finance releases it.')
    expect(holdSentence({ reason: 'over_limit', over: 100 }, 'INR', fmt))
      .toBe('This would take you past your credit limit by INR 100.00.')
    expect(holdSentence({ reason: 'refused_band' }, 'INR', fmt)).toBe("Your account's credit is under review.")
    expect(holdSentence({ reason: 'no_rate' }, 'INR', fmt)).toMatch(/no exchange rate/)
    expect(HOLD_REASON_LABEL).toEqual({ over_limit: 'Over limit', overdue: 'Overdue invoice', no_rate: 'No exchange rate', refused_band: 'Credit refused' })
  })
})

describe("an order's paying line", () => {
  it('is the estimate before invoicing and the invoice after', () => {
    expect(orderPayingLine({ payment_method: 'on_account', invoice_id: null }, null, 15, '2026-12-22'))
      .toBe('On account · Invoiced on the 1st of the month after delivery, due 15 days later: around 2027-01-16 if it is delivered this month.')
    expect(orderPayingLine({ payment_method: 'on_account', invoice_id: 'INV-9' }, { id: 'INV-9', due: '2027-01-31' }, 30, '2026-12-22'))
      .toBe('On account · Invoice INV-9 due 2027-01-31')
  })
  it('says nothing for another method, or a database before spec 30', () => {
    expect(orderPayingLine({ payment_method: 'card' }, null, 30, '2026-12-22')).toBeNull()
    expect(orderPayingLine({ payment_method: 'On account — Net 30' }, null, 30, '2026-12-22')).toBeNull()
  })
})

describe('days to pay on a terms amendment', () => {
  it('is a whole number from 0 to 120', () => {
    expect(daysToPayProblem('30')).toBeNull()
    expect(daysToPayProblem('0')).toBeNull()
    expect(daysToPayProblem('120')).toBeNull()
    expect(daysToPayProblem('')).toMatch(/how many days/)
    expect(daysToPayProblem('30.5')).toMatch(/whole number/)
    expect(daysToPayProblem('-1')).toMatch(/whole number/)
    expect(daysToPayProblem('121')).toMatch(/at most 120/)
  })
  it('is checked with the amendment only when the form asks for it', () => {
    const base = { kind: 'terms', terms: 'Net 45', was: 'Net 30', now_says: 'Net 45',
      why: 'The account asked for longer terms at renewal.', effective_on: '2026-12-22', signed_on: '2026-12-22' }
    const c = { starts_on: '2026-01-01', ends_on: '2027-12-31' }
    expect(validateAmendment(base, c)).toEqual({ ok: true })
    expect(validateAmendment({ ...base, net_days: '45' }, c)).toEqual({ ok: true })
    expect(validateAmendment({ ...base, net_days: '' }, c).ok).toBe(false)
    expect(validateAmendment({ ...base, kind: 'value', net_days: '' }, c).ok).toBe(true)
  })
})
