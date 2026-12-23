/* Reads and writes for device financing (spec 36). Rules live in financing.ts.

   Every read treats a database the migration has not reached as "not
   available", so the screens look as they did before it. Applications are
   read through `financing_applications_protected` (spec 25); every write is
   a definer function and nothing is selected back from a tagged table. */

import { supabase } from './supabase'
import { isMissing } from './priceBookPayload'
import type { RateCardRow, Prescreen } from './financing'

type WireError = { code?: string; message?: string } | null
type Res = { data: unknown; error: WireError; status?: number }

const msg = (e: WireError) => (e?.message ?? 'unknown error').replace(/^.*?\bERROR:\s*/i, '').trim()
const num = (v: unknown) => (v == null ? null : Number(v))

export interface FinancingApplication {
  id: string
  user_id: string | null
  provider_id: string
  connection_id: string
  product_id: string
  market: string
  currency: string
  attempt_id: string
  payment_ref: string
  order_refs: string[]
  amount: number
  term_months: number
  state: string
  sandbox: boolean
  consent_at: string
  provider_ref: string | null
  redirect_url: string | null
  decision_category: 'affordability' | 'identity' | 'credit_history' | 'other' | null
  decision_reason: string | null
  offer: Record<string, unknown> | null
  offer_expires_at: string | null
  decide_by: string | null
  hold_until: string
  reported_at: string | null
  created_at: string
  closed_reason: string | null
}

export interface FinancingPlan {
  id: string
  application_id: string
  provider_id: string
  currency: string
  order_refs: string[]
  principal: number
  term_months: number
  apr_pct: number
  monthly_amount: number
  total_payable: number
  upfront_fee: number
  funded_by: string
  state: string
  funding_state: string
  refunded_total: number
  activated_on: string | null
  cooling_off_ends: string | null
  paid_to_date: number
  outstanding: number | null
  next_due_on: string | null
  next_due_amount: number | null
  arrears_amount: number | null
  arrears_due_on: string | null
  payoff_amount: number | null
  payoff_valid_until: string | null
  manage_url: string | null
  reported_at: string | null
}

export interface Instalment { plan_id: string; seq: number; due_on: string; amount: number; state: string; paid_on: string | null }

export interface Provider { id: string; name: string; kind: 'live' | 'sandbox'; complaints_url: string | null; help_phone: string | null; manage_url: string | null }

const toApp = (r: Record<string, unknown>): FinancingApplication => ({
  ...(r as unknown as FinancingApplication), amount: Number(r.amount), term_months: Number(r.term_months),
})
const toPlan = (r: Record<string, unknown>): FinancingPlan => ({
  ...(r as unknown as FinancingPlan),
  principal: Number(r.principal), apr_pct: Number(r.apr_pct), monthly_amount: Number(r.monthly_amount),
  total_payable: Number(r.total_payable), upfront_fee: Number(r.upfront_fee), paid_to_date: Number(r.paid_to_date), refunded_total: Number(r.refunded_total ?? 0),
  outstanding: num(r.outstanding), next_due_amount: num(r.next_due_amount), arrears_amount: num(r.arrears_amount),
  payoff_amount: num(r.payoff_amount),
})

/* --------------------------------------------------------------- checkout -- */

export async function loadRateCard(market: string): Promise<{ available: boolean; rows: RateCardRow[] }> {
  const r = await supabase.rpc('financing_rate_card', { p_market: market }) as Res
  if (r.error) return { available: !isMissing(r.error, r.status), rows: [] }
  return { available: true, rows: ((r.data ?? []) as RateCardRow[]).map(x => ({ ...x, apr_pct: Number(x.apr_pct), interest_rate_pct: Number(x.interest_rate_pct), upfront_fee: Number(x.upfront_fee), monthly_fee: Number(x.monthly_fee), min_amount: num(x.min_amount), max_amount: num(x.max_amount), representative_amount: Number(x.representative_amount) })) }
}

export async function prescreen(userId: string | null, amount: number, market: string): Promise<Prescreen | null> {
  if (!userId) return { eligible: false, reasons: [{ code: 'sign_in', text: 'Sign in to apply.' }] }
  const r = await supabase.rpc('financing_prescreen', { p_user: userId, p_amount: amount, p_market: market }) as Res
  if (r.error) return null
  return r.data as Prescreen
}

export type Applied = { ok: true; application: string; state: string } | { ok: false; reason: string }

export async function apply(attemptId: string, productId: string, consent: boolean): Promise<Applied> {
  const r = await supabase.rpc('financing_apply', { p_attempt: attemptId, p_product: productId, p_consent: consent }) as Res
  if (r.error) return { ok: false, reason: msg(r.error) }
  const d = (r.data ?? {}) as { application: string; state: string }
  return { ok: true, application: d.application, state: d.state }
}

export async function acceptOffer(applicationId: string): Promise<{ ok: true; state: string } | { ok: false; reason: string }> {
  const r = await supabase.rpc('financing_accept_offer', { p_application: applicationId }) as Res
  if (r.error) return { ok: false, reason: msg(r.error) }
  return { ok: true, state: String((r.data as { state?: string } | null)?.state ?? '') }
}

export async function loadApplication(id: string): Promise<FinancingApplication | null> {
  const r = await supabase.from('financing_applications_protected').select('*').eq('id', id).maybeSingle() as Res
  return r.data ? toApp(r.data as Record<string, unknown>) : null
}

export async function loadProvider(id: string): Promise<Provider | null> {
  const r = await supabase.from('financing_providers').select('id, name, kind, complaints_url, help_phone, manage_url').eq('id', id).maybeSingle() as Res
  return (r.data ?? null) as Provider | null
}

/* ---------------------------------------------------------------- plans -- */

export interface PlanBook {
  available: boolean; plans: FinancingPlan[]; instalments: Instalment[]; providers: Provider[]
  /** Applications still open: waiting on the financier, or approved with an offer to accept. */
  open?: FinancingApplication[]
  error?: string
}

/* The plan's columns a buyer is granted: not the merchant discount (spec 36, I6). */
export const PLAN_COLUMNS = 'id, application_id, user_id, provider_id, market, currency, payment_ref, order_refs, principal, '
  + 'term_months, apr_pct, monthly_amount, total_payable, upfront_fee, monthly_fee, funded_by, state, funding_state, '
  + 'activated_on, cooling_off_ends, refunded_total, paid_to_date, outstanding, next_due_on, next_due_amount, '
  + 'arrears_amount, arrears_due_on, payoff_amount, payoff_valid_until, manage_url, reported_at, created_at, closed_at'

export async function loadMyPlans(): Promise<PlanBook> {
  const [plans, inst, prov, open] = await Promise.all([
    supabase.from('financing_plans').select(PLAN_COLUMNS).order('created_at', { ascending: false }),
    supabase.from('financing_plan_instalments').select('*').order('seq'),
    supabase.from('financing_providers').select('id, name, kind, complaints_url, help_phone, manage_url'),
    supabase.from('financing_applications_protected').select('*')
      .in('state', ['submitted', 'pending', 'referred', 'approved']).order('created_at', { ascending: false }),
  ]) as Res[]
  if (plans.error && isMissing(plans.error, plans.status)) return { available: false, plans: [], instalments: [], providers: [] }
  const errs = [plans, inst, prov, open].filter(r => r.error).map(r => msg(r.error))
  return {
    available: true,
    open: ((open.data ?? []) as Record<string, unknown>[]).map(toApp),
    plans: ((plans.data ?? []) as Record<string, unknown>[]).map(toPlan),
    instalments: ((inst.data ?? []) as Instalment[]).map(i => ({ ...i, amount: Number(i.amount) })),
    providers: (prov.data ?? []) as Provider[],
    ...(errs.length ? { error: `Some plan figures did not load (${errs.join('; ')}).` } : {}),
  }
}

export async function requestPayoff(planId: string): Promise<{ ok: true; amount: number | null; validUntil: string | null } | { ok: false; reason: string }> {
  const r = await supabase.rpc('financing_request_payoff_quote', { p_plan: planId }) as Res
  if (r.error) return { ok: false, reason: msg(r.error) }
  const d = (r.data ?? {}) as { amount?: unknown; valid_until?: string | null }
  return { ok: true, amount: num(d.amount), validUntil: d.valid_until ?? null }
}

/* ------------------------------------------------------------- operator -- */

export interface Connection {
  id: string; provider_id: string; market: string; mode: 'sandbox' | 'live'; status: string
  endpoint: string | null; merchant_id: string | null; auth_method: string
  secret_hint: string | null; webhook_secret_hint: string | null; funding_days: number
  last_test_at: string | null; last_test_ok: boolean | null; last_test_note: string | null
  last_error: string | null; paused_at: string | null; pause_reason: string | null
}
export interface Product extends Omit<RateCardRow, 'provider' | 'sandbox' | 'complaints_url' | 'help_phone'> { merchant_discount_pct: number; source: string; updated_by: string | null }
export interface OutboxRow { id: string; connection_id: string; kind: string; application_id: string | null; state: string; attempts: number; next_attempt_at: string; last_error: string | null; created_at: string }
export interface EventRow { id: number; provider_id: string; market: string; event_id: string; type: string; received_at: string; application_ref: string | null; state: string; error: string | null; duplicates: number }
export interface Payout { id: string; provider_id: string; market: string; currency: string; paid_on: string; bank_ref: string; gross: number; discount: number; clawbacks: number; fees: number; net: number; source: string }
export interface PayoutLine { id: string; payout_id: string; application_id: string | null; provider_application_ref: string | null; kind: string; amount: number; discount: number; expected: number | null; match_state: string }

export interface FinancingBook {
  available: boolean
  providers: Provider[]
  connections: Connection[]
  products: Product[]
  applications: FinancingApplication[]
  plans: FinancingPlan[]
  outbox: OutboxRow[]
  events: EventRow[]
  payouts: Payout[]
  lines: PayoutLine[]
  error?: string
}

export const NO_FINANCING: FinancingBook = {
  available: false, providers: [], connections: [], products: [], applications: [], plans: [],
  outbox: [], events: [], payouts: [], lines: [],
}

export async function loadFinancingBook(): Promise<FinancingBook> {
  const rs = await Promise.all([
    supabase.from('financing_providers').select('*'),
    supabase.from('financing_connections').select('*').order('id'),
    supabase.from('financing_products').select('*').order('market').order('term_months'),
    supabase.from('financing_applications_protected').select('*').order('created_at', { ascending: false }).limit(500),
    supabase.from('financing_plans').select(PLAN_COLUMNS).order('created_at', { ascending: false }).limit(500),
    supabase.from('financing_outbox').select('*').order('created_at', { ascending: false }).limit(300),
    supabase.from('financing_events').select('id, provider_id, market, event_id, type, received_at, application_ref, state, error, duplicates').order('received_at', { ascending: false }).limit(300),
    supabase.from('financing_payouts').select('*').order('paid_on', { ascending: false }).limit(200),
    supabase.from('financing_payout_lines').select('*').limit(1000),
  ]) as Res[]
  if (rs[1].error && isMissing(rs[1].error, rs[1].status)) return NO_FINANCING
  const errs = rs.filter(r => r.error && !isMissing(r.error, r.status)).map(r => msg(r.error))
  const rows = (i: number) => (rs[i].data ?? []) as Record<string, unknown>[]
  return {
    available: true,
    providers: rows(0) as unknown as Provider[],
    connections: rows(1) as unknown as Connection[],
    products: rows(2).map(p => ({ ...(p as unknown as Product), apr_pct: Number(p.apr_pct), interest_rate_pct: Number(p.interest_rate_pct), upfront_fee: Number(p.upfront_fee), monthly_fee: Number(p.monthly_fee), representative_amount: Number(p.representative_amount), min_amount: num(p.min_amount), max_amount: num(p.max_amount) })),
    applications: rows(3).map(toApp),
    plans: rows(4).map(toPlan),
    outbox: rows(5) as unknown as OutboxRow[],
    events: rows(6) as unknown as EventRow[],
    payouts: rows(7).map(p => ({ ...(p as unknown as Payout), gross: Number(p.gross), discount: Number(p.discount), clawbacks: Number(p.clawbacks), fees: Number(p.fees), net: Number(p.net) })),
    lines: rows(8).map(l => ({ ...(l as unknown as PayoutLine), amount: Number(l.amount), discount: Number(l.discount), expected: num(l.expected) })),
    ...(errs.length ? { error: `Some financing figures did not load (${errs.join('; ')}).` } : {}),
  }
}

type Done = { ok: true } | { ok: false; reason: string }
const call = async (fn: string, args: Record<string, unknown>): Promise<Done> => {
  const r = await supabase.rpc(fn, args) as Res
  return r.error ? { ok: false, reason: msg(r.error) } : { ok: true }
}

export const saveConnection = (p: Record<string, unknown>) => call('save_financing_connection', { p })
export const testConnection = (id: string) => call('test_financing_connection', { p_connection: id })
export const simulateDecision = (id: string, decision: 'approve' | 'decline') => call('simulate_financing_decision', { p_application: id, p_decision: decision })
export const retryEvent = (id: number, action: 'retry' | 'ignore', reason?: string) => call('retry_financing_event', { p_event: id, p_action: action, p_reason: reason ?? null })
export const retryCall = (id: string, action: 'retry' | 'drop', reason?: string) => call('retry_financing_call', { p_outbox: id, p_action: action, p_reason: reason ?? null })
export const acceptDifference = (line: string, note: string) => call('accept_payout_difference', { p_line: line, p_note: note })
/** Cancel an open application (the buyer leaves it): closes its payment, which closes the application. */
export async function cancelApplication(attemptId: string): Promise<Done> {
  const r = await supabase.rpc('settle_payment_attempt', { p_attempt: attemptId, p_outcome: 'cancelled' }) as Res
  return r.error ? { ok: false, reason: msg(r.error) } : { ok: true }
}
export const recordPayout = (p: Record<string, unknown>) => call('record_financing_payout', { p })
