/**
 * Subscription billing rules, without a database (migration 20261128100000).
 *
 * `bill_account_subscriptions` raises, for each business account and
 * currency, one recurring invoice a month, `INV-<digits>-<YYYYMM>-<currency>-S`.
 * Two follow-ups decide what happens to a subscription a month's invoice
 * missed (it was put on file after that invoice was raised):
 *
 *  - the account-month already has a subscription invoice (`-S` or `-S2`):
 *    that invoice is never changed, and the month goes on the next invoice as
 *    a part-month line, pro rata by days from the day the subscription
 *    started ("Part month 20–30 Sep 2026");
 *  - the account-month has no subscription invoice at all: the next run
 *    raises a supplementary one, `…-S2`, as the month's invoice would have
 *    read. Never a third.
 *
 * The SQL is the source of truth; this mirrors it so the rules are tested in
 * one place and the screens can say the same thing. Pure.
 */

const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec']

const parts = (iso: string): [number, number, number] => {
  const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(iso)
  if (!m) throw new Error(`Not a date: ${iso}`)
  return [Number(m[1]), Number(m[2]), Number(m[3])]
}

const round2 = (n: number) => Math.round((n + Number.EPSILON) * 100) / 100

/** Days in the month of an ISO date (YYYY-MM-DD). */
export function daysInMonth(iso: string): number {
  const [y, m] = parts(iso)
  return new Date(Date.UTC(y, m, 0)).getUTCDate()
}

/** "Sep 2026", as `to_char(month, 'Mon YYYY')` prints it. */
export function monthLabel(iso: string): string {
  const [y, m] = parts(iso)
  return `${MONTHS[m - 1]} ${y}`
}

export interface PartMonth {
  /** Billable days in the month, from the start date (or the 1st) to its end. */
  days: number
  /** Days in the month. */
  of: number
  /** The monthly amount, pro rata by days, to the cent. */
  amount: number
  /** The unit price, pro rata the same way. */
  unitPrice: number
  /** How the line reads after the subscription's name. */
  label: string
}

/**
 * What a subscription owes for one month it was missed in. `month` is any
 * date in that month; `started` its start date. A month it was on for every
 * day is the whole monthly amount.
 */
export function partMonth(
  { monthly, unitPrice, started, month }: { monthly: number; unitPrice: number; started: string; month: string },
): PartMonth {
  const [my, mm] = parts(month)
  const [sy, sm, sd] = parts(started)
  const of = daysInMonth(month)
  const startsThisMonth = sy === my && sm === mm
  if (sy > my || (sy === my && sm > mm)) {
    return { days: 0, of, amount: 0, unitPrice: 0, label: `Not started in ${monthLabel(month)}` }
  }
  const first = startsThisMonth ? sd : 1
  const days = of - first + 1
  const label = days === of
    ? `Month not billed at the time: ${monthLabel(month)}`
    : `Part month ${first}–${of} ${monthLabel(month)}`
  return {
    days, of,
    amount: round2((monthly * days) / of),
    unitPrice: round2((unitPrice * days) / of),
    label,
  }
}

/** The account's digits, as the invoice id carries them ("ENT-2007" → "2007"). */
const digits = (accountId: string) => accountId.replace('ENT-', '')

/** "202609" for any date in September 2026. */
const yyyymm = (iso: string) => {
  const [y, m] = parts(iso)
  return `${y}${String(m).padStart(2, '0')}`
}

/** The month's regular subscription invoice: `INV-<digits>-<YYYYMM>-<currency>-S`. */
export function subscriptionInvoiceId(accountId: string, month: string, currency: string): string {
  return `INV-${digits(accountId)}-${yyyymm(month)}-${currency}-S`
}

/** The month's supplementary subscription invoice: `…-S2`. */
export function supplementaryInvoiceId(accountId: string, month: string, currency: string): string {
  return `${subscriptionInvoiceId(accountId, month, currency)}2`
}

/** Whether an invoice id is a supplementary subscription invoice. */
export const isSupplementary = (invoiceId: string) => /^INV-\d+-\d{6}-[A-Z]{3}-S2$/.test(invoiceId)

/**
 * Where a missed month goes. `invoiced`: the account-month already has a
 * subscription invoice (-S or -S2). Already billed: nowhere.
 */
export function missedMonthGoesTo(
  { invoiced, billed }: { invoiced: boolean; billed: boolean },
): 'nowhere' | 'part-month line' | 'supplementary invoice' {
  if (billed) return 'nowhere'
  return invoiced ? 'part-month line' : 'supplementary invoice'
}
