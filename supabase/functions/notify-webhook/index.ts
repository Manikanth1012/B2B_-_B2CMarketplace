// notify-webhook (spec 37, phase 1). Deno, deployed with --no-verify-jwt.
//
// POST /functions/v1/notify-webhook/<channel_id>/receipt
//   The provider's signature is checked first, in constant time, with the
//   gateway's adapter and its Vault secret (notify_<id>_webhook); nothing of
//   the body is parsed or used before that. A mismatch answers 401 and only
//   counts the refusal (notify_webhook_rejected). Each mapped receipt goes to
//   notify_ingest_receipt as the service role: 200 for applied, duplicate,
//   stale, unmatched and unmapped, 500 only for an ingest error.
// GET  the same path: Meta's hub.challenge, when hub.verify_token matches
//   notify_<id>_verify.
// SES's SNS SubscriptionConfirmation is confirmed after its signature is
// checked, by fetching its SubscribeURL from an SNS host only.
// Phase 3 adds …/inbound.
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.45.4'
import { adapterFor, routeOf, secretNames, webhookStatus } from '../_shared/notify/index.ts'
import { snsCertUrlOk } from '../_shared/notify/ses.ts'
import { safeEqual } from '../_shared/crypto.ts'

const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } })

Deno.serve(async (req: Request) => {
  const url = new URL(req.url)
  const route = routeOf(url.pathname)
  if (!route) return json(404, { error: 'Expected /notify-webhook/<channel_id>/receipt' })
  const db = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
    auth: { persistSession: false },
  })
  const { data: gw } = await db.from('operator_channels').select('adapter,mode').eq('id', route.channel).maybeSingle()
  const adapter = gw && gw.mode === 'live' ? adapterFor(String(gw.adapter)) : null
  if (!adapter) return json(404, { error: 'Unknown gateway' })
  /* The public URL the provider signed (the function is behind a proxy). */
  const publicUrl = `${Deno.env.get('SUPABASE_URL')}/functions/v1/notify-webhook/${route.channel}/receipt${url.search}`

  if (req.method === 'GET') {
    if (adapter.id !== 'meta_whatsapp' || url.searchParams.get('hub.mode') !== 'subscribe') return json(405, { error: 'POST only' })
    const { data: token } = await db.rpc('notify_secret', { p_name: secretNames(route.channel).verify })
    const given = url.searchParams.get('hub.verify_token') ?? ''
    if (!token || !safeEqual(given, String(token))) {
      await db.rpc('notify_webhook_rejected', { p_channel: route.channel })
      return json(401, { error: 'Verify token does not match' })
    }
    return new Response(url.searchParams.get('hub.challenge') ?? '', { status: 200 })
  }
  if (req.method !== 'POST') return json(405, { error: 'POST only' })

  const { data: secret } = await db.rpc('notify_secret', { p_name: secretNames(route.channel).webhook })
  /* A path token (Route Mobile) is checked before the body is even read; a
     body signature needs the raw bytes, and nothing is parsed before it. */
  const pathToken = adapter.id === 'route_mobile'
  if (!secret || (pathToken && !(await adapter.verify(req.headers, '', publicUrl, String(secret))))) {
    await db.rpc('notify_webhook_rejected', { p_channel: route.channel })
    return json(401, { error: 'Signature does not match' })
  }
  const raw = await req.text()
  if (!pathToken && !(await adapter.verify(req.headers, raw, publicUrl, String(secret)))) {
    await db.rpc('notify_webhook_rejected', { p_channel: route.channel })
    return json(401, { error: 'Signature does not match' })
  }

  if (adapter.id === 'ses') {
    let m: { Type?: string; SubscribeURL?: string } = {}
    try { m = JSON.parse(raw) } catch { /* verified above, so it parses */ }
    if (m.Type === 'SubscriptionConfirmation' && m.SubscribeURL) {
      const sub = new URL(m.SubscribeURL)
      if (sub.protocol !== 'https:' || !snsCertUrlOk(`https://${sub.hostname}/x.pem`)) return json(400, { error: 'Not an SNS host' })
      const r = await fetch(m.SubscribeURL)
      return json(r.ok ? 200 : 502, { confirmed: r.ok })
    }
  }

  const receipts = adapter.mapReceipt(raw, req.headers, publicUrl)
  const states: string[] = []
  for (const rc of receipts) {
    const { data: state, error } = await db.rpc('notify_ingest_receipt', { p_channel: route.channel, p_receipt: rc })
    if (error) return json(500, { error: 'The receipt could not be recorded' })
    states.push(String(state))
  }
  const status = states.every(s => webhookStatus(s) === 200) ? 200 : 500
  return json(status, { receipts: states.length, states })
})
