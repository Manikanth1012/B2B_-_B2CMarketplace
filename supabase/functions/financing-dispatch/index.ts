// financing-dispatch (spec 36). Deno, JWT verification kept.
//
// Called every minute by a dashboard cron job with the header
// x-dispatch-secret: $FINANCING_DISPATCH_SECRET. Sends the due outbox rows of
// live connections through each connection's adapter, with the row id as the
// idempotency key, and records the answer with financing_mark_sent. The
// payload is built at send time by financing_outbound_payload and never
// stored. Sandbox connections are answered inside the database and are never
// in the queue this reads.
//
// Spec 38 part 9: an endpoint is called only when it is https on the
// provider's own hosts, and the secret is read only after that check. A
// failure answers a generic message with a request id; the detail is logged.
import { createClient } from 'npm:@supabase/supabase-js@2.110.9'
import { adapterFor, safeEqual, secretNames, providerHosts, allowedEndpoint } from '../_shared/financing/adapter.ts'
import { newRequestId, serverError } from '../_shared/errors.ts'
import type { CallKind } from '../_shared/financing/adapter.ts'

interface Due {
  id: string; kind: CallKind; connection_id: string; provider_id: string; market: string
  adapter: string; endpoint: string | null; idempotency_key: string
}

Deno.serve(async (req: Request) => {
  const expected = Deno.env.get('FINANCING_DISPATCH_SECRET')
  if (!expected || !safeEqual(req.headers.get('x-dispatch-secret') ?? '', expected)) {
    return new Response('Forbidden', { status: 403 })
  }
  const db = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
    auth: { persistSession: false },
  })

  const requestId = newRequestId()
  const { data: due, error } = await db.rpc('financing_due_calls', { p_limit: 50 })
  if (error) return serverError('financing-dispatch', requestId, error)

  /* The provider's hosts, read once per provider. allowed_hosts comes with
     section 10's migration; before it, the configured pages' hosts. */
  const hostsOf = new Map<string, string[]>()
  const hostsFor = async (provider: string): Promise<string[]> => {
    if (hostsOf.has(provider)) return hostsOf.get(provider)!
    let r = await db.from('financing_providers').select('manage_url, complaints_url, allowed_hosts').eq('id', provider).maybeSingle()
    if (r.error) r = await db.from('financing_providers').select('manage_url, complaints_url').eq('id', provider).maybeSingle()
    const hosts = providerHosts((r.data ?? null) as Parameters<typeof providerHosts>[0])
    hostsOf.set(provider, hosts)
    return hosts
  }

  const results: { id: string; state: string }[] = []
  for (const row of (due ?? []) as Due[]) {
    const adapter = adapterFor(row.adapter)
    let state = 'skipped'
    const hosts = await hostsFor(row.provider_id)
    if (!adapter || !row.endpoint) {
      const r = await db.rpc('financing_mark_sent', { p_outbox: row.id, p_ok: false, p_http: 0, p_error: 'No adapter or endpoint for this connection.', p_response: null })
      state = String(r.data ?? 'failed')
    } else if (!allowedEndpoint(row.endpoint, hosts)) {
      /* Refused before the secret is read. */
      const r = await db.rpc('financing_mark_sent', { p_outbox: row.id, p_ok: false, p_http: 0, p_error: "Endpoint refused: not https on the provider's allowed hosts.", p_response: null })
      state = String(r.data ?? 'failed')
    } else {
      const { data: payload } = await db.rpc('financing_outbound_payload', { p_outbox: row.id })
      const { data: secret } = await db.rpc('financing_secret', { p_name: secretNames(row.provider_id, row.market).api })
      const answer = await adapter.send({
        kind: row.kind, endpoint: row.endpoint, merchantId: (payload as { merchant_id?: string } | null)?.merchant_id ?? null,
        apiSecret: String(secret ?? ''), idempotencyKey: row.idempotency_key, payload: (payload ?? {}) as Record<string, unknown>,
        allowedHosts: hosts,
      })
      const r = await db.rpc('financing_mark_sent', {
        p_outbox: row.id, p_ok: answer.ok, p_http: answer.httpStatus, p_error: answer.error ?? null, p_response: answer.response ?? null,
      })
      state = String(r.data ?? (answer.ok ? 'sent' : 'pending'))
    }
    results.push({ id: row.id, state })
  }
  return new Response(JSON.stringify({ sent: results.length, results }), { headers: { 'content-type': 'application/json' } })
})
