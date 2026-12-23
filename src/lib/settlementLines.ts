/**
 * The arithmetic of a settlement line (spec 15), as
 * 20261216100000_sales_reach_settlement_and_ledger.sql writes it. The
 * database is the authority; this mirrors it so the rules can be tested
 * without one and so the Settlement screen can explain a line.
 */

/** Two decimals, half away from zero, as Postgres `round(numeric, 2)`. */
export function round2(x: number): number {
  const s = Math.sign(x)
  return (s * Math.round(Number((Math.abs(x) * 100).toFixed(6)))) / 100
}

/** What the buyer paid for the line in the order's own money, tax included.
    A price is tax-inclusive unless the order is a shopper's and the product
    is quoted before tax; then the tax is added as the basket adds it
    (basketMoney: the shelf rounded, plus its tax rounded). */
export function origGross(
  { unitPrice, quantity, inclusive, taxRate }:
  { unitPrice: number; quantity: number; inclusive: boolean; taxRate: number },
): number {
  const shelf = round2(unitPrice * quantity)
  return inclusive ? shelf : round2(shelf + round2((shelf * taxRate) / 100))
}

/** USD, at the rate (quote units per USD) on the order's date. Null with no
    rate: the line is held rather than converted at an invented rate. */
export function toUsd(orig: number, fxRate: number | null | undefined): number | null {
  if (fxRate == null || !(fxRate > 0)) return null
  return round2(orig / fxRate)
}

/** Tax inside a gross, commission and net. `settlement_line_money`. */
export function lineMoney(
  { gross, taxRate, commissionRate, fees, refunds }:
  { gross: number; taxRate: number; commissionRate: number; fees: number; refunds: number },
): { tax: number; commission: number; net: number } {
  const tax = round2((gross * taxRate) / (100 + taxRate))
  const commission = round2((gross * commissionRate) / 100)
  return { tax, commission, net: round2(gross - commission - fees - refunds) }
}

/** The plan's payment fee, once per order and seller, on the first line:
    pct of the gross written with it, plus the flat fee only if no earlier
    line of that order and seller exists. */
export function paymentFee(
  { grossWritten, pct, flat, firstForOrder }:
  { grossWritten: number; pct: number; flat: number; firstForOrder: boolean },
): number {
  return round2((grossWritten * pct) / 100 + (firstForOrder ? flat : 0))
}

/** The late-period rule: a sale on or before the end of the seller's latest
    statement moves to the day after it and keeps its own date. ISO dates. */
export function lateDate(
  saleOn: string, lastSettledEnd: string | null,
): { occurredOn: string; lateFrom: string | null } {
  if (lastSettledEnd && saleOn <= lastSettledEnd) {
    const d = new Date(`${lastSettledEnd}T00:00:00Z`)
    d.setUTCDate(d.getUTCDate() + 1)
    return { occurredOn: d.toISOString().slice(0, 10), lateFrom: saleOn }
  }
  return { occurredOn: saleOn, lateFrom: null }
}

export interface Leg { account: string; debit: number; credit: number; what: string }

/** The ledger entry for a line, through the default mapping: Dr clearing
    (1010) gross; Cr seller payable (2010) gross less commission and fees;
    Cr commission (4010) and fees (4020). A refund is Dr 2010, Cr 1010. No
    tax leg: the seller remits the sales tax on their own goods, so it stays
    in what they are paid. The 2010 movement equals the line's net. */
export function ledgerLegs(
  l: { gross: number; tax?: number; commission: number; fees: number; refunds: number },
): Leg[] {
  const legs: Leg[] = []
  const payable = round2(l.gross - l.commission - l.fees)
  if (l.gross) legs.push({ account: '1010', debit: l.gross, credit: 0, what: 'Clearing — gross collected' })
  if (payable) legs.push({ account: '2010', debit: 0, credit: payable, what: 'Seller payable' })
  if (l.commission) legs.push({ account: '4010', debit: 0, credit: l.commission, what: 'Commission revenue' })
  if (l.fees) legs.push({ account: '4020', debit: 0, credit: l.fees, what: 'Fee revenue' })
  if (l.refunds) {
    legs.push({ account: '2010', debit: l.refunds, credit: 0, what: 'Refund borne by the seller' })
    legs.push({ account: '1010', debit: 0, credit: l.refunds, what: 'Refund paid to the buyer' })
  }
  return legs
}

/** How an account moved over a line's legs: credits less debits. */
export function accountMovement(legs: readonly Leg[], account: string): number {
  return round2(legs.filter(g => g.account === account).reduce((a, g) => a + g.credit - g.debit, 0))
}

/** The plan's fee spread over a seller's lines, largest first: each line
    bears at most its gross less commission, and the rest moves on. */
export function spreadFee(fee: number, lines: readonly { gross: number; commission: number }[]): number[] {
  let left = round2(fee)
  return lines.map(l => {
    const take = Math.min(left, Math.max(round2(l.gross - l.commission), 0))
    left = round2(left - take)
    return round2(take)
  })
}

/** Whether the entry balances: debits equal credits and no leg is negative
    (deductions larger than the gross are refused). */
export function isBalanced(legs: readonly Leg[]): boolean {
  if (legs.some(g => g.debit < 0 || g.credit < 0)) return false
  const dr = legs.reduce((a, g) => a + g.debit, 0)
  const cr = legs.reduce((a, g) => a + g.credit, 0)
  return round2(dr) === round2(cr)
}

/** A whole line, priced: what `settlement_write_items` writes for one item. */
export function priceLine(input: {
  unitPrice: number; quantity: number; inclusive: boolean; taxRate: number
  fxRate: number | null; commissionRate: number | null
  fees?: number; refunds?: number
}): { held: true; reason: string; origGross: number } | {
  held: false; origGross: number; gross: number; tax: number; commission: number
  fees: number; refunds: number; net: number
} {
  const orig = origGross(input)
  const gross = toUsd(orig, input.fxRate)
  if (gross === null) return { held: true, reason: 'No USD rate on or before the order date.', origGross: orig }
  if (input.commissionRate == null) return { held: true, reason: 'No commission plan is agreed.', origGross: orig }
  const fees = input.fees ?? 0
  const refunds = input.refunds ?? 0
  const m = lineMoney({ gross, taxRate: input.taxRate, commissionRate: input.commissionRate, fees, refunds })
  return { held: false, origGross: orig, gross, fees, refunds, ...m }
}

/* Reverse charge and exemption (20261220100000). A line on account takes the
   tax basis its invoice charges: under reverse charge the buyer accounts for
   the tax, under exemption none is due, and either way the money from the
   sale is the untaxed price. */

export type TaxBasis = 'standard' | 'reverse_charge' | 'exempt'

/** The untaxed price of an order line, exactly as the invoice line is
    written: round(price × quantity / (1 + r/100), 2), r the order's rate
    (else the market's). */
export function untaxedGross(price: number, quantity: number, rate: number): number {
  return round2((price * quantity) / (1 + (rate || 0) / 100))
}

/** A line's figures at another gross (`settlement_line_retax_figures`):
    commission at the line's own rate; the percentage part of the fee scaled
    by the new gross over the old with the flat fee kept, never more than the
    gross less commission; tax at the order's rate on a standard line, else
    0; refunds kept. */
export function retaxedLine(
  line: { gross: number; commissionRate: number; fees: number; feeFlat: number; refunds: number },
  target: { gross: number; basis: TaxBasis; taxRate: number },
): { gross: number; tax: number; commission: number; fees: number; feeFlat: number; refunds: number; net: number } {
  const gross = round2(target.gross)
  const commission = round2((gross * line.commissionRate) / 100)
  const scaled = line.gross !== 0
    ? round2(line.feeFlat + round2(((line.fees - line.feeFlat) * gross) / line.gross))
    : line.fees
  const fees = round2(Math.min(scaled, Math.max(round2(gross - commission), 0)))
  const feeFlat = Math.min(line.feeFlat, fees)
  const tax = target.basis === 'standard' ? round2((gross * target.taxRate) / (100 + target.taxRate)) : 0
  return { gross, tax, commission, fees, feeFlat, refunds: line.refunds, net: round2(gross - commission - fees - line.refunds) }
}

/** The correcting line (`SL-TB-`) for a settled line: the difference between
    what the original and its earlier corrections carry and what the wanted
    basis gives. Negative when tax nobody collected comes out. Its net is what
    seller payable moves by. */
export function taxCorrection(
  carried: { gross: number; tax: number; commission: number; fees: number },
  wanted: { gross: number; tax: number; commission: number; fees: number },
): { gross: number; tax: number; commission: number; fees: number; net: number } {
  const gross = round2(wanted.gross - carried.gross)
  const tax = round2(wanted.tax - carried.tax)
  const commission = round2(wanted.commission - carried.commission)
  const fees = round2(wanted.fees - carried.fees)
  return { gross, tax, commission, fees, net: round2(gross - commission - fees) }
}

/** What the seller is told under a line that carried no tax. */
export function taxBasisLabel(basis: string | null | undefined): string | null {
  if (basis === 'reverse_charge') return 'Reverse charge — the buyer accounts for the tax'
  if (basis === 'exempt') return 'Exempt — no tax due'
  return null
}
