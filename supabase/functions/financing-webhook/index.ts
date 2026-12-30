// financing-webhook (spec 36). Deno, deployed with --no-verify-jwt.
//
// POST /functions/v1/financing-webhook/<provider>/<market>
// Verifies the financier's signature with its adapter and the connection's
// webhook secret (Vault: financing_<provider>_<market>_webhook), maps the
// event (personal fields dropped), and hands it to financing_ingest_event as
// the service role. 401 on a bad signature; 200 for applied, duplicate and
// stale.
//
// Spec 38 part 9: a manage_url not on the provider's own hosts is dropped
// before ingest, and a failure answers a generic message with a request id
// (the detail goes to the log).
import { createClient } from 'npm:@supabase/supabase-js@2.110.9'
import { adapterFor, routeOf, secretNames, webhookStatus, providerHosts } from '../_shared/financing/adapter.ts'
import { newRequestId, serverError } from '../_shared/errors.ts'

const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } })

Deno.serve(async (req: Request) => {
  if (req.method !== 'POST') return json(405, { error: 'POST only' })
  const route = routeOf(new URL(req.url).pathname)
  if (!route) return json(404, { error: 'Expected /financing-webhook/<provider>/<market>' })

  const db = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
    auth: { persistSession: false },
  })

  /* allowed_hosts comes with section 10's migration; before it, the
     configured pages' hosts. */
  let pr = await db.from('financing_providers').select('adapter, manage_url, complaints_url, allowed_hosts').eq('id', route.provider).maybeSingle()
  if (pr.error) pr = await db.from('financing_providers').select('adapter, manage_url, complaints_url').eq('id', route.provider).maybeSingle()
  const provider = pr.data as { adapter: string } | null
  const adapter = provider ? adapterFor(String(provider.adapter)) : null
  if (!adapter) return json(404, { error: 'Unknown financier' })

  const raw = await req.text()
  const { data: secret } = await db.rpc('financing_secret', { p_name: secretNames(route.provider, route.market).webhook })
  if (!secret || !(await adapter.verifyWebhook(req.headers, raw, String(secret)))) {
    return json(401, { error: 'Signature does not match' })
  }

  let body: unknown
  try { body = JSON.parse(raw) } catch { return json(400, { error: 'Not JSON' }) }
  const event = adapter.mapEvent(body, providerHosts(pr.data as Parameters<typeof providerHosts>[0]))
  if (!event) return json(400, { error: 'Not an event this adapter knows' })

  const { data: state, error } = await db.rpc('financing_ingest_event', {
    p_provider: route.provider, p_market: route.market, p_event: event,
  })
  if (error) return serverError('financing-webhook', newRequestId(), error)
  return json(webhookStatus(String(state)), { state })
})
