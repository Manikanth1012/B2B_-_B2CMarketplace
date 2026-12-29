/* The payment-webhook request handler (spec 38 part 2), kept apart from the
 * Deno entry point so Vitest tests it.
 *
 * POST /functions/v1/payment-webhook/<psp>:
 *   1. the provider's signature is checked first, over the raw body, in
 *      constant time and inside the replay window (401 otherwise);
 *   2. the event is mapped by the provider's adapter (no card number and no
 *      personal data are passed on);
 *   3. ingest_payment_event, as the service role, deduplicates, refuses a
 *      stale event, checks the amount and settles.
 * Every answer is generic and carries a request id; the detail goes to
 * console.error under the same id.
 */
import { paymentAdapterFor, paymentSecretName, pspOf } from './adapter.ts'
import type { PaymentEvent } from './adapter.ts'

export const MAX_BODY_BYTES = 64 * 1024

export interface WebhookDeps {
  secret: (name: string) => Promise<string | null>
  ingest: (event: PaymentEvent) => Promise<{ result: string | null; error: { code?: string; message: string } | null }>
  now?: () => number
  requestId?: () => string
  log?: (...args: unknown[]) => void
}

const reply = (status: number, body: Record<string, unknown>) =>
  new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json', 'cache-control': 'no-store' } })

export async function handlePaymentWebhook(req: Request, deps: WebhookDeps): Promise<Response> {
  const request_id = (deps.requestId ?? (() => crypto.randomUUID()))()
  const log = deps.log ?? ((...a: unknown[]) => console.error(...a))
  if (req.method !== 'POST') return reply(405, { error: 'Not allowed', request_id })

  const psp = pspOf(new URL(req.url).pathname)
  const adapter = psp ? paymentAdapterFor(psp) : null
  if (!psp || !adapter) return reply(404, { error: 'Not found', request_id })

  /* Refused before the body is read when the sender says it is too big
     (fix round 1, M8); and checked again after, for a sender that lied or
     sent no length. */
  const declared = Number(req.headers.get('content-length') ?? '')
  if (Number.isFinite(declared) && declared > MAX_BODY_BYTES) {
    log(`[payment-webhook ${request_id}] declared body too large for ${psp}`)
    return reply(413, { error: 'Not accepted', request_id })
  }
  const raw = await req.text()
  if (new TextEncoder().encode(raw).length > MAX_BODY_BYTES) {
    log(`[payment-webhook ${request_id}] body too large for ${psp}`)
    return reply(413, { error: 'Not accepted', request_id })
  }

  const secret = await deps.secret(paymentSecretName(psp))
  const verdict = await adapter.verify(req.headers, raw, secret ?? '', (deps.now ?? Date.now)())
  if (!verdict.ok) {
    log(`[payment-webhook ${request_id}] signature refused for ${psp}: ${verdict.why}`)
    return reply(401, { error: 'Not accepted', request_id })
  }

  let body: unknown
  try { body = JSON.parse(raw) } catch {
    log(`[payment-webhook ${request_id}] not JSON from ${psp}`)
    return reply(400, { error: 'Not accepted', request_id })
  }
  const event = adapter.map(body)
  if (!event) {
    /* Signed, but not an event we act on: acknowledged, so it is not retried. */
    return reply(200, { result: 'ignored', request_id })
  }

  const r = await deps.ingest(event)
  if (r.error) {
    log(`[payment-webhook ${request_id}] ingest failed for ${psp} event ${event.event_id}: ${r.error.code ?? ''} ${r.error.message}`)
    /* A malformed event is not retried; anything else is, by the provider. */
    return r.error.code === '22023'
      ? reply(400, { error: 'Not accepted', request_id })
      : reply(500, { error: 'Not processed', request_id })
  }
  return reply(200, { result: r.result ?? 'applied', request_id })
}
