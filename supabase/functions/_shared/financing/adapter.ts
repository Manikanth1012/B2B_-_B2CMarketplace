/* The financier adapter interface (spec 36), and the sandbox adapter.
 *
 * Pure TypeScript with no Deno-only imports, so Vitest tests it and both Edge
 * Functions (financing-webhook, financing-dispatch) import it. A real
 * financier is a new adapter in this folder plus a connection row; nothing
 * else changes. Uses only Web APIs (fetch, crypto.subtle, TextEncoder) that
 * Deno and Node 20+ both have.
 *
 * The in-database sandbox (`financing_sandbox_run`) answers sandbox calls
 * without any of this; the `sandbox` adapter here is the HTTP shape of the
 * same financier, for testing a deployed dispatcher against a stub.
 */

export type CallKind =
  | 'create_application' | 'accept_offer' | 'cancel' | 'notify_fulfilled' | 'refund'
  | 'early_settlement_quote' | 'status' | 'rate_card' | 'ping'

/** What the dispatcher hands an adapter: the connection and the payload built at send time. */
export interface Call {
  kind: CallKind
  endpoint: string
  merchantId: string | null
  apiSecret: string
  idempotencyKey: string
  payload: Record<string, unknown>
}

/** What the adapter makes of the financier's answer. Only references and links are kept. */
export interface Answer {
  ok: boolean
  httpStatus: number
  error?: string
  response?: { provider_ref?: string; redirect_url?: string }
}

/** A mapped event, in the shape `financing_ingest_event` takes. Personal fields are never carried. */
export interface MappedEvent {
  event_id: string
  type: string
  occurred_at: string
  application_ref?: string
  provider_ref?: string
  provider_status?: string
  decision_category?: 'affordability' | 'identity' | 'credit_history' | 'other'
  decision_reason?: string
  decide_by?: string
  offer?: Record<string, unknown>
  offer_expires_at?: string
  activated_on?: string
  paid_seqs?: number[]
  arrears?: { amount: number; due_on: string }
  payoff?: { amount: number; valid_until: string }
  paid_to_date?: number
  outstanding?: number
  manage_url?: string
  payout?: Record<string, unknown>
}

export interface FinancingAdapter {
  id: string
  /** Calls out. Each one is `send` with a kind; the adapter knows its paths. */
  send(call: Call, fetcher?: typeof fetch): Promise<Answer>
  /** Calls in. */
  verifyWebhook(headers: Headers, rawBody: string, secret: string): Promise<boolean>
  mapEvent(body: unknown): MappedEvent | null
}

/* ------------------------------------------------------------- signing -- */

const hex = (buf: ArrayBuffer) => [...new Uint8Array(buf)].map(b => b.toString(16).padStart(2, '0')).join('')

export async function hmacSha256(secret: string, message: string): Promise<string> {
  const enc = new TextEncoder()
  const key = await crypto.subtle.importKey('raw', enc.encode(secret), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign'])
  return hex(await crypto.subtle.sign('HMAC', key, enc.encode(message)))
}

/** Constant-time comparison of two hex strings. */
export function safeEqual(a: string, b: string): boolean {
  if (a.length !== b.length) return false
  let d = 0
  for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i)
  return d === 0
}

/** Signature header: `t=<unix seconds>,v1=<hex hmac of "t.body">`. Older than five minutes is refused. */
export async function verifySigned(headers: Headers, rawBody: string, secret: string, now = Date.now()): Promise<boolean> {
  const h = headers.get('x-financing-signature') ?? ''
  const parts = Object.fromEntries(h.split(',').map(p => p.trim().split('=') as [string, string]).filter(p => p.length === 2))
  const t = Number(parts.t)
  if (!secret || !parts.v1 || !Number.isFinite(t)) return false
  if (Math.abs(now / 1000 - t) > 300) return false
  return safeEqual(await hmacSha256(secret, `${t}.${rawBody}`), parts.v1)
}

export async function signBody(rawBody: string, secret: string, now = Date.now()): Promise<string> {
  const t = Math.floor(now / 1000)
  return `t=${t},v1=${await hmacSha256(secret, `${t}.${rawBody}`)}`
}

/* ------------------------------------------------------------ the sandbox -- */

const PATHS: Record<CallKind, string> = {
  create_application: '/applications', accept_offer: '/applications/accept', cancel: '/applications/cancel',
  notify_fulfilled: '/plans/activate', refund: '/plans/refund', early_settlement_quote: '/plans/payoff-quote',
  status: '/status', rate_card: '/rate-card', ping: '/ping',
}

const KEEP = new Set(['event_id', 'type', 'occurred_at', 'application_ref', 'provider_ref', 'provider_status', 'decision_category',
  'decision_reason', 'decide_by', 'offer', 'offer_expires_at', 'activated_on', 'paid_seqs', 'arrears', 'payoff', 'paid_to_date',
  'outstanding', 'manage_url', 'payout'])
const CATEGORIES = new Set(['affordability', 'identity', 'credit_history', 'other'])

export const sandboxAdapter: FinancingAdapter = {
  id: 'sandbox',

  async send(call, fetcher = fetch) {
    const url = call.endpoint.replace(/\/$/, '') + PATHS[call.kind]
    try {
      const res = await fetcher(url, {
        method: 'POST',
        headers: {
          'content-type': 'application/json',
          authorization: `Bearer ${call.apiSecret}`,
          'idempotency-key': call.idempotencyKey,
          ...(call.merchantId ? { 'x-merchant-id': call.merchantId } : {}),
        },
        body: JSON.stringify(call.payload),
      })
      const text = await res.text()
      let body: Record<string, unknown> = {}
      try { body = text ? JSON.parse(text) as Record<string, unknown> : {} } catch { body = {} }
      if (!res.ok) return { ok: false, httpStatus: res.status, error: String(body.error ?? text ?? res.statusText).slice(0, 300) }
      return {
        ok: true, httpStatus: res.status,
        response: {
          ...(typeof body.reference === 'string' ? { provider_ref: body.reference } : {}),
          ...(typeof body.redirect_url === 'string' ? { redirect_url: body.redirect_url } : {}),
        },
      }
    } catch (e) {
      return { ok: false, httpStatus: 0, error: e instanceof Error ? e.message : String(e) }
    }
  },

  verifyWebhook(headers, rawBody, secret) {
    return verifySigned(headers, rawBody, secret)
  },

  /* The sandbox's events are already in our shape; anything else is dropped,
     the buyer's own details first among them. */
  mapEvent(body) {
    if (!body || typeof body !== 'object') return null
    const b = body as Record<string, unknown>
    const id = b.event_id ?? b.id
    const type = b.type
    if (typeof id !== 'string' || typeof type !== 'string') return null
    const out: Record<string, unknown> = { event_id: id, type, occurred_at: typeof b.occurred_at === 'string' ? b.occurred_at : new Date().toISOString() }
    for (const [k, v] of Object.entries(b)) if (KEEP.has(k) && !(k in out)) out[k] = v
    if (typeof out.provider_status === 'string') out.provider_status = out.provider_status.trim().toUpperCase()
    if (out.decision_category !== undefined && !CATEGORIES.has(String(out.decision_category))) out.decision_category = 'other'
    return out as unknown as MappedEvent
  },
}

export const ADAPTERS: Record<string, FinancingAdapter> = { sandbox: sandboxAdapter }

export function adapterFor(id: string): FinancingAdapter | null {
  return ADAPTERS[id] ?? null
}

/** The path the webhook is called on: /functions/v1/financing-webhook/<provider>/<market>. */
export function routeOf(pathname: string): { provider: string; market: string } | null {
  const m = /\/financing-webhook\/([a-z][a-z0-9_]{1,30})\/([A-Z]{2})\/?$/.exec(pathname)
  return m ? { provider: m[1], market: m[2] } : null
}

/** What the webhook answers for an ingest state: 200 for applied, duplicate and stale; 422 for the rest. */
export function webhookStatus(state: string): number {
  return state === 'applied' || state === 'duplicate' || state === 'stale' ? 200 : 422
}

/** The Vault names of a connection's secrets. */
export function secretNames(provider: string, market: string): { api: string; webhook: string } {
  const base = `financing_${provider}_${market.toLowerCase()}`
  return { api: `${base}_api`, webhook: `${base}_webhook` }
}
