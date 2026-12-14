/* Rules for the e-invoicing authorities the operator manages (spec 27).
   Pure: the database client is never imported here. */

import type { ClearanceRecord, Regime } from './einvoice'

export type AuthMethod = 'none' | 'api_key' | 'basic' | 'oauth2' | 'certificate'
export type ConnStatus =
  'not_configured' | 'untested' | 'test_passed' | 'test_failed' | 'connected' | 'failing' | 'paused'

export interface AuthorityConnection {
  market: string
  endpoint: string | null
  auth_method: AuthMethod
  /** The last four characters of the credential, never the credential. */
  secret_hint: string | null
  mode: 'sandbox' | 'live'
  status: ConnStatus
  last_test_at: string | null
  last_test_ok: boolean | null
  last_test_note: string | null
  last_call_at: string | null
  last_error: string | null
  last_error_at: string | null
  paused_at: string | null
  pause_reason: string | null
  updated_at: string
  updated_by: string | null
}

export interface RegimeRevision {
  id: number
  market: string
  effective_from: string
  rules: Partial<Regime>
  applied_at: string | null
}

export const CONNECTION_STATUS_TEXT: Record<ConnStatus, string> = {
  not_configured: 'Not configured',
  untested: 'Not tested',
  test_passed: 'Test passed',
  test_failed: 'Test failed',
  connected: 'Live',
  failing: 'Live, calls failing',
  paused: 'Paused',
}

export function connectionTone(s: ConnStatus): 'success' | 'warning' | 'danger' | 'info' | 'neutral' {
  if (s === 'connected' || s === 'test_passed') return 'success'
  if (s === 'test_failed' || s === 'failing') return 'danger'
  if (s === 'untested' || s === 'paused') return 'warning'
  return 'neutral'
}

/** A connection goes live only after a passing test of exactly what is saved. */
export function canGoLive(c: AuthorityConnection | null, dirty: boolean): boolean {
  return !!c && !dirty && c.status !== 'paused' && c.last_test_ok === true && !!c.endpoint
}

/** The effective date of a rule change: today or later, a real date. */
export function effectiveDateError(date: string, today: string): string | null {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(date) || Number.isNaN(Date.parse(date))) return 'Pick a date.'
  if (date < today) return 'The effective date is today or later.'
  return null
}

export const RULE_KEYS = [
  'clearance', 'covers_b2b', 'covers_b2c', 'returns_irn', 'returns_qr', 'returns_control_unit', 'cancel_hours',
] as const

/** Whether the rules in the form differ from the saved regime. */
export function rulesChanged(saved: Regime, form: Record<typeof RULE_KEYS[number], string | number | boolean>): boolean {
  return RULE_KEYS.some(k => saved[k] !== form[k])
}

/** Markets that have no regime yet: the only ones an authority can be added for. */
export function marketsWithoutRegime<M extends { code: string }>(markets: readonly M[], regimes: readonly Regime[]): M[] {
  const have = new Set(regimes.map(r => r.market))
  return markets.filter(m => !have.has(m.code))
}

const DAY = 86400000

/** Clearances in the last 30 days, split the way the card shows them. */
export function recentCounts(
  records: readonly ClearanceRecord[], market: string, now: number,
): { cleared: number; failed: number; pending: number } {
  const out = { cleared: 0, failed: 0, pending: 0 }
  for (const r of records) {
    if (r.market !== market) continue
    const at = Date.parse(r.cleared_at ?? r.submitted_at ?? '')
    if (Number.isNaN(at) || now - at > 30 * DAY) continue
    if (r.status === 'cleared') out.cleared++
    else if (r.status === 'failed') out.failed++
    else if (r.status === 'pending') out.pending++
  }
  return out
}

/** The last 20 clearances of a market, newest first. */
export function latestClearances(records: readonly ClearanceRecord[], market: string, n = 20): ClearanceRecord[] {
  const when = (r: ClearanceRecord) => r.cleared_at ?? r.submitted_at ?? ''
  return records.filter(r => r.market === market).sort((a, b) => (when(a) < when(b) ? 1 : -1)).slice(0, n)
}

/** The IRN or the control unit number, whichever the authority returned. */
export function clearanceReference(r: ClearanceRecord): string | null {
  return r.irn ?? r.cu_invoice_no ?? r.transmission_ref ?? null
}

/** A pending row held back by a pause, as opposed to one waiting on the authority. */
export const heldByPause = (r: ClearanceRecord): boolean => r.status === 'pending' && r.failure_code === 'PAUSED'
