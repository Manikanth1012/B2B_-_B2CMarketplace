// notify-dispatch (spec 37, phase 1). Deno, JWT verification kept.
//
// Two callers:
//   - cron, every minute, with x-dispatch-secret: $NOTIFY_DISPATCH_SECRET
//     (compared in constant time): sends up to 200 due rows and the queued
//     provider pings;
//   - an operator's session JWT with { "log_id": "…" } (Test send): the
//     caller's own client must answer notify_is_operator(), and only that row
//     is sent.
// The payload is built at send time by notify_outbound_payload (the address
// read through the _protected views) and never stored or logged. Keys come
// from Vault through notify_secret. Sandbox rows are answered inside the
// database by the notify-tick cron job and never reach this function.
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.45.4'
import { adapterFor, secretNames } from '../_shared/notify/index.ts'
import type { Payload, Gateway } from '../_shared/notify/index.ts'
import { safeEqual, bearer } from '../_shared/crypto.ts'

interface DueMessage { id: string; channel_id: string; kind: string; adapter: string | null; attempts: number }
interface DuePing { channel_id: string; adapter: string | null }

const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } })

Deno.serve(async (req: Request) => {
  if (req.method !== 'POST') return json(405, { error: 'POST only' })
  const url = Deno.env.get('SUPABASE_URL')!
  const expected = Deno.env.get('NOTIFY_DISPATCH_SECRET') ?? ''
  const given = req.headers.get('x-dispatch-secret')

  let only: string | null = null
  if (given !== null) {
    if (!expected || !safeEqual(given, expected)) return json(403, { error: 'Forbidden' })
  } else {
    /* On demand: an operator, checked through their own client. */
    const jwt = bearer(req.headers.get('authorization'))
    if (!jwt) return json(401, { error: 'Sign in' })
    const caller = createClient(url, Deno.env.get('SUPABASE_ANON_KEY')!, {
      auth: { persistSession: false }, global: { headers: { Authorization: `Bearer ${jwt}` } },
    })
    const { data: isOp } = await caller.rpc('notify_is_operator')
    if (isOp !== true) return json(403, { error: 'Only the marketplace operator sends on demand' })
    let body: { log_id?: unknown } = {}
    try { body = await req.json() } catch { return json(400, { error: 'Send { "log_id": "…" }' }) }
    if (typeof body.log_id !== 'string' || !/^[A-Za-z0-9_-]{4,80}$/.test(body.log_id)) return json(400, { error: 'Send { "log_id": "…" }' })
    only = body.log_id
  }

  const db = createClient(url, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } })
  const { data: due, error } = await db.rpc('notify_due', { p_limit: 200, p_only: only })
  if (error) return json(500, { error: error.message })
  const messages = ((due as { messages?: DueMessage[] })?.messages ?? [])
  const pings = ((due as { pings?: DuePing[] })?.pings ?? [])

  const gatewayOf = async (channel: string): Promise<Gateway | null> => {
    const { data: secret } = await db.rpc('notify_secret', { p_name: secretNames(channel).api })
    if (!secret) return null
    const { data: ci } = await db.from('channel_integration').select('endpoint,auth_user,timeout_ms').eq('channel_id', channel).maybeSingle()
    const { data: oc } = await db.from('operator_channels').select('sender').eq('id', channel).maybeSingle()
    return {
      channel_id: channel, endpoint: ci?.endpoint ?? undefined, auth_user: ci?.auth_user ?? undefined,
      sender: oc?.sender ?? undefined, secret: String(secret), timeoutMs: ci?.timeout_ms ?? 10000,
      receiptUrl: `${url}/functions/v1/notify-webhook/${channel}/receipt`,
    }
  }

  const results: { id: string; state: string }[] = []
  for (const m of messages) {
    const adapter = adapterFor(m.adapter)
    const mark = (r: { ok: boolean; httpStatus: number; providerMessageId?: string; providerStatus?: string; permanent: boolean;
                       error?: string; cost?: number; costCurrency?: string; ms?: number }) =>
      db.rpc('notify_mark_sent', {
        p_log: m.id, p_ok: r.ok, p_http: r.httpStatus, p_provider_message_id: r.providerMessageId ?? null,
        p_provider_status: r.providerStatus ?? null, p_permanent: r.permanent, p_error: r.error ?? null,
        p_cost: r.cost ?? null, p_cost_currency: r.costCurrency ?? null, p_ms: r.ms ?? null,
      })
    let answer
    if (!adapter) {
      answer = { ok: false, httpStatus: 0, permanent: true, error: `No adapter for ${m.adapter ?? 'this gateway'}` }
    } else {
      const { data: payload } = await db.rpc('notify_outbound_payload', { p_log: m.id })
      const p = payload as Payload | null
      const g = await gatewayOf(m.channel_id)
      if (!p) answer = { ok: false, httpStatus: 0, permanent: false, error: 'The payload could not be built' }
      else if (p.error) answer = { ok: false, httpStatus: 0, permanent: true, error: p.error, providerStatus: 'payload' }
      else if (!g) answer = { ok: false, httpStatus: 0, permanent: false, error: `No key in Vault (${secretNames(m.channel_id).api})` }
      else answer = await adapter.send(p, g)
    }
    const r = await mark(answer)
    results.push({ id: m.id, state: String(r.data ?? (answer.ok ? 'sent' : 'queued')) })
  }

  for (const p of pings) {
    const adapter = adapterFor(p.adapter)
    const g = await gatewayOf(p.channel_id)
    const r = !adapter ? { ok: false, httpStatus: 0, error: 'No adapter' }
      : !g ? { ok: false, httpStatus: 0, error: `No key in Vault (${secretNames(p.channel_id).api})` }
      : await adapter.ping(g)
    await db.rpc('notify_mark_ping', { p_channel: p.channel_id, p_ok: r.ok, p_ms: (r as { ms?: number }).ms ?? null,
                                       p_http: r.httpStatus, p_error: r.error ?? null })
  }

  /* Counts and ids only: no address, body or key is logged. */
  console.log(JSON.stringify({ sent: results.length, pings: pings.length }))
  return json(200, { sent: results.length, pings: pings.length, results })
})
