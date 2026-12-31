/**
 * Retention and erasure (spec 38 part 8): what Operator › Data protection
 * reads and writes on its Requests and Retention tabs.
 *
 * - Requests: the shoppers' data requests (consumer_data_requests), approved
 *   or refused with decide_data_request, and an approved erasure carried out
 *   through the erase-customer Edge Function (the operator's session asks
 *   erase_customer; the service role then closes the login). The database
 *   decides who may: compliance in full.
 * - Retention: retention_policies and the last night's `retention` job row,
 *   changed with save_retention_policy (compliance in full).
 *
 * Before 20261231300000 the tables and functions are not there, and each tab
 * says so.
 */
import { supabase } from './supabase'
import { isMissingObject } from './piiRepo'
import { retentionNight } from './dataRights'
import type { DataRequest, ErasureSummary, RetentionPolicy, RetentionNight } from './dataRights'

export { ERASURE_KIND, intervalDays, keptFor, retentionNight } from './dataRights'
export type { DataRequest, ErasureSummary, RequestStatus, RetentionAction, RetentionPolicy, RetentionRun, RetentionNight } from './dataRights'

export type Done<T = undefined> = { ok: true; value: T } | { ok: false; reason: string }
type Wire = { message?: string; code?: string } | null | undefined

const NOT_YET = 'Retention and erasure are not switched on in this database yet (migration 20261231300000).'
const fail = (error: Wire): { ok: false; reason: string } => ({
  ok: false,
  reason: isMissingObject(error) ? NOT_YET : (error?.message ?? 'That did not go through.'),
})

/* ------------------------------------------------------------ requests -- */

export interface RequestsBook {
  available: boolean
  requests: DataRequest[]
  canCompliance: boolean
  loadError?: string
}

export async function loadRequests(): Promise<RequestsBook> {
  const [r, can] = await Promise.all([
    supabase.from('consumer_data_requests').select('*').order('raised', { ascending: false }).limit(300),
    supabase.rpc('has_capability', { p_capability: 'compliance', p_level: 'full' }),
  ])
  const requests = (r.data ?? []) as DataRequest[]
  const available = !r.error || !isMissingObject(r.error)
  /* Erasure itself needs the part 8 columns: before them the screen lists the
     requests and offers nothing. */
  const ids = [...new Set(requests.map(x => x.user_id).filter((x): x is string => !!x))]
  if (ids.length) {
    const p = await supabase.from('consumer_profile_protected').select('user_id, name').in('user_id', ids)
    const names = new Map(((p.data ?? []) as { user_id: string; name: string | null }[]).map(x => [x.user_id, x.name]))
    for (const x of requests) x.who = x.user_id ? names.get(x.user_id) ?? null : null
  }
  return {
    available,
    requests,
    canCompliance: !can.error && can.data === true,
    ...(r.error && available ? { loadError: `The requests did not load (${r.error.message}).` } : {}),
  }
}

export async function decideRequest(id: string, decision: 'approve' | 'refuse', note: string): Promise<Done> {
  const { error } = await supabase.rpc('decide_data_request', {
    p_request: id, p_decision: decision, p_note: note.trim() || null,
  })
  return error ? fail(error) : { ok: true, value: undefined }
}

export interface EraseResult { erasedAs: string | null; loginClosed: boolean }

/** Erase through the Edge Function. Its answers are fixed sentences; a
    failure carries a request id to quote. */
export async function eraseCustomer(userId: string, requestId: string): Promise<Done<EraseResult>> {
  const { data, error } = await supabase.functions.invoke('erase-customer', {
    body: { user_id: userId, request_id: requestId },
  })
  if (error) {
    let reason = 'The erasure did not go through.'
    try {
      const ctx = (error as { context?: { json?: () => Promise<unknown> } }).context
      const body = ctx?.json ? (await ctx.json()) as { error?: string; request_id?: string } : null
      if (body?.error) reason = body.request_id ? `${body.error} (request ${body.request_id})` : body.error
    } catch { /* keep the generic sentence */ }
    return { ok: false, reason }
  }
  const d = (data ?? {}) as { erased?: { summary?: ErasureSummary }; login_closed?: boolean }
  return { ok: true, value: { erasedAs: d.erased?.summary?.erased_as ?? null, loginClosed: d.login_closed === true } }
}

/* ----------------------------------------------------------- retention -- */

export interface RetentionBook {
  available: boolean
  policies: RetentionPolicy[]
  last: RetentionNight | null
  canCompliance: boolean
  loadError?: string
}

export async function loadRetention(): Promise<RetentionBook> {
  const [p, j, can] = await Promise.all([
    supabase.from('retention_policies').select('*').order('sort_order').order('id'),
    supabase.from('scheduled_job_log').select('ran_on, ok, error, result').eq('job', 'retention')
      .order('started_at', { ascending: false }).limit(1),
    supabase.rpc('has_capability', { p_capability: 'compliance', p_level: 'full' }),
  ])
  if (isMissingObject(p.error)) return { available: false, policies: [], last: null, canCompliance: false }
  const failed = p.error ?? j.error
  const row = ((j.data ?? []) as { ran_on: string; ok: boolean; error: string | null; result: unknown }[])[0] ?? null
  return {
    available: true,
    policies: (p.data ?? []) as RetentionPolicy[],
    last: retentionNight(row),
    canCompliance: !can.error && can.data === true,
    ...(failed ? { loadError: `Retention did not load (${failed.message}).` } : {}),
  }
}

export async function saveRetentionPolicy(id: string, days: number | null, enabled: boolean): Promise<Done> {
  const { error } = await supabase.rpc('save_retention_policy', { p_id: id, p_days: days, p_enabled: enabled })
  return error ? fail(error) : { ok: true, value: undefined }
}
