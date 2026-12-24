/* Buyer protection (spec 33), pure: the window, the words each persona reads,
 * the reasons a problem may be reported for, and the decision drawer's refund
 * amounts. Mirrors 20261221100000; no database here. */

export type ProtectionState = 'protected' | 'disputed' | 'released' | 'refunded' | 'closed'
export type ProtectionKind = 'shipped' | 'activated'
export type Funding = 'prepaid' | 'on_account'
export type Outcome = 'upheld_seller' | 'refunded' | 'partial' | 'redelivered'
export type ProblemReason = 'not-received' | 'faulty' | 'not-activated'
type Tone = 'success' | 'warning' | 'danger' | 'info' | 'neutral'

export interface Protection {
  id: string
  order_id: string
  order_ref: string
  part_id: string | null
  partner_id: string
  partner_name: string | null
  account_id: string | null
  market: string
  currency: string
  kind: ProtectionKind
  funding: Funding
  amount: number
  fulfilled_on: string
  protected_until: string
  state: ProtectionState
  dispute_id: string | null
  dispute_due: string | null
  dispute_status: string | null
  dispute_outcome: string | null
  reason: ProblemReason | null
  released_on: string | null
  released_how: 'confirmed' | 'window' | 'decision' | 'withdrawn' | null
}

export interface ProtectionTerms {
  market: string
  enabled: boolean
  shipped_days: number
  activated_days: number
  decide_days: number
  updated_by: string | null
  updated_at: string | null
}

const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec']

function parts(iso: string): [number, number, number] | null {
  const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(iso ?? '')
  return m ? [Number(m[1]), Number(m[2]), Number(m[3])] : null
}

/** '2027-01-05' → '5 Jan 2027' (the database's FMDD Mon YYYY). */
export function longDate(iso: string | null | undefined): string {
  const p = iso ? parts(iso) : null
  return p ? `${p[2]} ${MONTHS[p[1] - 1]} ${p[0]}` : ''
}

/** '2027-01-05' → '5 Jan'. */
export function dayMonth(iso: string | null | undefined): string {
  const p = iso ? parts(iso) : null
  return p ? `${p[2]} ${MONTHS[p[1] - 1]}` : ''
}

/** The last protected day: the delivery date plus the window, across month and
 *  year ends; null when the window is 0 days (no protection). */
export function windowEnd(fulfilledOn: string, days: number): string | null {
  const p = parts(fulfilledOn)
  if (!p || !Number.isFinite(days) || days <= 0) return null
  const d = new Date(Date.UTC(p[0], p[1] - 1, p[2] + Math.floor(days)))
  return d.toISOString().slice(0, 10)
}

/** The protection's terms for a kind, in days. */
export function windowDays(terms: Pick<ProtectionTerms, 'enabled' | 'shipped_days' | 'activated_days'> | null | undefined,
                           kind: ProtectionKind): number {
  if (!terms || !terms.enabled) return 0
  return kind === 'shipped' ? terms.shipped_days : terms.activated_days
}

export const isLive = (p: Pick<Protection, 'state'>) => p.state === 'protected' || p.state === 'disputed'

/** The buyer's badge and line: the shopper (prepaid) and the business (on account) read different words. */
export function buyerBadge(p: Pick<Protection, 'state' | 'funding' | 'protected_until' | 'dispute_due' | 'dispute_outcome'>):
  { tone: Tone; label: string; line: string | null } {
  switch (p.state) {
    case 'protected':
      return {
        tone: 'info',
        label: `Protected until ${dayMonth(p.protected_until)}`,
        line: p.funding === 'on_account'
          ? `The seller is paid once you confirm, or on ${dayMonth(p.protected_until)}`
          : `Your payment is held by the marketplace until ${dayMonth(p.protected_until)}`,
      }
    case 'disputed':
      return {
        tone: 'warning',
        label: p.dispute_due ? `Disputed – the marketplace decides by ${dayMonth(p.dispute_due)}` : 'Disputed – the marketplace decides',
        line: 'The seller is not paid until the marketplace decides.',
      }
    case 'released':
      return { tone: 'success', label: 'Released to the seller', line: null }
    case 'refunded':
      return { tone: 'success', label: 'Refunded to you', line: null }
    default:
      return { tone: 'neutral', label: 'Protection closed', line: null }
  }
}

/** The seller's chip on an order. */
export function sellerChip(p: Pick<Protection, 'state' | 'funding' | 'protected_until' | 'released_on'>): { tone: Tone; label: string } {
  switch (p.state) {
    case 'protected':
      return p.funding === 'on_account'
        ? { tone: 'info', label: `On account – paid to you once accepted, or on ${dayMonth(p.protected_until)}` }
        : { tone: 'info', label: `Paid – held until ${dayMonth(p.protected_until)}` }
    case 'disputed':
      return { tone: 'warning', label: 'Disputed – frozen until the marketplace decides' }
    case 'released':
      return { tone: 'success', label: p.released_on ? `Released ${dayMonth(p.released_on)}` : 'Released' }
    case 'refunded':
      return { tone: 'danger', label: 'Refunded to the buyer' }
    default:
      return { tone: 'neutral', label: 'Protection closed' }
  }
}

/** "Received as described" for goods, "Working as described" for a service. */
export const confirmLabel = (kind: ProtectionKind) => kind === 'shipped' ? 'Received as described' : 'Working as described'

export const REASON_LABEL: Record<ProblemReason, string> = {
  'not-received': 'It did not arrive',
  'not-activated': 'It was never activated',
  faulty: 'It is faulty or not as described',
}

/** The "as described" reasons offered per kind. Anything else is a refund request. */
export function reasonsFor(kind: ProtectionKind): ProblemReason[] {
  return kind === 'shipped' ? ['not-received', 'faulty'] : ['not-activated', 'faulty']
}

/** A line of at least six words, as the database asks. */
export function detailProblem(detail: string): string | null {
  const words = detail.trim().split(/\s+/).filter(Boolean).length
  return words < 6 ? 'Say what is wrong in a line of at least six words, so the marketplace can decide.' : null
}

/** Whether the buyer may still act: protected, inside the window, no dispute yet. */
export function canAct(p: Pick<Protection, 'state' | 'protected_until' | 'dispute_id'>, today: string): boolean {
  return p.state === 'protected' && today <= p.protected_until
}

export const canReport = (p: Pick<Protection, 'state' | 'protected_until' | 'dispute_id'>, today: string) =>
  canAct(p, today) && !p.dispute_id

export interface ScopeItem { item_id: string; product_name: string; quantity: number; total: number }

/** The drawer's starting amounts: each item in full. */
export function defaultRefunds(items: ScopeItem[]): Record<string, number> {
  return Object.fromEntries(items.map(i => [i.item_id, i.total]))
}

/** What is wrong with the amounts for an outcome, or null. A part refund needs
 *  something on at least one item; no amount may be below 0 or above its item. */
export function refundProblem(outcome: Outcome, items: ScopeItem[], amounts: Record<string, number>): string | null {
  if (outcome !== 'partial') return null
  let total = 0
  for (const i of items) {
    const a = amounts[i.item_id] ?? 0
    if (!Number.isFinite(a) || a < 0) return `The amount for ${i.product_name} has to be 0 or more.`
    if (a > i.total + 1e-9) return `${i.product_name} cost ${i.total.toFixed(2)}; a refund cannot be more.`
    total += a
  }
  if (total <= 0) return 'A part refund refunds something on at least one item.'
  return null
}

/** What a part refund really is: every item in full is a refund in full
 *  (nothing was sold, nothing posts), as decide_protection_dispute routes it. */
export function effectiveOutcome(outcome: Outcome, items: ScopeItem[], amounts: Record<string, number>): Outcome {
  if (outcome !== 'partial' || items.length === 0) return outcome
  return items.every(i => Math.abs((amounts[i.item_id] ?? 0) - i.total) < 0.005) ? 'refunded' : outcome
}

/** The amounts sent with a part refund: only the items with something on them. */
export function refundPayload(items: ScopeItem[], amounts: Record<string, number>): { item: string; amount: number }[] {
  return items
    .map(i => ({ item: i.item_id, amount: Math.round((amounts[i.item_id] ?? 0) * 100) / 100 }))
    .filter(x => x.amount > 0)
}

export const OUTCOME_LABEL: Record<Outcome, string> = {
  upheld_seller: 'Release to the seller',
  refunded: 'Refund in full',
  partial: 'Refund in part',
  redelivered: 'Send again',
}

export const RELEASED_HOW: Record<NonNullable<Protection['released_how']>, string> = {
  confirmed: 'Confirmed by the buyer',
  window: 'Window passed',
  decision: 'Decided by the marketplace',
  withdrawn: 'Buyer withdrew the problem',
}

/** A terms row's problem before it is saved, mirroring save_protection_terms. */
export function termsProblem(t: Pick<ProtectionTerms, 'enabled' | 'shipped_days' | 'activated_days' | 'decide_days'>): string | null {
  const int = (n: number) => Number.isInteger(n)
  if (!int(t.shipped_days) || t.shipped_days < 0 || t.shipped_days > 30) return 'The window for shipped goods is 0 to 30 days.'
  if (!int(t.activated_days) || t.activated_days < 0 || t.activated_days > 14) return 'The window for activated services is 0 to 14 days.'
  if (!int(t.decide_days) || t.decide_days < 1 || t.decide_days > 30) return 'The marketplace decides a dispute in 1 to 30 days.'
  if (t.enabled && t.shipped_days === 0 && t.activated_days === 0) return 'With both windows at 0 days nothing is protected. Give a window, or switch it off.'
  return null
}

/** Whether a settlement line is held under protection rather than for a missing rate, terms or plan. */
export const isProtectionHold = (l: { protection_id?: string | null }) => !!l.protection_id
