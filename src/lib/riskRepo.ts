/**
 * The only module that reads and writes the risk screens' data: held orders,
 * the scores behind them, the rules and bands, and the account scores
 * (migration 20261113600000).
 *
 * The tables are readable by the operator only and have no write policies; every
 * write is a function call. Before the migration is applied every call fails
 * with "does not exist" (or PostgREST's "could not find ... in the schema cache"),
 * and `missing` says so, so a caller can carry on exactly as before. What a score
 * means lives in risk.ts. A buyer never reads order_risk: `heldRefs` reads only
 * the status of the buyer's own orders.
 */
import { supabase } from './supabase'
import { piiSource } from './piiRepo'
import { isMissing } from './basketRepo'
import type { Kept } from './basketRepo'
import { DEFAULT_ACCOUNT_BANDS, DEFAULT_ORDER_BANDS } from './risk'
import type { AccountBand, Bands, Comparator, OrderBand, RiskReason, RiskSignal, RuleDraft, RuleValue, SignalType } from './risk'

export type { Kept }

const fail = <T>(error: unknown): Kept<T> => {
  if (error && typeof error === 'object' && 'message' in (error as object)) {
    const e = error as { message?: string; code?: string }
    return { ok: false, missing: isMissing(e), error: e.message ?? 'The request failed.' }
  }
  return { ok: false, missing: false, error: error instanceof Error ? error.message : 'The request failed.' }
}

export interface HeldRow {
  order_ref: string
  buyer: string
  total: number
  currency: string
  score: number
  band: OrderBand
  reasons: RiskReason[]
  scored_at: string
}
export interface FlaggedRow extends HeldRow {
  status: string
  decision: string | null
  decided_by: string | null
  decided_at: string | null
  note: string | null
}
/** An order whose scoring failed when it was paid for (20261128100000): placed unscored, with the error. */
export interface UnscoredRow {
  order_ref: string
  buyer: string
  total: number
  currency: string
  status: string
  fault: string
  at: string
}
export interface AccountRiskRow {
  kind: 'shopper' | 'business'
  id: string
  name: string
  score: number
  band: AccountBand
  reasons: RiskReason[]
  scored_at: string
}
export interface RuleRow {
  id: string
  applies: 'order' | 'account'
  label: string
  points: number
  enabled: boolean
  threshold: number | null
  unit: string | null
  sort_order: number
  /* Spec 22 (20261205100000). Absent before it: every rule is built in and live. */
  kind?: 'built_in' | 'custom'
  signal?: string | null
  comparator?: Comparator | null
  value?: RuleValue
  per_each?: boolean
  retired_at?: string | null
  retired_by?: string | null
}
export interface RuleChange {
  id: number; rule_id: string; field: string; was: string | null; now: string | null; by_name: string; at: string
  /** Why a rule was retired (20261205100000). */
  note?: string | null
}
export interface RiskBook {
  held: HeldRow[]
  flagged: FlaggedRow[]
  /** Empty before 20261128100000, which adds the trace. */
  unscored: UnscoredRow[]
  accounts: AccountRiskRow[]
  rules: RuleRow[]
  bands: { order: Bands; account: Bands }
  changes: RuleChange[]
  /** The signals a custom rule is built from; empty before 20261205100000. */
  signals?: RiskSignal[]
  /** Rules can be added, edited, retired and restored: 20261205100000 is applied. */
  editor?: boolean
}

type Rec = Record<string, unknown>

const reasonsOf = (v: unknown): RiskReason[] =>
  Array.isArray(v)
    ? (v as Rec[]).map(r => ({ rule: String(r.rule ?? ''), label: String(r.label ?? ''), points: Number(r.points ?? 0) }))
    : []

const numOrNull = (v: unknown): number | null =>
  (v === null || v === undefined || !Number.isFinite(Number(v)) ? null : Number(v))

const toRow = (s: Rec, o: Rec): FlaggedRow => ({
  order_ref: String(o.order_ref),
  buyer: String(o.buyer_name ?? 'Unknown buyer'),
  total: Number(o.total ?? 0),
  currency: String(o.currency ?? ''),
  score: Number(s.score),
  band: s.band as OrderBand,
  reasons: reasonsOf(s.reasons),
  scored_at: String(s.scored_at),
  status: String(o.status ?? ''),
  decision: s.decision === null || s.decision === undefined ? null : String(s.decision),
  decided_by: s.decided_by === null || s.decided_by === undefined ? null : String(s.decided_by),
  decided_at: s.decided_at === null || s.decided_at === undefined ? null : String(s.decided_at),
  note: s.note === null || s.note === undefined ? null : String(s.note),
})

const ORDER_COLS = 'id, order_ref, buyer_name, total, currency, status'
const RULE_COLS = 'id, applies, label, points, enabled, threshold, unit, sort_order'
const RULE_COLS_22 = `${RULE_COLS}, kind, signal, comparator, value, per_each, retired_at, retired_by`
const CHANGE_COLS = 'id, rule_id, field, was, now, by_name, at'
const SIGNAL_COLS = 'id, applies, type, counts, label, meaning, hint, sort_order, available'

type Read = { data: unknown; error: { message?: string; code?: string } | null }

/** A read with spec 22's columns, or, before 20261205100000 (a missing
    column or table), the same read with the columns that were there. */
async function readEither(run: (cols: string) => PromiseLike<Read>, cols: string, before: string): Promise<Read & { later: boolean }> {
  const full = await run(cols)
  if (!full.error) return { ...full, later: true }
  if (!isMissing(full.error)) return { ...full, later: false }
  return { ...(await run(before)), later: false }
}

const ruleOf = (r: Rec): RuleRow => {
  const row: RuleRow = {
    id: String(r.id), applies: r.applies === 'account' ? 'account' : 'order', label: String(r.label ?? r.id),
    points: Number(r.points), enabled: r.enabled === true, threshold: numOrNull(r.threshold),
    unit: r.unit === null || r.unit === undefined ? null : String(r.unit), sort_order: Number(r.sort_order ?? 0),
  }
  if (r.kind === undefined) return row
  const v = r.value
  return {
    ...row,
    kind: r.kind === 'custom' ? 'custom' : 'built_in',
    signal: r.signal === null || r.signal === undefined ? null : String(r.signal),
    comparator: r.comparator === null || r.comparator === undefined ? null : String(r.comparator) as Comparator,
    value: Array.isArray(v) ? v.map(String) : v === null || v === undefined ? null : Number(v),
    per_each: r.per_each === true,
    retired_at: r.retired_at === null || r.retired_at === undefined ? null : String(r.retired_at),
    retired_by: r.retired_by === null || r.retired_by === undefined ? null : String(r.retired_by),
  }
}

const signalOf = (s: Rec): RiskSignal => ({
  id: String(s.id), applies: s.applies === 'account' ? 'account' : 'order',
  type: (['number', 'boolean', 'text'].includes(String(s.type)) ? String(s.type) : 'number') as SignalType,
  counts: s.counts === true, label: String(s.label ?? s.id), meaning: String(s.meaning ?? ''),
  hint: s.hint === null || s.hint === undefined ? null : String(s.hint), sort_order: Number(s.sort_order ?? 0),
  available: s.available !== false,
})

const changeOf = (c: Rec): RuleChange => ({
  id: Number(c.id), rule_id: String(c.rule_id), field: String(c.field),
  was: c.was === null || c.was === undefined ? null : String(c.was),
  now: c.now === null || c.now === undefined ? null : String(c.now),
  by_name: String(c.by_name), at: String(c.at),
  note: c.note === null || c.note === undefined ? null : String(c.note),
})
const SCORE_COLS = 'order_id, score, band, reasons, scored_at, decision, decided_by, decided_at, note'

/**
 * The Flagged list: orders scored for review in the 30 days to `since`, and
 * held orders decided in those 30 days. The window runs from the decision for
 * a decided order, not from when it was scored. Newest first by that date.
 */
export function flaggedFilter(since: string): string {
  const q = `"${since}"`
  return `and(band.eq.review,decision.is.null,scored_at.gte.${q}),and(decision.not.is.null,decided_at.gte.${q})`
}
const flaggedAt = (r: FlaggedRow) => r.decided_at ?? r.scored_at

/** Everything the Risk screen shows. Orders are joined to their scores here, with no foreign-key embed. */
export async function loadRiskBook(now: Date = new Date()): Promise<Kept<RiskBook>> {
  try {
    const since = new Date(now.getTime() - 30 * 86_400_000).toISOString()
    const [ordersSrc, profilesSrc] = await Promise.all([piiSource('orders'), piiSource('consumer_profile')])
    const [heldOrders, flaggedScores, accounts, rules, settings, changes, profiles, companies] = await Promise.all([
      supabase.from(ordersSrc).select(ORDER_COLS).eq('status', 'held'),
      supabase.from('order_risk').select(SCORE_COLS).or(flaggedFilter(since)),
      supabase.from('account_risk').select('kind, id, score, band, reasons, scored_at').order('score', { ascending: false }),
      readEither(cols => supabase.from('risk_rules').select(cols).order('sort_order'), RULE_COLS_22, RULE_COLS),
      supabase.from('risk_settings').select('kind, review_at, hold_at'),
      readEither(cols => supabase.from('risk_rule_changes').select(cols).order('at', { ascending: false }).limit(50),
        `${CHANGE_COLS}, note`, CHANGE_COLS),
      supabase.from(profilesSrc).select('user_id, name'),
      supabase.from('enterprise_accounts').select('id, company'),
    ])
    const first = [heldOrders.error, flaggedScores.error, accounts.error, rules.error, settings.error, changes.error].find(Boolean)
    if (first) return fail(first)

    /* The signal catalogue (20261205100000). Without it, or without the new
       rule columns, the Rules tab tunes the built-in rules as before and
       offers no Add or Retire. */
    let signals: RiskSignal[] = []
    let editor = false
    if (rules.later) {
      const sg = await supabase.from('risk_signals').select(SIGNAL_COLS).order('sort_order')
      if (!sg.error) {
        signals = ((sg.data ?? []) as Rec[]).map(signalOf)
        editor = true
      }
    }

    const heldList = (heldOrders.data ?? []) as Rec[]
    const heldIds = heldList.map(o => String(o.id))
    const heldScores = heldIds.length
      ? await supabase.from('order_risk').select(SCORE_COLS).in('order_id', heldIds)
      : { data: [] as Rec[], error: null }
    if (heldScores.error) return fail(heldScores.error)
    const scoreOf = new Map(((heldScores.data ?? []) as Rec[]).map(s => [String(s.order_id), s]))
    const held = heldList
      .filter(o => scoreOf.has(String(o.id)))
      .map(o => toRow(scoreOf.get(String(o.id))!, o))
      .sort((a, b) => (a.scored_at < b.scored_at ? 1 : -1))

    const fs = (flaggedScores.data ?? []) as Rec[]
    const flaggedIds = fs.map(s => String(s.order_id))
    const flaggedOrders = flaggedIds.length
      ? await supabase.from(ordersSrc).select(ORDER_COLS).in('id', flaggedIds)
      : { data: [] as Rec[], error: null }
    if (flaggedOrders.error) return fail(flaggedOrders.error)
    const orderOf = new Map(((flaggedOrders.data ?? []) as Rec[]).map(o => [String(o.id), o]))
    const flagged = fs
      .filter(s => orderOf.has(String(s.order_id)) && orderOf.get(String(s.order_id))!.status !== 'held')
      .map(s => toRow(s, orderOf.get(String(s.order_id))!))
      .sort((a, b) => (flaggedAt(a) < flaggedAt(b) ? 1 : -1))

    /* Scoring faults (20261128100000). Before it the columns do not exist and
       the list is empty; the rest of the screen reads as before. */
    const unscored: UnscoredRow[] = []
    const faults = await supabase.from('order_risk').select('order_id, fault, scored_at')
      .eq('status', 'score_failed').gte('scored_at', since).order('scored_at', { ascending: false })
    if (!faults.error && (faults.data ?? []).length > 0) {
      const fr = (faults.data ?? []) as Rec[]
      const fo = await supabase.from(ordersSrc).select(ORDER_COLS).in('id', fr.map(f => String(f.order_id)))
      const byId = new Map(((fo.data ?? []) as Rec[]).map(o => [String(o.id), o]))
      for (const f of fr) {
        const o = byId.get(String(f.order_id))
        if (!o) continue
        unscored.push({
          order_ref: String(o.order_ref), buyer: String(o.buyer_name ?? 'Unknown buyer'),
          total: Number(o.total ?? 0), currency: String(o.currency ?? ''), status: String(o.status ?? ''),
          fault: String(f.fault ?? 'No reason was recorded.'), at: String(f.scored_at),
        })
      }
    }

    const shopperName = new Map(((profiles.data ?? []) as Rec[]).map(p => [String(p.user_id), String(p.name ?? '')]))
    const companyName = new Map(((companies.data ?? []) as Rec[]).map(c => [String(c.id), String(c.company ?? c.id)]))
    const accountRows: AccountRiskRow[] = ((accounts.data ?? []) as Rec[]).map(a => {
      const kind = a.kind === 'business' ? 'business' : 'shopper'
      const id = String(a.id)
      const name = (kind === 'business' ? companyName.get(id) : shopperName.get(id)) || (kind === 'business' ? id : 'Unknown shopper')
      return { kind, id, name, score: Number(a.score), band: a.band as AccountBand, reasons: reasonsOf(a.reasons), scored_at: String(a.scored_at) }
    })

    const bandFor = (kind: string, fallback: Bands): Bands => {
      const s = ((settings.data ?? []) as Rec[]).find(x => x.kind === kind)
      return s ? { review_at: Number(s.review_at), hold_at: Number(s.hold_at) } : fallback
    }

    return {
      ok: true,
      value: {
        held, flagged, unscored, accounts: accountRows,
        rules: ((rules.data ?? []) as Rec[]).map(ruleOf),
        bands: { order: bandFor('order', DEFAULT_ORDER_BANDS), account: bandFor('account', DEFAULT_ACCOUNT_BANDS) },
        changes: ((changes.data ?? []) as Rec[]).map(changeOf),
        signals, editor,
      },
    }
  } catch (e) {
    return fail(e)
  }
}

/** Release a held order, or cancel it and refund it. The note is required. */
export async function decideHeldOrder(ref: string, decision: 'release' | 'cancel', note: string): Promise<Kept<unknown>> {
  try {
    const { data, error } = await supabase.rpc('decide_held_order', { p_order_ref: ref, p_decision: decision, p_note: note })
    if (error) return fail(error)
    return { ok: true, value: data }
  } catch (e) {
    return fail(e)
  }
}

export async function updateRiskRule(
  id: string, edit: { points: number; enabled: boolean; threshold: number | null },
): Promise<Kept<unknown>> {
  try {
    const { data, error } = await supabase.rpc('update_risk_rule', {
      p_id: id, p_points: edit.points, p_enabled: edit.enabled, p_threshold: edit.threshold,
    })
    if (error) return fail(error)
    return { ok: true, value: data }
  } catch (e) {
    return fail(e)
  }
}

/** Add a custom rule (no id) or edit one (spec 22). Returns the rule's id. */
export async function saveRiskRule(draft: RuleDraft & { id?: string }): Promise<Kept<{ id: string; created: boolean }>> {
  try {
    const { data, error } = await supabase.rpc('save_risk_rule', { p: draft })
    if (error) return fail(error)
    const r = (data ?? {}) as Rec
    return { ok: true, value: { id: String(r.id ?? draft.id ?? ''), created: r.created === true } }
  } catch (e) {
    return fail(e)
  }
}

/** Retire a rule: switched off, never scored, kept for the history. */
export async function retireRiskRule(id: string, note: string | null): Promise<Kept<unknown>> {
  try {
    const { data, error } = await supabase.rpc('retire_risk_rule', { p_id: id, p_note: note })
    if (error) return fail(error)
    return { ok: true, value: data }
  } catch (e) {
    return fail(e)
  }
}

/** Bring a retired rule back, switched off. */
export async function restoreRiskRule(id: string): Promise<Kept<unknown>> {
  try {
    const { data, error } = await supabase.rpc('restore_risk_rule', { p_id: id })
    if (error) return fail(error)
    return { ok: true, value: data }
  } catch (e) {
    return fail(e)
  }
}

/** Every change to one rule, newest first. */
export async function ruleHistory(id: string): Promise<Kept<RuleChange[]>> {
  try {
    const r = await readEither(
      cols => supabase.from('risk_rule_changes').select(cols).eq('rule_id', id).order('at', { ascending: false }).limit(200),
      `${CHANGE_COLS}, note`, CHANGE_COLS)
    if (r.error) return fail(r.error)
    return { ok: true, value: ((r.data ?? []) as Rec[]).map(changeOf) }
  } catch (e) {
    return fail(e)
  }
}

export async function setRiskBands(kind: 'order' | 'account', bands: Bands): Promise<Kept<unknown>> {
  try {
    const { data, error } = await supabase.rpc('set_risk_bands', {
      p_kind: kind, p_review_at: bands.review_at, p_hold_at: bands.hold_at,
    })
    if (error) return fail(error)
    return { ok: true, value: data }
  } catch (e) {
    return fail(e)
  }
}

/** Score every account now. Returns what the nightly job's result holds. */
export async function rescoreAccounts(): Promise<Kept<{ scored: number; review: number; high: number; failed?: number }>> {
  try {
    const { data, error } = await supabase.rpc('refresh_account_risk')
    if (error) return fail(error)
    const r = (data ?? {}) as Rec
    /* `failed`: accounts that could not be scored and kept their last score
       (20261127100000); absent before it, read as 0. */
    return { ok: true, value: {
      scored: Number(r.scored ?? 0), review: Number(r.review ?? 0), high: Number(r.high ?? 0), failed: Number(r.failed ?? 0),
    } }
  } catch (e) {
    return fail(e)
  }
}

/** The risk score of each order given, by order id; empty when there is none or the tables are missing. */
export async function orderScores(orderIds: string[]): Promise<Map<string, { score: number; band: OrderBand }>> {
  const out = new Map<string, { score: number; band: OrderBand }>()
  if (orderIds.length === 0) return out
  try {
    const { data, error } = await supabase.from('order_risk').select('order_id, score, band').in('order_id', orderIds)
    if (error) return out
    /* A row with no band is a scoring fault (20261128100000), not a score. */
    for (const r of (data ?? []) as Rec[]) {
      if (r.band === null || r.band === undefined || r.score === null || r.score === undefined) continue
      out.set(String(r.order_id), { score: Number(r.score), band: r.band as OrderBand })
    }
  } catch { /* fail soft */ }
  return out
}

/** The band of each business account (by account id); empty when the tables are missing. */
export async function accountBands(kind: 'shopper' | 'business'): Promise<Map<string, { score: number; band: AccountBand }>> {
  const out = new Map<string, { score: number; band: AccountBand }>()
  try {
    const { data, error } = await supabase.from('account_risk').select('id, score, band').eq('kind', kind)
    if (error) return out
    for (const r of (data ?? []) as Rec[]) out.set(String(r.id), { score: Number(r.score), band: r.band as AccountBand })
  } catch { /* fail soft */ }
  return out
}

/** Which of the just-placed order references are being held. Never throws; [] when unknown. */
export async function heldRefs(refs: string[]): Promise<string[]> {
  if (refs.length === 0) return []
  try {
    const { data, error } = await supabase.from('orders').select('order_ref, status').in('order_ref', refs)
    if (error) return []
    return ((data ?? []) as Rec[]).filter(o => o.status === 'held').map(o => String(o.order_ref))
  } catch {
    return []
  }
}
