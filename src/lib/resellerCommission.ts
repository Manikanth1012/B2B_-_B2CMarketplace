/* Reseller commission arithmetic (spec 35), as 20261225100000 computes it.
   Pure: the database writes the lines; the screens explain them with this. */

export interface LadderStep { from: number; rate: number }

const cents = (n: number) => Math.round((n + Number.EPSILON) * 100) / 100

/** The sale value commission is paid on: the seller line's gross less its tax. */
export function saleValue(gross: number, tax: number): number {
  return cents(gross - tax)
}

/** The rate a ladder gives at a trailing value: the highest step at or below it, else the base. */
export function rateAt(base: number, tiers: LadderStep[], volume: number): number {
  const steps = [...tiers].filter(t => Number.isFinite(t.from) && Number.isFinite(t.rate)).sort((a, b) => a.from - b.from)
  let rate = base
  for (const t of steps) if (t.from <= volume) rate = t.rate
  return cents(rate)
}

/** The next step up the ladder from a trailing value, and how far away it is. */
export function nextStep(tiers: LadderStep[], volume: number): { from: number; rate: number; toGo: number } | null {
  const next = [...tiers].sort((a, b) => a.from - b.from).find(t => t.from > volume)
  return next ? { from: next.from, rate: next.rate, toGo: cents(next.from - volume) } : null
}

/** round(sale value x rate / 100, 2), then the cap (the marketplace's commission on the seller's line; none on its own items). */
export function commissionAmount(value: number, rate: number, cap: number | null): { amount: number; capped: boolean } {
  const raw = cents(value * rate / 100)
  if (cap !== null && raw > cap) return { amount: Math.max(cap, 0), capped: true }
  return { amount: raw, capped: false }
}

/** The clawback a refund makes: round(amount x refunded / item gross, 2), never more than is left. */
export function clawback(amount: number, refunded: number, itemGross: number, clawedByOthers = 0): number {
  if (itemGross <= 0) return 0
  const want = Math.min(cents(amount * refunded / itemGross), amount)
  return Math.max(Math.min(want, cents(amount - clawedByOthers)), 0)
}

const day = (iso: string) => Date.UTC(+iso.slice(0, 4), +iso.slice(5, 7) - 1, +iso.slice(8, 10))

/** Refunds approved within 180 days of the sale are clawed back; after that the marketplace bears them. */
export function withinClawbackWindow(saleOn: string, decidedOn: string): boolean {
  return (day(decidedOn) - day(saleOn)) / 86400000 <= 180
}

/** Which billed month of a subscription a month is: 1 for its first. */
export function monthNo(firstMonth: string, month: string): number {
  const m = (iso: string) => +iso.slice(0, 4) * 12 + +iso.slice(5, 7)
  return m(month) - m(firstMonth) + 1
}

/** Whether a billed month still earns on a plan of `recurring` months. */
export function monthEarns(no: number, recurring: number): boolean {
  return no >= 1 && no <= recurring
}

/** A statement's lines, split as the seller and reseller screens read them. */
export function splitBySource<T extends { source?: string | null; net: number }>(lines: T[]): { sales: number; channel: number } {
  let sales = 0
  let channel = 0
  for (const l of lines) {
    if (l.source === 'reseller_commission') channel += Number(l.net)
    else sales += Number(l.net)
  }
  return { sales: cents(sales), channel: cents(channel) }
}

export const SALE_STATE_LABEL: Record<string, string> = {
  not_yet_payable: 'Not yet payable',
  on_statement: 'On statement',
  paid: 'Paid',
}
