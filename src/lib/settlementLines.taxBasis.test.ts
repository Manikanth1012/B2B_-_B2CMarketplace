// Reverse charge and exemption in the ledger (20261220100000), the arithmetic.
import { describe, it, expect } from 'vitest'
import { untaxedGross, retaxedLine, taxCorrection, taxBasisLabel, toUsd, lineMoney } from './settlementLines'

describe('untaxedGross', () => {
  it('is the invoice line: price × quantity / (1 + r/100), rounded once', () => {
    expect(untaxedGross(1000, 1, 18)).toBe(847.46)
    expect(untaxedGross(549, 3, 18)).toBe(1395.76)   // 1647 / 1.18 = 1395.762…
    expect(untaxedGross(1.18, 1, 18)).toBe(1)
  })

  it('rounds half away from zero, as Postgres does', () => {
    expect(untaxedGross(1, 1, 60)).toBe(0.63)         // 0.625
  })

  it('leaves an untaxed market alone', () => {
    expect(untaxedGross(100, 2, 0)).toBe(200)
  })
})

describe('retaxedLine', () => {
  const line = { gross: 343.15, commissionRate: 12.5, fees: 6.72, feeFlat: 0.2, refunds: 0 }
  const untaxed = toUsd(untaxedGross(29998, 1, 18), 87.42)!

  it('prices commission at the line rate and scales only the percentage fee', () => {
    expect(untaxed).toBe(290.8)
    const r = retaxedLine(line, { gross: untaxed, basis: 'reverse_charge', taxRate: 18 })
    expect(r.commission).toBe(36.35)                  // 290.80 × 12.5%
    expect(r.fees).toBe(5.73)                         // 0.20 + 6.52 × 290.80 / 343.15
    expect(r.feeFlat).toBe(0.2)
    expect(r.tax).toBe(0)
    expect(r.net).toBe(248.72)
  })

  it('caps the fee at the gross less commission, the flat fee with it', () => {
    const r = retaxedLine({ gross: 10, commissionRate: 50, fees: 4.9, feeFlat: 4.5, refunds: 0 },
      { gross: 8.47, basis: 'exempt', taxRate: 18 })
    expect(r.commission).toBe(4.24)
    expect(r.fees).toBe(4.23)
    expect(r.feeFlat).toBe(4.23)
    expect(r.net).toBe(0)
  })

  it('splits the tax out again at standard, refunds kept', () => {
    const r = retaxedLine({ ...line, refunds: 10 }, { gross: 343.15, basis: 'standard', taxRate: 18 })
    expect(r.tax).toBe(lineMoney({ gross: 343.15, taxRate: 18, commissionRate: 12.5, fees: 6.72, refunds: 10 }).tax)
    expect(r.commission).toBe(42.89)
    expect(r.fees).toBe(6.72)
    expect(r.net).toBe(283.54)
  })
})

describe('taxCorrection', () => {
  const original = { gross: 343.15, tax: 52.34, commission: 42.89, fees: 6.72 }
  const wanted = { gross: 290.8, tax: 0, commission: 36.35, fees: 5.73 }

  it('takes back the tax nobody collected, with its commission and fee', () => {
    const c = taxCorrection(original, wanted)
    expect(c).toEqual({ gross: -52.35, tax: -52.34, commission: -6.54, fees: -0.99, net: -44.82 })
    // Seller payable across the original and its correction is the untaxed net.
    expect(Math.round((293.54 + c.net) * 100) / 100).toBe(248.72)
  })

  it('writes nothing more once the original and its corrections carry what is wanted', () => {
    const first = taxCorrection(original, wanted)
    const carried = {
      gross: original.gross + first.gross, tax: original.tax + first.tax,
      commission: original.commission + first.commission, fees: original.fees + first.fees,
    }
    expect(taxCorrection(carried, wanted)).toEqual({ gross: 0, tax: 0, commission: 0, fees: 0, net: 0 })
  })

  it('flips every sign when the invoice turns out standard', () => {
    expect(taxCorrection(wanted, original)).toEqual({ gross: 52.35, tax: 52.34, commission: 6.54, fees: 0.99, net: 44.82 })
  })
})

describe('taxBasisLabel', () => {
  it('names the two untaxed bases and nothing else', () => {
    expect(taxBasisLabel('reverse_charge')).toBe('Reverse charge — the buyer accounts for the tax')
    expect(taxBasisLabel('exempt')).toBe('Exempt — no tax due')
    expect(taxBasisLabel('standard')).toBeNull()
    expect(taxBasisLabel(undefined)).toBeNull()
  })
})
