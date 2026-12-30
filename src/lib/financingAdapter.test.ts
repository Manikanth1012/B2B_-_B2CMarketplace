// The financier adapter (supabase/functions/_shared/financing/adapter.ts):
// pure TypeScript, so it is tested here; both Edge Functions import it.
import { describe, it, expect, vi } from 'vitest'
import {
  sandboxAdapter, signBody, verifySigned, hmacSha256, safeEqual, routeOf, webhookStatus, secretNames, adapterFor,
  providerHosts, allowedEndpoint,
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
    const fetcher = vi.fn(async () => new Response(JSON.stringify({ reference: 'SBX-1', redirect_url: 'https://apply.fin.example/a', name: 'Priya' }), { status: 201 }))
    const a = await sandboxAdapter.send({ kind: 'create_application', endpoint: 'https://fin.example/', merchantId: 'M1', apiSecret: 's', idempotencyKey: 'k-1', payload: { a: 1 }, allowedHosts: ['fin.example'] }, fetcher as unknown as typeof fetch)
    expect(a).toEqual({ ok: true, httpStatus: 201, response: { provider_ref: 'SBX-1', redirect_url: 'https://apply.fin.example/a' } })
    const [url, init] = fetcher.mock.calls[0] as unknown as [string, RequestInit]
    expect(url).toBe('https://fin.example/applications')
    expect((init.headers as Record<string, string>)['idempotency-key']).toBe('k-1')
  })
  it('reports a failure with its status', async () => {
    const fetcher = vi.fn(async () => new Response('{"error":"down"}', { status: 503 }))
    const a = await sandboxAdapter.send({ kind: 'ping', endpoint: 'https://fin.example', merchantId: null, apiSecret: 's', idempotencyKey: 'k', payload: {}, allowedHosts: ['fin.example'] }, fetcher as unknown as typeof fetch)
    expect(a).toEqual({ ok: false, httpStatus: 503, error: 'down' })
    const boom = vi.fn(async () => { throw new Error('offline') })
    expect(await sandboxAdapter.send({ kind: 'ping', endpoint: 'https://fin.example', merchantId: null, apiSecret: 's', idempotencyKey: 'k', payload: {}, allowedHosts: ['fin.example'] }, boom as unknown as typeof fetch))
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

/* Spec 38 part 9 (section 10's URL rule, SEC-25). */
describe("the provider's hosts", () => {
  it('come from allowed_hosts, else its configured pages without www', () => {
    expect(providerHosts({ allowed_hosts: ['api.fin.test'] })).toEqual(['api.fin.test'])
    expect(providerHosts({ manage_url: 'https://www.fin.example/p', complaints_url: 'http://bad.test/' })).toEqual(['fin.example'])
    expect(providerHosts(null)).toEqual([])
  })

  it.each([
    ['http://fin.example/', false], ['https://evil.test/', false], ['https://169.254.169.254/', false],
    ['https://u:p@fin.example/', false], ['https://api.fin.example/v1', true],
  ])('an endpoint %s is allowed: %s', (endpoint, ok) => {
    expect(allowedEndpoint(endpoint, ['fin.example']) !== null).toBe(ok)
  })

  it('refuses to call an endpoint off its hosts, without fetching', async () => {
    const fetcher = vi.fn()
    const a = await sandboxAdapter.send({ kind: 'ping', endpoint: 'https://evil.test', merchantId: null, apiSecret: 's', idempotencyKey: 'k', payload: {}, allowedHosts: ['fin.example'] }, fetcher as unknown as typeof fetch)
    expect(a.ok).toBe(false)
    expect(fetcher).not.toHaveBeenCalled()
    const none = await sandboxAdapter.send({ kind: 'ping', endpoint: 'https://fin.example', merchantId: null, apiSecret: 's', idempotencyKey: 'k', payload: {} }, fetcher as unknown as typeof fetch)
    expect(none.ok).toBe(false)
  })

  it('drops a redirect_url and a manage_url that are not on its hosts', async () => {
    const fetcher = vi.fn(async () => new Response(JSON.stringify({ reference: 'R', redirect_url: 'javascript:alert(1)' }), { status: 201 }))
    const a = await sandboxAdapter.send({ kind: 'create_application', endpoint: 'https://fin.example', merchantId: null, apiSecret: 's', idempotencyKey: 'k', payload: {}, allowedHosts: ['fin.example'] }, fetcher as unknown as typeof fetch)
    expect(a.response).toEqual({ provider_ref: 'R' })
    expect(sandboxAdapter.mapEvent({ id: 'e', type: 't', manage_url: 'https://evil.test/x' }, ['fin.example'])!.manage_url).toBeUndefined()
    expect(sandboxAdapter.mapEvent({ id: 'e', type: 't', manage_url: 'https://my.fin.example/x' }, ['fin.example'])!.manage_url).toBe('https://my.fin.example/x')
  })
})

describe('safeEqual (SEC-25)', () => {
  it('is false for unequal lengths without an early exit, and true only for equal strings', () => {
    expect(safeEqual('', '')).toBe(true)
    expect(safeEqual('a', '')).toBe(false)
    expect(safeEqual('', 'a')).toBe(false)
    expect(safeEqual('abcdef', 'abc')).toBe(false)
    expect(safeEqual('abc', 'abcdef')).toBe(false)
    expect(safeEqual('abc\u0000', 'abc')).toBe(false)
  })
})
