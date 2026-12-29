/* What notify-dispatch and notify-webhook do, with the database and the
   network passed in, so the order of checks is tested in Vitest: the
   signature before the body is used (a path token before it is even read),
   the operator check before an on-demand send, and the dispatch's claim
   limit and time budget. The Edge Functions only wire these to Supabase. */
import { safeEqual, bearer } from '../crypto.ts'
import { routeOf, secretNames, webhookStatus } from './adapter.ts'
import type { Payload, Gateway, SendResult, MappedReceipt } from './adapter.ts'
import { adapterFor } from './index.ts'
import { snsCertUrlOk } from './ses.ts'
import { hostAllowed } from './hosts.ts'

const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } })

/* --------------------------------------------------------------- webhook -- */

export interface WebhookDeps {
  gateway(channel: string): Promise<{ adapter: string | null; mode: string } | null>
  secret(name: string): Promise<string | null>
  rejected(channel: string): Promise<void>
  ingest(channel: string, receipt: MappedReceipt): Promise<{ state: string | null; error: boolean }>
  /** The public URL the provider signed (the function sits behind a proxy). */
  publicUrl(channel: string, search: string): string
  fetcher?: typeof fetch
}

export async function handleWebhook(req: Request, d: WebhookDeps): Promise<Response> {
  const url = new URL(req.url)
  const route = routeOf(url.pathname)
  if (!route) return json(404, { error: 'Expected /notify-webhook/<channel_id>/receipt' })
  const gw = await d.gateway(route.channel)
  const adapter = gw && gw.mode === 'live' ? adapterFor(gw.adapter) : null
  if (!adapter) return json(404, { error: 'Unknown gateway' })
  const publicUrl = d.publicUrl(route.channel, url.search)

  if (req.method === 'GET') {
    if (adapter.id !== 'meta_whatsapp' || url.searchParams.get('hub.mode') !== 'subscribe') return json(405, { error: 'POST only' })
    const token = await d.secret(secretNames(route.channel).verify)
    if (!token || !safeEqual(url.searchParams.get('hub.verify_token') ?? '', token)) {
      await d.rejected(route.channel)
      return json(401, { error: 'Verify token does not match' })
    }
    return new Response(url.searchParams.get('hub.challenge') ?? '', { status: 200 })
  }
  if (req.method !== 'POST') return json(405, { error: 'POST only' })

  const secret = await d.secret(secretNames(route.channel).webhook)
  /* A path token is checked before the body is read; a body signature needs
     the raw bytes, and nothing is parsed before it passes. */
  const pathToken = adapter.id === 'route_mobile'
  if (!secret || (pathToken && !(await adapter.verify(req.headers, '', publicUrl, secret)))) {
    await d.rejected(route.channel)
    return json(401, { error: 'Signature does not match' })
  }
  const raw = await req.text()
  if (!pathToken && !(await adapter.verify(req.headers, raw, publicUrl, secret, d.fetcher))) {
    await d.rejected(route.channel)
    return json(401, { error: 'Signature does not match' })
  }

  if (adapter.id === 'ses') {
    let m: { Type?: string; SubscribeURL?: string } = {}
    try { m = JSON.parse(raw) } catch { /* verified above, so it parses */ }
    if (m.Type === 'SubscriptionConfirmation' && m.SubscribeURL) {
      const sub = new URL(m.SubscribeURL)
      if (sub.protocol !== 'https:' || !snsCertUrlOk(`https://${sub.hostname}/x.pem`)) return json(400, { error: 'Not an SNS host' })
      const r = await (d.fetcher ?? fetch)(m.SubscribeURL)
      return json(r.ok ? 200 : 502, { confirmed: r.ok })
    }
  }

  const states: string[] = []
  for (const rc of adapter.mapReceipt(raw, req.headers, publicUrl)) {
    const r = await d.ingest(route.channel, rc)
    if (r.error) return json(500, { error: 'The receipt could not be recorded' })
    states.push(String(r.state))
  }
  return json(states.every(s => webhookStatus(s) === 200) ? 200 : 500, { receipts: states.length, states })
}

/* -------------------------------------------------------------- dispatch -- */

/** Cron (x-dispatch-secret, constant time) or an operator's session for one log id. */
export async function authorizeDispatch(req: Request, expected: string, isOperator: (jwt: string) => Promise<boolean>):
  Promise<{ ok: true; only: string | null } | { ok: false; status: number; error: string }> {
  const given = req.headers.get('x-dispatch-secret')
  if (given !== null) {
    return expected && safeEqual(given, expected) ? { ok: true, only: null } : { ok: false, status: 403, error: 'Forbidden' }
  }
  const jwt = bearer(req.headers.get('authorization'))
  if (!jwt) return { ok: false, status: 401, error: 'Sign in' }
  if (!(await isOperator(jwt))) return { ok: false, status: 403, error: 'Only the marketplace operator sends on demand' }
  let body: { log_id?: unknown } = {}
  try { body = await req.json() } catch { return { ok: false, status: 400, error: 'Send { "log_id": "…" }' } }
  if (typeof body.log_id !== 'string' || !/^[A-Za-z0-9_-]{4,80}$/.test(body.log_id)) return { ok: false, status: 400, error: 'Send { "log_id": "…" }' }
  return { ok: true, only: body.log_id }
}

export interface DueMessage { id: string; channel_id: string; kind: string; adapter: string | null; attempts: number }
export interface DuePing { channel_id: string; adapter: string | null }

export interface DispatchDeps {
  payload(id: string): Promise<Payload | null>
  /** The gateway with its key from Vault, or null when no key is set. */
  gateway(channel: string): Promise<Gateway | null>
  markSent(id: string, r: SendResult): Promise<string | null>
  markPing(channel: string, r: { ok: boolean; httpStatus: number; error?: string; ms?: number }): Promise<void>
  release(ids: string[]): Promise<void>
  now(): number
}

export const DISPATCH_BUDGET_MS = 50_000
/** Adapters that send to the saved endpoint, so the key follows it. */
export const CONFIGURABLE_HOST = new Set(['route_mobile', 'meta_whatsapp'])
export const DISPATCH_LIMIT = 25

/** Sends what was claimed until the budget runs out, then hands the rest back. */
export async function runDispatch(messages: DueMessage[], pings: DuePing[], d: DispatchDeps, budgetMs = DISPATCH_BUDGET_MS) {
  const started = d.now()
  const gateways = new Map<string, Gateway | null>()
  const gatewayOf = async (c: string) => {
    if (!gateways.has(c)) gateways.set(c, await d.gateway(c))
    return gateways.get(c) ?? null
  }
  const results: { id: string; state: string }[] = []
  const left: string[] = []
  for (const m of messages.slice(0, DISPATCH_LIMIT)) {
    if (d.now() - started > budgetMs) { left.push(m.id); continue }
    const adapter = adapterFor(m.adapter)
    let answer: SendResult
    const p = adapter ? await d.payload(m.id) : null
    const g = adapter ? await gatewayOf(m.channel_id) : null
    if (!adapter) answer = { ok: false, httpStatus: 0, permanent: true, error: `No adapter for ${m.adapter ?? 'this gateway'}` }
    else if (!p) answer = { ok: false, httpStatus: 0, permanent: false, error: 'The payload could not be built' }
    else if (p.error) answer = { ok: false, httpStatus: 0, permanent: true, error: p.error, providerStatus: 'payload' }
    else if (!g) answer = { ok: false, httpStatus: 0, permanent: false, error: `No key in Vault (${secretNames(m.channel_id).api})` }
    /* Twilio, SendGrid, SES and FCM call fixed hosts whatever is saved; only
       the adapters that call the saved endpoint need it on the provider host. */
    else if (CONFIGURABLE_HOST.has(m.adapter!) && !hostAllowed(m.adapter!, g.endpoint)) {
      answer = { ok: false, httpStatus: 0, permanent: false, error: 'The endpoint is not an https address on the provider\'s own host' }
    }
    else answer = await adapter.send(p, g)
    results.push({ id: m.id, state: String((await d.markSent(m.id, answer)) ?? (answer.ok ? 'sent' : 'queued')) })
  }
  left.push(...messages.slice(DISPATCH_LIMIT).map(m => m.id))
  if (left.length) await d.release(left)
  for (const p of pings) {
    if (d.now() - started > budgetMs) break
    const adapter = adapterFor(p.adapter)
    const g = await gatewayOf(p.channel_id)
    const r = !adapter ? { ok: false, httpStatus: 0, error: 'No adapter' }
      : !g ? { ok: false, httpStatus: 0, error: `No key in Vault (${secretNames(p.channel_id).api})` }
      : await adapter.ping(g)
    await d.markPing(p.channel_id, r)
  }
  return { sent: results.length, released: left.length, results }
}

export { json }
