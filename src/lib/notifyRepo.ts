/* Reads and writes for delivery (spec 37, phase 1). Rules live in notify.ts.

   Before migration 20261224100000 every read reports `available: false`, so
   the screens look as they did. Keys are never read or sent from here: the
   screens show hints only, and every write is a definer function. */

import { supabase } from './supabase'
import { isMissing } from './basketRepo'

type WireError = { code?: string; message?: string } | null
const msg = (e: WireError) => (e?.message ?? 'unknown error').replace(/^.*?\bERROR:\s*/i, '').trim()
export type Done = { ok: true; note?: string } | { ok: false; reason: string }

export interface DeliveryGateway {
  id: string; name: string; kind: string | null; transport: string; protocol: string; sender: string
  enabled: boolean; is_primary: boolean; has_receipt: boolean; mode: 'sandbox' | 'live'; adapter: string | null
  webhook_token_hint: string | null; sort_order: number; note: string | null
}
export interface DeliveryIntegration {
  channel_id: string; endpoint: string | null; port: number | null; auth_mode: string; auth_user: string | null
  secret_hint: string | null; secret_set_on: string | null; sender_registry: string | null; sender_ref: string | null
  sender_ok: boolean; dlr_url: string | null; timeout_ms: number; retry_attempts: number; retry_backoff: string
  retry_after_ms: number; failover_id: string | null; status: string; last_test_at: string | null
  last_test_ms: number | null; last_test_note: string | null; note: string | null
}
export interface Health {
  channel_id: string; sent_24h: number; delivered_24h: number; failed_24h: number; delivery_rate_24h: number | null
  sent_7d: number; delivered_7d: number; failed_7d: number; delivery_rate_7d: number | null
  median_latency_s_24h: number | null; last_receipt_at: string | null; last_error: string | null
  circuit: 'open' | 'closed'; webhook_rejected: number; unmapped_24h: number
}
export interface CostRow {
  channel_id: string; gateway: string; kind_id: string; destination: string | null; month: string
  estimate_currency: string | null; estimate: number; billed_currency: string | null; billed: number | null
  messages: number; sandbox_messages: number
}
export interface LiveRate { channel_id: string; destination: string; currency: string; unit_rate: number }
export interface Attempt { attempt_no: number; channel_id: string | null; at: string; ms: number | null; http_status: number | null
  provider_code: string | null; error: string | null; permanent: boolean; ok: boolean; sandbox: boolean }
export interface Receipt { event_id: string; provider_status: string | null; mapped_status: string | null; outcome: string; received_at: string; duplicates: number }

export interface DeliveryBook {
  available: boolean
  mode: 'sandbox' | 'live'
  gateways: DeliveryGateway[]
  integrations: DeliveryIntegration[]
  health: Health[]
  costs: CostRow[]
  rates: LiveRate[]
  rules: { id: string; enabled: boolean; kinds: string[] }[]
  /** Whether each live gateway's keys are in Vault (booleans only). */
  keys: { channel_id: string; api: boolean; webhook: boolean }[]
  /** Today's rows, for the KPIs: state, not_before, cost. */
  today: { state: string; not_before: string | null; sandbox: boolean }[]
  error?: string
}

const INTEGRATION_COLS = 'channel_id,endpoint,port,auth_mode,auth_user,secret_hint,secret_set_on,sender_registry,sender_ref,'
  + 'sender_ok,dlr_url,timeout_ms,retry_attempts,retry_backoff,retry_after_ms,failover_id,status,last_test_at,last_test_ms,'
  + 'last_test_note,note'

export async function loadDeliveryBook(): Promise<DeliveryBook> {
  const empty: DeliveryBook = { available: false, mode: 'sandbox', gateways: [], integrations: [], health: [], costs: [], rates: [], rules: [], keys: [], today: [] }
  let s: { data: unknown; error: WireError }
  try {
    s = await supabase.from('notify_settings').select('mode').maybeSingle()
  } catch {
    /* No client or no answer: the screens fall back to how they were. */
    return empty
  }
  if (s.error) return isMissing(s.error) ? empty : { ...empty, error: msg(s.error) }
  const since = new Date(); since.setHours(0, 0, 0, 0)
  const month = new Date().toISOString().slice(0, 7) + '-01'
  const [g, ci, h, c, r, ru, t, k] = await Promise.all([
    supabase.from('operator_channels').select('id,name,kind,transport,protocol,sender,enabled,is_primary,has_receipt,mode,adapter,webhook_token_hint,sort_order,note').order('sort_order'),
    supabase.from('channel_integration').select(INTEGRATION_COLS),
    supabase.from('notify_channel_health').select('*'),
    supabase.from('notify_cost_by_provider').select('*').gte('month', month),
    supabase.from('channel_rate').select('channel_id,destination,currency,unit_rate').is('effective_to', null),
    supabase.from('notification_rules').select('id,enabled,kinds'),
    supabase.from('notification_log').select('state,not_before,sandbox').gte('sent_at', since.toISOString()).limit(5000),
    supabase.rpc('notify_key_status'),
  ])
  const errors = [g, ci, h, c, r, ru, t].filter(x => x.error).map(x => msg(x.error))
  return {
    available: true,
    mode: ((s.data as { mode?: string } | null)?.mode === 'live' ? 'live' : 'sandbox'),
    gateways: (g.data ?? []) as DeliveryGateway[],
    integrations: (ci.data ?? []) as unknown as DeliveryIntegration[],
    health: (h.data ?? []) as Health[],
    costs: (c.data ?? []) as CostRow[],
    rates: (r.data ?? []) as LiveRate[],
    rules: (ru.data ?? []) as DeliveryBook['rules'],
    today: (t.data ?? []) as DeliveryBook['today'],
    keys: (k.data ?? []) as DeliveryBook['keys'],
    ...(errors.length ? { error: `Some of this did not load (${errors.join('; ')}).` } : {}),
  }
}

async function rpc<T>(name: string, args: Record<string, unknown>): Promise<{ ok: true; data: T } | { ok: false; reason: string }> {
  const { data, error } = await supabase.rpc(name, args)
  if (error) return { ok: false, reason: isMissing(error) ? 'Delivery is not set up yet. Apply migration 20261224100000 first.' : msg(error) }
  return { ok: true, data: data as T }
}

export async function saveMode(mode: 'sandbox' | 'live'): Promise<Done> {
  const r = await rpc('save_notify_mode', { p_mode: mode })
  return r.ok ? { ok: true, note: mode === 'live' ? 'Live: messages now go to the providers.' : 'Sandbox: nothing leaves the platform.' } : r
}

export async function testConnection(channel: string, by: string): Promise<Done> {
  const r = await rpc<{ ok: boolean; detail: string; pending?: boolean }>('test_channel', { p_channel: channel, p_by: by })
  if (!r.ok) return r
  return r.data.ok ? { ok: true, note: r.data.detail } : { ok: false, reason: r.data.detail }
}

export async function saveIntegration(p: Record<string, unknown>): Promise<Done> {
  const r = await rpc('save_channel_integration', { p })
  return r.ok ? { ok: true, note: 'Saved. Test the connection to verify it.' } : r
}

export async function loadTestRecipients(): Promise<{ user_id: string; label: string; persona: string }[]> {
  const r = await rpc<{ user_id: string; label: string; persona: string }[]>('notify_test_recipients', {})
  return r.ok ? r.data ?? [] : []
}

/** A test message; a live one is sent at once by notify-dispatch rather than waiting for the minute. */
export async function testSend(channel: string, user: string): Promise<Done> {
  const r = await rpc<{ log_id: string; state: string; sandbox: boolean }>('notify_test_send', { p_channel: channel, p_user: user })
  if (!r.ok) return r
  if (r.data.sandbox) return { ok: true, note: `Sandbox: ${r.data.state}. The next minutes deliver it.` }
  const { data, error } = await supabase.functions.invoke('notify-dispatch', { body: { log_id: r.data.log_id } })
  if (error) return { ok: true, note: 'Queued. notify-dispatch did not answer, so it goes with the next scheduled run.' }
  const state = ((data as { results?: { id: string; state: string }[] } | null)?.results ?? [])
    .find(x => x.id === r.data.log_id)?.state
  if (state === 'sent' || state === 'delivered') return { ok: true, note: 'The provider accepted it. The receipt shows on the delivery log.' }
  if (state === 'failed') return { ok: false, reason: 'The provider refused it. The reason is on the delivery log.' }
  if (state === 'queued') return { ok: true, note: 'The provider did not take it yet; it is retried. See the delivery log.' }
  return { ok: true, note: 'Queued: it was not ready to send yet (quiet hours, or the gateway is busy).' }
}

/** Enable or disable a gateway, audited (save_gateway_enabled). */
export async function setGatewayEnabled(channel: string, enabled: boolean): Promise<Done> {
  const r = await rpc('save_gateway_enabled', { p_channel: channel, p_enabled: enabled })
  return r.ok ? { ok: true, note: enabled ? 'Enabled.' : 'Disabled: its queue moves to the failover gateway or waits.' } : r
}

export async function retryNotification(id: string): Promise<Done> {
  const r = await rpc('retry_notification', { p_log: id })
  return r.ok ? { ok: true, note: 'Re-queued once.' } : r
}

export async function loadTimeline(id: string): Promise<{ attempts: Attempt[]; receipts: Receipt[] }> {
  const [a, r] = await Promise.all([
    supabase.from('notification_attempts').select('attempt_no,channel_id,at,ms,http_status,provider_code,error,permanent,ok,sandbox').eq('log_id', id).order('attempt_no'),
    supabase.from('notification_receipts').select('event_id,provider_status,mapped_status,outcome,received_at,duplicates').eq('log_id', id).order('received_at'),
  ])
  return { attempts: (a.data ?? []) as Attempt[], receipts: (r.data ?? []) as Receipt[] }
}

/* ------------------------------------------------- the recipient's side -- */

export interface MyStatus {
  available: boolean
  stopped: { kind: string; label: string; source: string; at: string; scope: string }[]
  quiet: { market: string; market_name: string; starts: string; ends: string; classes: string[]; time_zone: string } | null
}

export async function loadMyStatus(): Promise<MyStatus> {
  const { data, error } = await supabase.rpc('my_notify_status')
  if (error) return { available: false, stopped: [], quiet: null }
  const d = (data ?? {}) as { stopped?: MyStatus['stopped']; quiet?: MyStatus['quiet'] }
  return { available: true, stopped: d.stopped ?? [], quiet: d.quiet ?? null }
}

export async function saveMyOptout(kind: string, stop: boolean): Promise<Done> {
  const r = await rpc('save_my_optout', { p_kind: kind, p_stop: stop })
  return r.ok ? { ok: true, note: stop ? 'Stopped. Mandatory messages still reach you another way.' : 'Resumed.' } : r
}

export async function saveMyMarketingConsent(rule: string, kinds: string[]): Promise<Done> {
  const r = await rpc('save_my_marketing_consent', { p_rule: rule, p_kinds: kinds })
  return r.ok ? { ok: true, note: kinds.length ? 'Thank you: your consent is saved with today\'s date.' : 'Consent withdrawn.' } : r
}
