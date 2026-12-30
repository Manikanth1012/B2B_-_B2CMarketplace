// notify-dispatch (spec 37, phase 1). Deno, JWT verification kept.
//
// Cron, every minute, with x-dispatch-secret: $NOTIFY_DISPATCH_SECRET
// (constant time) and Authorization: Bearer <anon key> for the gateway; or
// an operator's session JWT with { "log_id": "…" } (Test send), checked with
// notify_is_operator() through the caller's own client.
// At most 25 rows a call, inside a 50-second budget: what is not reached is
// handed back (notify_release). The lease outlasts the budget plus twice the
// gateway's timeout, so a row in flight is not handed to a second run. Each
// send carries the key <log id>:<attempt> (a send lost to a lapsed lease
// reuses it). No provider documents dedup on it, so a send accepted but not
// recorded can arrive twice. Payloads are built at
// send time and never logged; keys come from Vault. The logic is in
// _shared/notify/handlers.ts, where it is tested.
import { createClient } from 'npm:@supabase/supabase-js@2.110.9'
import { newRequestId, serverError } from '../_shared/errors.ts'
import { authorizeDispatch, runDispatch, json, DISPATCH_LIMIT } from '../_shared/notify/handlers.ts'
import type { DueMessage, DuePing } from '../_shared/notify/handlers.ts'
import type { Payload } from '../_shared/notify/adapter.ts'
import { secretNames } from '../_shared/notify/adapter.ts'

Deno.serve(async (req: Request) => {
  if (req.method !== 'POST') return json(405, { error: 'POST only' })
  const url = Deno.env.get('SUPABASE_URL')!
  const auth = await authorizeDispatch(req, Deno.env.get('NOTIFY_DISPATCH_SECRET') ?? '', async jwt => {
    const caller = createClient(url, Deno.env.get('SUPABASE_ANON_KEY')!, {
      auth: { persistSession: false }, global: { headers: { Authorization: `Bearer ${jwt}` } },
    })
    const { data } = await caller.rpc('notify_is_operator')
    return data === true
  })
  if (!auth.ok) return json(auth.status, { error: auth.error })

  const db = createClient(url, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } })
  const { data: due, error } = await db.rpc('notify_due', { p_limit: DISPATCH_LIMIT, p_only: auth.only })
  /* Generic to the caller, detail to the log (spec 38 part 9, SEC-25). */
  if (error) return serverError('notify-dispatch', newRequestId(), error)
  const messages = ((due as { messages?: DueMessage[] })?.messages ?? [])
  const pings = ((due as { pings?: DuePing[] })?.pings ?? [])

  const out = await runDispatch(messages, pings, {
    now: () => Date.now(),
    payload: async id => {
      const { data } = await db.rpc('notify_outbound_payload', { p_log: id })
      return (data ?? null) as Payload | null
    },
    gateway: async channel => {
      const { data: secret } = await db.rpc('notify_secret', { p_name: secretNames(channel).api })
      if (!secret) return null
      const { data: ci } = await db.from('channel_integration').select('endpoint,auth_user,timeout_ms').eq('channel_id', channel).maybeSingle()
      const { data: oc } = await db.from('operator_channels').select('sender').eq('id', channel).maybeSingle()
      return {
        channel_id: channel, endpoint: ci?.endpoint ?? undefined, auth_user: ci?.auth_user ?? undefined,
        sender: oc?.sender ?? undefined, secret: String(secret), timeoutMs: ci?.timeout_ms ?? 10000,
        receiptUrl: `${url}/functions/v1/notify-webhook/${channel}/receipt`,
      }
    },
    markSent: async (id, r) => {
      const { data } = await db.rpc('notify_mark_sent', {
        p_log: id, p_ok: r.ok, p_http: r.httpStatus, p_provider_message_id: r.providerMessageId ?? null,
        p_provider_status: r.providerStatus ?? null, p_permanent: r.permanent, p_error: r.error ?? null,
        p_cost: r.cost ?? null, p_cost_currency: r.costCurrency ?? null, p_ms: r.ms ?? null,
      })
      return data ? String(data) : null
    },
    markPing: async (channel, r) => {
      await db.rpc('notify_mark_ping', { p_channel: channel, p_ok: r.ok, p_ms: r.ms ?? null, p_http: r.httpStatus, p_error: r.error ?? null })
    },
    release: async ids => { await db.rpc('notify_release', { p_ids: ids }) },
  })

  /* Counts and ids only: no address, body or key is logged. */
  console.log(JSON.stringify({ sent: out.sent, released: out.released, pings: pings.length }))
  return json(200, { ...out, pings: pings.length })
})
