// The financier adapter (supabase/functions/_shared/financing/adapter.ts):
// pure TypeScript, so it is tested here; both Edge Functions import it.
import { describe, it, expect, vi } from 'vitest'
import {
  sandboxAdapter, signBody, verifySigned, hmacSha256, safeEqual, routeOf, webhookStatus, secretNames, adapterFor,
} from '../../supabase/functions/_shared/financing/adapter'

const now = Date.parse('2026-12-23T10:00:00Z')

describe('signature checking', () => {
  it('accepts its own signature and refuses a changed body, a wrong secret and an old timestamp', async () => {
    const body = '{"event_id":"e1","type":"application.updated"}'
    const sig = await signBody(body, 'whsec', now)
    const h = new Headers({ 'x-financing-signature': sig })
    expect(await verifySigned(h, body, 'whsec', now)).toBe(true)
    expect(await verifySigned(h, body + ' ', 'whsec', now)).toBe(false)
    expect(await verifySigned(h, body, 'other', now)).toBe(false)
    expect(await verifySigned(h, body, 'whsec', now + 10 * 60_000)).toBe(false)
    expect(await verifySigned(new Headers(), body, 'whsec', now)).toBe(false)
    expect(await verifySigned(h, body, '', now)).toBe(false)
  })
  it('is HMAC-SHA256 in hex, compared in constant time', async () => {
    expect(await hmacSha256('key', 'The quick brown fox jumps over the lazy dog'))
      .toBe('f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8')
    expect(safeEqual('abc', 'abc')).toBe(true)
    expect(safeEqual('abc', 'abd')).toBe(false)
    expect(safeEqual('abc', 'ab')).toBe(false)
  })
})

describe('event mapping', () => {
  it('keeps the mapped fields, upper-cases the status, and drops personal ones', () => {
    const e = sandboxAdapter.mapEvent({
      id: 'e9', type: 'application.updated', application_ref: 'FA-1', provider_status: 'approved',
      customer: { name: 'Priya', email: 'p@x', dob: '1990-01-01' }, income: 90000, decision_category: 'weird',
    })!
    expect(e.event_id).toBe('e9')
    expect(e.provider_status).toBe('APPROVED')
    expect(e.decision_category).toBe('other')
    expect(JSON.stringify(e)).not.toMatch(/Priya|p@x|1990|income|customer/)
  })
  it('refuses a body with no id or type', () => {
    expect(sandboxAdapter.mapEvent({ type: 'x' })).toBeNull()
    expect(sandboxAdapter.mapEvent('nope')).toBeNull()
  })
})

describe('the sandbox adapter sends with the idempotency key', () => {
  it('posts to the kind\'s path and keeps only the reference and redirect', async () => {
    const fetcher = vi.fn(async () => new Response(JSON.stringify({ reference: 'SBX-1', redirect_url: 'https://x/apply', name: 'Priya' }), { status: 201 }))
    const a = await sandboxAdapter.send({ kind: 'create_application', endpoint: 'https://fin.example/', merchantId: 'M1', apiSecret: 's', idempotencyKey: 'k-1', payload: { a: 1 } }, fetcher as unknown as typeof fetch)
    expect(a).toEqual({ ok: true, httpStatus: 201, response: { provider_ref: 'SBX-1', redirect_url: 'https://x/apply' } })
    const [url, init] = fetcher.mock.calls[0] as unknown as [string, RequestInit]
    expect(url).toBe('https://fin.example/applications')
    expect((init.headers as Record<string, string>)['idempotency-key']).toBe('k-1')
  })
  it('reports a failure with its status', async () => {
    const fetcher = vi.fn(async () => new Response('{"error":"down"}', { status: 503 }))
    const a = await sandboxAdapter.send({ kind: 'ping', endpoint: 'https://fin.example', merchantId: null, apiSecret: 's', idempotencyKey: 'k', payload: {} }, fetcher as unknown as typeof fetch)
    expect(a).toEqual({ ok: false, httpStatus: 503, error: 'down' })
    const boom = vi.fn(async () => { throw new Error('offline') })
    expect(await sandboxAdapter.send({ kind: 'ping', endpoint: 'x', merchantId: null, apiSecret: 's', idempotencyKey: 'k', payload: {} }, boom as unknown as typeof fetch))
      .toEqual({ ok: false, httpStatus: 0, error: 'offline' })
  })
})

describe('routing and answers', () => {
  it('reads the provider and market from the path', () => {
    expect(routeOf('/functions/v1/financing-webhook/acme_finance/IN')).toEqual({ provider: 'acme_finance', market: 'IN' })
    expect(routeOf('/functions/v1/financing-webhook/acme')).toBeNull()
    expect(routeOf('/functions/v1/financing-webhook/Acme/IN')).toBeNull()
  })
  it('answers 200 for applied, duplicate and stale', () => {
    expect(['applied', 'duplicate', 'stale', 'unmapped', 'failed'].map(webhookStatus)).toEqual([200, 200, 200, 422, 422])
  })
  it('names the Vault secrets the way the database accepts them', () => {
    expect(secretNames('acme_finance', 'IN')).toEqual({ api: 'financing_acme_finance_in_api', webhook: 'financing_acme_finance_in_webhook' })
    const re = /^financing_[a-z][a-z0-9_]*_[a-z]{2}_(api|webhook)$/
    expect(re.test(secretNames('sandbox', 'KE').api)).toBe(true)
    expect(adapterFor('sandbox')).toBe(sandboxAdapter)
    expect(adapterFor('nobody')).toBeNull()
  })
})
