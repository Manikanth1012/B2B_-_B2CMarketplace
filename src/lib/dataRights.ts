/**
 * Retention and erasure (spec 38 part 8): the shapes the Data protection
 * screen reads, and the pure helpers. No database here (dataRightsRepo.ts
 * reads and writes).
 */

export type RequestStatus = 'open' | 'approved' | 'refused' | 'completed'

export interface DataRequest {
  id: string
  kind: string
  raised: string
  due: string
  status: RequestStatus
  user_id: string | null
  decided_by?: string | null
  decided_at?: string | null
  decision_note?: string | null
  completed_by?: string | null
  completed_at?: string | null
  erasure_summary?: ErasureSummary | null
  auth_done_at?: string | null
  /** The shopper's name as this operator may see it (consumer_profile_protected). */
  who?: string | null
}

export interface ErasureSummary {
  erased_as?: string
  counts?: Record<string, number>
  kept?: Record<string, number>
}

export { ERASURE_KIND } from './privacy'

export type RetentionAction = 'null_column' | 'delete_row' | 'keep'

export interface RetentionPolicy {
  id: string
  table_name: string
  column_name: string | null
  action: RetentionAction
  /** Postgres interval text, e.g. '90 days', '2 years', '8 years'. */
  after: string
  why: string
  enabled: boolean
  sort_order: number
  updated_at: string
  updated_by: string
}

export interface RetentionRun {
  policy: string
  table?: string
  column?: string | null
  action?: RetentionAction
  count?: number
  skipped?: string
}

export interface RetentionNight {
  ranOn: string
  ok: boolean
  error: string | null
  deleted: number | null
  cleared: number | null
  skipped: string | null
  runs: RetentionRun[]
}

const num = (v: unknown): number | null => (typeof v === 'number' && Number.isFinite(v) ? v : null)

/** The job log's `retention` row, read defensively: the shape is the SQL function's. */
export function retentionNight(row: { ran_on: string; ok: boolean; error: string | null; result: unknown } | null): RetentionNight | null {
  if (!row) return null
  const r = (row.result && typeof row.result === 'object' ? row.result : {}) as Record<string, unknown>
  const runs = Array.isArray(r.policies)
    ? (r.policies as unknown[]).filter((p): p is Record<string, unknown> => !!p && typeof p === 'object').map((p): RetentionRun => ({
        policy: String(p.policy ?? ''),
        table: typeof p.table === 'string' ? p.table : undefined,
        column: typeof p.column === 'string' ? p.column : null,
        action: p.action === 'null_column' || p.action === 'delete_row' ? (p.action as RetentionAction) : undefined,
        count: num(p.count) ?? undefined,
        skipped: typeof p.skipped === 'string' ? p.skipped : undefined,
      }))
    : []
  return {
    ranOn: row.ran_on, ok: row.ok, error: row.error,
    deleted: num(r.deleted), cleared: num(r.cleared),
    skipped: typeof r.skipped === 'string' ? r.skipped : null,
    runs,
  }
}

/** '90 days' → 90, '2 years' → 730, '1 year 6 mons' → 545. Null when it cannot be read. */
export function intervalDays(after: string): number | null {
  if (typeof after !== 'string' || !after.trim()) return null
  let days = 0
  let seen = false
  for (const m of after.matchAll(/(\d+)\s*(years?|mons?|months?|days?)/gi)) {
    const n = Number(m[1])
    const u = m[2].toLowerCase()
    days += u.startsWith('y') ? n * 365 : u.startsWith('mon') ? n * 30 : n
    seen = true
  }
  return seen ? days : null
}

/** '90 days', '2 years', '180 days': how the screen says how long. */
export function keptFor(after: string): string {
  const d = intervalDays(after)
  if (d === null) return after
  if (d % 365 === 0) return `${d / 365} ${d === 365 ? 'year' : 'years'}`
  return `${d} ${d === 1 ? 'day' : 'days'}`
}
