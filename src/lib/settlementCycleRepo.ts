/* Reading the contracted cycles, and firing a run.
 *
 * The run itself is `run_settlements` in the database and not here, for the
 * same reason `settle_payment_attempt` is: a run writes statements, attaches
 * lines to them and stamps a run record, and those three have to move together
 * or not at all. Three writes from a browser cannot promise that.
 */

import { supabase } from './supabase'
import { piiSource } from './piiRepo'
import type { Terms } from './settlementCycle'
import type { Rule, Certificate } from './withholding'

export interface DueRow {
  partner_id: string
  partner_name: string
  partner_status: string
  frequency: Terms['frequency']
  align: Terms['align']
  pay_within_days: number
  hold_days: number
  minimum_payout: number
  payout_currency: string
  contract_ref: string | null
  agreed_on: string
  period_start: string | null
  period_end: string | null
  closed_on: string | null
  due_on: string | null
  next_close: string | null
  statement_id: string | null
  statement_status: string | null
  state: 'not trading' | 'not started' | 'settled' | 'waiting'
}

export interface AccruingRow {
  partner_id: string
  partner_name: string
  frequency: Terms['frequency']
  period_start: string
  period_end: string
  closed_on: string
  due_on: string
  hold_days: number
  hold_reason: string | null
  minimum_payout: number
  payout_currency: string
  gross: number
  commission: number
  fees: number
  refunds: number
  net: number
  lines: number
  held_back: number
  /* What the last closed period could not pay, and the two facts the
     withholding rules are applied against. All three came onto the view
     together: without them the accrual card projected a payment nobody was
     going to make. */
  carried_in: number
  market: string
  tax_residence: string
  treaty_on_file: boolean
  /* The rolling reserve. It came onto the view for the same reason
     `carried_in` did: without it the card projected a payment nobody was going
     to make, wrong by the whole retention. */
  reserve_pct: number
  reserve_matured: number
  reserve_held: number
}

export interface Run {
  id: string
  ran_on: string
  kind: 'scheduled' | 'manual' | 'catch-up'
  ran_by: string
  status: 'complete' | 'partial' | 'failed'
  considered: number
  settled: number
  /* Named, not counted. "Three partners were skipped" is not something anybody
     can act on. */
  skipped: { partner_id: string; partner: string; reason: string; already?: boolean }[]
  started_at: string
  finished_at: string | null
  note: string | null
}

export interface CycleBook {
  terms: Terms[]
  due: DueRow[]
  accruing: AccruingRow[]
  runs: Run[]
  loadError?: string
}

/* PostgREST returns numeric as a string, so every figure that will be added,
   compared or formatted has to be a number before it leaves this module. The
   alternative is `"1200" + "50" === "120050"` somewhere on a screen. */
const num = <T>(row: T, keys: readonly string[]): T => {
  const out = { ...(row as object) } as Record<string, unknown>
  for (const k of keys) if (out[k] != null) out[k] = Number(out[k])
  return out as T
}

/* Every numeric column on the accruing view, in one place. It was written out
   twice and the second copy was the one that fell behind when `carried_in`
   arrived — a carry-in left as the string "250.00" adds to a net as "531.41250.00". */
const ACCRUAL_FIGURES = [
  'gross', 'commission', 'fees', 'refunds', 'net', 'lines',
  'held_back', 'carried_in', 'minimum_payout', 'hold_days',
  'reserve_pct', 'reserve_matured', 'reserve_held',
] as const

export async function loadCycleBook(): Promise<CycleBook> {
  const [t, d, a, r] = await Promise.all([
    supabase.from('partner_settlement_terms').select('*').order('partner_id'),
    supabase.from('settlement_due').select('*').order('partner_id'),
    supabase.from('settlement_accruing').select('*').order('partner_id'),
    supabase.from('settlement_run').select('*').order('ran_on', { ascending: false }).limit(50),
  ])
  const errors: string[] = []
  const grab = <T>(res: { data: unknown; error: { message: string } | null }, what: string): T[] => {
    if (res.error) errors.push(`${what}: ${res.error.message}`)
    return (res.data ?? []) as T[]
  }
  return {
    terms: grab<Terms>(t, 'the contracts').map(x => num(x, ['minimum_payout', 'hold_days', 'pay_within_days', 'closes_on_day'])),
    due: grab<DueRow>(d, 'what is due').map(x => num(x, ['minimum_payout', 'hold_days', 'pay_within_days'])),
    accruing: grab<AccruingRow>(a, 'what is accruing')
      .map(x => num(x, ACCRUAL_FIGURES)),
    runs: grab<Run>(r, 'the runs'),
    ...(errors.length ? { loadError: `Some of the settlement cycle did not load (${errors.join('; ')}).` } : {}),
  }
}

/** One partner's agreed cycle, for the seller's own console. */
export async function loadMyTerms(partnerId: string): Promise<Terms | null> {
  const { data } = await supabase.from('partner_settlement_terms')
    .select('*').eq('partner_id', partnerId).maybeSingle()
  return data ? num(data as Terms, ['minimum_payout', 'hold_days', 'pay_within_days', 'closes_on_day']) : null
}

export async function loadMyAccrual(partnerId: string): Promise<AccruingRow | null> {
  const { data } = await supabase.from('settlement_accruing')
    .select('*').eq('partner_id', partnerId).maybeSingle()
  return data
    ? num(data as AccruingRow, ACCRUAL_FIGURES)
    : null
}

export type Result = { ok: true; note: string } | { ok: false; reason: string }

export async function saveTerms(terms: Terms): Promise<Result> {
  const { error } = await supabase.from('partner_settlement_terms')
    .upsert({ ...terms, updated_at: new Date().toISOString() })
  if (error) {
    return { ok: false, reason: error.message.replace(/^.*?\bERROR:\s*/i, '').replace(/^P0001:\s*/, '').trim() }
  }
  return { ok: true, note: `Settlement cycle saved for ${terms.partner_id}.` }
}

/**
 * Fire a run.
 *
 * `kind` is what it is, not how it was started: a scheduled run fired by hand
 * because the scheduler was down is still a scheduled run, and a catch-up for
 * one missed partner is a catch-up whoever pressed it.
 */
export async function runSettlements(
  { asOf, actor, kind = 'manual', only }: {
    asOf?: string; actor: string; kind?: Run['kind']; only?: string | null
  },
): Promise<Result & { run?: { run_id: string; considered: number; settled: number; skipped: Run['skipped'] } }> {
  const { data, error } = await supabase.rpc('run_settlements', {
    p_as_of: asOf ?? new Date().toISOString().slice(0, 10),
    p_actor: actor,
    p_kind: kind,
    p_only: only ?? null,
  })
  if (error) {
    return { ok: false, reason: error.message.replace(/^.*?\bERROR:\s*/i, '').replace(/^P0001:\s*/, '').trim() }
  }
  const run = data as { run_id: string; considered: number; settled: number; skipped: Run['skipped'] }
  return {
    ok: true,
    note: run.settled === 0
      ? `Nothing to settle — ${run.considered} contracts checked and every closed period is already settled.`
      : `${run.settled} of ${run.considered} settled as ${run.run_id}.`,
    run,
  }
}

/* ---------------------------------------------------- tax deducted at source */

export interface WithholdingBook {
  rules: Rule[]
  certificates: Certificate[]
  loadError?: string
}

/** The seller's own deductions, with the statute and the document they claim
    each one back with. RLS scopes it; the filter is for size. */
export async function loadMyWithholding(partnerId: string): Promise<WithholdingBook> {
  const [r, c] = await Promise.all([
    supabase.from('withholding_rule').select('*').order('sort_order'),
    supabase.from('my_tax_deducted').select('*').eq('partner_id', partnerId)
      .order('period_start', { ascending: false }),
  ])
  const errors: string[] = []
  if (r.error) errors.push(`the rules: ${r.error.message}`)
  if (c.error) errors.push(`what was deducted: ${c.error.message}`)
  return {
    rules: ((r.data ?? []) as Rule[]).map(x =>
      num(x, ['resident_rate', 'non_resident_rate', 'treaty_rate', 'threshold_amount', 'sort_order'])),
    certificates: ((c.data ?? []) as Certificate[]).map(x => num(x, ['amount'])),
    ...(errors.length ? { loadError: `Some of the tax detail did not load (${errors.join('; ')}).` } : {}),
  }
}

/** Every partner's position, for the operator. */
export async function loadWithholdingPositions(): Promise<{
  rules: Rule[]
  payees: {
    partner_id: string; partner_name: string; market: string
    tax_residence: string | null; treaty_on_file: boolean
    treaty_expires: string | null; tax_id: string | null; tax_label: string | null
  }[]
  loadError?: string
}> {
  const bankSrc = await piiSource('partner_bank')
  const [r, b] = await Promise.all([
    supabase.from('withholding_rule').select('*').order('sort_order'),
    supabase.from(bankSrc)
      .select('partner_id, tax_residence, treaty_on_file, treaty_expires, tax_id, tax_label'),
  ])
  const { data: partners } = await supabase.from('partners').select('id, name, market')
  const byId = new Map((partners ?? []).map(p => [(p as { id: string }).id, p as { id: string; name: string; market: string }]))
  const errors: string[] = []
  if (r.error) errors.push(`the rules: ${r.error.message}`)
  if (b.error) errors.push(`the payees: ${b.error.message}`)
  return {
    rules: ((r.data ?? []) as Rule[]).map(x =>
      num(x, ['resident_rate', 'non_resident_rate', 'treaty_rate', 'threshold_amount', 'sort_order'])),
    payees: ((b.data ?? []) as {
      partner_id: string; tax_residence: string | null; treaty_on_file: boolean
      treaty_expires: string | null; tax_id: string | null; tax_label: string | null
    }[]).map(x => ({
      ...x,
      partner_name: byId.get(x.partner_id)?.name ?? x.partner_id,
      market: byId.get(x.partner_id)?.market ?? '—',
    })),
    ...(errors.length ? { loadError: `Some of the tax position did not load (${errors.join('; ')}).` } : {}),
  }
}
