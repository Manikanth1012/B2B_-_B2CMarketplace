/* The only module that reads or writes usage billing (spec 32). Reads come
   straight from the tables (RLS gives the operator all, a seller their own, a
   business account the subscriptions its unit scope reads); every write is one
   of the calls in 20261219100000_usage_billing.sql. Before that migration the
   tables are missing, every read answers `available: false` or empty, and the
   screens show no usage section and no error. Nothing here selects back after
   a write. */
import { supabase } from './supabase'
import type { Offer, Tier, TierRow } from './usage'

export type Done = { ok: true; value?: unknown } | { ok: false; reason: string }

export interface ProductMeter extends Offer { id: string; product_id: string; meter: string; currency: string; partner_id: string | null; set_by: string | null; set_at: string }
export interface SubscriptionMeter { id: string; subscription_id: string; meter: string; label: string; unit: string; included_per_unit: number; included_fixed: number; tiers: Tier[]; effective_from: string; partner_id: string | null; account_id: string | null }
export interface UsageRecord { id: string; subscription_id: string; meter: string; occurred_on: string; quantity: number; external_id: string; source: string; recorded_by: string; recorded_at: string; corrects: string | null; reason: string | null; late: boolean; partner_id: string | null }
export interface IngestLog { id: string; called_by: string; source: string; partner_id: string | null; called_at: string; received: number; accepted: number; duplicate: number; refused: number; refusals: { index: number; external_id: string | null; subscription_id: string | null; reason: string }[] }
export interface UsageCharge { id: string; subscription_id: string; meter: string; covers_month: string; kind: 'usage' | 'adjustment'; state: 'pending' | 'invoiced'; quantity: number; included: number; billable: number; amount: number; quantity_delta: number | null; breakdown: TierRow[]; currency: string; label: string; unit: string; account_id: string; partner_id: string | null; subscription_name: string | null; seller: string | null; company: string | null; rated_at: string; invoice_id: string | null; invoice_line_id: string | null; split_from: string | null; note: string | null }
export interface RunningMeter { meter: string; label: string; unit: string; currency: string; used: number; included: number; billable: number; estimate: number; breakdown: TierRow[]; last_received: string | null; records: number }
export interface NotRated { covers_month: string; subscription_id: string; meter: string; account_id: string; currency: string }

const n = (v: unknown) => Number(v ?? 0)

const numbers = <T extends Record<string, unknown>>(r: T, keys: string[]): T => {
  const o: Record<string, unknown> = { ...r }
  for (const k of keys) if (o[k] !== null && o[k] !== undefined) o[k] = Number(o[k])
  return o as T
}

/** Rows of a table, or null when it is not there yet (before the migration). */
async function rows<T>(table: string, build: (q: ReturnType<typeof supabase.from>) => unknown): Promise<T[] | null> {
  try {
    const { data, error } = await (build(supabase.from(table)) as Promise<{ data: unknown[] | null; error: unknown }>)
    if (error || !data) return null
    return data as T[]
  } catch {
    return null
  }
}

async function call(fn: string, args: Record<string, unknown>): Promise<Done> {
  try {
    const { data, error } = await supabase.rpc(fn, args)
    if (error) return { ok: false, reason: (error as { message?: string }).message ?? 'The request was refused.' }
    return { ok: true, value: data }
  } catch (e) {
    return { ok: false, reason: e instanceof Error ? e.message : 'The request could not be sent.' }
  }
}

export interface UsageBook {
  available: boolean
  meters: SubscriptionMeter[]
  records: UsageRecord[]
  charges: UsageCharge[]
}

/** Meters, records and charges as RLS lets this caller read them. */
export async function loadUsageBook(opts: { subscriptionIds?: string[]; since?: string } = {}): Promise<UsageBook> {
  const meters = await rows<SubscriptionMeter>('subscription_meters', q => {
    let x = q.select('*').order('effective_from')
    if (opts.subscriptionIds) x = x.in('subscription_id', opts.subscriptionIds)
    return x
  })
  if (meters === null) return { available: false, meters: [], records: [], charges: [] }
  const [records, charges] = await Promise.all([
    rows<UsageRecord>('usage_records', q => {
      let x = q.select('*').order('occurred_on', { ascending: false }).limit(1000)
      if (opts.subscriptionIds) x = x.in('subscription_id', opts.subscriptionIds)
      if (opts.since) x = x.gte('occurred_on', opts.since)
      return x
    }),
    rows<UsageCharge>('usage_charges', q => {
      let x = q.select('*').order('covers_month', { ascending: false }).limit(1000)
      if (opts.subscriptionIds) x = x.in('subscription_id', opts.subscriptionIds)
      return x
    }),
  ])
  return {
    available: true,
    meters: meters.map(m => numbers(m as unknown as Record<string, unknown>, ['included_per_unit', 'included_fixed']) as unknown as SubscriptionMeter),
    records: (records ?? []).map(r => ({ ...r, quantity: n(r.quantity) })),
    charges: (charges ?? []).map(c => numbers(c as unknown as Record<string, unknown>, ['quantity', 'included', 'billable', 'amount', 'quantity_delta']) as unknown as UsageCharge),
  }
}

/** The offers on listings; null before the migration. */
export async function loadProductMeters(productIds?: string[]): Promise<ProductMeter[] | null> {
  const r = await rows<ProductMeter>('product_meters', q => {
    let x = q.select('*').order('product_id').order('meter')
    if (productIds) x = x.in('product_id', productIds)
    return x
  })
  return r === null ? null : r.map(m => numbers(m as unknown as Record<string, unknown>, ['included_per_unit', 'included_fixed']) as unknown as ProductMeter)
}

export async function loadIngestLog(): Promise<IngestLog[] | null> {
  const r = await rows<IngestLog>('usage_ingest_log', q => q.select('*').order('called_at', { ascending: false }).limit(200))
  return r
}

/** Running usage this month for one subscription, worked out on read. */
export async function loadUsageToDate(subscriptionId: string): Promise<RunningMeter[] | null> {
  const r = await call('usage_to_date', { p_subscription: subscriptionId })
  if (!r.ok) return null
  return ((r.value ?? []) as Record<string, unknown>[]).map(x => ({
    ...(x as unknown as RunningMeter),
    used: n(x.used), included: n(x.included), billable: n(x.billable), estimate: n(x.estimate),
    records: n(x.records), breakdown: (x.breakdown ?? []) as TierRow[],
  }))
}

export async function loadNotRated(): Promise<NotRated[] | null> {
  const r = await call('usage_not_rated', {})
  return r.ok ? (r.value ?? []) as NotRated[] : null
}

export const saveProductMeter = (product: string, meter: string, offer: Partial<Offer> & { remove?: boolean }) =>
  call('save_product_meter', { p_product: product, p_meter: meter, p_offer: offer })

export const attachSubscriptionMeter = (subscription: string, meter: string, overrides: Record<string, unknown> = {}) =>
  call('attach_subscription_meter', { p_subscription: subscription, p_meter: meter, p_overrides: overrides })

export interface RecordInput { subscription_id?: string; meter?: string; occurred_on?: string; quantity: number; external_id: string; corrects?: string; reason?: string }
export interface RecordResult { index: number; external_id: string | null; status: 'accepted' | 'duplicate' | 'refused'; reason?: string; id?: string; billed_next_month?: boolean }

/** Sends records; each comes back with its own answer. */
export async function recordUsage(records: RecordInput[]): Promise<{ ok: true; results: RecordResult[] } | { ok: false; reason: string }> {
  const r = await call('record_usage', { p_records: records })
  if (!r.ok) return r
  const v = (r.value ?? {}) as { results?: RecordResult[] }
  return { ok: true, results: v.results ?? [] }
}

/** A fresh external id for a record typed in by hand. */
export const manualId = (prefix = 'manual') => `${prefix}-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 8)}`

export interface Listing { id: string; name: string; currency: string; partner_id: string | null }

/** Listings to price usage on: a seller's own, or (no partner given) every one. */
export async function loadListings(partnerId?: string | null): Promise<Listing[]> {
  const r = await rows<Listing>('products', q => {
    let x = q.select('id,name,currency,partner_id').order('name')
    if (partnerId) x = x.eq('partner_id', partnerId)
    return x
  })
  return r ?? []
}

/** The subscriptions a caller can record against, from the meters RLS lets them read. */
export function subChoices(book: UsageBook, names: Record<string, string> = {}): { id: string; name: string; meters: string[] }[] {
  const by = new Map<string, Set<string>>()
  for (const m of book.meters) {
    if (!by.has(m.subscription_id)) by.set(m.subscription_id, new Set())
    by.get(m.subscription_id)!.add(m.meter)
  }
  const named = (id: string) => names[id] ?? book.charges.find(c => c.subscription_id === id)?.subscription_name ?? id
  return [...by.entries()].map(([id, ms]) => ({ id, name: named(id), meters: [...ms].sort() })).sort((a, b) => a.name.localeCompare(b.name))
}

export interface SubRow { id: string; name: string; account_id: string; product_id: string | null; status: string; currency: string | null; seller: string }

/** Business subscriptions as RLS lets the caller read them (the operator: all). */
export async function loadSubscriptions(): Promise<SubRow[]> {
  const r = await rows<SubRow>('enterprise_subscriptions', q => q.select('id,name,account_id,product_id,status,currency,seller').order('account_id').order('sort_order'))
  return r ?? []
}

export interface InvoiceSkip { account: string; currency: string; reason: string; ran_on: string }

/** The account-currencies the latest invoices job held back for usage not rated yet. */
export async function loadUsageSkips(): Promise<InvoiceSkip[]> {
  const r = await rows<{ ran_on: string; result: { subscriptions?: { skipped?: { account: string; currency: string; reason: string }[] } } | null }>(
    'scheduled_job_log', q => q.select('ran_on,result').eq('job', 'invoices').order('started_at', { ascending: false }).limit(1))
  const last = (r ?? [])[0]
  if (!last) return []
  return (last.result?.subscriptions?.skipped ?? [])
    .filter(s => /not rated yet/.test(s.reason ?? ''))
    .map(s => ({ ...s, ran_on: last.ran_on }))
}
