/* The notification adapter interface (spec 37, phase 1).
 *
 * Pure TypeScript with no Deno-only imports, so Vitest tests it and both Edge
 * Functions (notify-dispatch, notify-webhook) import it. One file per
 * provider beside this one; a new provider is a file here plus a gateway row.
 *
 * Calls out:  send(payload) and ping().
 * Calls in:   verify(headers, rawBody, url, secret) and mapReceipt(body).
 *             (mapInbound is phase 3.)
 */

/** What notify_outbound_payload builds at send time. The address is never stored. */
export interface Payload {
  log_id: string
  idempotency_key: string
  kind: 'email' | 'sms' | 'push' | 'whatsapp'
  channel_id: string
  adapter: string
  endpoint?: string
  port?: number
  auth_user?: string
  sender?: string
  timeout_ms?: number
  address?: string
  subject?: string
  body?: string
  whatsapp?: { template: string; language: string; params: string[] }
  /** Which send this is, after the retry. The idempotency key is `<log id>:<attempt>`, and a send lost to a lapsed
      lease reuses its key. It is sent to Twilio as I-Twilio-Idempotency-Token, but Twilio does not document dedup on
      Messages create, and Route Mobile, SES, SendGrid, FCM and Meta take no key: no adapter guarantees dedup, so a
      send a provider accepted but whose answer was lost can arrive twice. */
  attempt?: number
  sandbox?: boolean
  /** Set when the payload cannot be sent (no address, no approved template). */
  error?: string
}

/** The gateway as the adapter needs it, plus the key from Vault and the receipt URL. */
export interface Gateway {
  channel_id: string
  endpoint?: string
  auth_user?: string
  sender?: string
  secret: string
  /** Where the provider should post receipts: …/notify-webhook/<channel>/receipt. */
  receiptUrl?: string
  timeoutMs?: number
}

export interface SendResult {
  ok: boolean
  httpStatus: number
  providerMessageId?: string
  providerStatus?: string
  /** A refusal that will never succeed (an invalid number, a template refused). */
  permanent: boolean
  error?: string
  cost?: number
  costCurrency?: string
  ms?: number
}

export interface PingResult { ok: boolean; httpStatus: number; error?: string; ms?: number }

/** One receipt in the shape notify_ingest_receipt takes. */
export interface MappedReceipt {
  event_id?: string
  provider_message_id: string
  status: string
  at?: string
  cost?: number
  cost_currency?: string
  error?: string
  error_code?: string
}

export type Fetcher = typeof fetch

export interface NotifyAdapter {
  id: string
  send(p: Payload, g: Gateway, fetcher?: Fetcher): Promise<SendResult>
  ping(g: Gateway, fetcher?: Fetcher): Promise<PingResult>
  /** Constant time; false for anything not signed by the provider. */
  verify(headers: Headers, rawBody: string, url: string, secret: string, fetcher?: Fetcher): Promise<boolean>
  /** Zero or more receipts; personal fields are never carried. */
  mapReceipt(rawBody: string, headers: Headers, url: string): MappedReceipt[]
}

/* ------------------------------------------------------------ the rules -- */

/** Whether a failed HTTP answer is worth retrying: a timeout, 408, 429 or a 5xx. */
export function isTransient(httpStatus: number): boolean {
  return httpStatus === 0 || httpStatus === 408 || httpStatus === 429 || httpStatus >= 500
}

/** The retry schedule after the nth failed attempt, in minutes; null after the 5th. */
export function retryDelayMinutes(attempts: number): number | null {
  return ({ 1: 1, 2: 5, 3: 30, 4: 120 } as Record<number, number>)[attempts] ?? null
}

/** A call with a timeout, measured. A network fault or timeout is HTTP 0. */
export async function timed(fetcher: Fetcher, url: string, init: RequestInit, timeoutMs = 10000):
  Promise<{ res: Response | null; ms: number; error?: string }> {
  const started = Date.now()
  const ctl = new AbortController()
  const t = setTimeout(() => ctl.abort(), timeoutMs)
  try {
    const res = await fetcher(url, { ...init, signal: ctl.signal })
    return { res, ms: Date.now() - started }
  } catch (e) {
    return { res: null, ms: Date.now() - started, error: e instanceof Error ? e.message : String(e) }
  } finally {
    clearTimeout(t)
  }
}

export async function readJson(res: Response): Promise<Record<string, unknown>> {
  const text = await res.text()
  try { return text ? JSON.parse(text) as Record<string, unknown> : {} } catch { return { raw: text.slice(0, 300) } }
}

/** Phone numbers and emails out of provider text (the same rule as notify_scrub). */
export function scrub(text: string): string {
  return text
    .replace(/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/g, '[email]')
    .replace(/\+?[0-9](?:[ ().-]?[0-9]){6,}/g, '[number]')
}

/** A failure from a non-2xx answer, permanent unless the status is transient. */
export function failure(httpStatus: number, error: string, ms?: number, providerStatus?: string, permanent?: boolean): SendResult {
  return {
    ok: false, httpStatus, error: scrub(error).slice(0, 300), ms, providerStatus,
    permanent: permanent ?? !isTransient(httpStatus),
  }
}

/* --------------------------------------------------------------- routes -- */

/** /functions/v1/notify-webhook/<channel_id>/receipt */
export function routeOf(pathname: string): { channel: string; route: 'receipt' } | null {
  const m = /\/notify-webhook\/([a-z0-9][a-z0-9-]{1,60})\/(receipt)\/?$/.exec(pathname)
  return m ? { channel: m[1], route: 'receipt' } : null
}

/** 200 for applied, duplicate, stale and unmatched (and unmapped), so providers do not retry forever. */
export function webhookStatus(state: string): number {
  return ['applied', 'duplicate', 'stale', 'unmatched', 'unmapped'].includes(state) ? 200 : 500
}

/** The Vault names of a gateway's secrets. Hyphens are kept: notify_ch-002_api. */
export function secretNames(channel: string): { api: string; webhook: string; verify: string } {
  return { api: `notify_${channel}_api`, webhook: `notify_${channel}_webhook`, verify: `notify_${channel}_verify` }
}

export function parseForm(raw: string): Record<string, string> {
  const out: Record<string, string> = {}
  for (const [k, v] of new URLSearchParams(raw)) out[k] = v
  return out
}
