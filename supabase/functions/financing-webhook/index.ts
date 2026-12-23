// financing-webhook (spec 36). Deno, deployed with --no-verify-jwt.
//
// POST /functions/v1/financing-webhook/<provider>/<market>
// Verifies the financier's signature with its adapter and the connection's
// webhook secret (Vault: financing_<provider>_<market>_webhook), maps the
// event (personal fields dropped), and hands it to financing_ingest_event as
// the service role. 401 on a bad signature; 200 for applied, duplicate and
// stale.
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.45.4'
import { adapterFor, routeOf, secretNames, webhookStatus } from '../_shared/financing/adapter.ts'

const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } })

Deno.serve(async (req: Request) => {
  if (req.method !== 'POST') return json(405, { error: 'POST only' })
  const route = routeOf(new URL(req.url).pathname)
  if (!route) return json(404, { error: 'Expected /financing-webhook/<provider>/<market>' })

  const db = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
    auth: { persistSession: false },
  })

  const { data: provider } = await db.from('financing_providers').select('adapter').eq('id', route.provider).maybeSingle()
  const adapter = provider ? adapterFor(String(provider.adapter)) : null
  if (!adapter) return json(404, { error: 'Unknown financier' })

  const raw = await req.text()
  const { data: secret } = await db.rpc('financing_secret', { p_name: secretNames(route.provider, route.market).webhook })
  if (!secret || !(await adapter.verifyWebhook(req.headers, raw, String(secret)))) {
    return json(401, { error: 'Signature does not match' })
  }

  let body: unknown
  try { body = JSON.parse(raw) } catch { return json(400, { error: 'Not JSON' }) }
  const event = adapter.mapEvent(body)
  if (!event) return json(400, { error: 'Not an event this adapter knows' })

  const { data: state, error } = await db.rpc('financing_ingest_event', {
    p_provider: route.provider, p_market: route.market, p_event: event,
  })
  if (error) return json(500, { error: error.message })
  return json(webhookStatus(String(state)), { state })
})
