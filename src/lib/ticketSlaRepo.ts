/* Reads and writes for ticket SLAs (spec 24). Rules live in ticketSla.ts.

   Every read treats a database the migration has not reached as "not
   available" rather than as an error, so the screens look and work as they
   did before it. */

import { supabase } from './supabase'
import { isMissing } from './priceBookPayload'
import type {
  TicketSla, EscalationEvent, EscalationStep, TicketingConnection, OutboxRow, SlaPolicy, AuthMethod, SlaState,
} from './ticketSla'

export interface SlaBook {
  /** False before the migration: the screen shows what it always did. */
  available: boolean
  rows: Record<string, TicketSla>
  escalations: EscalationEvent[]
  matrix: EscalationStep[]
  connection: TicketingConnection | null
  outbox: OutboxRow[]
  policies: SlaPolicy[]
  error?: string
}

export const NO_SLA: SlaBook = {
  available: false, rows: {}, escalations: [], matrix: [], connection: null, outbox: [], policies: [],
}

type Res = { data: unknown; error: { code?: string; message?: string } | null; status?: number }

export async function loadSlaBook(): Promise<SlaBook> {
  const [rows, esc, matrix, conn, outbox, policies] = await Promise.all([
    supabase.from('ticket_sla').select('*'),
    supabase.from('ticket_escalations').select('*').order('at', { ascending: false }),
    supabase.from('ticket_escalation_matrix').select('*').order('priority').order('level'),
    supabase.from('ticketing_connection').select('*').eq('id', 1).maybeSingle(),
    /* Recent requests (30 days, at most 500), so the latest one per ticket
       says whether it is still waiting, was confirmed, or was not. */
    supabase.from('ticketing_outbox').select('*')
      .gte('requested_at', new Date(Date.now() - 30 * 86400000).toISOString())
      .order('requested_at', { ascending: false }).limit(500),
    supabase.from('support_sla').select('priority, label, respond_mins, resolve_mins').order('sort_order'),
  ]) as Res[]
  if (rows.error && isMissing(rows.error, rows.status)) return NO_SLA
  const errors = [rows, esc, matrix, conn, outbox, policies]
    .filter(r => r.error && !isMissing(r.error, r.status))
    .map(r => r.error?.message ?? 'unknown error')
  const byTicket: Record<string, TicketSla> = {}
  for (const r of (rows.data ?? []) as TicketSla[]) byTicket[r.ticket_id] = r
  return {
    available: true,
    rows: byTicket,
    escalations: (esc.data ?? []) as EscalationEvent[],
    matrix: (matrix.data ?? []) as EscalationStep[],
    connection: (conn.data ?? null) as TicketingConnection | null,
    outbox: (outbox.data ?? []) as OutboxRow[],
    policies: (policies.data ?? []) as SlaPolicy[],
    ...(errors.length ? { error: `Some SLA figures did not load (${errors.join('; ')}).` } : {}),
  }
}

export type EscalateResult =
  | { ok: true; mode: 'outbox'; system: string; level: number }
  | { ok: true; mode: 'local'; level: number | null; to?: string | null }
  | { ok: false; reason: string }

/**
 * The Escalate button. With a live central system the request goes to its
 * outbox and waits for the next sync; without one it escalates here. Before the
 * migration it does what the console always did: sets the flag on the ticket.
 */
export async function requestEscalation(ticketId: string, reason?: string): Promise<EscalateResult> {
  const { data, error, status } = await supabase.rpc('request_ticket_escalation', {
    p_ticket: ticketId, p_reason: reason ?? null,
  }) as Res
  if (error && isMissing(error, status)) {
    const res = await supabase.from('support_tickets').update({
      escalated: true, escalated_at: new Date().toISOString(),
    }).eq('id', ticketId) as Res
    if (res.error) return { ok: false, reason: res.error.message ?? 'Not escalated.' }
    return { ok: true, mode: 'local', level: null }
  }
  if (error) return { ok: false, reason: friendly(error.message) }
  const r = (data ?? {}) as { mode?: string; system?: string; level?: number; to?: string | null }
  if (r.mode === 'outbox') return { ok: true, mode: 'outbox', system: r.system ?? 'the ticketing system', level: r.level ?? 1 }
  return { ok: true, mode: 'local', level: r.level ?? null, to: r.to ?? null }
}

export interface ConnectionForm {
  system_name: string
  base_url: string
  auth_method: AuthMethod
}

export async function saveConnection(
  form: ConnectionForm, secret: string, mode: 'sandbox' | 'live',
): Promise<{ ok: true; connection: TicketingConnection } | { ok: false; reason: string }> {
  const { data, error } = await supabase.rpc('save_ticketing_connection', {
    p_system: form.system_name, p_base_url: form.base_url, p_auth_method: form.auth_method,
    p_secret: secret.trim() ? secret : null, p_mode: mode,
  }) as Res
  if (error) return { ok: false, reason: friendly(error.message) }
  return { ok: true, connection: data as TicketingConnection }
}

export async function testConnection(): Promise<{ ok: boolean; detail: string; checks: string[] }> {
  const { data, error } = await supabase.rpc('test_ticketing_connection') as Res
  if (error) return { ok: false, detail: friendly(error.message), checks: [] }
  const r = (data ?? {}) as { ok?: boolean; detail?: string; checks?: string[] }
  return { ok: !!r.ok, detail: r.detail ?? '', checks: r.checks ?? [] }
}

/** Sandbox only: one sample central payload for one ticket. */
export async function demoSync(ticketId: string): Promise<{ ok: true; result: string } | { ok: false; reason: string }> {
  const { data, error } = await supabase.rpc('demo_ticket_sla_sync', { p_ticket: ticketId }) as Res
  if (error) return { ok: false, reason: friendly(error.message) }
  return { ok: true, result: ((data ?? {}) as { result?: string }).result ?? 'applied' }
}

export async function loadConnection(): Promise<{ available: boolean; connection: TicketingConnection | null; error?: string }> {
  const { data, error, status } = await supabase.from('ticketing_connection').select('*').eq('id', 1).maybeSingle() as Res
  if (error && isMissing(error, status)) return { available: false, connection: null }
  if (error) return { available: true, connection: null, error: error.message }
  return { available: true, connection: (data ?? null) as TicketingConnection | null }
}

/** The escalation ladder per priority, read-only here. Empty before the migration. */
export async function loadMatrix(): Promise<EscalationStep[]> {
  const { data, error } = await supabase.from('ticket_escalation_matrix').select('*')
    .order('priority').order('level') as Res
  if (error) return []
  return (data ?? []) as EscalationStep[]
}

/** What a requester may read: due times and the state of their own tickets. */
export interface RequesterSla {
  ticket_id: string
  respond_due_at: string | null
  responded: boolean
  resolve_due_at: string | null
  state: SlaState
  source: 'central' | 'local_estimate'
}

export async function loadRequesterSla(): Promise<Record<string, RequesterSla>> {
  const { data, error } = await supabase.from('ticket_sla_requester').select('*') as Res
  if (error) return {}
  const out: Record<string, RequesterSla> = {}
  for (const r of (data ?? []) as RequesterSla[]) out[r.ticket_id] = r
  return out
}

function friendly(message?: string): string {
  const m = (message ?? '').replace(/^.*?\bERROR:\s*/i, '').trim()
  if (/row-level security|permission denied/i.test(m)) return 'You are not allowed to do that.'
  return m || 'That did not work.'
}
