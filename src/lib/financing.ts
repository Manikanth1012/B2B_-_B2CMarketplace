/* Device financing through third-party financiers (spec 36). Pure: no
   database here.

   The financier is the lender. It decides credit, owns the loan and collects
   the instalments. The marketplace pre-screens for eligibility (never a credit
   decision), shows the rate card's figures up front, and mirrors what the
   financier reports. `financingQuote` is the same arithmetic as the
   database's `financing_quote_for`. */

import { safeExternalUrl, hostOf } from './url'

export type FundedBy = 'buyer' | 'marketplace' | 'promotion'

/** One row of the rate card, as `financing_rate_card(market)` returns it. */
export interface RateCardRow {
  id: string
  provider_id: string
  provider: string
  sandbox: boolean
  complaints_url: string | null
  help_phone: string | null
  market: string
  currency: string
  term_months: number
  interest_rate_pct: number
  apr_pct: number
  upfront_fee: number
  monthly_fee: number
  funded_by: FundedBy
  min_amount: number | null
  max_amount: number | null
  category_ids: string[]
  cooling_off_days: number
  representative_amount: number
  representative_example: string
  min_kyc_level?: string | null
  min_days_on_network?: number | null
}

export interface Quote {
  amount: number
  term: number
  monthly: number
  /** The last instalment, which takes the rounding at 0%. */
  last: number
  upfront_fee: number
  monthly_fee: number
  total_payable: number
  cost_of_credit: number
  apr: number
}

const cents = (x: number) => Math.round((x + Number.EPSILON) * 100) / 100

/**
 * The plan's figures: the standard annuity at the nominal rate, rounded to
 * cents, with the fees added. At 0% the figure is exact: the instalments add
 * up to the price, the last one taking the rounding. APR is twelve times the
 * monthly rate at which the payments are worth the credit (price less the
 * upfront fee), to two places.
 */
export function financingQuote(price: number, product: Pick<RateCardRow, 'term_months' | 'interest_rate_pct' | 'upfront_fee' | 'monthly_fee'>): Quote | null {
  const n = product.term_months
  if (!(price > 0) || !(n >= 1)) return null
  const i = (Number(product.interest_rate_pct) || 0) / 1200
  const fee = Number(product.upfront_fee) || 0
  const mf = Number(product.monthly_fee) || 0
  let m: number
  let last: number
  if (i === 0) {
    m = cents(price / n)
    last = cents(price - m * (n - 1))
  } else {
    m = cents(price * i / (1 - Math.pow(1 + i, -n)))
    last = m
  }
  const sum = m * (n - 1) + last + n * mf
  const total = cents(fee + sum)
  const credit = price - fee
  let apr = 0
  if (sum > credit) {
    let lo = 0
    let hi = 1
    for (let t = 0; t < 60; t++) {
      const mid = (lo + hi) / 2
      let pv = 0
      for (let k = 1; k <= n; k++) pv += ((k === n ? last : m) + mf) / Math.pow(1 + mid, k)
      if (pv > credit) lo = mid
      else hi = mid
    }
    apr = cents(lo * 1200)
  }
  return {
    amount: price, term: n, monthly: m, last, upfront_fee: fee, monthly_fee: mf,
    total_payable: total, cost_of_credit: cents(total - price), apr,
  }
}

/** Whether a row's stated APR matches its own figures at its representative amount, within 0.1 points. */
export function aprConsistent(row: Pick<RateCardRow, 'term_months' | 'interest_rate_pct' | 'upfront_fee' | 'monthly_fee' | 'apr_pct' | 'representative_amount'>): boolean {
  const q = financingQuote(Number(row.representative_amount), row)
  return q !== null && Math.abs(q.apr - Number(row.apr_pct)) <= 0.1
}

/** Who pays the interest, in the words checkout shows. */
export function fundedByLine(row: Pick<RateCardRow, 'funded_by' | 'interest_rate_pct'>): string {
  if (row.funded_by === 'marketplace') return '0%: interest paid by Aventa'
  if (row.funded_by === 'promotion') return '0%: launch offer'
  return Number(row.interest_rate_pct) === 0 ? '0%: no interest' : 'Interest paid by you'
}

/** The terms a basket can take: in range, and with an APR that matches its figures. */
export function termsFor(amount: number, rows: readonly RateCardRow[]): RateCardRow[] {
  return rows
    .filter(r => aprConsistent(r))
    .filter(r => (r.min_amount == null || amount >= r.min_amount) && (r.max_amount == null || amount <= r.max_amount))
    .sort((a, b) => a.term_months - b.term_months)
}

/* --------------------------------------------------------------- basket -- */

export const DEVICES_ONLY = 'Instalments cover devices only. Buy the other items in a separate order.'

/** Every line in the rate card's categories and bought once. Null when the basket qualifies. */
export function basketProblem(
  lines: readonly { category_id?: string | null; model?: string | null }[],
  categories: readonly string[] = ['device'],
): string | null {
  if (lines.length === 0) return 'There is nothing in the basket to pay for.'
  const bad = lines.some(l => !l.category_id || !categories.includes(l.category_id) || (l.model ?? 'oneoff') !== 'oneoff')
  return bad ? DEVICES_ONLY : null
}

/* ----------------------------------------------------------- pre-screen -- */

export type PrescreenCode =
  | 'sign_in' | 'open_application' | 'account_standing' | 'failed_payments'
  | 'not_offered' | 'amount_range' | 'verify_identity' | 'network_tenure'

export interface Prescreen { eligible: boolean; reasons: { code: PrescreenCode; text: string }[] }

/** The pre-screen's wording, for the codes; the database sends its own text and this is the fallback. */
export function prescreenText(code: PrescreenCode, provider = 'the financier'): string {
  switch (code) {
    case 'sign_in': return 'Sign in to apply.'
    case 'open_application': return `You have an application waiting on ${provider}. You can apply again once they decide.`
    case 'account_standing': return 'Instalments are not available on this account at the moment. Contact support.'
    case 'failed_payments': return 'Several payments on this account failed this week. Try again in a few days, or pay another way.'
    case 'not_offered': return 'Device plans are not offered in this market yet. Pay another way.'
    case 'amount_range': return 'This basket is outside the amounts device plans cover. Change the basket or pay another way.'
    case 'verify_identity': return 'Instalments need a verified identity. Verify your account to apply.'
    case 'network_tenure': return 'Instalments need a little longer on the network. Pay another way for now.'
  }
}

/** The first reason a pre-screen gives, or null when eligible. */
export function prescreenProblem(p: Prescreen | null): string | null {
  if (!p || p.eligible) return null
  const r = p.reasons[0]
  return r ? (r.text || prescreenText(r.code)) : 'Instalments are not available on this account at the moment. Contact support.'
}

/* ------------------------------------------------------------- wording -- */

export type DecisionCategory = 'affordability' | 'identity' | 'credit_history' | 'other'

const CATEGORY_WORDS: Record<DecisionCategory, string> = {
  affordability: 'They said the plan did not look affordable on what they know.',
  identity: 'They could not confirm who you are.',
  credit_history: 'They said it was because of your credit history.',
  other: 'They gave another reason.',
}

/** The adverse-action wording: who decided, where to ask, what to do next. Same as financing_decline_text. */
export function declineText(provider: string, complaintsUrl: string | null, category: DecisionCategory | null): string {
  const base = `${provider} could not approve this plan. The decision was ${provider}'s, not Aventa's. You can ask them why at ${complaintsUrl ?? 'their website'}. You can still pay another way.`
  return category ? `${base} ${CATEGORY_WORDS[category]}` : base
}

/** The arrears callout: what the financier reports, and who to contact. No fees or threats from us. */
export function arrearsText(provider: string, amount: string, dueOn: string): string {
  return `${provider} reports a missed payment of ${amount} due ${dueOn}. Contact ${provider} to arrange it.`
}

/** The line every plan screen carries: whose figures these are. */
export function reportedLine(provider: string, at: string | null): string {
  return `As reported by ${provider}${at ? ` at ${at}` : ''}.`
}

/* ---------------------------------------------------------- hold times -- */

export const INSTANT_HOLD_MINUTES = 30
export const REFERRAL_HOLD_HOURS = 48

/** How long a basket is held: 30 minutes while deciding; a referral until the earlier of the financier's date and 48 hours. */
export function holdUntil(state: 'submitted' | 'pending' | 'referred', from: Date, decideBy: Date | null = null): Date {
  if (state !== 'referred') return new Date(from.getTime() + INSTANT_HOLD_MINUTES * 60_000)
  const cap = new Date(from.getTime() + REFERRAL_HOLD_HOURS * 3_600_000)
  return decideBy && decideBy < cap ? decideBy : cap
}

/** How often the waiting screen asks: every 5 seconds for the first minute, then every minute. */
export function pollDelay(elapsedMs: number): number {
  return elapsedMs < 60_000 ? 5_000 : 60_000
}

export function referralText(provider: string, until: string): string {
  return `${provider} is reviewing your application. Your order is held until ${until}. We will tell you when they decide.`
}

/* --------------------------------------------------------- status map -- */

export type ApplicationState =
  | 'submitted' | 'pending' | 'referred' | 'approved' | 'accepted' | 'declined' | 'cancelled' | 'expired' | 'error'
export type PlanState =
  | 'pending' | 'active' | 'in_arrears' | 'settled_early' | 'completed' | 'defaulted' | 'cancelled' | 'refunded'
type Tone = 'success' | 'warning' | 'danger' | 'info' | 'neutral'

const APP: Record<ApplicationState, { label: string; tone: Tone; rank: number }> = {
  submitted: { label: 'Submitted', tone: 'info', rank: 1 },
  pending: { label: 'Waiting on the financier', tone: 'info', rank: 2 },
  referred: { label: 'Referred to the financier', tone: 'warning', rank: 3 },
  approved: { label: 'Approved: offer to accept', tone: 'success', rank: 4 },
  accepted: { label: 'Accepted', tone: 'success', rank: 9 },
  declined: { label: 'Declined by the financier', tone: 'danger', rank: 9 },
  cancelled: { label: 'Cancelled', tone: 'neutral', rank: 9 },
  expired: { label: 'Expired', tone: 'neutral', rank: 9 },
  error: { label: 'Financier error', tone: 'danger', rank: 9 },
}

const PLAN: Record<PlanState, { label: string; tone: Tone; rank: number }> = {
  pending: { label: 'Starts on delivery', tone: 'info', rank: 1 },
  active: { label: 'Active', tone: 'success', rank: 2 },
  in_arrears: { label: 'Missed payment', tone: 'warning', rank: 2 },
  settled_early: { label: 'Paid off early', tone: 'neutral', rank: 9 },
  completed: { label: 'Paid off', tone: 'neutral', rank: 9 },
  defaulted: { label: 'Defaulted', tone: 'danger', rank: 9 },
  cancelled: { label: 'Cancelled', tone: 'neutral', rank: 9 },
  refunded: { label: 'Refunded', tone: 'neutral', rank: 9 },
}

export function applicationStatus(s: string): { label: string; tone: Tone } {
  return APP[s as ApplicationState] ?? { label: s, tone: 'neutral' }
}

export function planStatus(s: string): { label: string; tone: Tone } {
  return PLAN[s as PlanState] ?? { label: s, tone: 'neutral' }
}

/** The database's ordering rule (financing_state_rank): an event that would move a record back is stale; a terminal state never moves. */
export function wouldApply(kind: 'application' | 'plan', current: string, next: string): boolean {
  const table = (kind === 'application' ? APP : PLAN) as Record<string, { rank: number }>
  const c = table[current]?.rank ?? 0
  const n = table[next]?.rank ?? 0
  if (c === 9) return current === next
  return n >= c
}

/** Map a financier's status word to ours through its status map; null leaves the event unmapped. */
export function mapStatus(
  map: readonly { kind: 'application' | 'plan'; provider_status: string; our_status: string }[],
  kind: 'application' | 'plan', providerStatus: string,
): string | null {
  const w = providerStatus.trim().toUpperCase()
  return map.find(m => m.kind === kind && m.provider_status === w)?.our_status ?? null
}

/** Whether an operator may simulate a decision: a sandbox application that is referred. */
export function canSimulate(a: { sandbox: boolean; state: string }): boolean {
  return a.sandbox && a.state === 'referred'
}

/** Whether a connection can go live: a passing test of exactly what is saved. */
export function canGoLive(c: { last_test_ok: boolean | null; mode: string; paused_at?: string | null } | null, dirty: boolean): boolean {
  return !!c && !dirty && c.last_test_ok === true && c.mode !== 'live' && !c.paused_at
}

/** Retries at 1, 5, 30, 120 and 720 minutes; after the sixth failure, none. */
export function retryDelayMinutes(failures: number): number | null {
  return ([1, 5, 30, 120, 720][failures - 1]) ?? null
}

/* ---------------------------------------------------- the checkout row -- */

export const NOT_AVAILABLE = 'Device plans are not available right now. Pay another way.'
export const NO_TERM_COVERS = 'No device plan covers this amount. Pay another way.'

/**
 * Why the device-plan row is disabled for this basket, or null: the basket
 * first (devices only), then the rate card (none before the migration, or
 * none in force), then the amount, then the pre-screen.
 */
export function devicePlanProblem({ lines, rateCard, amount, screened }: {
  lines: readonly { category_id?: string | null; model?: string | null }[]
  rateCard: readonly RateCardRow[] | null
  amount: number
  screened: Prescreen | null
}): string | null {
  const basket = basketProblem(lines, rateCard?.[0]?.category_ids ?? ['device'])
  if (basket) return basket
  if (!rateCard || rateCard.length === 0) return NOT_AVAILABLE
  if (termsFor(amount, rateCard).length === 0) return NO_TERM_COVERS
  return prescreenProblem(screened)
}

/* ------------------------------------------------------ the lender's links -- */

/**
 * The hosts a financier's links may point at (spec 38 part 9, section 10).
 *
 * The provider's own: its `allowed_hosts` when the column exists, else the
 * hosts of the pages the operator configured for it (plans, complaints). A
 * leading `www.` is dropped, so `apply.lender.example` passes when the
 * complaints page is on `www.lender.example`. A link the financier sends back
 * (`redirect_url`, `manage_url`) on any other host is not shown.
 */
export function financierHosts(p: {
  allowed_hosts?: readonly string[] | null
  manage_url?: string | null
  complaints_url?: string | null
} | null | undefined): string[] {
  if (!p) return []
  if (p.allowed_hosts && p.allowed_hosts.length) return [...p.allowed_hosts]
  const hosts = [hostOf(p.manage_url), hostOf(p.complaints_url)]
    .filter((h): h is string => !!h)
    .map(h => h.replace(/^www\./, ''))
  return [...new Set(hosts)]
}

/** A financier's link, or null when it is not https on the provider's own host. */
export function financierLink(
  url: string | null | undefined,
  provider: Parameters<typeof financierHosts>[0],
): string | null {
  return safeExternalUrl(url, financierHosts(provider))
}
