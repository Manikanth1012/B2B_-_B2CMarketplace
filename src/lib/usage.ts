/* Usage-based and tiered billing (spec 32): the arithmetic and the words,
   with no data access. The database is the authority (`rate_ladder`,
   `usage_ladder_problems` and `usage_charge_text` in
   20261219100000_usage_billing.sql); these mirror it so a seller sees their
   ladder priced while they edit it, and a buyer sees the same estimate the
   database would write. The shared cases are in `usageFixtures.ts`. */

export interface Tier { up_to: number | null; unit_price: number }

export interface Offer {
  label: string
  unit: string
  currency?: string
  included_per_unit: number
  included_fixed: number
  tiers: Tier[]
}

export interface TierRow { from: number; up_to: number | null; quantity: number; unit_price: number; amount: number }

export interface Rated { used: number; included: number; billable: number; amount: number; breakdown: TierRow[] }

/** Rounded to `dp` places, half away from zero, as Postgres rounds numeric. */
export function round(n: number, dp = 2): number {
  const f = 10 ** dp
  const v = Math.abs(n) * f
  /* A hair added so binary fractions like 1.005 round as decimals do. */
  const r = Math.round(v + 1e-7) / f
  return n < 0 ? -r : r
}

/** Graduated rating over an allowance; the boundary unit stays in the lower tier, and the month is rounded once. */
export function rateLadder(used: number, included: number, tiers: readonly Tier[]): Rated {
  const u = Math.max(Number(used) || 0, 0)
  const inc = Math.max(Number(included) || 0, 0)
  const billable = Math.max(round(u - inc, 6), 0)
  let prev = 0
  let sum = 0
  const breakdown: TierRow[] = []
  for (const t of tiers) {
    if (prev >= billable) break
    const cap = typeof t.up_to === 'number' ? t.up_to : null
    const q = round((cap === null ? billable : Math.min(billable, cap)) - prev, 6)
    if (q > 0) {
      const amount = q * t.unit_price
      breakdown.push({ from: prev, up_to: cap, quantity: q, unit_price: t.unit_price, amount })
      sum += amount
    }
    prev = cap === null ? billable : cap
  }
  return { used: u, included: inc, billable, amount: round(sum, 2), breakdown }
}

/** The allowance a meter gives a subscription of `quantity` units. */
export function allowance(meter: { included_per_unit: number; included_fixed: number }, quantity: number): number {
  return round((Number(meter.included_per_unit) || 0) * (Number(quantity) || 0) + (Number(meter.included_fixed) || 0), 6)
}

const isNum = (v: unknown): v is number => typeof v === 'number' && Number.isFinite(v)

/** What is wrong with a ladder, in the database's own sentences; empty when nothing is. */
export function ladderProblems(offer: { tiers: readonly unknown[] | null | undefined; included_per_unit?: unknown; included_fixed?: unknown } | readonly unknown[]): string[] {
  const out: string[] = []
  let tiers: readonly unknown[] | null | undefined
  if (Array.isArray(offer)) {
    tiers = offer
  } else {
    const o = offer as { tiers: readonly unknown[] | null | undefined; included_per_unit?: unknown; included_fixed?: unknown }
    tiers = o.tiers
    for (const key of ['included_per_unit', 'included_fixed'] as const) {
      const v = o[key]
      if (v === undefined || v === null) continue
      if (!isNum(v)) out.push(`The allowance (${key.replace(/_/g, ' ')}) is not a number.`)
      else if (v < 0) out.push(`The allowance (${key.replace(/_/g, ' ')}) cannot be negative.`)
    }
  }
  if (!tiers || tiers.length === 0) return [...out, 'There must be at least one tier.']
  let prev: number | null = null
  let prevI: number | null = null
  tiers.forEach((raw, idx) => {
    const i = idx + 1
    if (!raw || typeof raw !== 'object') { out.push(`Tier ${i} is not a tier.`); return }
    const t = raw as { up_to?: unknown; unit_price?: unknown }
    if (!isNum(t.unit_price)) out.push(`Tier ${i} has no price.`)
    else if (t.unit_price < 0) out.push(`Tier ${i} has a negative price.`)
    if (t.up_to === null || t.up_to === undefined) {
      if (i < tiers!.length) out.push(`Only the last tier may be open; tier ${i} is open.`)
    } else if (!isNum(t.up_to)) {
      out.push(`Tier ${i} ends at something that is not a number.`)
    } else {
      if (t.up_to <= 0) out.push(`Tier ${i} must end above 0.`)
      else if (prev !== null && t.up_to <= prev) out.push(`Tier ${i} must end above ${prev}, where tier ${prevI} ends.`)
      prev = t.up_to
      prevI = i
      if (i === tiers!.length) out.push('The last tier must be open: leave its "up to" empty.')
    }
  })
  return out
}

/** A quantity as the database prints it: up to six decimals, no trailing zeros. */
export function usageNum(n: number | null | undefined): string {
  if (n === null || n === undefined || !Number.isFinite(Number(n))) return ''
  const s = round(Number(n), 6).toFixed(6).replace(/0+$/, '').replace(/\.$/, '')
  return s === '-0' ? '0' : s
}

/** A unit price: at least two decimals, up to six. */
export function priceText(n: number): string {
  const s = round(Number(n), 6).toFixed(6).replace(/0+$/, '')
  const [w, f = ''] = s.split('.')
  return `${w}.${f.padEnd(2, '0')}`
}

const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec']

/** `2026-12-01` → `Dec 2026`. */
export function monthLabel(iso: string): string {
  const m = /^(\d{4})-(\d{2})/.exec(iso ?? '')
  return m ? `${MONTHS[Number(m[2]) - 1]} ${m[1]}` : iso
}

/** One tier's part of a line: `112.4 GB at 0.80`. */
export function tierText(row: Pick<TierRow, 'quantity' | 'unit_price'>, unit: string): string {
  return `${usageNum(row.quantity)} ${unit} at ${priceText(row.unit_price)}`
}

export interface ChargeLike {
  kind: 'usage' | 'adjustment'
  subscription: string
  label: string
  unit: string
  covers_month: string
  quantity: number
  included: number
  billable: number
  quantity_delta: number | null
  amount: number
  breakdown: readonly Pick<TierRow, 'quantity' | 'unit_price'>[]
}

/** The invoice line's words, exactly as `usage_charge_text` writes them. */
export function chargeText(c: ChargeLike): string {
  const month = monthLabel(c.covers_month)
  if (c.kind === 'usage') {
    let head = `${c.subscription} — ${c.label}, ${month}: ${usageNum(c.quantity)} ${c.unit} used`
    if ((c.billable ?? 0) <= 0) {
      return c.included > 0 ? `${head}, within the ${usageNum(c.included)} ${c.unit} included` : head
    }
    if (c.included > 0) head += `, ${usageNum(c.included)} ${c.unit} included`
    const tiers = c.breakdown.map(r => tierText(r, c.unit)).join(', ')
    return tiers ? `${head}, ${tiers}` : head
  }
  const delta = usageNum(Math.abs(c.quantity_delta ?? 0))
  return c.amount < 0
    ? `${c.subscription} — Correction to ${month} ${c.label.toLowerCase()} usage: −${delta} ${c.unit}`
    : `${c.subscription} — ${c.label} usage added to ${month} after it was billed: +${delta} ${c.unit}`
}

/**
 * The floor on credits: positives first, then each credit only down to a net
 * of 0. Returns what each credit applies and what of it waits for the next
 * invoice, as `bill_account_subscriptions` splits it.
 */
export function applyCredits(positives: number, credits: readonly number[]): { applied: number[]; carried: number[]; net: number } {
  let net = round(positives, 2)
  const applied: number[] = []
  const carried: number[] = []
  for (const c of credits) {
    const want = Math.abs(c)
    if (net <= 0) { applied.push(0); carried.push(want); continue }
    const a = round(Math.min(want, net), 2)
    applied.push(a)
    carried.push(round(want - a, 2))
    net = round(net - a, 2)
  }
  return { applied, carried, net }
}

/** "Usage · Data · Dec 2026", how a seller's statement names a usage line. */
export function statementLabel(label: string, month: string): string {
  return `Usage · ${label} · ${monthLabel(month)}`
}

/** The note a buyer's "Dispute this usage" fills in. */
export function disputeNote(line: { description: string; covers_month?: string | null }): string {
  const month = line.covers_month ? monthLabel(line.covers_month) : 'this month'
  return `Disputing usage for ${month}: ${line.description}. Please check the quantity against the records.`
}

/**
 * An invoice's lines as a bill prints them (spec 32): subscription lines in
 * the charges, usage and other one-off lines under "Usage and one-off
 * charges", and credit lines summed into "Credits and adjustments". A
 * usage-only subscription's flat line, billed at 0.00, reads "Included".
 */
export function billSections<L extends { kind: string; amount: number | string; unit_price?: number | string | null }>(lines: readonly L[]): {
  subs: (L & { shown?: string })[]; usage: L[]; credits: number
} {
  const subs = lines.filter(l => l.kind === 'subscription')
    .map(l => (Number(l.amount) === 0 && Number(l.unit_price ?? 0) === 0 ? { ...l, shown: 'Included' } : l))
  const usage = lines.filter(l => l.kind !== 'subscription' && l.kind !== 'credit')
  const credits = Math.round(lines.filter(l => l.kind === 'credit').reduce((a, l) => a + Number(l.amount), 0) * 100) / 100
  return { subs, usage, credits }
}

/** How much of an allowance is used, 0–100 and beyond (over the allowance). */
export function usedPct(used: number, included: number): number | null {
  if (!(included > 0)) return null
  return Math.round((used / included) * 100)
}
