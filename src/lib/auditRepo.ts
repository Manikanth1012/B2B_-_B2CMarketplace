/*
 * The audit log, from the browser (spec 38 part 6).
 *
 * The browser never writes an audit row itself. `logEvent` asks the server
 * (`log_event`) to record what happened; the server stamps who did it, when,
 * and the row's link in the hash chain, so nothing the browser sends can
 * name somebody else or backdate an entry. A persona files only its own
 * kinds of entry: an operator the categories in operator_audit_categories, a
 * seller Partners, Onboarding and Commercial, a customer Preferences,
 * Security and Privacy (in their own log).
 *
 * `verifyAuditChain` asks the server to recompute a log's chain (audit at
 * read) and says where the first broken link is, or that it is intact.
 */
import { supabase } from './supabase'
import { isMissingFunction } from './enquiryPayload'

export type AuditSeverity = 'info' | 'notice' | 'warn' | 'warning' | 'high'

export interface AuditEvent {
  category: string
  /** A dotted identifier: `refund.approved`, `password.changed`. */
  action: string
  /** What it happened to (the operator log's `object`). */
  target?: string | null
  outcome?: string
  severity?: AuditSeverity | string
  /** The operator log's before and after. */
  before?: string | null
  after?: string | null
  /** A customer's own log: the line they read, and one more. */
  label?: string
  detail?: string | null
}

export type LogEventResult = { ok: true; id: string } | { ok: false; reason: string }

/** The arguments `log_event` takes. Exported for the tests. */
export function logEventArgs(e: AuditEvent): {
  p_category: string; p_action: string; p_target: string | null; p_outcome: string; p_detail: Record<string, string>
} {
  const detail: Record<string, string> = {}
  if (e.severity) detail.severity = e.severity
  if (e.before != null) detail.before = e.before
  if (e.after != null) detail.after = e.after
  if (e.label) detail.label = e.label
  if (e.detail != null) detail.detail = e.detail
  return {
    p_category: e.category,
    p_action: e.action,
    p_target: e.target ?? null,
    p_outcome: e.outcome ?? 'success',
    p_detail: detail,
  }
}

export async function logEvent(e: AuditEvent): Promise<LogEventResult> {
  const { data, error } = await supabase.rpc('log_event', logEventArgs(e))
  if (error) {
    const reason = isMissingFunction(error, 'log_event')
      ? 'The audit log is not taking entries yet: apply migration 20261231200000.'
      : error.message
    /* Most callers carry on after the action itself succeeded; a refused
       entry (rate limit, length, category) is still said somewhere. */
    console.warn(`Audit entry ${e.category}/${e.action} not written: ${reason}`)
    return { ok: false, reason }
  }
  return { ok: true, id: String(data ?? '') }
}

export type AuditTable = 'operator_audit_log' | 'consumer_audit_log'

export interface ChainBreak {
  id: string | null
  seq: number | null
  when_ts: string | null
  reason: string
}

export interface ChainReport {
  table: AuditTable
  intact: boolean
  checked: number
  since: string | null
  firstSeq: number | null
  lastSeq: number | null
  lastAt: string | null
  broken: ChainBreak | null
}

export type VerifyResult =
  | { ok: true; report: ChainReport }
  | { ok: false; missing: boolean; reason: string }

/** The server's answer, in the screen's shape. Exported for the tests. */
export function toChainReport(raw: Record<string, unknown>): ChainReport {
  const num = (v: unknown) => (v === null || v === undefined ? null : Number(v))
  const str = (v: unknown) => (v === null || v === undefined ? null : String(v))
  const b = raw.broken as Record<string, unknown> | null | undefined
  return {
    table: String(raw.table) as AuditTable,
    intact: raw.intact === true,
    checked: Number(raw.checked ?? 0),
    since: str(raw.since),
    firstSeq: num(raw.first_seq),
    lastSeq: num(raw.last_seq),
    lastAt: str(raw.last_at),
    broken: b ? { id: str(b.id), seq: num(b.seq), when_ts: str(b.when_ts), reason: String(b.reason ?? 'The chain does not hold.') } : null,
  }
}

export async function verifyAuditChain(table: AuditTable, from?: string | null): Promise<VerifyResult> {
  const { data, error } = await supabase.rpc('verify_audit_chain', { p_table: table, p_from: from ?? null })
  if (error) {
    if (isMissingFunction(error, 'verify_audit_chain')) {
      return { ok: false, missing: true, reason: 'Chain verification arrives with migration 20261231200000.' }
    }
    if (error.code === '42501') {
      return { ok: false, missing: false, reason: 'Your role does not read the audit log (it needs Audit at read).' }
    }
    return { ok: false, missing: false, reason: error.message }
  }
  return { ok: true, report: toChainReport((data ?? {}) as Record<string, unknown>) }
}
