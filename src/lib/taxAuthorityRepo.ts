/* Reads and writes for the e-invoicing authorities (spec 27). Rules live in
   taxAuthority.ts. A database the migration has not reached is "not available"
   rather than an error, so the screen looks as it did before it. */

import { supabase } from './supabase'
import { isMissing } from './priceBookPayload'
import type { AuthorityConnection, AuthMethod, RegimeRevision } from './taxAuthority'

type Res = { data: unknown; error: { code?: string; message?: string } | null; status?: number }

export interface AuthorityBook {
  /** False before the migration: the screen shows what it always did. */
  available: boolean
  connections: Record<string, AuthorityConnection>
  revisions: RegimeRevision[]
  markets: { code: string; name: string }[]
  error?: string
}

export const NO_AUTHORITIES: AuthorityBook = { available: false, connections: {}, revisions: [], markets: [] }

const friendly = (m: string | undefined): string => (m ?? 'The change was refused.').replace(/^ERROR:\s*/, '')

export async function loadAuthorityBook(): Promise<AuthorityBook> {
  /* Best effort: applies any change whose date has come. Refused for a non-operator, missing before the migration. */
  await supabase.rpc('apply_due_tax_regime_changes')
  const [conn, rev, mk] = await Promise.all([
    supabase.from('tax_authority_connection').select('*'),
    supabase.from('tax_regime_revision').select('*').is('applied_at', null).order('effective_from'),
    supabase.from('markets').select('code,name').order('sort_order'),
  ]) as Res[]
  if (conn.error && isMissing(conn.error, conn.status)) return NO_AUTHORITIES
  const errors = [conn, rev, mk].filter(r => r.error && !isMissing(r.error, r.status)).map(r => r.error?.message ?? 'unknown error')
  const connections: Record<string, AuthorityConnection> = {}
  for (const c of (conn.data ?? []) as AuthorityConnection[]) connections[c.market] = c
  return {
    available: true,
    connections,
    revisions: (rev.data ?? []) as RegimeRevision[],
    markets: (mk.data ?? []) as { code: string; name: string }[],
    ...(errors.length ? { error: `Some of the authority record did not load (${errors.join('; ')}).` } : {}),
  }
}

export interface RegimeForm {
  market: string
  authority: string
  scheme: string
  clearance: string
  covers_b2b: boolean
  covers_b2c: boolean
  returns_irn: boolean
  returns_qr: boolean
  returns_control_unit: boolean
  cancel_hours: number
  effective_from?: string
  note: string
}

export type Outcome<T extends object = object> = ({ ok: true } & T) | { ok: false; reason: string }

export async function saveRegime(
  form: RegimeForm, extra: { discard_pending?: boolean } = {},
): Promise<Outcome<{ applied: boolean; scheduled_for: string | null; created: boolean }>> {
  const { data, error } = await supabase.rpc('save_tax_regime', { p: { ...form, ...extra } }) as Res
  if (error) return { ok: false, reason: friendly(error.message) }
  const r = (data ?? {}) as { applied?: boolean; scheduled_for?: string | null; created?: boolean }
  return { ok: true, applied: !!r.applied, scheduled_for: r.scheduled_for ?? null, created: !!r.created }
}

export interface ConnectionForm {
  endpoint: string
  auth_method: AuthMethod
}

export async function saveConnection(
  market: string, form: ConnectionForm, secret: string, mode: 'sandbox' | 'live',
): Promise<Outcome<{ connection: AuthorityConnection }>> {
  const { data, error } = await supabase.rpc('save_tax_authority_connection', {
    p_market: market, p_endpoint: form.endpoint, p_auth_method: form.auth_method,
    p_secret: secret.trim() ? secret : null, p_mode: mode,
  }) as Res
  if (error) return { ok: false, reason: friendly(error.message) }
  return { ok: true, connection: data as AuthorityConnection }
}

export async function testConnection(market: string): Promise<{ ok: boolean; detail: string; checks: string[] }> {
  const { data, error } = await supabase.rpc('test_tax_authority_connection', { p_market: market }) as Res
  if (error) return { ok: false, detail: friendly(error.message), checks: [] }
  const r = (data ?? {}) as { ok?: boolean; detail?: string; checks?: string[] }
  return { ok: !!r.ok, detail: r.detail ?? '', checks: r.checks ?? [] }
}

export async function pauseAuthority(market: string, reason: string): Promise<Outcome> {
  const { error } = await supabase.rpc('pause_tax_authority', { p_market: market, p_reason: reason }) as Res
  return error ? { ok: false, reason: friendly(error.message) } : { ok: true }
}

/** Sent: cleared or recorded as not required. Held: still waiting after the resume. */
export async function resumeAuthority(market: string): Promise<Outcome<{ sent: number; held: number }>> {
  const { data, error } = await supabase.rpc('resume_tax_authority', { p_market: market }) as Res
  if (error) return { ok: false, reason: friendly(error.message) }
  const r = (data ?? {}) as { sent?: number; held?: number }
  return { ok: true, sent: Number(r.sent ?? 0), held: Number(r.held ?? 0) }
}

/** Drops the scheduled change and nothing else: no form values travel with it. */
export async function discardScheduledChange(market: string): Promise<Outcome> {
  const { error } = await supabase.rpc('save_tax_regime', { p: { market, discard_pending: true } }) as Res
  return error ? { ok: false, reason: friendly(error.message) } : { ok: true }
}
