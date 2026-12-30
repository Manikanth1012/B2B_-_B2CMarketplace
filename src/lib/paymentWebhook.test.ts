// payment-webhook (spec 38 part 2): the signed sandbox PSP's signature check
// (good and bad vectors, the replay window, unequal lengths), its event
// mapping (no card number or personal data passed on), and the handler
// (generic answers with a request id, a duplicate acknowledged).
import { describe, it, expect, vi } from 'vitest'
import { createHmac } from 'node:crypto'
import { safeEqual } from '../../supabase/functions/_shared/crypto'
import {
  sandboxSign, verifySandboxSignature, mapSandboxEvent, paymentAdapterFor, pspOf, paymentSecretName,
  hmacSha256Hex, REPLAY_WINDOW_SECONDS, SANDBOX_SIGNATURE_HEADER,
} from '../../supabase/functions/_shared/payments/adapter'
import type { PaymentEvent } from '../../supabase/functions/_shared/payments/adapter'
import { handlePaymentWebhook, MAX_BODY_BYTES } from '../../supabase/functions/_shared/payments/handler'
import { readFileSync } from 'node:fs'

const SECRET = 'whsec_test_sandbox_secret_0123'
const NOW = Date.parse('2026-12-29T10:00:00Z')
const body = JSON.stringify({
  id: 'evt_1', type: 'payment.succeeded', created: '2026-12-29T09:59:58Z',
  data: { attempt_id: 'PA-1', payment_id: 'pay_1', amount: 549, currency: 'inr', method: { brand: 'Visa', last4: '4242' } },
})
const headersWith = (sig: string | null) => new Headers(sig === null ? {} : { [SANDBOX_SIGNATURE_HEADER]: sig })

describe('the sandbox PSP signature', () => {
  it('is HMAC-SHA256 of "<t>.<body>", the vector Node computes', async () => {
    const t = Math.floor(NOW / 1000)
    const node = createHmac('sha256', SECRET).update(`${t}.${body}`).digest('hex')
    expect(await hmacSha256Hex(SECRET, `${t}.${body}`)).toBe(node)
    expect(await sandboxSign(body, SECRET, NOW)).toBe(`t=${t},v1=${node}`)
  })

  it('accepts a good signature', async () => {
    const sig = await sandboxSign(body, SECRET, NOW)
    expect(await verifySandboxSignature(headersWith(sig), body, SECRET, NOW)).toEqual({ ok: true })
  })

  it('refuses a changed body, a wrong secret, a missing or malformed header and an empty secret', async () => {
    const sig = await sandboxSign(body, SECRET, NOW)
    expect(await verifySandboxSignature(headersWith(sig), body.replace('549', '1'), SECRET, NOW)).toEqual({ ok: false, why: 'mismatch' })
    expect(await verifySandboxSignature(headersWith(sig), body, 'another_secret', NOW)).toEqual({ ok: false, why: 'mismatch' })
    expect(await verifySandboxSignature(headersWith(null), body, SECRET, NOW)).toEqual({ ok: false, why: 'missing' })
    expect(await verifySandboxSignature(headersWith('v1=abc'), body, SECRET, NOW)).toEqual({ ok: false, why: 'malformed' })
    expect(await verifySandboxSignature(headersWith('t=1,v1=nothex!'), body, SECRET, NOW)).toEqual({ ok: false, why: 'malformed' })
    expect(await verifySandboxSignature(headersWith(sig), body, '', NOW)).toEqual({ ok: false, why: 'no_secret' })
  })

  it('refuses a signature outside the replay window, either way', async () => {
    const old = await sandboxSign(body, SECRET, NOW - (REPLAY_WINDOW_SECONDS + 1) * 1000)
    const future = await sandboxSign(body, SECRET, NOW + (REPLAY_WINDOW_SECONDS + 1) * 1000)
    const edge = await sandboxSign(body, SECRET, NOW - (REPLAY_WINDOW_SECONDS - 1) * 1000)
    expect(await verifySandboxSignature(headersWith(old), body, SECRET, NOW)).toEqual({ ok: false, why: 'stale' })
    expect(await verifySandboxSignature(headersWith(future), body, SECRET, NOW)).toEqual({ ok: false, why: 'stale' })
    expect(await verifySandboxSignature(headersWith(edge), body, SECRET, NOW)).toEqual({ ok: true })
  })

  it('refuses a truncated or padded signature: unequal lengths are compared in full', async () => {
    const sig = await sandboxSign(body, SECRET, NOW)
    expect(await verifySandboxSignature(headersWith(sig.slice(0, -2)), body, SECRET, NOW)).toEqual({ ok: false, why: 'mismatch' })
    expect(await verifySandboxSignature(headersWith(sig + '00'), body, SECRET, NOW)).toEqual({ ok: false, why: 'mismatch' })
  })
})

describe('safeEqual', () => {
  it('is false for unequal lengths, including a prefix and the empty string', () => {
    expect(safeEqual('abcdef', 'abcdef')).toBe(true)
    expect(safeEqual('abcdef', 'abcde')).toBe(false)
    expect(safeEqual('abcde', 'abcdef')).toBe(false)
    expect(safeEqual('', 'a')).toBe(false)
    expect(safeEqual('a', '')).toBe(false)
    expect(safeEqual('', '')).toBe(true)
    expect(safeEqual('abcdef', 'abcdeg')).toBe(false)
  })
})

describe('the sandbox PSP event mapping', () => {
  it('maps a payment event to what ingest_payment_event takes', () => {
    expect(mapSandboxEvent(JSON.parse(body))).toEqual({
      psp: 'sandbox', event_id: 'evt_1', kind: 'payment', occurred_at: '2026-12-29T09:59:58Z', outcome: 'succeeded',
      amount: 549, currency: 'INR', attempt_id: 'PA-1', psp_payment_id: 'pay_1', instrument: { brand: 'Visa', last4: '4242' },
    })
  })

  it('maps each outcome, and drops an event type it does not know', () => {
    for (const [type, outcome] of [['payment.failed', 'failed'], ['payment.cancelled', 'cancelled'], ['payment.expired', 'expired']]) {
      expect(mapSandboxEvent({ id: 'e', type, data: { amount: 1, currency: 'USD' } })?.outcome).toBe(outcome)
    }
    expect(mapSandboxEvent({ id: 'e', type: 'charge.dispute', data: { amount: 1, currency: 'USD' } })).toBeNull()
    expect(mapSandboxEvent({ type: 'payment.succeeded', data: { amount: 1, currency: 'USD' } })).toBeNull()
    expect(mapSandboxEvent({ id: 'e', type: 'payment.succeeded', data: { currency: 'USD' } })).toBeNull()
    expect(mapSandboxEvent('not an object')).toBeNull()
  })

  it('never passes on a card number, a whole UPI ID or a whole mobile number', () => {
    const upi = mapSandboxEvent({ id: 'e', type: 'payment.succeeded', data: { amount: 1, currency: 'INR', method: { vpa: 'priya@okhdfcbank', number: '4111111111111111' } } })!
    expect(upi.instrument).toEqual({ handle: 'pri…@okhdfcbank' })
    const mpesa = mapSandboxEvent({ id: 'e', type: 'payment.succeeded', data: { amount: 1, currency: 'KES', method: { msisdn: '254722000123' } } })!
    expect(mpesa.instrument).toEqual({ handle: '0123' })
    const card = mapSandboxEvent({ id: 'e', type: 'payment.succeeded', data: { amount: 1, currency: 'INR', method: { brand: 'Visa', last4: '4111111111111111', pan: '4111111111111111' } } })!
    expect(card.instrument).toEqual({ brand: 'Visa' })
    for (const e of [upi, mpesa, card]) expect(JSON.stringify(e)).not.toMatch(/[0-9]{12,}|priya@/)
  })

  it('maps a saved card by its token, brand, last four and expiry', () => {
    expect(mapSandboxEvent({ id: 'e', type: 'setup.completed', created: '2026-12-29T10:00:00Z',
      data: { customer: 'u-1', token: 'tok_abc', brand: 'Visa', last4: '4242', exp_month: 12, exp_year: 2030 } }))
      .toEqual({ psp: 'sandbox', event_id: 'e', kind: 'setup', occurred_at: '2026-12-29T10:00:00Z',
        user_id: 'u-1', token: 'tok_abc', brand: 'Visa', last4: '4242', exp_month: 12, exp_year: 2030 })
    expect(mapSandboxEvent({ id: 'e', type: 'setup.completed', data: { customer: 'u-1', token: 'tok', brand: 'Visa', last4: '42' } })).toBeNull()
  })

  it('finds the adapter and the secret by the path', () => {
    expect(pspOf('/functions/v1/payment-webhook/sandbox')).toBe('sandbox')
    expect(pspOf('/functions/v1/payment-webhook/Sandbox')).toBeNull()
    expect(pspOf('/functions/v1/payment-webhook/../x')).toBeNull()
    expect(paymentAdapterFor('sandbox')?.psp).toBe('sandbox')
    expect(paymentAdapterFor('__proto__')).toBeNull()
    expect(paymentSecretName('sandbox')).toBe('payment_webhook_sandbox')
  })
})

describe('the handler', () => {
  const URL_ = 'https://x.supabase.co/functions/v1/payment-webhook/sandbox'
  const deps = (ingest = vi.fn().mockResolvedValue({ result: 'applied', error: null })) => ({
    secret: vi.fn().mockResolvedValue(SECRET), ingest, now: () => NOW, requestId: () => 'req-1', log: vi.fn(),
  })
  const post = async (raw: string, sig?: string | null, url = URL_) => new Request(url, {
    method: 'POST', body: raw,
    headers: sig === null ? {} : { [SANDBOX_SIGNATURE_HEADER]: sig ?? await sandboxSign(raw, SECRET, NOW) },
  })

  it('ingests a signed event as mapped, and answers with a request id', async () => {
    const d = deps()
    const res = await handlePaymentWebhook(await post(body), d)
    expect(res.status).toBe(200)
    expect(await res.json()).toEqual({ result: 'applied', request_id: 'req-1' })
    expect(d.secret).toHaveBeenCalledWith('payment_webhook_sandbox')
    const ev = d.ingest.mock.calls[0][0] as PaymentEvent
    expect(ev).toMatchObject({ psp: 'sandbox', event_id: 'evt_1', outcome: 'succeeded', amount: 549, currency: 'INR' })
  })

  it('acknowledges a duplicate without failing, so the provider stops retrying', async () => {
    const d = deps(vi.fn().mockResolvedValue({ result: 'duplicate', error: null }))
    const res = await handlePaymentWebhook(await post(body), d)
    expect(res.status).toBe(200)
    expect((await res.json()).result).toBe('duplicate')
  })

  it('refuses a bad signature with a generic 401 and ingests nothing', async () => {
    const d = deps()
    const res = await handlePaymentWebhook(await post(body, 't=1,v1=00'), d)
    expect(res.status).toBe(401)
    expect(await res.json()).toEqual({ error: 'Not accepted', request_id: 'req-1' })
    expect(d.ingest).not.toHaveBeenCalled()
    const replayed = await handlePaymentWebhook(await post(body, await sandboxSign(body, SECRET, NOW - 3_600_000)), d)
    expect(replayed.status).toBe(401)
    const noSecret = await handlePaymentWebhook(await post(body), { ...d, secret: vi.fn().mockResolvedValue(null) })
    expect(noSecret.status).toBe(401)
  })

  it('answers only POST, only on a known provider, and refuses an oversized body', async () => {
    const d = deps()
    expect((await handlePaymentWebhook(new Request(URL_, { method: 'GET' }), d)).status).toBe(405)
    expect((await handlePaymentWebhook(await post(body, undefined, URL_.replace('sandbox', 'nobody')), d)).status).toBe(404)
    const big = 'x'.repeat(MAX_BODY_BYTES + 1)
    expect((await handlePaymentWebhook(await post(big), d)).status).toBe(413)
    /* Refused on the declared length, before the body is read (M8). */
    const declared = new Request(URL_, { method: 'POST', body: '{}', headers: { 'content-length': String(MAX_BODY_BYTES + 1) } })
    const text = vi.spyOn(declared, 'text')
    expect((await handlePaymentWebhook(declared, d)).status).toBe(413)
    expect(text).not.toHaveBeenCalled()
    expect(d.ingest).not.toHaveBeenCalled()
  })

  it('hides the database error behind a generic answer, and logs it under the request id', async () => {
    const d = deps(vi.fn().mockResolvedValue({ result: null, error: { code: 'XX000', message: 'relation "secret_table" does not exist' } }))
    const res = await handlePaymentWebhook(await post(body), d)
    expect(res.status).toBe(500)
    const text = await res.text()
    expect(text).not.toMatch(/secret_table|relation/)
    expect(JSON.parse(text)).toEqual({ error: 'Not processed', request_id: 'req-1' })
    expect(String(d.log.mock.calls[0][0])).toContain('req-1')
    const bad = deps(vi.fn().mockResolvedValue({ result: null, error: { code: '22023', message: 'An event needs its id.' } }))
    expect((await handlePaymentWebhook(await post(body), bad)).status).toBe(400)
  })

  it('acknowledges a signed event it does not act on', async () => {
    const raw = JSON.stringify({ id: 'evt_2', type: 'charge.dispute' })
    const d = deps()
    const res = await handlePaymentWebhook(await post(raw), d)
    expect(res.status).toBe(200)
    expect((await res.json()).result).toBe('ignored')
    expect(d.ingest).not.toHaveBeenCalled()
  })
})

describe('the Edge Function', () => {
  const index = readFileSync(new URL('../../supabase/functions/payment-webhook/index.ts', import.meta.url), 'utf8')
  const config = readFileSync(new URL('../../supabase/config.toml', import.meta.url), 'utf8')
  it('pins its imports to exact versions and runs as the service role', () => {
    const imports = [...index.matchAll(/from '([^']+)'/g)].map(m => m[1])
    /* Through the import map, which pins the exact version (spec 38 part 9). */
    expect(imports).toEqual(['@supabase/supabase-js', '../_shared/payments/handler.ts'])
    const map = JSON.parse(readFileSync(new URL('../../supabase/functions/deno.json', import.meta.url), 'utf8'))
    expect(map.imports['@supabase/supabase-js']).toBe('npm:@supabase/supabase-js@2.110.9')
    expect(index).toContain("Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')")
    expect(index).toContain("db.rpc('ingest_payment_event', { p: event })")
    expect(index).toContain("db.rpc('payment_secret', { p_name: name })")
  })
  it('is declared with verify_jwt = false', () => {
    expect(config).toMatch(/\[functions\.payment-webhook\]\r?\nverify_jwt = false/)
  })
})
