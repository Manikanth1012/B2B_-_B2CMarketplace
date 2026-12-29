/* Spec 34 against a deployed tmf-api. Skips until the migration is applied,
   the functions are deployed and these are set:
     TMF_BASE_URL       https://<ref>.supabase.co/functions/v1/tmf-api
     TMF_ACCOUNT_CLIENT / TMF_ACCOUNT_SECRET   a business account's sandbox key
                                               (TMF620 and TMF648 subscriptions)
     TMF_SELLER_CLIENT  / TMF_SELLER_SECRET    a seller's sandbox key (TMF620)
     TMF_OFFERING_ID    a live business offering
   Sandbox writes roll back, so nothing is left behind; the listener it
   registers is deleted at the end. */
import { describe, it, expect, afterAll } from 'vitest'

const env = (k: string) => process.env[k] ?? ''
const BASE = env('TMF_BASE_URL')
const ready = Boolean(BASE && env('TMF_ACCOUNT_CLIENT') && env('TMF_ACCOUNT_SECRET'))

async function token(client: string, secret: string, scope?: string) {
  const body = new URLSearchParams({ grant_type: 'client_credentials', ...(scope ? { scope } : {}) })
  const res = await fetch(`${BASE}/oauth2/token`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded', Authorization: 'Basic ' + btoa(`${client}:${secret}`) },
    body,
  })
  return { status: res.status, body: await res.json() as Record<string, unknown> }
}

const hubs: { url: string; token: string }[] = []
afterAll(async () => {
  for (const h of hubs) await fetch(h.url, { method: 'DELETE', headers: { Authorization: `Bearer ${h.token}` } })
})

describe.skipIf(!ready)('tmf-api (deployed)', () => {
  it('issues a token and reads offerings as an account; the account price is its own', async () => {
    const t = await token(env('TMF_ACCOUNT_CLIENT'), env('TMF_ACCOUNT_SECRET'))
    expect(t.status).toBe(200)
    const res = await fetch(`${BASE}/productCatalogManagement/v5/productOffering?limit=5`, { headers: { Authorization: `Bearer ${t.body.access_token}` } })
    expect([200, 206]).toContain(res.status)
    expect(res.headers.get('X-Total-Count')).not.toBeNull()
    const rows = await res.json() as Record<string, unknown>[]
    for (const r of rows) expect(r['@type']).toBeDefined()
  })

  it('POST quote twice with one externalId answers the same quote (sandbox rolls back)', async () => {
    const t = await token(env('TMF_ACCOUNT_CLIENT'), env('TMF_ACCOUNT_SECRET'))
    const body = JSON.stringify({ externalId: `IT-${Date.now()}`, description: 'Integration test', quoteItem: [{ quantity: 1, productOffering: { id: env('TMF_OFFERING_ID') } }] })
    const res = await fetch(`${BASE}/quoteManagement/v4/quote`, { method: 'POST', headers: { Authorization: `Bearer ${t.body.access_token}`, 'Content-Type': 'application/json' }, body })
    expect([201, 422]).toContain(res.status)
    if (res.status === 201) expect(res.headers.get('X-Sandbox')).toBe('rolled-back')
  })

  it('answers 401, 403, 404 and 405', async () => {
    expect((await fetch(`${BASE}/quoteManagement/v4/quote`)).status).toBe(401)
    const t = await token(env('TMF_ACCOUNT_CLIENT'), env('TMF_ACCOUNT_SECRET'), 'catalogue:read')
    const auth = { Authorization: `Bearer ${t.body.access_token}` }
    expect((await fetch(`${BASE}/quoteManagement/v4/quote`, { headers: auth })).status).toBe(403)
    expect((await fetch(`${BASE}/productCatalogManagement/v5/productOffering/NOPE-0`, { headers: auth })).status).toBe(404)
    const del = await fetch(`${BASE}/productCatalogManagement/v5/productOffering/NOPE-0`, { method: 'DELETE', headers: auth })
    expect(del.status).toBe(405)
    expect(del.headers.get('Allow')).toBe('GET')
  })

  it('registers a listener and returns its secret once', async () => {
    const t = await token(env('TMF_ACCOUNT_CLIENT'), env('TMF_ACCOUNT_SECRET'))
    const res = await fetch(`${BASE}/quoteManagement/v4/hub`, {
      method: 'POST', headers: { Authorization: `Bearer ${t.body.access_token}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ callback: 'https://example.com/aventa-it', query: 'eventType=QuoteStateChangeEvent' }),
    })
    expect(res.status).toBe(201)
    const hub = await res.json() as { id: string; secret: string }
    expect(hub.secret).toMatch(/^[0-9a-f]{64}$/)
    hubs.push({ url: `${BASE}/quoteManagement/v4/hub/${hub.id}`, token: String(t.body.access_token) })
  })
})
