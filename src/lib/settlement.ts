/* What a seller is actually paid, and in what.
   No React and no Supabase, so the rules can be tested without a network.

   A settlement has two legs and they are not the same currency:

     computed in   the marketplace's reporting currency. Commission is a
                   percentage of a figure the marketplace books, and it books in
                   one currency so a take rate means something across three
                   markets.
     paid in       whatever the seller's bank account receives. Kestrel Devices
                   banks with HDFC in Bengaluru; it is paid in rupees however
                   the statement was computed.

   The conversion between them is dated and frozen. A statement reprinted next
   year has to come out the same as the one the seller was paid against, and
   recomputing at today's rate is the single most common way currency handling
   goes wrong. */

import { rateOn, roundMinor , round2} from './money'
import type { Rate, Currency } from './money'
import { payableOf } from './settlementCycle'

export interface Payout {
  currency: string
  net: number
  /* 1 where nothing was converted, rather than null — every statement then
     reads the same way instead of half of them being a case to notice. */
  rate: number
  asOf: string
}

export type PayoutResult =
  | { ok: true; payout: Payout }
  | { ok: false; reason: string }

/**
 * The last day of a period from its label.
 *
 * A settlement is converted at the fix in force when the period closed, not at
 * the fix in force when somebody opens the screen. Returns null on anything it
 * cannot read, because guessing a date here would silently pick a rate.
 *
 * Four vocabularies, because partners settle on four cycles and each names its
 * periods its own way — "Q2 2026" is what a quarterly seller calls it, and
 * parsing only "Feb 2026" left eleven statements undatable the moment the
 * contracted cycles went in.
 *
 * Prefer `period_end` off the row where you have it. This exists for the case
 * where all you have is what was printed.
 */
export function periodEnd(period: string): string | null {
  const s = period.trim()
  const utcEnd = (y: number, monthAfter: number) =>
    /* Day 0 of the next month is the last day of this one, and it handles
       February in a leap year without anybody writing down which years those
       are. */
    new Date(Date.UTC(y, monthAfter, 0)).toISOString().slice(0, 10)

  const month = /^([A-Za-z]{3})[a-z]*\s+(\d{4})$/.exec(s)
  if (month) {
    const months = ['jan', 'feb', 'mar', 'apr', 'may', 'jun', 'jul', 'aug', 'sep', 'oct', 'nov', 'dec']
    const i = months.indexOf(month[1].toLowerCase())
    return i < 0 ? null : utcEnd(Number(month[2]), i + 1)
  }

  const quarter = /^Q([1-4])\s+(\d{4})$/i.exec(s)
  if (quarter) return utcEnd(Number(quarter[2]), Number(quarter[1]) * 3)

  const half = /^H([12])\s+(\d{4})$/i.exec(s)
  if (half) return utcEnd(Number(half[2]), Number(half[1]) * 6)

  const year = /^(\d{4})$/.exec(s)
  if (year) return `${year[1]}-12-31`

  return null
}

/**
 * The payout leg of a statement.
 *
 * Refuses rather than guessing when there is no rate on file at or before the
 * period end — a settlement converted at a rate that did not exist yet is a
 * figure nobody can reconcile, and it is better to show the operator why than
 * to produce one.
 */
export function payoutFor(
  { net, from, to, period, rates, currencies = [] }: {
    net: number
    from: string
    to: string
    period: string
    rates: readonly Rate[]
    currencies?: readonly Currency[]
  },
): PayoutResult {
  const end = periodEnd(period)
  if (!end) {
    return { ok: false, reason: `"${period}" is not a period this can date. Write it as "Aug 2026".` }
  }
  if (from === to) {
    return { ok: true, payout: { currency: to, net: round2(net), rate: 1, asOf: end } }
  }
  const r = rateOn(rates, from, to, end)
  if (!r) {
    return {
      ok: false,
      reason: `There is no ${from}→${to} rate on file at or before ${end}, so this cannot be settled into that account yet.`,
    }
  }
  const minor = currencies.find(c => c.code === to)?.minor_units
  const converted = net * r.rate
  return {
    ok: true,
    payout: {
      currency: to,
      net: minor === undefined ? round2(converted) : roundMinor(converted, minor),
      rate: r.rate,
      asOf: r.as_of,
    },
  }
}

/**
 * Does a statement still reproduce its own conversion?
 *
 * The check that catches a rate edited without the amount, or an amount edited
 * without the rate — the two halves of the same drift, and neither is visible
 * on the screen because both look like ordinary numbers.
 */
export function payoutAgrees(
  statement: {
    net: number; payout_net: number; fx_rate: number
    /* What was retained against later refunds, and what matured and came back.
       The payout stopped being the net converted the moment a reserve became a
       thing the run actually withholds: `net` is what the period earned, and
       the payout is what reaches the bank after a retention that is returned
       on a date. Optional because rows cut before it existed carry neither. */
    reserve_withheld?: number
    reserve_released?: number
    /* A debt carried in from earlier periods comes off the payout, which is
       never below zero (`settlement_payout_leg`). */
    carried_in?: number
    /* After 20261219200000 the holdback and anything under the minimum are
       kept back and carried out, and a holdback carried in is paid
       (`carry_paid` false). The leg is `payableOf`, the one the screens add. */
    carried_out?: number
    held_back?: number
    carry_paid?: boolean | null
  },
  tolerance = 0.01,
): boolean {
  const paid = payableOf(statement)
  const drift = Math.abs(
    Number(statement.payout_net) - round2(paid * Number(statement.fx_rate)))
  /* The epsilon is not slack in the tolerance — it is the tolerance surviving
     binary. A row exactly one cent out computes a drift of
     0.010000000002037268 and would be reported as drifted on some statements
     and not others depending on nothing anybody can see. */
  return drift <= tolerance + 1e-9
}

/**
 * Whether a statement's own arithmetic holds, before any currency is involved.
 *
 * `adjustments` is the credit and debit notes that landed on it. It is optional
 * because this ran for months before notes existed, and absent has to mean zero
 * rather than NaN — but it is not optional to the sum. A note is by definition
 * not about a sale, so it appears in no order line and in none of the other
 * figures; leaving it out reported every statement carrying one as broken by
 * exactly the correction the marketplace had made.
 */
export function statementAddsUp(
  s: {
    gross: number; commission: number; fees: number
    withholding: number; refunds: number; net: number
    adjustments?: number
  },
  tolerance = 0.01,
): boolean {
  const expected = Number(s.gross) - Number(s.commission) - Number(s.fees)
    - Number(s.withholding) - Number(s.refunds) + Number(s.adjustments ?? 0)
  return Math.abs(Number(s.net) - expected) <= tolerance
}


