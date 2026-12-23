// financing-dispatch (spec 36). Deno, JWT verification kept.
//
// Called every minute by a dashboard cron job with the header
// x-dispatch-secret: $FINANCING_DISPATCH_SECRET. Sends the due outbox rows of
// live connections through each connection's adapter, with the row id as the
// idempotency key, and records the answer with financing_mark_sent. The
// payload is built at send time by financing_outbound_payload and never
// stored. Sandbox connections are answered inside the database and are never
// in the queue this reads.
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.45.4'
import { adapterFor, safeEqual, secretNames } from '../_shared/financing/adapter.ts'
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

  const { data: due, error } = await db.rpc('financing_due_calls', { p_limit: 50 })
  if (error) return new Response(JSON.stringify({ error: error.message }), { status: 500 })

  const results: { id: string; state: string }[] = []
  for (const row of (due ?? []) as Due[]) {
    const adapter = adapterFor(row.adapter)
    let state = 'skipped'
    if (!adapter || !row.endpoint) {
      const r = await db.rpc('financing_mark_sent', { p_outbox: row.id, p_ok: false, p_http: 0, p_error: 'No adapter or endpoint for this connection.', p_response: null })
      state = String(r.data ?? 'failed')
    } else {
      const { data: payload } = await db.rpc('financing_outbound_payload', { p_outbox: row.id })
      const { data: secret } = await db.rpc('financing_secret', { p_name: secretNames(row.provider_id, row.market).api })
      const answer = await adapter.send({
        kind: row.kind, endpoint: row.endpoint, merchantId: (payload as { merchant_id?: string } | null)?.merchant_id ?? null,
        apiSecret: String(secret ?? ''), idempotencyKey: row.idempotency_key, payload: (payload ?? {}) as Record<string, unknown>,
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
