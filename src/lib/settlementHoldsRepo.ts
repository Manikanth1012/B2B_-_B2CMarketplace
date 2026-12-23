/* What has been sold and is not yet settled (spec 15): held lines with their
 * reason, late lines with the date they really happened, and faults a sale
 * hit on its way to settlement. Reads 20261216100000's columns and tables;
 * before that migration is applied the read says so (`missing`).
 */
import { supabase } from './supabase'
import { isMissing } from './basketRepo'

export type Got<T> = { ok: true; value: T } | { ok: false; missing: boolean; error: string }

export interface UnsettledLine {
  id: string
  partner_id: string | null
  held_for: string | null
  order_ref: string
  product_name: string
  source: 'order' | 'subscription' | 'refund' | 'tax_basis' | null
  gross: number
  net: number
  refunds: number
  orig_currency: string | null
  orig_gross: number | null
  occurred_on: string
  late_from: string | null
  held_reason: string | null
}

export interface SettlementFault {
  id: string
  kind: string
  ref: string
  partner_id: string | null
  fault: string
  last_at: string
}

export interface NotYetSettled {
  held: UnsettledLine[]
  late: UnsettledLine[]
  faults: SettlementFault[]
  partners: Record<string, string>
}

const LINE_COLUMNS =
  'id,partner_id,held_for,order_ref,product_name,source,gross,net,refunds,orig_currency,orig_gross,occurred_on,late_from,held_reason'

type PgError = { message?: string; code?: string } | null | undefined

function fail<T>(e: PgError): Got<T> {
  return { ok: false, missing: isMissing(e ?? {}), error: e?.message ?? 'The request failed.' }
}

const num = (l: UnsettledLine): UnsettledLine =>
  ({ ...l, gross: Number(l.gross), net: Number(l.net), refunds: Number(l.refunds),
     orig_gross: l.orig_gross == null ? null : Number(l.orig_gross) })

export async function loadNotYetSettled(): Promise<Got<NotYetSettled>> {
  try {
    const [heldRes, lateRes, faultRes, ptRes] = await Promise.all([
      supabase.from('settlement_lines').select(LINE_COLUMNS)
        .not('held_reason', 'is', null).order('occurred_on'),
      supabase.from('settlement_lines').select(LINE_COLUMNS)
        .not('late_from', 'is', null).is('statement_id', null).order('occurred_on'),
      supabase.from('settlement_line_faults').select('id,kind,ref,partner_id,fault,last_at')
        .is('resolved_at', null).order('last_at', { ascending: false }),
      supabase.from('partners').select('id,name'),
    ])
    for (const r of [heldRes, lateRes, faultRes]) if (r.error) return fail(r.error)
    const partners: Record<string, string> = {}
    for (const p of (ptRes.data ?? []) as { id: string; name: string }[]) partners[p.id] = p.name
    return {
      ok: true,
      value: {
        held: ((heldRes.data ?? []) as UnsettledLine[]).map(num),
        late: ((lateRes.data ?? []) as UnsettledLine[]).map(num),
        faults: (faultRes.data ?? []) as SettlementFault[],
        partners,
      },
    }
  } catch (e) {
    return { ok: false, missing: false, error: e instanceof Error ? e.message : 'The request failed.' }
  }
}

export interface RetryResult {
  released: number
  faults_tried: number
  faults_cleared: number
  still_held: number
  open_faults: number
}

/** Writes every held line again and retries every fault. Operator only. */
export async function retryHolds(): Promise<Got<RetryResult>> {
  const { data, error } = await supabase.rpc('retry_settlement_holds')
  if (error) return fail(error)
  return { ok: true, value: data as RetryResult }
}

/** One sentence for a retry, for the toast. */
export function retrySummary(r: RetryResult): string {
  const parts = [`${r.released} ${r.released === 1 ? 'line' : 'lines'} released`]
  if (r.faults_tried > 0) parts.push(`${r.faults_cleared} of ${r.faults_tried} faults cleared`)
  return `${parts.join(', ')}. ${r.still_held} still held, ${r.open_faults} open ${r.open_faults === 1 ? 'fault' : 'faults'}.`
}
