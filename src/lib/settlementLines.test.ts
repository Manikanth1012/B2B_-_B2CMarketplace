import { describe, it, expect } from 'vitest'
import {
  round2, origGross, toUsd, lineMoney, paymentFee, lateDate, ledgerLegs, isBalanced, priceLine,
  accountMovement, spreadFee,
} from './settlementLines'

describe('settlement line arithmetic', () => {
  it('rounds half away from zero, as Postgres does', () => {
    expect(round2(1.005)).toBe(1.01)
    expect(round2(2.675)).toBe(2.68)
    expect(round2(-1.005)).toBe(-1.01)
    expect(round2(0)).toBe(0)
  })

  it('takes a tax-inclusive price as it is and adds tax to an exclusive one', () => {
    expect(origGross({ unitPrice: 14999, quantity: 2, inclusive: true, taxRate: 18 })).toBe(29998)
    expect(origGross({ unitPrice: 100, quantity: 3, inclusive: false, taxRate: 16 })).toBe(348)
  })

  it('converts at the order-date rate and refuses to invent one', () => {
    expect(toUsd(29998, 87.42)).toBe(343.15)
    expect(toUsd(100, 1)).toBe(100)
    expect(toUsd(100, null)).toBeNull()
    expect(toUsd(100, 0)).toBeNull()
  })

  it('splits tax out of the gross and prices commission on the gross', () => {
    const m = lineMoney({ gross: 343.15, taxRate: 18, commissionRate: 12.5, fees: 6.72, refunds: 0 })
    expect(m.tax).toBe(52.34)          // 343.15 × 18 / 118
    expect(m.commission).toBe(42.89)   // 343.15 × 12.5%
    expect(m.net).toBe(293.54)         // 343.15 − 42.89 − 6.72
  })

  it('takes refunds off the net', () => {
    const m = lineMoney({ gross: 100, taxRate: 0, commissionRate: 10, fees: 0, refunds: 25 })
    expect(m).toEqual({ tax: 0, commission: 10, net: 65 })
  })

  it('charges the payment fee once per order and seller', () => {
    expect(paymentFee({ grossWritten: 343.15, pct: 1.9, flat: 0.2, firstForOrder: true })).toBe(6.72)
    expect(paymentFee({ grossWritten: 343.15, pct: 1.9, flat: 0.2, firstForOrder: false })).toBe(6.52)
    expect(paymentFee({ grossWritten: 0, pct: 0, flat: 0, firstForOrder: true })).toBe(0)
  })

  it('holds a line with no rate or no plan rather than pricing it', () => {
    expect(priceLine({ unitPrice: 10, quantity: 1, inclusive: true, taxRate: 0, fxRate: null, commissionRate: 10 }).held).toBe(true)
    expect(priceLine({ unitPrice: 10, quantity: 1, inclusive: true, taxRate: 0, fxRate: 1, commissionRate: null }).held).toBe(true)
    const ok = priceLine({ unitPrice: 549, quantity: 1, inclusive: true, taxRate: 18, fxRate: 87.42, commissionRate: 15, fees: 0.32 })
    expect(ok).toMatchObject({ held: false, origGross: 549, gross: 6.28, tax: 0.96, commission: 0.94, net: 5.02 })
  })
})

describe('the late-period rule', () => {
  it('keeps a sale in an open period where it is', () => {
    expect(lateDate('2026-12-10', '2026-11-30')).toEqual({ occurredOn: '2026-12-10', lateFrom: null })
    expect(lateDate('2026-12-10', null)).toEqual({ occurredOn: '2026-12-10', lateFrom: null })
  })

  it('moves a sale in a settled period to the first day after it, keeping its date', () => {
    expect(lateDate('2026-09-14', '2026-11-30')).toEqual({ occurredOn: '2026-12-01', lateFrom: '2026-09-14' })
    expect(lateDate('2026-11-30', '2026-11-30')).toEqual({ occurredOn: '2026-12-01', lateFrom: '2026-11-30' })
    expect(lateDate('2026-12-31', '2026-12-31')).toEqual({ occurredOn: '2027-01-01', lateFrom: '2026-12-31' })
  })
})

describe('the posting', () => {
  it('balances a sale with no tax leg: the seller remits the tax, so payable is gross less commission and fees', () => {
    const legs = ledgerLegs({ gross: 343.15, tax: 52.34, commission: 42.89, fees: 6.72, refunds: 0 })
    expect(isBalanced(legs)).toBe(true)
    expect(legs.some(g => g.account === '2200')).toBe(false)
    expect(legs.find(g => g.account === '2010')?.credit).toBe(293.54)
    expect(legs.find(g => g.account === '1010')?.debit).toBe(343.15)
  })

  it('moves seller payable by exactly the line net, refunds included', () => {
    const line = { gross: 100, tax: 13.79, commission: 10, fees: 2.1, refunds: 25 }
    const net = lineMoney({ gross: 100, taxRate: 16, commissionRate: 10, fees: 2.1, refunds: 25 }).net
    expect(accountMovement(ledgerLegs(line), '2010')).toBe(net)
    expect(accountMovement(ledgerLegs(line), '1010')).toBe(-75)
  })

  it('balances a refund line as the reverse of cash and payable', () => {
    const legs = ledgerLegs({ gross: 0, tax: 0, commission: 0, fees: 0, refunds: 25 })
    expect(legs).toHaveLength(2)
    expect(isBalanced(legs)).toBe(true)
    expect(accountMovement(legs, '2010')).toBe(-25)
  })

  it('refuses an entry whose commission and fees exceed its gross', () => {
    expect(isBalanced(ledgerLegs({ gross: 10, commission: 8, fees: 3, refunds: 0 }))).toBe(false)
    expect(isBalanced(ledgerLegs({ gross: 10, tax: 9, commission: 5, fees: 1, refunds: 0 }))).toBe(true)
  })

  it('balances whatever the rounding, and payable always equals net', () => {
    for (let i = 1; i < 400; i++) {
      const gross = round2(i * 3.37)
      const fees = paymentFee({ grossWritten: gross, pct: 1.9, flat: 0.2, firstForOrder: i % 2 === 0 })
      const m = lineMoney({ gross, taxRate: 16, commissionRate: 11.25, fees, refunds: 0 })
      const legs = ledgerLegs({ gross, tax: m.tax, commission: m.commission, fees, refunds: 0 })
      expect(isBalanced(legs)).toBe(true)
      expect(accountMovement(legs, '2010')).toBe(m.net)
    }
  })
})

describe('the payment fee across lines', () => {
  it('lands on the largest line first and never makes a line negative', () => {
    const lines = [{ gross: 50, commission: 5 }, { gross: 2, commission: 0.2 }]
    expect(spreadFee(1.15, lines)).toEqual([1.15, 0])
    // a fee larger than the first line can bear moves on to the next
    expect(spreadFee(46, lines)).toEqual([45, 1])
    expect(spreadFee(0, lines)).toEqual([0, 0])
  })
})

describe('a price quoted before tax', () => {
  it('adds the tax the way the basket does: the shelf rounded, plus its tax rounded', () => {
    for (let c = 1; c < 3000; c += 7) {
      const unitPrice = c / 100
      const shelf = round2(unitPrice * 3)
      expect(origGross({ unitPrice, quantity: 3, inclusive: false, taxRate: 16 }))
        .toBe(round2(shelf + round2(shelf * 0.16)))
    }
    expect(origGross({ unitPrice: 0.25, quantity: 1, inclusive: false, taxRate: 18 })).toBe(0.3)
  })
})
