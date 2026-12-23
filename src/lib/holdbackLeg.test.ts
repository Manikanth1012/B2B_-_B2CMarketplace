// 20261219200000: the enforced payout leg. A statement raised after the
// cut-over (`carry_paid` false) keeps its holdback and anything under the
// minimum back and carries them out; the next statement pays them, once. A
// statement raised before keeps the old leg, and its positive carry was paid.
import { describe, it, expect } from 'vitest'
import {
  payoutLeg, payableOf, owedFromEarlier, paidFromEarlier, heldOn, keptUnderMinimum,
  withholdsCarry, heldUntilLabel,
} from './settlementCycle'
import type { Terms } from './settlementCycle'
import { payoutAgrees } from './settlement'

describe('payoutLeg (the enforced settlement_payout_leg)', () => {
  it('withholds the holdback and carries it out', () => {
    expect(payoutLeg({ net: 1000, heldBack: 200 })).toEqual(
      { payable: 800, payoutNet: 800, carriedOut: 200, held: 200, keptUnderMinimum: 0 })
  })

  it('pays a holdback carried in with the next period, then clears it', () => {
    const sep = payoutLeg({ net: 1000, heldBack: 200 })
    const oct = payoutLeg({ net: 500, carriedIn: sep.carriedOut, heldBack: 0 })
    expect(oct.payable).toBe(700)
    expect(oct.carriedOut).toBe(0)
    // Across both periods the seller is paid what they earned, exactly once.
    expect(sep.payable + oct.payable + oct.carriedOut).toBe(1500)
  })

  it('converts before testing the minimum, and keeps a small payment back', () => {
    const small = payoutLeg({ net: 1.5, fx: 129, minimum: 250 })
    expect(small).toEqual({ payable: 0, payoutNet: 0, carriedOut: 1.5, held: 0, keptUnderMinimum: 1.5 })
    const next = payoutLeg({ net: 1, carriedIn: small.carriedOut, fx: 129, minimum: 250 })
    expect(next.payable).toBe(2.5)
    expect(next.payoutNet).toBe(322.5)
    expect(next.carriedOut).toBe(0)
  })

  it('carries the holdback and the amount under the minimum together', () => {
    const r = payoutLeg({ net: 300, heldBack: 200, minimum: 250 })
    expect(r).toEqual({ payable: 0, payoutNet: 0, carriedOut: 300, held: 200, keptUnderMinimum: 100 })
  })

  it('still recovers a debt, and carries what is left of it', () => {
    expect(payoutLeg({ net: 150, carriedIn: -100 }).payable).toBe(50)
    const short = payoutLeg({ net: 40, carriedIn: -100, heldBack: 30 })
    expect(short).toEqual({ payable: 0, payoutNet: 0, carriedOut: -60, held: 0, keptUnderMinimum: 0 })
  })

  it('never holds back more than the period has, and never pays below zero', () => {
    expect(payoutLeg({ net: 100, heldBack: 300 })).toEqual(
      { payable: 0, payoutNet: 0, carriedOut: 100, held: 100, keptUnderMinimum: 0 })
    expect(payoutLeg({ net: -50, heldBack: 30 }).payoutNet).toBe(0)
  })
})

describe('payableOf, either side of the cut-over', () => {
  it('a statement raised after it pays net plus the carry in, less what it carries out', () => {
    const s = { net: 900, carry_paid: false, carried_in: 50, held_back: 200, carried_out: 200 }
    expect(withholdsCarry(s)).toBe(true)
    expect(payableOf(s)).toBe(750)
    expect(paidFromEarlier(s)).toBe(50)
    expect(heldOn(s)).toBe(200)
    expect(keptUnderMinimum(s)).toBe(0)
    expect(owedFromEarlier(s)).toBe(0)
  })

  it('separates the holdback from what was kept under the minimum', () => {
    const s = { net: 300, carry_paid: false, held_back: 200, carried_out: 300 }
    expect(payableOf(s)).toBe(0)
    expect(heldOn(s)).toBe(200)
    expect(keptUnderMinimum(s)).toBe(100)
  })

  it('a statement raised before it ignores a positive carry and held nothing', () => {
    const s = { net: 900, carry_paid: true, carried_in: 678.14, held_back: 200, carried_out: 200 }
    expect(withholdsCarry(s)).toBe(false)
    expect(payableOf(s)).toBe(900)
    expect(paidFromEarlier(s)).toBe(0)
    expect(heldOn(s)).toBe(0)
    expect(keptUnderMinimum(s)).toBe(0)
    // A row read before the column existed reads the same way.
    expect(payableOf({ net: 900, carried_in: 678.14, held_back: 200, carried_out: 200 })).toBe(900)
  })

  it('a short statement after it pays nothing and owes its debt', () => {
    const s = { net: -40, carry_paid: false, carried_in: -100, carried_out: -140 }
    expect(payableOf(s)).toBe(0)
    expect(owedFromEarlier(s)).toBe(100)
  })

  it('payoutAgrees reads the same leg', () => {
    expect(payoutAgrees({ net: 900, payout_net: 64125, fx_rate: 85.5, carry_paid: false,
      carried_in: 50, held_back: 200, carried_out: 200 })).toBe(true)
    // Paying the holdback at once on a new statement is drift.
    expect(payoutAgrees({ net: 900, payout_net: 900, fx_rate: 1, carry_paid: false,
      carried_in: 0, held_back: 200, carried_out: 200 })).toBe(false)
  })
})

describe('heldUntilLabel', () => {
  const terms: Terms = {
    partner_id: 'PTR-1', frequency: 'monthly', align: 'calendar', starts_on: '2026-01-01',
    closes_on_day: 0, pay_within_days: 30, hold_days: 14, hold_reason: 'Returns window',
    minimum_payout: 0, payout_currency: 'INR', agreed_on: '2026-01-01', agreed_by: 'x', contract_ref: null,
  }
  it('names the next close', () => {
    expect(heldUntilLabel({ period_end: '2027-01-31' }, terms)).toBe('Held back until 2027-02-28')
  })
  it('says the next statement when the cycle is not known', () => {
    expect(heldUntilLabel({ period_end: '2027-01-31' }, null)).toBe('Held back until the next statement')
  })
})
