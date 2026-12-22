// The TypeScript mirror of the database's `settlement_payout_leg`, which every
// "due" and "paid" total on the operator and seller screens adds up.
import { describe, it, expect } from 'vitest'
import { payableOf, owedFromEarlier } from './settlementCycle'
import { payoutAgrees } from './settlement'

describe('payableOf', () => {
  it('is the net when nothing is retained, returned or owed', () => {
    expect(payableOf({ net: 150 })).toBe(150)
  })

  it('takes a debt carried in off the payout (Sep −100 carried, Oct 150 pays 50)', () => {
    expect(payableOf({ net: 150, carried_in: -100 })).toBe(50)
    expect(owedFromEarlier({ net: 150, carried_in: -100 })).toBe(100)
  })

  it('is never below zero: a short statement pays nothing', () => {
    expect(payableOf({ net: -100 })).toBe(0)
    expect(payableOf({ net: 40, carried_in: -100 })).toBe(0)
  })

  it('ignores a positive carried-in (the holdback), as the database does', () => {
    expect(payableOf({ net: 150, carried_in: 30 })).toBe(150)
    expect(owedFromEarlier({ net: 150, carried_in: 30 })).toBe(0)
  })

  it('takes the reserve retained off and adds the reserve returned', () => {
    expect(payableOf({ net: 1000, reserve_withheld: 100, reserve_released: 40 })).toBe(940)
  })

  it('reads numbers PostgREST hands back as strings', () => {
    expect(payableOf({ net: '150.00', carried_in: '-100.00' })).toBe(50)
  })
})

describe('payoutAgrees with a debt carried in', () => {
  it('agrees when the payout is the net less the debt, converted', () => {
    expect(payoutAgrees({ net: 150, payout_net: 5000, fx_rate: 100, carried_in: -100 })).toBe(true)
  })

  it('agrees with a zero payout on a short statement', () => {
    expect(payoutAgrees({ net: -100, payout_net: 0, fx_rate: 1 })).toBe(true)
  })

  it('flags a payout that ignored the debt', () => {
    expect(payoutAgrees({ net: 150, payout_net: 150, fx_rate: 1, carried_in: -100 })).toBe(false)
  })
})
