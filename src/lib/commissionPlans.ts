/* Commission agreed per category (spec 23). Pure: the rules the screens show
 * before they write, mirroring what 20261213100000 enforces. The database is
 * the authority; these only stop a form being sent that it would refuse.
 */
import { rateAt } from './partnerCommerce'
import type { CommissionPlan, CommissionTier } from './partnerCommerce'

/** A plan as the operator's screen reads it, with its versioning columns. */
export interface ManagedPlan extends CommissionPlan {
  supersedes?: string | null
  retired_at?: string | null
  retired_by?: string | null
  /* Spec 35: take (what the marketplace takes from a seller) or payout (what it pays a reseller). */
  kind?: PlanKind
  recurring_months?: number | null
}

export type PlanKind = 'take' | 'payout'
export const KIND_LABEL: Record<PlanKind, string> = { take: 'Take (seller pays)', payout: 'Payout (reseller earns)' }
export const kindOf = (p: Pick<ManagedPlan, 'kind'>): PlanKind => (p.kind === 'payout' ? 'payout' : 'take')

export type AgreementState = 'proposed' | 'accepted' | 'superseded' | 'withdrawn'

/** One row of `partner_category_plans`. */
export interface CategoryPlanRow {
  id: string
  partner_id: string
  category_id: string
  plan_id: string
  state: AgreementState
  proposed_by: string | null
  proposed_at: string
  accepted_by: string | null
  accepted_at: string | null
  accepted_on_behalf: boolean
  accept_note: string | null
  effective_from: string | null
  ended_at: string | null
  note: string | null
  withdrawn_by: string | null
  withdrawn_at: string | null
  withdraw_note: string | null
  /** True for the rows the migration carried over from the seller's plan:
      their lines keep the rate they were recorded at. Absent before the column. */
  seeded?: boolean
}

/* ------------------------------------------------------------ plans ---- */

/** Rates are held to two decimals, as the settlement lines hold them. */
export const round2 = (n: number): number => Math.round(n * 100) / 100

/** Whether a change to a plan moves what a seller pays: the base rate, the ladder or the model.
    Only such a change makes a new version that sellers accept; the rest is changed in place. */
export function rateAffecting(plan: Pick<CommissionPlan, 'base_rate' | 'tiers' | 'model'>, draft: Pick<PlanDraft, 'base_rate' | 'tiers' | 'model'>): boolean {
  if (round2(plan.base_rate) !== draft.base_rate || plan.model !== draft.model) return true
  const a = plan.tiers.length > 0 ? plan.tiers : [{ from: 0, rate: plan.base_rate }]
  if (a.length !== draft.tiers.length) return true
  return a.some((t, i) => t.from !== draft.tiers[i].from || round2(t.rate) !== draft.tiers[i].rate)
}

/** Steps that each have a volume and a 0-100 rate, each starting above the last. */
export function tiersValid(tiers: readonly CommissionTier[]): boolean {
  let prev: number | null = null
  for (const t of tiers) {
    if (!Number.isFinite(t.from) || !Number.isFinite(t.rate)) return false
    if (t.from < 0 || t.rate < 0 || t.rate > 100) return false
    if (prev !== null && t.from <= prev) return false
    prev = t.from
  }
  return true
}

/** A plan fits a category when it is for that category or for every category. */
export function planFits(plan: Pick<ManagedPlan, 'category_id'>, categoryId: string): boolean {
  return plan.category_id === null || plan.category_id === categoryId
}

/** A newer version of this plan, if one exists. */
export function newerVersion(plan: ManagedPlan, plans: readonly ManagedPlan[]): ManagedPlan | null {
  return plans.find(p => p.supersedes === plan.id) ?? null
}

/** Can be offered: not retired and the latest version of itself. */
export function offerable(plan: ManagedPlan, plans: readonly ManagedPlan[]): boolean {
  return !plan.retired_at && newerVersion(plan, plans) === null
}

/** The plans the desk may offer for one category, in the marketplace's order. */
export function plansFor(categoryId: string, plans: readonly ManagedPlan[]): ManagedPlan[] {
  return plans
    .filter(p => offerable(p, plans) && planFits(p, categoryId))
    .sort((a, b) => a.sort_order - b.sort_order || a.id.localeCompare(b.id))
}

/** "22% from the first sale · 19% from $50,000 · …" */
export function ladderText(plan: Pick<CommissionPlan, 'tiers' | 'base_rate'>): string {
  if (plan.tiers.length === 0) return `${plan.base_rate}% flat`
  return plan.tiers
    .map(t => t.from === 0 ? `${t.rate}% from the first sale` : `${t.rate}% from $${t.from.toLocaleString('en-US')}`)
    .join(' · ')
}

/** Sellers on a plan: anybody with an accepted row on it, or with it as their own plan. */
export function sellersOnPlan(
  planId: string,
  rows: readonly Pick<CategoryPlanRow, 'partner_id' | 'plan_id' | 'state'>[],
  partners: readonly { id: string; plan_id: string | null }[],
): number {
  const ids = new Set<string>()
  for (const r of rows) if (r.plan_id === planId && r.state === 'accepted') ids.add(r.partner_id)
  for (const p of partners) if (p.plan_id === planId) ids.add(p.id)
  return ids.size
}

/* --------------------------------------------------------- the form ---- */

export interface PlanForm {
  id: string | null
  name: string
  category_id: string
  model: string
  tiers: { from: string; rate: string }[]
  fees: string
  payment_fee_pct: string
  payment_fee_flat: string
  cycle: string
  hold: string
  kind?: PlanKind
  recurring_months?: string
}

export interface PlanDraft {
  id?: string
  name: string
  category_id: string | null
  model: string
  base_rate: number
  tiers: CommissionTier[]
  fees: string
  payment_fee_pct: number
  payment_fee_flat: number
  cycle: string
  hold: string
  kind?: PlanKind
  recurring_months?: number
}

export function formFrom(plan: ManagedPlan | null): PlanForm {
  if (!plan) {
    return {
      id: null, name: '', category_id: '', model: 'Commission on sale',
      tiers: [{ from: '0', rate: '' }], fees: 'None', payment_fee_pct: '0', payment_fee_flat: '0',
      cycle: 'Monthly, net 30', hold: 'None',
    }
  }
  const tiers = plan.tiers.length > 0 ? plan.tiers : [{ from: 0, rate: plan.base_rate }]
  return {
    id: plan.id, name: plan.name, category_id: plan.category_id ?? '', model: plan.model,
    tiers: tiers.map(t => ({ from: String(t.from), rate: String(t.rate) })),
    fees: plan.fees, payment_fee_pct: String(plan.payment_fee_pct ?? 0), payment_fee_flat: String(plan.payment_fee_flat ?? 0),
    cycle: plan.cycle, hold: plan.hold,
    ...(kindOf(plan) === 'payout' ? { kind: 'payout' as const, recurring_months: String(plan.recurring_months ?? 12) } : {}),
  }
}

const num = (s: string): number | null => {
  const t = s.trim()
  if (t === '') return null
  const n = Number(t)
  return Number.isFinite(n) ? n : null
}

/** The form read as a plan, or the first thing wrong with it. The first rung's rate is the base rate. */
export function readPlanForm(form: PlanForm): { ok: true; draft: PlanDraft } | { ok: false; error: string } {
  if (!form.name.trim()) return { ok: false, error: 'Give the plan a name.' }
  if (!form.model.trim()) return { ok: false, error: 'Say how the split works (the model).' }
  if (form.tiers.length === 0) return { ok: false, error: 'The ladder needs at least one step.' }
  const tiers: CommissionTier[] = []
  for (const [i, t] of form.tiers.entries()) {
    const from = num(t.from)
    const rate = num(t.rate)
    if (from === null || from < 0) return { ok: false, error: `Step ${i + 1}: the volume it starts from is a number, 0 or more.` }
    if (rate === null || rate < 0 || rate > 100) return { ok: false, error: `Step ${i + 1}: the rate is a number from 0 to 100.` }
    /* Two decimals, as the database rounds them and the lines hold them. */
    tiers.push({ from, rate: round2(rate) })
  }
  if (tiers[0].from !== 0) return { ok: false, error: 'The first step starts from the first sale (0).' }
  if (!tiersValid(tiers)) return { ok: false, error: 'Each step starts above the one before.' }
  if (!form.fees.trim()) return { ok: false, error: 'Say what fees apply, or "None".' }
  if (!form.cycle.trim()) return { ok: false, error: 'Say the settlement cycle.' }
  if (!form.hold.trim()) return { ok: false, error: 'Say the hold, or "None".' }
  const pct = num(form.payment_fee_pct) ?? 0
  const flat = num(form.payment_fee_flat) ?? 0
  if (pct < 0 || pct > 20) return { ok: false, error: 'The payment fee is from 0 to 20 per cent.' }
  if (flat < 0 || flat > 100) return { ok: false, error: 'The flat payment fee is from 0 to 100.' }
  /* Spec 35: a payout plan pays a reseller for up to 1 to 36 billed months of a subscription. */
  let payout: { kind: 'payout'; recurring_months: number } | null = null
  if (form.kind === 'payout') {
    const months = num(form.recurring_months ?? '12')
    if (months === null || !Number.isInteger(months) || months < 1 || months > 36) {
      return { ok: false, error: 'Recurring months are a whole number from 1 to 36.' }
    }
    payout = { kind: 'payout', recurring_months: months }
  }
  return {
    ok: true,
    draft: {
      ...(form.id ? { id: form.id } : {}),
      name: form.name.trim(), category_id: form.category_id || null, model: form.model.trim(),
      base_rate: tiers[0].rate, tiers, fees: form.fees.trim(), payment_fee_pct: pct, payment_fee_flat: flat,
      cycle: form.cycle.trim(), hold: form.hold.trim(),
      ...(payout ?? {}),
    },
  }
}

/* ----------------------------------------- commission by category ---- */

export interface CategoryLine {
  categoryId: string
  /** The accepted row, if any. */
  current: CategoryPlanRow | null
  /** The plan that applies today: the accepted one once effective, else the seller's own plan. */
  plan: ManagedPlan | null
  /** True when the plan shown is the seller's own plan standing in for a category with no row. */
  fallback: boolean
  /** True when an agreement made since the migration governs today: its lines settle on the ladder. */
  agreed: boolean
  /** The rate lines in this category settle at today: the ladder rate under an agreement, else the
      rate the latest line was recorded at (or the plan's base rate when there is none). */
  rateNow: number | null
  /** The category the plan shown is for, when that is not this one (a carried-over plan). */
  planIsFor: string | null
  pending: CategoryPlanRow | null
  pendingPlan: ManagedPlan | null
  /** The proposal's rate at the seller's trailing twelve-month gross. */
  pendingRate: number | null
}

const todayIso = (now: Date) => now.toISOString().slice(0, 10)

/**
 * One line per category: the requested ones and any with a row of their own,
 * in the marketplace's category order.
 */
export function categoryLines(input: {
  requested: readonly string[]
  rows: readonly CategoryPlanRow[]
  plans: readonly ManagedPlan[]
  order: readonly { id: string; sort_order: number }[]
  ownPlanId: string | null
  volume: number | null
  /** The rate the latest settlement line in each category was recorded at. */
  recorded?: Readonly<Record<string, number>>
  now?: Date
}): CategoryLine[] {
  const today = todayIso(input.now ?? new Date())
  const ids = new Set<string>(input.requested)
  for (const r of input.rows) if (r.state === 'accepted' || r.state === 'proposed') ids.add(r.category_id)
  const rank = (id: string) => input.order.find(c => c.id === id)?.sort_order ?? 999
  const planOf = (id: string | null | undefined) => (id ? input.plans.find(p => p.id === id) ?? null : null)

  return [...ids].sort((a, b) => rank(a) - rank(b) || a.localeCompare(b)).map(categoryId => {
    const mine = input.rows.filter(r => r.category_id === categoryId)
    const current = mine.find(r => r.state === 'accepted') ?? null
    const pending = mine.find(r => r.state === 'proposed') ?? null
    /* What applies today: an accepted row already in effect; else the row it
       superseded that still covers today; else the seller's own plan. */
    const inForce = mine
      .filter(r => (r.state === 'accepted' || r.state === 'superseded') && r.effective_from && r.effective_from <= today
        && (!r.ended_at || today < r.ended_at))
      .sort((a, b) => (b.effective_from ?? '').localeCompare(a.effective_from ?? ''))[0] ?? null
    const plan = planOf(inForce?.plan_id) ?? planOf(input.ownPlanId)
    const agreed = inForce !== null && inForce.seeded !== true
    const pendingPlan = planOf(pending?.plan_id)
    const recorded = input.recorded?.[categoryId]
    return {
      categoryId, current,
      plan,
      fallback: !inForce && plan !== null,
      agreed,
      rateNow: !plan ? null
        : agreed ? round2(rateAt(plan, input.volume ?? 0))
        : recorded ?? plan.base_rate,
      planIsFor: plan && plan.category_id !== null && plan.category_id !== categoryId ? plan.category_id : null,
      pending,
      pendingPlan,
      pendingRate: pendingPlan ? round2(rateAt(pendingPlan, input.volume ?? 0)) : null,
    }
  })
}

/** The rate each category's latest line was recorded at, from the seller's lines. */
export function recordedRates(lines: readonly { category_id: string | null; commission_rate: number; occurred_on: string }[]): Record<string, number> {
  const out: Record<string, { on: string; rate: number }> = {}
  for (const l of lines) {
    if (!l.category_id) continue
    const was = out[l.category_id]
    if (!was || l.occurred_on > was.on) out[l.category_id] = { on: l.occurred_on, rate: Number(l.commission_rate) }
  }
  return Object.fromEntries(Object.entries(out).map(([k, v]) => [k, v.rate]))
}

/**
 * Why a category cannot be approved yet for a trading seller: no plan is agreed
 * for it (the database refuses the same). Null when it can, or when the
 * agreements did not load (the database still decides).
 */
export function commissionBlock(
  partnerStatus: string, categoryId: string, rows: readonly CategoryPlanRow[] | null,
): { reason: string; pending: CategoryPlanRow | null } | null {
  if (rows === null || (partnerStatus !== 'live' && partnerStatus !== 'suspended')) return null
  const mine = rows.filter(r => r.category_id === categoryId)
  if (mine.some(r => r.state === 'accepted')) return null
  const pending = mine.find(r => r.state === 'proposed') ?? null
  return {
    pending,
    reason: pending
      ? 'A commission plan is proposed and waiting for the seller to accept it (or for you to accept it on their behalf, with a note).'
      : 'No commission plan is agreed for this category yet. Propose one first.',
  }
}

/** Words for a row's state, and the tone to show it in. */
export function stateLabel(line: CategoryLine, now: Date = new Date()): { text: string; tone: 'success' | 'warning' | 'info' | 'neutral' | 'danger' } {
  if (line.pending) return { text: 'Proposal waiting', tone: 'warning' }
  if (line.current && !line.current.effective_from) return { text: 'Accepted, effective when Agreements clears', tone: 'info' }
  if (line.current && line.current.effective_from && line.current.effective_from > todayIso(now)) {
    return { text: `Accepted, effective ${line.current.effective_from}`, tone: 'info' }
  }
  if (line.current?.seeded) return { text: 'Carried over from the seller\'s plan', tone: 'neutral' }
  if (line.current) return { text: 'Agreed', tone: 'success' }
  if (line.fallback) return { text: 'Seller\'s plan', tone: 'neutral' }
  return { text: 'Nothing agreed', tone: 'danger' }
}

/** Requested categories with no accepted plan: what keeps Agreements from clearing. */
export function missingAgreements(lines: readonly CategoryLine[], requested: readonly string[]): string[] {
  return requested.filter(id => !lines.find(l => l.categoryId === id)?.current)
}
