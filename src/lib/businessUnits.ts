/* Business units (spec 31): a tree under the account, who sits where, and
   the approval rules each unit tightens. No React and no Supabase, so the
   arithmetic is tested without a network. `effectiveRules` mirrors
   `unit_rules_for` in 20261218100000_business_units.sql, and `minimumNeed`
   mirrors `need_minimum`: the screen and the database must give one answer. */
import type { CostCentre, Member, Need, Policy, Requisition, Check } from './enterprise'
import type { OffContractRule } from './accountPrices'

/** The root plus three below it. */
export const MAX_DEPTH = 3

export interface BusinessUnit {
  id: string
  account_id: string
  parent_id: string | null
  name: string
  code: string | null
  path: string[]
  depth: number
  sort_order: number
  created_by?: string | null
  created_at?: string | null
}

export interface UnitRules {
  unit_id: string
  account_id: string
  threshold: number | null
  security_signoff: boolean | null
  self_approve: boolean | null
  off_contract: OffContractRule | null
  note: string | null
  updated_by?: string | null
  updated_on?: string | null
}

/** Who set a value: a unit id, or 'account'. */
export type SetBy = string

export interface EffectiveRules {
  unit_id: string
  threshold: number | null
  threshold_set_by: SetBy
  security_signoff: boolean
  security_set_by: SetBy
  self_approve: boolean
  self_approve_set_by: SetBy
  off_contract: OffContractRule
  off_contract_set_by: SetBy
}

const RANK: OffContractRule[] = ['allow', 'reason', 'approval']

/* ------------------------------------------------------------- the tree -- */

/**
 * Units from rows, with path and depth worked out from the parents, and what
 * is wrong with them: a missing parent, a loop, or a fifth level. A unit with
 * a problem is left out of `units`.
 */
export type UnitRow = Omit<BusinessUnit, 'path' | 'depth' | 'code' | 'sort_order'> & Partial<Pick<BusinessUnit, 'path' | 'depth' | 'code' | 'sort_order'>>

export function buildTree(rows: readonly UnitRow[]): {
  units: BusinessUnit[]; problems: string[]
} {
  const byId = new Map(rows.map(r => [r.id, r]))
  const problems: string[] = []
  const out: BusinessUnit[] = []
  for (const r of rows) {
    const path: string[] = [r.id]
    let at = r
    let bad: string | null = null
    while (at.parent_id !== null) {
      const up = byId.get(at.parent_id)
      if (!up) { bad = `${r.name} sits under a unit that does not exist.`; break }
      if (path.includes(up.id)) { bad = `${r.name} sits under one of its own units.`; break }
      if (up.account_id !== r.account_id) { bad = `${r.name} sits under a unit of another account.`; break }
      path.unshift(up.id)
      at = up
    }
    if (!bad && path.length - 1 > MAX_DEPTH) bad = `${r.name} is below the fourth level.`
    if (bad) { problems.push(bad); continue }
    out.push({ ...r, code: r.code ?? null, sort_order: r.sort_order ?? 0, path, depth: path.length - 1 })
  }
  return { units: out, problems }
}

/** Depth first, siblings by sort order then name: the order the table shows. */
export function treeOrder(units: readonly BusinessUnit[]): BusinessUnit[] {
  const kids = new Map<string | null, BusinessUnit[]>()
  for (const u of units) {
    const k = kids.get(u.parent_id) ?? []
    k.push(u)
    kids.set(u.parent_id, k)
  }
  for (const k of kids.values()) k.sort((a, b) => a.sort_order - b.sort_order || a.name.localeCompare(b.name))
  const out: BusinessUnit[] = []
  const walk = (parent: string | null) => {
    for (const u of kids.get(parent) ?? []) { out.push(u); walk(u.id) }
  }
  walk(null)
  return out
}

export function rootOf(units: readonly BusinessUnit[]): BusinessUnit | null {
  return units.find(u => u.parent_id === null) ?? null
}

export function unitById(units: readonly BusinessUnit[], id: string | null | undefined): BusinessUnit | null {
  return id ? units.find(u => u.id === id) ?? null : null
}

/** Whether `unitId` is `ancestorId` or below it. */
export function isUnder(units: readonly BusinessUnit[], unitId: string | null | undefined, ancestorId: string | null | undefined): boolean {
  const u = unitById(units, unitId)
  return !!u && !!ancestorId && u.path.includes(ancestorId)
}

/** The unit and every unit below it. */
export function subtreeIds(units: readonly BusinessUnit[], unitId: string | null | undefined): string[] {
  return unitId ? units.filter(u => u.path.includes(unitId)).map(u => u.id) : []
}

/** "SmartBuild › South › Karnataka". */
export function pathLabel(units: readonly BusinessUnit[], unitId: string | null | undefined): string {
  const u = unitById(units, unitId)
  if (!u) return ''
  return u.path.map(id => unitById(units, id)?.name ?? id).join(' › ')
}

export function childrenOf(units: readonly BusinessUnit[], unitId: string): BusinessUnit[] {
  return units.filter(u => u.parent_id === unitId)
}

/** Why moving `unitId` under `parentId` cannot happen, or null. Mirrors enterprise_unit_tree. */
export function moveProblem(units: readonly BusinessUnit[], unitId: string, parentId: string | null): string | null {
  const u = unitById(units, unitId)
  if (!u) return 'There is no such unit.'
  if (u.parent_id === null) return parentId === null ? null : 'The account’s top unit stays at the top.'
  if (parentId === null) return 'An account has one top unit. Choose where this one sits.'
  const p = unitById(units, parentId)
  if (!p) return 'There is no such parent unit.'
  if (p.account_id !== u.account_id) return 'A unit’s parent must be in the same account.'
  if (p.path.includes(u.id)) return `${u.name} cannot move under one of its own units — that would make a loop.`
  const height = Math.max(0, ...units.filter(d => d.path.includes(u.id)).map(d => d.depth - u.depth))
  if (p.depth + 1 + height > MAX_DEPTH) {
    return height ? `Moving ${u.name} there would put the units below it past the fourth level.`
      : `${u.name} would be a fifth level. An account has at most four.`
  }
  return null
}

/** Why a new unit cannot go under `parentId` with this name, or null. */
export function addProblem(units: readonly BusinessUnit[], parentId: string, name: string, exceptId?: string): string | null {
  const n = name.trim()
  if (n.length < 1 || n.length > 80) return 'A unit needs a name of 1 to 80 characters.'
  const p = unitById(units, parentId)
  if (!p) return 'There is no such unit to put it under.'
  if (!exceptId && p.depth + 1 > MAX_DEPTH) return `${p.name} is at the fourth level, so nothing can go below it.`
  if (units.some(u => u.parent_id === parentId && u.id !== exceptId && u.name.trim().toLowerCase() === n.toLowerCase())) {
    return `There is already a unit called ${n} there. Choose another name.`
  }
  return null
}

/* -------------------------------------------------------- who sits where -- */

/** The unit a cost centre's rows belong to: its own, the root with none. */
export function unitOfCentre(
  centres: readonly Pick<CostCentre, 'id' | 'unit_id'>[], units: readonly BusinessUnit[], centreId: string | null,
): string | null {
  if (!centreId) return rootOf(units)?.id ?? null
  return centres.find(c => c.id === centreId)?.unit_id ?? null
}

/** The cost centres inside a unit's subtree. */
export function centresInScope<T extends Pick<CostCentre, 'unit_id'>>(centres: readonly T[], units: readonly BusinessUnit[], unitId: string | null | undefined): T[] {
  const ids = new Set(subtreeIds(units, unitId))
  return centres.filter(c => !!c.unit_id && ids.has(c.unit_id))
}

/** A unit's budget for the quarter: the caps of the cost centres in its subtree. Shown, never stored. */
export function unitBudget(
  centres: readonly Pick<CostCentre, 'unit_id' | 'cap_quarter' | 'spent_quarter'>[], units: readonly BusinessUnit[], unitId: string,
): { cap: number; spent: number; count: number } {
  const mine = centresInScope(centres, units, unitId)
  return {
    cap: Math.round(mine.reduce((s, c) => s + Number(c.cap_quarter), 0) * 100) / 100,
    spent: Math.round(mine.reduce((s, c) => s + Number(c.spent_quarter), 0) * 100) / 100,
    count: mine.length,
  }
}

/** Whether a member sits at the root. No unit (before the migration) reads as the root. */
export function atRoot(me: Pick<Member, 'unit_id'> | null, units: readonly BusinessUnit[] | null): boolean {
  if (!units || !me?.unit_id) return true
  return unitById(units, me.unit_id)?.parent_id === null
}

/* --------------------------------------------------------- the rules -- */

/**
 * The rules that apply in a unit, from the account down its path: the lowest
 * threshold, security sign-off on if anything says on, self-approval off if
 * any unit says off, off-contract buying the strictest. Each names who set
 * it. Mirrors `unit_rules_for`.
 */
export function effectiveRules(
  unitId: string, units: readonly BusinessUnit[], rules: readonly UnitRules[],
  policy: Pick<Policy, 'threshold' | 'security_signoff' | 'self_approve'> | null,
  offContract: OffContractRule = 'allow',
): EffectiveRules {
  const eff: EffectiveRules = {
    unit_id: unitId,
    threshold: policy ? Number(policy.threshold) : null, threshold_set_by: 'account',
    security_signoff: !!policy?.security_signoff, security_set_by: 'account',
    self_approve: !!policy?.self_approve, self_approve_set_by: 'account',
    off_contract: offContract, off_contract_set_by: 'account',
  }
  const u = unitById(units, unitId)
  for (const step of u?.path ?? []) {
    const r = rules.find(x => x.unit_id === step)
    if (!r) continue
    if (r.threshold !== null && r.threshold !== undefined && (eff.threshold === null || Number(r.threshold) < eff.threshold)) {
      eff.threshold = Number(r.threshold); eff.threshold_set_by = step
    }
    if (r.security_signoff === true && !eff.security_signoff) { eff.security_signoff = true; eff.security_set_by = step }
    if (r.self_approve === false && eff.self_approve) { eff.self_approve = false; eff.self_approve_set_by = step }
    if (r.off_contract && RANK.indexOf(r.off_contract) > RANK.indexOf(eff.off_contract)) {
      eff.off_contract = r.off_contract; eff.off_contract_set_by = step
    }
  }
  return eff
}

/** The account policy with a unit's effective values in it, for needFor and canDecide. */
export function effectivePolicy(policy: Policy, eff: EffectiveRules): Policy {
  return {
    ...policy,
    threshold: eff.threshold ?? policy.threshold,
    security_signoff: eff.security_signoff,
    self_approve: eff.self_approve,
  }
}

/** The least a requisition needs, as `need_minimum` decides it: two decimals, at or above is finance. */
export function minimumNeed(amount: number, vertical: string, threshold: number | null, security: boolean): Need {
  const r2 = (n: number) => Math.round(n * 100) / 100
  const finance = threshold !== null && r2(amount) >= r2(threshold)
  const it = vertical === 'security' && security
  return finance && it ? 'both' : finance ? 'finance' : it ? 'it' : 'none'
}

export function needCovers(need: Need, min: Need): boolean {
  if (min === 'none') return true
  if (min === 'finance') return need === 'finance' || need === 'both'
  if (min === 'it') return need === 'it' || need === 'both'
  return need === 'both'
}

/** The unit name behind a "set by", or null for the account. */
export function setByName(units: readonly BusinessUnit[], by: SetBy): string | null {
  return by === 'account' ? null : unitById(units, by)?.name ?? null
}

/**
 * What the panel and raiseRequisition judge a requisition by: the account's
 * policy and buying rule, tightened by the units above the chosen cost
 * centre. Without units (before the migration) it is the account's, exactly.
 */
export function unitPolicyFor(
  policy: Policy, offContract: OffContractRule, units: readonly BusinessUnit[] | null | undefined,
  rules: readonly UnitRules[] | null | undefined, centres: readonly Pick<CostCentre, 'id' | 'unit_id'>[], centreId: string | null,
): { policy: Policy; rule: OffContractRule; unit: BusinessUnit | null; setFor: { threshold?: string; security?: string } } {
  if (!units || units.length === 0) return { policy, rule: offContract, unit: null, setFor: {} }
  const unitId = unitOfCentre(centres, units, centreId)
  if (!unitId) return { policy, rule: offContract, unit: null, setFor: {} }
  const eff = effectiveRules(unitId, units, rules ?? [], policy, offContract)
  const t = setByName(units, eff.threshold_set_by)
  const s = setByName(units, eff.security_set_by)
  return {
    policy: effectivePolicy(policy, eff), rule: eff.off_contract, unit: unitById(units, unitId),
    setFor: { ...(t ? { threshold: t } : {}), ...(s ? { security: s } : {}) },
  }
}

/** "as account", or a short list of what a unit's own row tightens. */
export function rulesSummary(
  r: UnitRules | undefined, fmt: (n: number) => string,
): string {
  if (!r) return 'as account'
  const parts = [
    r.threshold !== null && r.threshold !== undefined ? `threshold ${fmt(Number(r.threshold))}` : null,
    r.security_signoff ? 'IT sign-off on security' : null,
    r.self_approve === false ? 'no self-approval' : null,
    r.off_contract && r.off_contract !== 'allow' ? `off price book: ${r.off_contract}` : null,
  ].filter(Boolean)
  return parts.length ? parts.join(' · ') : 'as account'
}

/**
 * The tighter-only rule for the editor: why a value is looser than what the
 * unit inherits, or null. `inherited` is the parent's effective rules (the
 * account's for the root).
 */
export function tighterProblem(
  field: 'threshold' | 'off_contract' | 'self_approve' | 'security_signoff',
  value: number | string | boolean | null, inherited: EffectiveRules, fmt: (n: number) => string,
): string | null {
  if (value === null || value === '') return null
  if (field === 'threshold') {
    const n = Number(value)
    if (!Number.isFinite(n) || n < 0) return 'A threshold is a figure of zero or more.'
    if (inherited.threshold !== null && n > inherited.threshold) {
      return `${fmt(n)} is above the ${fmt(inherited.threshold)} this unit already inherits. A unit can only lower the threshold.`
    }
    return null
  }
  if (field === 'off_contract') {
    if (RANK.indexOf(value as OffContractRule) < RANK.indexOf(inherited.off_contract)) {
      return `This unit already inherits “${inherited.off_contract}”. A unit can only make off-contract buying stricter.`
    }
    return null
  }
  if (field === 'self_approve' && value === true) {
    return 'A unit can only turn self-approval off. Turning it on is the account’s decision.'
  }
  if (field === 'security_signoff' && value === false && inherited.security_signoff) {
    return 'Security sign-off is already on above this unit. A unit can only turn it on.'
  }
  return null
}

/** Units whose own row tightens the approval policy, and those that tighten off-contract buying. */
export function tighteningUnits(
  rules: readonly UnitRules[], policy: Pick<Policy, 'threshold' | 'security_signoff' | 'self_approve'> | null, offContract: OffContractRule,
): { approval: number; offContract: number } {
  let approval = 0
  let off = 0
  for (const r of rules) {
    if ((r.threshold !== null && policy && Number(r.threshold) < Number(policy.threshold))
        || (r.security_signoff === true && !policy?.security_signoff)
        || (r.self_approve === false && !!policy?.self_approve)) approval++
    if (r.off_contract && RANK.indexOf(r.off_contract) > RANK.indexOf(offContract)) off++
  }
  return { approval, offContract: off }
}

/**
 * What a change to a unit's rules does, counted against the pending
 * requisitions in its subtree. Their stored need is not changed; this says
 * what they would have needed.
 */
export function unitRulesImpact(
  before: EffectiveRules, after: EffectiveRules, pending: readonly Pick<Requisition, 'amount' | 'vertical' | 'raised_by' | 'need'>[],
  unitName: string, judge: (r: Pick<Requisition, 'amount'>) => number | null = r => Number(r.amount),
): string[] {
  const out: string[] = []
  const judged = pending.map(r => ({ r, amount: judge(r) })).filter((x): x is { r: typeof x.r; amount: number } => x.amount !== null)
  if (after.threshold !== before.threshold) {
    const was = judged.filter(x => before.threshold !== null && x.amount >= before.threshold).length
    const now = judged.filter(x => after.threshold !== null && x.amount >= after.threshold).length
    out.push(`${now} of the ${judged.length} pending requisitions in ${unitName} and below would need finance approval, against ${was} today.`)
  }
  if (after.security_signoff && !before.security_signoff) {
    const n = judged.filter(x => x.r.vertical === 'security').length
    out.push(`${n} pending security purchase${n === 1 ? '' : 's'} would need IT sign-off.`)
  }
  if (!after.self_approve && before.self_approve) {
    out.push('Nobody in this unit could sign a requisition they raised themselves.')
  }
  if (RANK.indexOf(after.off_contract) > RANK.indexOf(before.off_contract)) {
    out.push(after.off_contract === 'approval'
      ? 'Anything bought off the price book here would go to a finance approver.'
      : 'Anything bought off the price book here would need a reason on the line.')
  }
  if (out.length) out.push('Requisitions already raised keep what they needed on the day.')
  return out
}

/* ------------------------------------------------------- who may decide -- */

/**
 * The spec 31 refusal, before the rest of canDecide: an approver decides
 * only within their own unit and below. Null when it is in scope (or there
 * are no units).
 */
export function decideScopeProblem(
  req: Pick<Requisition, 'id' | 'cost_centre'>, me: Pick<Member, 'unit_id'>, units: readonly BusinessUnit[] | null | undefined,
  centres: readonly Pick<CostCentre, 'id' | 'unit_id'>[],
): string | null {
  if (!units || units.length === 0 || !me.unit_id) return null
  const unit = unitOfCentre(centres, units, req.cost_centre)
  if (unit && isUnder(units, unit, me.unit_id)) return null
  const mine = unitById(units, me.unit_id)?.name ?? 'your unit'
  const theirs = unitById(units, unit)?.name ?? 'a cost centre outside your units'
  return `${req.id} is for ${theirs}, which is outside ${mine} — your approvals cover ${mine} and the units below it.`
}

/** The raising refusal: the cost centre must be in the raiser's subtree, the root without one. */
export function raiseScopeProblem(
  centreId: string | null, me: Pick<Member, 'unit_id'>, units: readonly BusinessUnit[] | null | undefined,
  centres: readonly Pick<CostCentre, 'id' | 'unit_id' | 'name'>[],
): string | null {
  if (!units || units.length === 0 || !me.unit_id) return null
  const unit = unitOfCentre(centres, units, centreId)
  if (unit && isUnder(units, unit, me.unit_id)) return null
  const mine = unitById(units, me.unit_id)?.name ?? 'your unit'
  if (!centreId) return `A requisition with no cost centre belongs to the whole account, and you raise for ${mine} and the units below it. Choose one of your cost centres.`
  const cc = centres.find(c => c.id === centreId)?.name ?? centreId
  return `${cc} is outside ${mine} — you raise for ${mine} and the units below it.`
}

/** canDecide's verdict, with the unit's scope checked first and its self-approval used. */
export function scopedCheck(problem: string | null, inner: () => Check): Check {
  return problem ? { ok: false, reason: problem } : inner()
}

/* --------------------------------------------------- moving somebody -- */

interface Scoped { cost_centre: string | null }

/**
 * What a person stops seeing when moved: the requisitions and orders that
 * are in their current subtree, not in the new one, and not their own.
 */
export function narrowing(
  person: Pick<Member, 'id' | 'unit_id'>, toUnit: string, units: readonly BusinessUnit[],
  centres: readonly Pick<CostCentre, 'id' | 'unit_id'>[],
  reqs: readonly (Scoped & { raised_by: string })[], orders: readonly (Scoped & { ordered_by: string | null })[],
): { requisitions: number; orders: number } {
  const unitOf = (cc: string | null) => unitOfCentre(centres, units, cc)
  const sees = (home: string | null | undefined, cc: string | null) => isUnder(units, unitOf(cc), home)
  const lost = (r: Scoped, own: boolean) => !own && sees(person.unit_id, r.cost_centre) && !sees(toUnit, r.cost_centre)
  return {
    requisitions: reqs.filter(r => lost(r, r.raised_by === person.id)).length,
    orders: orders.filter(o => lost(o, o.ordered_by === person.id)).length,
  }
}

/* --------------------------------------------------------- operator -- */

/**
 * Units below the root whose subtree holds a cost centre that no active
 * approver below the root can decide (an approver decides their home unit
 * and the units under it): only the root's approvers decide those.
 */
export function unitsWithoutApprover(
  units: readonly BusinessUnit[], centres: readonly Pick<CostCentre, 'unit_id'>[],
  people: readonly Pick<Member, 'unit_id' | 'status' | 'approves_finance' | 'approves_it'>[],
): BusinessUnit[] {
  const approvers = people.filter(p => p.status === 'active' && (p.approves_finance || p.approves_it) && !!p.unit_id)
  const onlyRoot = (unitId: string | null | undefined) => {
    const u = unitById(units, unitId)
    return !!u && !approvers.some(p => u.path.slice(1).includes(p.unit_id as string))
  }
  return treeOrder(units).filter(u => u.parent_id !== null
    && centresInScope(centres, units, u.id).some(c => onlyRoot(c.unit_id)))
}

/* --------------------------------------------------------- the log -- */

export interface UnitLogLike { unit_id: string | null; actor: string | null; action: string; detail: Record<string, unknown>; at: string }

/** The unit log as audit lines: who did what to which unit. Names come from the people list (spec 25 masking applies there). */
export function unitLogEntries(
  log: readonly UnitLogLike[], people: readonly Pick<Member, 'id' | 'name'>[], units: readonly BusinessUnit[],
): { when: string; who: string; action: string; detail: string; severity: 'high' | 'normal' | 'info' }[] {
  const who = (id: string | null) => (id ? people.find(p => p.id === id)?.name ?? id : 'The marketplace')
  const unit = (id: unknown) => (typeof id === 'string' ? unitById(units, id)?.name ?? id : '—')
  return log.map(l => {
    const d = l.detail ?? {}
    const at = l.at.slice(0, 10)
    switch (l.action) {
      case 'created': return { when: at, who: who(l.actor), action: 'Added a unit', detail: `${String(d.name ?? '')} under ${unit(d.parent)}`, severity: 'normal' as const }
      case 'renamed': return { when: at, who: who(l.actor), action: 'Renamed a unit', detail: `${String(d.from ?? '')} → ${String(d.to ?? '')}`, severity: 'info' as const }
      case 'moved': return { when: at, who: who(l.actor), action: 'Moved a unit', detail: `${unit(l.unit_id)}: from ${unit(d.from)} to ${unit(d.to)}`, severity: 'high' as const }
      case 'deleted': return { when: at, who: who(l.actor), action: 'Deleted a unit', detail: String(d.name ?? l.unit_id ?? ''), severity: 'normal' as const }
      case 'rules': return { when: at, who: who(l.actor), action: 'Changed a unit’s approval rules', detail: unit(l.unit_id), severity: 'high' as const }
      case 'cost_centre': return { when: at, who: who(l.actor), action: 'Moved a cost centre', detail: `${String(d.cost_centre ?? '')}: from ${unit(d.from)} to ${unit(d.to)}`, severity: 'high' as const }
      default: return {
        when: at, who: who(l.actor), action: 'Moved a person to another unit',
        detail: `${who(typeof d.user === 'string' ? d.user : null)}: from ${unit(d.from)} to ${unit(d.to)}${d.cost_centre_cleared ? ` · default cost centre ${String(d.cost_centre_cleared)} cleared` : ''}`,
        severity: 'high' as const,
      }
    }
  })
}
