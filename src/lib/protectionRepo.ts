/* Buyer protection (spec 33, 20261221100000). Every read says `missing` before
 * the migration is applied, so a screen shows no badge, no button and no error. */
import { supabase } from './supabase'
import { isMissing } from './basketRepo'
import { piiSource } from './piiRepo'
import type { Outcome, ProblemReason, Protection, ProtectionTerms, ScopeItem } from './protection'

export type Got<T> = { ok: true; value: T } | { ok: false; missing: boolean; error: string }
type PgError = { message?: string; code?: string } | null | undefined

const fail = <T>(e: PgError): Got<T> => ({ ok: false, missing: isMissing(e ?? {}), error: e?.message ?? 'The request failed.' })
const caught = <T>(e: unknown): Got<T> => ({ ok: false, missing: false, error: e instanceof Error ? e.message : 'The request failed.' })

const toProtection = (r: Record<string, unknown>): Protection => ({ ...(r as unknown as Protection), amount: Number(r.amount) })

/** The protections on these orders that the caller may read (`protection_list`). */
export async function loadProtections(orderIds: string[]): Promise<Got<Protection[]>> {
  if (orderIds.length === 0) return { ok: true, value: [] }
  try {
    const { data, error } = await supabase.rpc('protection_list', { p_orders: orderIds })
    if (error) return fail(error)
    return { ok: true, value: ((data ?? []) as Record<string, unknown>[]).map(toProtection) }
  } catch (e) { return caught(e) }
}

/** Grouped by order id, for a list of orders. */
export function byOrder(list: Protection[]): Record<string, Protection[]> {
  const out: Record<string, Protection[]> = {}
  for (const p of list) (out[p.order_id] ??= []).push(p)
  return out
}

async function call<T>(fn: string, args: Record<string, unknown>): Promise<Got<T>> {
  try {
    const { data, error } = await supabase.rpc(fn, args)
    if (error) return fail(error)
    return { ok: true, value: data as T }
  } catch (e) { return caught(e) }
}

export const confirmProtection = (id: string) => call<{ already: boolean }>('confirm_order_protection', { p_id: id })

export const raiseProtectionDispute = (id: string, reason: ProblemReason, detail: string) =>
  call<{ dispute_id: string; due_on: string }>('raise_protection_dispute', { p_id: id, p_reason: reason, p_detail: detail })

export const withdrawProtectionDispute = (id: string) => call<unknown>('withdraw_protection_dispute', { p_id: id })

export const decideProtection = (id: string, outcome: Outcome, refunds: { item: string; amount: number }[] | null, note: string) =>
  call<unknown>('decide_protection_dispute', { p_id: id, p_outcome: outcome, p_refunds: refunds, p_note: note })

export const saveProtectionTerms = (t: Pick<ProtectionTerms, 'market' | 'enabled' | 'shipped_days' | 'activated_days' | 'decide_days'>) =>
  call<{ switched_on: boolean; sellers_told: number }>('save_protection_terms', {
    p_market: t.market, p_enabled: t.enabled, p_shipped_days: t.shipped_days,
    p_activated_days: t.activated_days, p_decide_days: t.decide_days,
  })

export async function loadScopeItems(id: string): Promise<Got<ScopeItem[]>> {
  const r = await call<{ item_id: string; product_name: string; quantity: number; total: number }[]>('protection_scope_items', { p_id: id })
  if (!r.ok) return r
  return { ok: true, value: (r.value ?? []).map(i => ({ ...i, total: Number(i.total) })) }
}

export async function loadTerms(): Promise<Got<ProtectionTerms[]>> {
  try {
    const { data, error } = await supabase.from('order_protection_terms')
      .select('market,enabled,shipped_days,activated_days,decide_days,updated_by,updated_at').order('market')
    if (error) return fail(error)
    return { ok: true, value: (data ?? []) as ProtectionTerms[] }
  } catch (e) { return caught(e) }
}

export interface QueueRow extends Protection {
  buyer: string | null
  dispute_reason: string | null
  dispute_detail: string | null
}

const COLUMNS = 'id,order_id,order_ref,part_id,partner_id,account_id,market,currency,kind,funding,amount,fulfilled_on,' +
  'protected_until,state,dispute_id,reason,released_on,released_how'

/** The operator's queue: every protection live or released in the last 30
 *  days, with the case behind a dispute, the seller's name, and the buyer's
 *  name from orders_protected (spec 25). */
export async function loadQueue(today: string): Promise<Got<QueueRow[]>> {
  try {
    const since = new Date(Date.parse(today) - 30 * 86400000).toISOString().slice(0, 10)
    const res = await supabase.from('order_protection').select(COLUMNS)
      .or(`state.in.(protected,disputed),released_on.gte.${since}`).order('protected_until')
    if (res.error) return fail(res.error)
    const rows = (res.data ?? []) as unknown as Record<string, unknown>[]
    const orderIds = [...new Set(rows.map(r => String(r.order_id)))]
    const dspIds = rows.map(r => r.dispute_id).filter((x): x is string => typeof x === 'string')
    const partnerIds = [...new Set(rows.map(r => String(r.partner_id)))]
    const ordersSrc = await piiSource('orders')
    const [orders, disputes, partners] = await Promise.all([
      orderIds.length ? supabase.from(ordersSrc).select('id,buyer_name').in('id', orderIds) : Promise.resolve({ data: [], error: null }),
      dspIds.length ? supabase.from('disputes').select('id,due_on,status,outcome,reason,detail').in('id', dspIds) : Promise.resolve({ data: [], error: null }),
      partnerIds.length ? supabase.from('partners').select('id,name').in('id', partnerIds) : Promise.resolve({ data: [], error: null }),
    ])
    const buyer = new Map(((orders.data ?? []) as { id: string; buyer_name: string | null }[]).map(o => [o.id, o.buyer_name]))
    const dsp = new Map(((disputes.data ?? []) as { id: string; due_on: string | null; status: string; outcome: string | null; reason: string; detail: string | null }[]).map(d => [d.id, d]))
    const pname = new Map(((partners.data ?? []) as { id: string; name: string }[]).map(p => [p.id, p.name]))
    return {
      ok: true,
      value: rows.map(r => {
        const d = r.dispute_id ? dsp.get(String(r.dispute_id)) : undefined
        return {
          ...toProtection(r),
          partner_name: pname.get(String(r.partner_id)) ?? null,
          dispute_due: d?.due_on ?? null, dispute_status: d?.status ?? null, dispute_outcome: d?.outcome ?? null,
          dispute_reason: d?.reason ?? null, dispute_detail: d?.detail ?? null,
          buyer: buyer.get(String(r.order_id)) ?? null,
        }
      }),
    }
  } catch (e) { return caught(e) }
}

/** The held lines under protection, by id, for Not yet settled to leave out.
 *  Empty before the migration (the column is not there). */
export async function loadProtectionHoldIds(): Promise<Set<string>> {
  try {
    const { data, error } = await supabase.from('settlement_lines').select('id').not('protection_id', 'is', null)
    return error ? new Set() : new Set(((data ?? []) as { id: string }[]).map(r => r.id))
  } catch { return new Set() }
}
