/**
 * Fraud and risk scoring — the bands, the wording and the rule checks, without a database.
 *
 * The database adds up the points of the rules that fired on an order or an
 * account (spec 13). What a score means is decided here so every screen reads
 * it the same way:
 *
 *  - which band a score falls in (orders: Low, Review, Hold; accounts: Low,
 *    Review, High), from thresholds an operator can edit;
 *  - how the reasons behind a score read on one line;
 *  - what colour each band wears;
 *  - whether an edit to a rule or to the bands is acceptable.
 *
 * A buyer or seller never sees a score or a rule: only HELD_FOR_BUYER.
 * Pure: no Supabase.
 */

export type OrderBand = 'low' | 'review' | 'hold'
export type AccountBand = 'low' | 'review' | 'high'

export interface RiskReason { rule: string; label: string; points: number }
export interface Bands { review_at: number; hold_at: number }

export const DEFAULT_ORDER_BANDS: Bands = { review_at: 40, hold_at: 70 }
export const DEFAULT_ACCOUNT_BANDS: Bands = { review_at: 40, hold_at: 70 }

/** The only thing a buyer is told about a held order. */
export const HELD_FOR_BUYER = "We're checking this order \u2014 usually within a few hours."

/** Hold from the hold threshold up, Review from the review threshold up, else Low. */
export function orderBand(score: number, b: Bands): OrderBand {
  if (score >= b.hold_at) return 'hold'
  if (score >= b.review_at) return 'review'
  return 'low'
}

/** High from the upper threshold up, Review from the lower threshold up, else Low. */
export function accountBand(score: number, b: Bands): AccountBand {
  if (score >= b.hold_at) return 'high'
  if (score >= b.review_at) return 'review'
  return 'low'
}

/** "New account +20 · First order +10": biggest first, ties by label.
    A rule that took points off reads "Label −15" with a true minus sign. */
export function reasonsLine(reasons: readonly RiskReason[]): string {
  if (reasons.length === 0) return 'No rules fired'
  return [...reasons]
    .sort((a, b) => b.points - a.points || a.label.localeCompare(b.label))
    .map(r => (r.points < 0 ? `${r.label} \u2212${-r.points}` : `${r.label} +${r.points}`))
    .join(' \u00b7 ')
}

/** What each band is called on every screen, never the raw value. */
export const BAND_LABEL: Record<OrderBand | AccountBand, string> = { low: 'Low', review: 'Review', hold: 'Hold', high: 'High' }

/** An account's band as Accounts and Credit print it beside the account: "Low risk", never "low". */
export const ACCOUNT_RISK_LABEL: Record<AccountBand, string> = { low: 'Low risk', review: 'Needs review', high: 'High risk' }

/** Green for low, amber for review, red for hold or high. */
export function bandTone(band: OrderBand | AccountBand): 'success' | 'warning' | 'danger' {
  if (band === 'low') return 'success'
  if (band === 'review') return 'warning'
  return 'danger'
}

/** Null when the edit is fine, else one plain sentence saying what to fix.
    The threshold only matters for a rule that has one. */
export function ruleEditProblem(edit: {
  points: number
  threshold: number | null
  needsThreshold: boolean
}): string | null {
  if (!Number.isInteger(edit.points)) return 'Points must be a whole number.'
  if (edit.points < -50 || edit.points > 100) return 'Points must be between \u221250 and 100.'
  if (edit.needsThreshold) {
    const t = edit.threshold
    if (t === null || !Number.isFinite(t) || t <= 0) return 'This rule needs a threshold above zero.'
  }
  return null
}

/** Null when the two thresholds are fine, else one plain sentence. */
export function bandsProblem(b: Bands): string | null {
  const whole = (n: number) => Number.isInteger(n) && n >= 1 && n <= 100
  if (!whole(b.review_at) || !whole(b.hold_at)) return 'Both thresholds must be whole numbers from 1 to 100.'
  if (b.review_at >= b.hold_at) return 'The review threshold must be below the hold threshold.'
  return null
}

/* ------------------------------------------------ custom rules (spec 22) -- */

/** What a signal is: a number, yes or no, or text. Decides which comparisons it takes. */
export type SignalType = 'number' | 'boolean' | 'text'
export type Comparator = '>=' | '>' | '<=' | '<' | '=' | 'in' | 'true'

/** One fact a custom rule can be built on (`risk_signals`, seeded by migration). */
export interface RiskSignal {
  id: string
  applies: 'order' | 'account'
  type: SignalType
  /** A count: a rule on it may give its points for each one. */
  counts: boolean
  /** The words a sentence uses: "the order total in USD". */
  label: string
  meaning: string
  /** Example values, for a text signal. */
  hint: string | null
  sort_order: number
  /** False for a signal not recorded yet (channel): offered disabled, never for a new rule. Absent means true. */
  available?: boolean
}

/** The comparisons each type of signal takes, in the order the drawer offers them. */
export const COMPARATORS: Record<SignalType, Comparator[]> = {
  number: ['>=', '>', '<=', '<', '='],
  boolean: ['true'],
  text: ['=', 'in'],
}

export const COMPARATOR_LABEL: Record<Comparator, string> = {
  '>=': 'is at least', '>': 'is more than', '<=': 'is at most', '<': 'is less than',
  '=': 'is', in: 'is one of', true: 'is true',
}

/* "when there are at least 2", for a rule that counts each one. */
const COUNT_WORDS: Partial<Record<Comparator, string>> = {
  '>=': 'at least', '>': 'more than', '<=': 'at most', '<': 'fewer than', '=': 'exactly',
}

export const SIGNAL_TYPE_LABEL: Record<SignalType, string> = { number: 'a number', boolean: 'yes or no', text: 'text' }

/** A custom rule's value: a number, a list of text values, or none (a yes-or-no signal). */
export type RuleValue = number | string[] | null

export function comparatorsFor(type: SignalType): Comparator[] {
  return COMPARATORS[type]
}

/** The value as typed into the drawer, read for a signal type and comparison.
    Text is a comma-separated list: trimmed, empties dropped, repeats once. */
export function parseRuleValue(type: SignalType, comparator: Comparator | '', raw: string):
  { ok: true; value: RuleValue } | { ok: false; error: string } {
  if (type === 'boolean') return { ok: true, value: null }
  const text = raw.trim()
  if (type === 'number') {
    if (text === '') return { ok: false, error: 'Give a number to compare with.' }
    const n = Number(text)
    if (!Number.isFinite(n)) return { ok: false, error: 'The value must be a number.' }
    return { ok: true, value: n }
  }
  const list = [...new Set(text.split(',').map(s => s.trim()).filter(Boolean))]
  if (list.length === 0) return { ok: false, error: 'Give at least one value.' }
  if (comparator === '=' && list.length > 1) return { ok: false, error: '"is" takes one value. Use "is one of" for several.' }
  return { ok: true, value: list }
}

/** A stored value as the drawer shows it for editing: "500" or "card, wallet". */
export function ruleValueText(value: RuleValue | undefined): string {
  if (value === null || value === undefined) return ''
  return Array.isArray(value) ? value.join(', ') : String(value)
}

const pointsWords = (n: number) => `${Math.abs(n)} ${Math.abs(n) === 1 ? 'point' : 'points'}`

/** The rule in plain words: "Adds 20 points when the order total in USD is at least 500".
    A part not filled in yet reads "…". */
export function rulePreview(rule: {
  points: number | null
  comparator: Comparator | '' | null
  value: RuleValue | undefined
  per_each: boolean
  threshold: number | null
}, signal: RiskSignal | undefined): string {
  const pts = rule.points === null || !Number.isFinite(rule.points) ? null : rule.points
  const verb = pts === null ? 'Adds … points' : pts < 0 ? `Takes ${pointsWords(pts)} off` : `Adds ${pointsWords(pts)}`
  if (!signal) return `${verb} when …`
  const v = rule.value
  const shown = v === null || v === undefined || (Array.isArray(v) && v.length === 0)
    ? '…' : Array.isArray(v) ? v.join(', ') : String(v)
  const cmp = rule.comparator || null

  if (signal.type === 'boolean') return `${verb} when ${signal.label}`
  if (rule.per_each && signal.counts) {
    const words = cmp ? COUNT_WORDS[cmp] ?? '…' : '…'
    const cap = rule.threshold !== null && Number.isFinite(rule.threshold) ? `, ${pointsWords(rule.threshold)} at most` : ''
    return `${verb} for each one of the ${signal.label}, when there are ${words} ${shown}${cap}`
  }
  return `${verb} when ${signal.label} ${cmp ? COMPARATOR_LABEL[cmp] : '…'} ${shown}`
}

/** What the drawer holds, as typed. */
export interface RuleForm {
  applies: 'order' | 'account'
  label: string
  signal: string
  comparator: Comparator | ''
  value: string
  points: string
  per_each: boolean
  cap: string
  enabled: boolean
}

/** A rule as `save_risk_rule` takes it. */
export interface RuleDraft {
  applies: 'order' | 'account'
  label: string
  signal: string
  comparator: Comparator
  value: RuleValue
  points: number
  per_each: boolean
  threshold: number | null
  enabled: boolean
}

/** The largest cap a "for each" rule takes (save_risk_rule checks the same). */
export const CAP_MAX = 10000

/** "The channel" from "the channel": a signal's label at the start of a sentence or option. */
export const capitalise = (s: string) => s.charAt(0).toUpperCase() + s.slice(1)

/** The drawer's fields read into a rule, or one plain sentence saying what to fix.
    `takenLabels` are the labels of the other live rules of the same kind;
    `keptSignal` is the signal an edited rule already has (kept even when it is
    no longer available). The database makes the same checks (save_risk_rule). */
export function readRuleForm(form: RuleForm, signals: readonly RiskSignal[], takenLabels: readonly string[],
  keptSignal?: string | null):
  { ok: true; draft: RuleDraft } | { ok: false; error: string } {
  const label = form.label.trim()
  if (!label) return { ok: false, error: 'Give the rule a label.' }
  if (label.length > 80) return { ok: false, error: 'A label is at most 80 characters.' }
  if (takenLabels.some(l => l.trim().toLowerCase() === label.toLowerCase())) {
    return { ok: false, error: `Another ${form.applies} rule is already called ${label}.` }
  }
  const signal = signals.find(s => s.id === form.signal && s.applies === form.applies)
  if (!signal) return { ok: false, error: 'Choose a signal.' }
  if (signal.available === false && signal.id !== keptSignal) {
    return { ok: false, error: `${capitalise(signal.label)} is not recorded yet, so a rule on it would never fire.` }
  }
  const comparator = form.comparator
  if (!comparator || !COMPARATORS[signal.type].includes(comparator)) {
    return { ok: false, error: `Choose how to compare ${signal.label}, which is ${SIGNAL_TYPE_LABEL[signal.type]}.` }
  }
  const value = parseRuleValue(signal.type, comparator, form.value)
  if (!value.ok) return value
  const points = form.points.trim() === '' ? NaN : Number(form.points)
  const bad = ruleEditProblem({ points, threshold: null, needsThreshold: false })
  if (bad) return { ok: false, error: bad }
  const perEach = form.per_each && signal.counts
  let threshold: number | null = null
  if (perEach && form.cap.trim() !== '') {
    threshold = Number(form.cap)
    if (!Number.isInteger(threshold) || threshold < 1 || threshold > CAP_MAX) {
      return { ok: false, error: `A cap must be a whole number from 1 to ${CAP_MAX}.` }
    }
  }
  return {
    ok: true,
    draft: {
      applies: form.applies, label, signal: signal.id, comparator, value: value.value,
      points, per_each: perEach, threshold, enabled: form.enabled,
    },
  }
}

/** One line of the change log. `labelOf` names a rule by its id. */
export function changeLine(c: { rule_id: string; field: string; was: string | null; now: string | null; by_name: string; note?: string | null },
  labelOf: (id: string) => string = id => id): string {
  const name = labelOf(c.rule_id)
  if (c.field === 'created') return `${c.by_name} added ${name}`
  if (c.field === 'retired') {
    if (c.now === 'true') return `${c.by_name} retired ${name}${c.note ? `: ${c.note}` : ''}`
    return `${c.by_name} restored ${name}`
  }
  const field = c.field === 'per_each' ? 'per each' : c.field
  return `${c.by_name} changed ${name} ${field} from ${c.was ?? 'nothing'} to ${c.now ?? 'nothing'}`
}
