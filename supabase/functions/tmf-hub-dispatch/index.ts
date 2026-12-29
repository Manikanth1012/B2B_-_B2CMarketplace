// tmf-hub-dispatch: sends due TMF hub events (spec 34, decision 9), then
// purges expired tokens and old outbox rows. Called every minute by a
// dashboard cron job with the service-role key (JWT verification stays on)
// and the x-dispatch-secret header, compared in constant time with the
// TMF_DISPATCH_SECRET function secret.
// deno-lint-ignore-file no-explicit-any
import { timingSafeEqual } from '../_shared/tmf/index.ts'
import { drainOutbox, purge } from '../_shared/tmf-deno/dispatch.ts'

Deno.serve(async (req: Request) => {
  const expected = Deno.env.get('TMF_DISPATCH_SECRET') ?? ''
  const given = req.headers.get('x-dispatch-secret') ?? ''
  if (req.method !== 'POST') {
    return new Response(JSON.stringify({ error: 'POST only' }), { status: 405, headers: { Allow: 'POST', 'Content-Type': 'application/json' } })
  }
  if (expected.length < 16 || !timingSafeEqual(given, expected)) {
    return new Response(JSON.stringify({ error: 'unauthorized' }), { status: 401, headers: { 'Content-Type': 'application/json' } })
  }
  try {
    const totals = { sent: 0, failed: 0, dropped: 0 }
    // At most five rounds of twenty, so one minute's call stays short.
    for (let round = 0; round < 5; round++) {
      const r = await drainOutbox(20)
      totals.sent += r.sent; totals.failed += r.failed; totals.dropped += r.dropped
      if (r.sent + r.failed + r.dropped < 20) break
    }
    const purged = await purge()
    return new Response(JSON.stringify({ ...totals, purged }), { status: 200, headers: { 'Content-Type': 'application/json' } })
  } catch (e) {
    const reference = crypto.randomUUID()
    console.error('tmf-hub-dispatch', reference, e)
    return new Response(JSON.stringify({ error: 'dispatch failed', reference }), { status: 500, headers: { 'Content-Type': 'application/json' } })
  }
})
