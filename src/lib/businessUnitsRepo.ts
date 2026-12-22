/* The only module that reads or writes business units (spec 31). The tree,
   its rules and its log are read straight from their tables (RLS gives an
   account its own); every write is one of the five calls in
   20261218100000_business_units.sql, which check the caller's account, role
   and scope again and refuse in a sentence. Before that migration the tables
   are missing, and every read here answers "no units", so the screens behave
   as they did. */
import { supabase } from './supabase'
import { piiSource } from './piiRepo'
import { buildTree } from './businessUnits'
import type { BusinessUnit, UnitRow, UnitRules } from './businessUnits'
import type { CostCentre, Member, Policy } from './enterprise'
import type { OffContractRule } from './accountPrices'

export type Done = { ok: true; note?: string; value?: unknown } | { ok: false; reason: string }

const num = (v: unknown): number | null => (v === null || v === undefined || v === '' ? null : Number(v))

function rulesRow(r: Record<string, unknown>): UnitRules {
  return {
    unit_id: String(r.unit_id), account_id: String(r.account_id),
    threshold: num(r.threshold),
    security_signoff: (r.security_signoff ?? null) as boolean | null,
    self_approve: (r.self_approve ?? null) as boolean | null,
    off_contract: (r.off_contract ?? null) as OffContractRule | null,
    note: (r.note ?? null) as string | null,
    updated_by: (r.updated_by ?? null) as string | null,
    updated_on: (r.updated_on ?? null) as string | null,
  }
}

/** The account's units and their rules; `units` null when the tables are not there. */
export async function loadUnits(accountId?: string): Promise<{ units: BusinessUnit[] | null; rules: UnitRules[] }> {
  try {
    let uq = supabase.from('enterprise_units').select('*')
    let rq = supabase.from('enterprise_unit_rules').select('*')
    if (accountId) { uq = uq.eq('account_id', accountId); rq = rq.eq('account_id', accountId) }
    const [u, r] = await Promise.all([uq.order('depth').order('sort_order'), rq])
    if (u.error || !u.data) return { units: null, rules: [] }
    const rows = u.data as unknown as UnitRow[]
    if (rows.length === 0) return { units: null, rules: [] }
    return {
      units: buildTree(rows).units,
      rules: r.error ? [] : ((r.data ?? []) as Record<string, unknown>[]).map(rulesRow),
    }
  } catch {
    return { units: null, rules: [] }
  }
}

/** The account's orders, cost centre and orderer only, for "what would they stop seeing". */
export async function loadOrderScopes(accountId: string): Promise<{ cost_centre: string | null; ordered_by: string | null }[]> {
  try {
    const { data, error } = await supabase.from('orders').select('cost_centre,ordered_by').eq('account_id', accountId)
    if (error) return []
    return (data ?? []) as { cost_centre: string | null; ordered_by: string | null }[]
  } catch {
    return []
  }
}

export interface UnitLogEntry { id: number; unit_id: string | null; actor: string | null; action: string; detail: Record<string, unknown>; at: string }

/** The unit log, newest first; empty when it is not there. */
export async function loadUnitLog(): Promise<UnitLogEntry[]> {
  try {
    const { data, error } = await supabase.from('enterprise_unit_log').select('*').order('at', { ascending: false }).limit(200)
    if (error) return []
    return (data ?? []) as UnitLogEntry[]
  } catch {
    return []
  }
}

/** Everything the operator's Units drawer shows for one account, read only. */
export interface OperatorUnitsBook {
  units: BusinessUnit[] | null
  rules: UnitRules[]
  centres: CostCentre[]
  people: Member[]
  policy: Policy | null
  offContract: OffContractRule
  loadError?: string
}

export async function loadOperatorUnits(accountId: string): Promise<OperatorUnitsBook> {
  const { units, rules } = await loadUnits(accountId)
  if (!units) return { units: null, rules: [], centres: [], people: [], policy: null, offContract: 'allow' }
  try {
    const usersSrc = await piiSource('enterprise_users')
    const [c, p, pol, b] = await Promise.all([
      supabase.from('enterprise_cost_centres').select('*').eq('account_id', accountId).order('sort_order'),
      supabase.from(usersSrc).select('*').eq('account_id', accountId).order('sort_order'),
      supabase.from('enterprise_approval_policy').select('*').eq('account_id', accountId).maybeSingle(),
      supabase.from('enterprise_buying_rules').select('off_contract').eq('account_id', accountId).maybeSingle(),
    ])
    const errors = [c.error, p.error, pol.error].filter(Boolean).map(e => e!.message)
    return {
      units, rules,
      centres: ((c.data ?? []) as CostCentre[]).map(x => ({ ...x, cap_quarter: Number(x.cap_quarter), spent_quarter: Number(x.spent_quarter) })),
      people: (p.data ?? []) as Member[],
      policy: pol.data ? { ...(pol.data as Policy), threshold: Number((pol.data as Policy).threshold) } : null,
      offContract: ((b.data as { off_contract?: OffContractRule } | null)?.off_contract ?? 'allow'),
      ...(errors.length ? { loadError: `Some of this did not load (${errors.join('; ')}).` } : {}),
    }
  } catch (e) {
    return { units, rules, centres: [], people: [], policy: null, offContract: 'allow', loadError: e instanceof Error ? e.message : 'The units did not load.' }
  }
}

/* ------------------------------------------------------------ writes -- */

function friendly(message: string): string {
  return message.replace(/^.*?\bERROR:\s*/i, '').trim()
}

async function call(fn: string, args: Record<string, unknown>, note: (d: Record<string, unknown>) => string): Promise<Done> {
  try {
    const { data, error } = await supabase.rpc(fn, args)
    if (error) return { ok: false, reason: friendly(error.message) }
    const d = (data ?? {}) as Record<string, unknown>
    return { ok: true, note: note(d), value: d }
  } catch (e) {
    return { ok: false, reason: e instanceof Error ? e.message : 'That did not save.' }
  }
}

export function saveBusinessUnit(id: string | null, parent: string | null, name: string, code: string | null = null): Promise<Done> {
  return call('save_business_unit', { p_id: id, p_parent: parent, p_name: name.trim(), p_code: code },
    () => (id ? `${name.trim()} saved.` : `${name.trim()} added.`))
}

export function deleteBusinessUnit(unit: Pick<BusinessUnit, 'id' | 'name'>): Promise<Done> {
  return call('delete_business_unit', { p_id: unit.id }, () => `${unit.name} deleted.`)
}

export function moveCostCentreToUnit(centre: Pick<CostCentre, 'id' | 'name'>, unit: Pick<BusinessUnit, 'id' | 'name'>): Promise<Done> {
  return call('move_cost_centre_to_unit', { p_cost_centre: centre.id, p_unit: unit.id },
    () => `${centre.name} is in ${unit.name} now. Its requisitions, orders and budget moved with it.`)
}

export function setUserUnit(person: Pick<Member, 'id' | 'name'>, unit: Pick<BusinessUnit, 'id' | 'name'>): Promise<Done> {
  return call('set_user_unit', { p_user: person.id, p_unit: unit.id }, d =>
    `${person.name} is in ${unit.name} now.${d.cost_centre_cleared ? ` Their default cost centre ${String(d.cost_centre_cleared)} is outside it, so it was cleared.` : ''}`)
}

export interface RulesDraft {
  threshold: number | null
  security_signoff: boolean | null
  self_approve: boolean | null
  off_contract: OffContractRule | null
  note: string | null
}

export function saveUnitRules(unit: Pick<BusinessUnit, 'id' | 'name'>, draft: RulesDraft): Promise<Done> {
  return call('save_unit_rules', { p_unit: unit.id, p_rules: draft }, () => `Rules for ${unit.name} saved. They apply to requisitions raised from now on.`)
}

/** Whether business units are set up on this database (the migration applied). */
export async function unitsAvailable(): Promise<boolean> {
  try {
    const { error } = await supabase.from('enterprise_units').select('id').limit(1)
    return !error
  } catch {
    return false
  }
}
