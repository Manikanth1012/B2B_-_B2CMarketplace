/* The payment provider adapter interface (spec 38 part 2), and the signed
 * sandbox PSP that the tests use.
 *
 * Pure TypeScript with Web APIs only (crypto.subtle, TextEncoder), so Vitest
 * tests it and the payment-webhook Edge Function imports it. A real provider
 * is a new adapter in this folder, a `payment_providers` row, its webhook
 * secret in Vault (payment_webhook_<psp>) and its origin in the CSP; nothing
 * else changes. No live PSP is chosen yet.
 *
 * What an adapter passes on (`PaymentEvent`, the shape ingest_payment_event
 * takes) carries no card number and no personal data: a card is its brand
 * and last four, a UPI ID is masked, a mobile number is its last four.
 */
import { hmac, safeEqual, toHex } from '../crypto.ts'

/** What ingest_payment_event takes. */
export interface PaymentEvent {
  psp: string
  event_id: string
  kind: 'payment' | 'setup'
  occurred_at: string
  /* payment */
  outcome?: 'succeeded' | 'failed' | 'cancelled' | 'expired'
  attempt_id?: string
  amount?: number
  currency?: string
  psp_payment_id?: string
  reason?: string
  instrument?: { brand?: string; last4?: string; handle?: string }
  tenure_months?: number
  instalment?: number
  /* setup (a saved card) */
  user_id?: string
  token?: string
  brand?: string
  last4?: string
  exp_month?: number
  exp_year?: number
}

export type Verdict = { ok: true } | { ok: false; why: 'missing' | 'malformed' | 'stale' | 'mismatch' | 'no_secret' }

export interface PaymentAdapter {
  psp: string
  /** Checks the provider's signature over the raw body, in constant time, inside the replay window. */
  verify(headers: Headers, rawBody: string, secret: string, now?: number): Promise<Verdict>
  /** The provider's event in our shape, or null for an event we do not act on. */
  map(body: unknown): PaymentEvent | null
}

/** Five minutes either side: an older (or future-dated) signature is refused. */
export const REPLAY_WINDOW_SECONDS = 300

export async function hmacSha256Hex(secret: string, message: string): Promise<string> {
  return toHex(await hmac('SHA-256', secret, message))
}

/* ------------------------------------------------------ the sandbox PSP -- */

export const SANDBOX_SIGNATURE_HEADER = 'x-sandbox-psp-signature'

/** `t=<unix seconds>,v1=<hex HMAC-SHA256 of "<t>.<raw body>">`. */
export async function sandboxSign(rawBody: string, secret: string, now = Date.now()): Promise<string> {
  const t = Math.floor(now / 1000)
  return `t=${t},v1=${await hmacSha256Hex(secret, `${t}.${rawBody}`)}`
}

export async function verifySandboxSignature(headers: Headers, rawBody: string, secret: string, now = Date.now()): Promise<Verdict> {
  if (!secret) return { ok: false, why: 'no_secret' }
  const h = headers.get(SANDBOX_SIGNATURE_HEADER)
  if (!h) return { ok: false, why: 'missing' }
  const parts = new Map<string, string>()
  for (const p of h.split(',')) {
    const i = p.indexOf('=')
    if (i > 0) parts.set(p.slice(0, i).trim(), p.slice(i + 1).trim())
  }
  const t = Number(parts.get('t'))
  const v1 = parts.get('v1') ?? ''
  if (!Number.isInteger(t) || !/^[0-9a-f]+$/i.test(v1)) return { ok: false, why: 'malformed' }
  if (Math.abs(now / 1000 - t) > REPLAY_WINDOW_SECONDS) return { ok: false, why: 'stale' }
  const want = await hmacSha256Hex(secret, `${t}.${rawBody}`)
  /* safeEqual takes the same time whatever the lengths and wherever they differ. */
  return safeEqual(want, v1.toLowerCase()) ? { ok: true } : { ok: false, why: 'mismatch' }
}

const OUTCOMES: Record<string, PaymentEvent['outcome']> = {
  'payment.succeeded': 'succeeded',
  'payment.failed': 'failed',
  'payment.cancelled': 'cancelled',
  'payment.expired': 'expired',
}

const str = (v: unknown, max = 200): string | undefined =>
  typeof v === 'string' && v.trim() !== '' && v.length <= max ? v.trim() : undefined
const num = (v: unknown): number | undefined => {
  const n = typeof v === 'number' ? v : typeof v === 'string' && v.trim() !== '' ? Number(v) : NaN
  return Number.isFinite(n) ? n : undefined
}
const four = (v: unknown): string | undefined => {
  const s = typeof v === 'string' ? v.trim() : typeof v === 'number' ? String(v) : ''
  return /^[0-9]{4}$/.test(s) ? s : undefined
}
const lastFour = (v: unknown): string | undefined => {
  const d = (typeof v === 'string' ? v : '').replace(/\D/g, '')
  return d.length >= 4 ? d.slice(-4) : undefined
}
const maskVpa = (v: unknown): string | undefined => {
  const s = typeof v === 'string' ? v.trim() : ''
  if (!s.includes('@')) return undefined
  const [local, domain] = s.split('@')
  return `${local.slice(0, 3)}…@${domain ?? ''}`
}

/**
 * The sandbox PSP's events:
 *   { id, type: 'payment.succeeded' | 'payment.failed' | 'payment.cancelled'
 *     | 'payment.expired' | 'setup.completed', created: ISO time,
 *     data: { attempt_id, payment_id, amount, currency, reason,
 *             method: { brand, last4, vpa, msisdn, bank }, tenure_months,
 *             instalment, customer, token, exp_month, exp_year } }
 * Only what ingest_payment_event needs is kept: a card number, a full UPI ID
 * or a full mobile number never leaves this function.
 */
export function mapSandboxEvent(body: unknown): PaymentEvent | null {
  if (!body || typeof body !== 'object') return null
  const b = body as Record<string, unknown>
  const id = str(b.id)
  const type = str(b.type, 40)
  const d = (b.data && typeof b.data === 'object' ? b.data : {}) as Record<string, unknown>
  if (!id || !type) return null
  const occurred_at = str(b.created, 40) ?? new Date().toISOString()
  if (type === 'setup.completed') {
    const user_id = str(d.customer, 64)
    const token = str(d.token)
    const brand = str(d.brand, 32)
    const last4 = four(d.last4)
    const exp_month = num(d.exp_month)
    const exp_year = num(d.exp_year)
    if (!user_id || !token || !brand || !last4 || !exp_month || !exp_year) return null
    return { psp: 'sandbox', event_id: id, kind: 'setup', occurred_at, user_id, token, brand, last4, exp_month, exp_year }
  }
  const outcome = OUTCOMES[type]
  if (!outcome) return null
  const amount = num(d.amount)
  const currency = str(d.currency, 3)?.toUpperCase()
  if (amount === undefined || !currency) return null
  const m = (d.method && typeof d.method === 'object' ? d.method : {}) as Record<string, unknown>
  const handle = maskVpa(m.vpa) ?? lastFour(m.msisdn) ?? str(m.bank, 60)
  const instrument = { ...(str(m.brand, 32) ? { brand: str(m.brand, 32) } : {}), ...(four(m.last4) ? { last4: four(m.last4) } : {}), ...(handle ? { handle } : {}) }
  const event: PaymentEvent = {
    psp: 'sandbox', event_id: id, kind: 'payment', occurred_at, outcome,
    amount, currency,
    ...(str(d.attempt_id, 64) ? { attempt_id: str(d.attempt_id, 64) } : {}),
    ...(str(d.payment_id) ? { psp_payment_id: str(d.payment_id) } : {}),
    ...(str(d.reason, 300) ? { reason: str(d.reason, 300) } : {}),
    ...(Object.keys(instrument).length ? { instrument } : {}),
    ...(num(d.tenure_months) !== undefined ? { tenure_months: num(d.tenure_months) } : {}),
    ...(num(d.instalment) !== undefined ? { instalment: num(d.instalment) } : {}),
  }
  return event
}

export const sandboxPsp: PaymentAdapter = {
  psp: 'sandbox',
  verify: (headers, rawBody, secret, now) => verifySandboxSignature(headers, rawBody, secret, now),
  map: mapSandboxEvent,
}

export const PAYMENT_ADAPTERS: Record<string, PaymentAdapter> = { sandbox: sandboxPsp }

export function paymentAdapterFor(psp: string): PaymentAdapter | null {
  return Object.prototype.hasOwnProperty.call(PAYMENT_ADAPTERS, psp) ? PAYMENT_ADAPTERS[psp] : null
}

/** /functions/v1/payment-webhook/<psp>. */
export function pspOf(pathname: string): string | null {
  const m = /\/payment-webhook\/([a-z][a-z0-9_]{1,31})\/?$/.exec(pathname)
  return m ? m[1] : null
}

/** The Vault name of a provider's webhook secret. */
export function paymentSecretName(psp: string): string {
  return `payment_webhook_${psp}`
}
