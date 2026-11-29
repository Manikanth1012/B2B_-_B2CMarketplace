import { describe, expect, it } from 'vitest'
import {
  daysInMonth, isSupplementary, missedMonthGoesTo, monthLabel, partMonth, subscriptionInvoiceId, supplementaryInvoiceId,
} from './subscriptionBilling'

describe('part months', () => {
  it('counts the days in a month, leap years included', () => {
    expect(daysInMonth('2026-09-14')).toBe(30)
    expect(daysInMonth('2026-02-01')).toBe(28)
    expect(daysInMonth('2028-02-01')).toBe(29)
    expect(daysInMonth('2026-12-31')).toBe(31)
  })

  it('bills from the day it started to the month end, pro rata by days', () => {
    const p = partMonth({ monthly: 90, unitPrice: 30, started: '2026-09-20', month: '2026-09-01' })
    expect(p).toMatchObject({ days: 11, of: 30, amount: 33, unitPrice: 11 })
    expect(p.label).toBe('Part month 20–30 Sep 2026')
  })

  it('rounds to the cent', () => {
    expect(partMonth({ monthly: 100, unitPrice: 50, started: '2026-10-10', month: '2026-10-01' }).amount).toBe(70.97)
  })

  it('bills a whole month missed as the whole month, and says so', () => {
    const p = partMonth({ monthly: 90, unitPrice: 30, started: '2026-08-20', month: '2026-09-01' })
    expect(p).toMatchObject({ days: 30, of: 30, amount: 90 })
    expect(p.label).toBe('Month not billed at the time: Sep 2026')
    expect(partMonth({ monthly: 90, unitPrice: 30, started: '2026-09-01', month: '2026-09-01' }).amount).toBe(90)
  })

  it('owes nothing for a month before it started', () => {
    expect(partMonth({ monthly: 90, unitPrice: 30, started: '2026-10-02', month: '2026-09-01' }).amount).toBe(0)
  })

  it('prints the month as the database does', () => {
    expect(monthLabel('2026-11-30')).toBe('Nov 2026')
  })
})

describe('supplementary invoices', () => {
  it('numbers the month’s invoice -S and its supplement -S2', () => {
    expect(subscriptionInvoiceId('ENT-2007', '2026-09-01', 'INR')).toBe('INV-2007-202609-INR-S')
    expect(supplementaryInvoiceId('ENT-2007', '2026-09-15', 'USD')).toBe('INV-2007-202609-USD-S2')
    expect(isSupplementary('INV-2007-202609-USD-S2')).toBe(true)
    expect(isSupplementary('INV-2007-202609-USD-S')).toBe(false)
    expect(isSupplementary('INV-2007-202609-USD')).toBe(false)
  })

  it('raises -S2 only when the account-month has no subscription invoice; else a part-month line', () => {
    expect(missedMonthGoesTo({ invoiced: false, billed: false })).toBe('supplementary invoice')
    expect(missedMonthGoesTo({ invoiced: true, billed: false })).toBe('part-month line')
    expect(missedMonthGoesTo({ invoiced: true, billed: true })).toBe('nowhere')
  })
})
