// Spec 34: the pure TMF layer, tested without Deno.
import { describe, it, expect } from 'vitest'
import {
  parseQuery, buildWhere, pageResult, projectFields, withHref, supportedFilters,
  statusForPgCode, fromPgError, tmfError, unauthorized, methodNotAllowed, tooMany,
  validateQuotePatch, mapQuoteCreate, quoteState, patchStatus, lifecycle, QUOTE_STATE, PATCH_STATUS,
  parseHubQuery, matchesFilters, callbackProblem, retryDelayMinutes, RETRY_MINUTES,
  signBody, verifySignature, timingSafeEqual, sha256Hex, buildEnvelope,
  parseTokenRequest, tokenResponse, matchRoute, apiPath,
  listenerSummary, lockouts, isMissing,
} from './tmf'
import type { Listener, OutboxEntry } from './tmf'

const qs = (s: string) => new URLSearchParams(s)

describe('filters', () => {
  it('maps whitelisted attributes to columns, comma values as OR', () => {
    const r = parseQuery('productOffering', qs('lifecycleStatus=Launched,Retired&place.id=KE&isBundle=false'))
    expect(r.ok).toBe(true)
    if (!r.ok) return
    expect(r.value.filters).toEqual([
      { attribute: 'lifecycleStatus', column: 'lifecycle_status', kind: 'scalar', values: ['Launched', 'Retired'] },
      { attribute: 'place.id', column: 'place_ids', kind: 'array', values: ['KE'] },
      { attribute: 'isBundle', column: 'is_bundle', kind: 'bool', values: ['false'] },
    ])
    const w = buildWhere(r.value.filters)
    expect(w.sql).toBe(' where "lifecycle_status" = any ($1::text[]) and "place_ids" && $2::text[] and "is_bundle" = any ($3::boolean[])')
    expect(w.params).toEqual([['Launched', 'Retired'], ['KE'], [false]])
  })

  it('an unknown filter is a 400 naming the supported ones', () => {
    const r = parseQuery('productOffering', qs('price=10'))
    expect(r.ok).toBe(false)
    if (r.ok) return
    expect(r.error.status).toBe(400)
    expect(r.error.body.message).toContain('Unsupported filter: price')
    for (const f of supportedFilters('productOffering')) expect(r.error.body.message).toContain(f)
  })

  it('quote dates take gt and lt, ISO only', () => {
    const r = parseQuery('quote', qs('quoteDate.gt=2026-12-01T00:00:00Z&state=approved'))
    expect(r.ok && buildWhere(r.value.filters).sql).toBe(' where "quote_date" > $1::timestamptz and "state" = any ($2::text[])')
    expect(parseQuery('quote', qs('quoteDate.gt=yesterday')).ok).toBe(false)
  })

  it('partnership takes onboardingState; catalog takes no filters', () => {
    expect(parseQuery('partnership', qs('onboardingState=live')).ok).toBe(true)
    const r = parseQuery('catalog', qs('name=x'))
    expect(!r.ok && r.error.body.message).toContain('takes no attribute filters')
  })

  it('sorting is by id only', () => {
    expect(parseQuery('quote', qs('sort=id')).ok).toBe(true)
    expect(parseQuery('quote', qs('sort=-quoteDate')).ok).toBe(false)
  })
})

describe('paging', () => {
  it('defaults to 50, caps at the maximum, refuses nonsense', () => {
    const r = parseQuery('category', qs(''))
    expect(r.ok && [r.value.offset, r.value.limit]).toEqual([0, 50])
    const big = parseQuery('category', qs('limit=5000&offset=10'))
    expect(big.ok && [big.value.offset, big.value.limit]).toEqual([10, 200])
    expect(parseQuery('category', qs('limit=0')).ok).toBe(false)
    expect(parseQuery('category', qs('offset=-1')).ok).toBe(false)
    const custom = parseQuery('category', qs('limit=500'), { pageDefault: 20, pageMax: 300 })
    expect(custom.ok && custom.value.limit).toBe(300)
  })

  it('206 while more rows exist, 200 when complete, with both counts', () => {
    expect(pageResult(120, 50, 0)).toEqual({ status: 206, headers: { 'X-Total-Count': '120', 'X-Result-Count': '50' } })
    expect(pageResult(120, 20, 100).status).toBe(200)
    expect(pageResult(0, 0, 0).status).toBe(200)
  })
})

describe('fields and href', () => {
  it('keeps id, href and @type always', () => {
    const r = withHref({ id: 'SKU 1', '@type': 'ProductOffering', name: 'A', description: 'B' }, 'https://x/v5/productOffering/')
    expect(r.href).toBe('https://x/v5/productOffering/SKU%201')
    expect(projectFields(r, ['name'])).toEqual({ id: 'SKU 1', '@type': 'ProductOffering', name: 'A', href: r.href })
    expect(projectFields(r, null)).toEqual(r)
  })
  it('fields must be attribute names', () => {
    expect(parseQuery('quote', qs('fields=state,note')).ok).toBe(true)
    expect(parseQuery('quote', qs('fields=state;drop')).ok).toBe(false)
  })
})

describe('errors', () => {
  it('maps Postgres codes', () => {
    expect(statusForPgCode('P0001')).toBe(422)
    expect(statusForPgCode('42501')).toBe(403)
    expect(statusForPgCode('23505')).toBe(409)
    expect(statusForPgCode('22P02')).toBe(400)
    expect(statusForPgCode('XX000')).toBe(500)
    expect(statusForPgCode(undefined)).toBe(500)
  })
  it('passes the database sentence through, never SQL on a 500', () => {
    expect(fromPgError({ code: 'P0001', message: 'This quote ran out on 01 Dec 2026.' }, 'ref').body.message)
      .toBe('This quote ran out on 01 Dec 2026.')
    const e = fromPgError({ code: '42P01', message: 'relation "secret_table" does not exist' }, 'ref-1')
    expect(e.status).toBe(500)
    expect(e.body.message).not.toContain('secret_table')
    expect(e.body.referenceError).toBe('ref-1')
  })
  it('has the TMF shape and the right headers', () => {
    expect(tmfError(404, 'gone').body).toEqual({ code: '404', reason: 'Not Found', message: 'gone', status: '404', '@type': 'Error' })
    expect(unauthorized().headers['WWW-Authenticate']).toMatch(/^Bearer/)
    expect(methodNotAllowed(['GET']).headers.Allow).toBe('GET')
    expect(tooMany(12.2).headers['Retry-After']).toBe('13')
  })
})

describe('quote state maps', () => {
  it('five statuses onto five states, one to one', () => {
    const states = Object.values(QUOTE_STATE)
    expect(new Set(states).size).toBe(5)
    expect(quoteState('submitted')).toBe('inProgress')
    expect(quoteState('quoted', true)).toBe('approved')
    expect(quoteState('declined')).toBe('rejected')
    expect(quoteState('withdrawn')).toBe('cancelled')
  })
  it('PATCH accepts only accepted, rejected and cancelled, and maps back', () => {
    expect(Object.keys(PATCH_STATUS).sort()).toEqual(['accepted', 'cancelled', 'rejected'])
    for (const [state, status] of Object.entries(PATCH_STATUS)) expect(QUOTE_STATE[status]).toBe(state)
    expect(patchStatus('inProgress')).toBeNull()
    expect(patchStatus('pending')).toBeNull()
  })
  it('lifecycle covers every product status', () => {
    for (const s of ['draft', 'pending', 'rejected', 'scheduled', 'live', 'paused', 'suspended', 'retired']) expect(lifecycle(s)).not.toBeNull()
    expect(lifecycle('live')).toBe('Launched')
    expect(lifecycle('paused')).toBe('Suspended')
  })
})

describe('merge-patch', () => {
  const mp = 'application/merge-patch+json'
  it('accept, cancel, a note alone', () => {
    expect(validateQuotePatch(mp, { state: 'accepted' })).toEqual({ ok: true, value: { kind: 'state', status: 'accepted', state: 'accepted', note: null } })
    expect(validateQuotePatch(mp, { state: 'cancelled' }).ok).toBe(true)
    expect(validateQuotePatch(mp, { note: [{ text: 'Please hurry' }] })).toEqual({ ok: true, value: { kind: 'note', note: 'Please hurry' } })
  })
  it('reject needs a note', () => {
    expect(validateQuotePatch(mp, { state: 'rejected' }).ok).toBe(false)
    const r = validateQuotePatch(mp, { state: 'rejected', note: [{ text: 'Too dear' }] })
    expect(r.ok && r.value).toEqual({ kind: 'state', status: 'declined', state: 'rejected', note: 'Too dear' })
  })
  it('anything else is a 400 listing what can be patched', () => {
    const r = validateQuotePatch(mp, { quoteItem: [] })
    expect(!r.ok && r.error.status).toBe(400)
    expect(!r.ok && r.error.body.message).toContain('Only these can be patched')
    expect(validateQuotePatch(mp, { state: 'approved' }).ok).toBe(false)
    expect(validateQuotePatch('text/plain', { state: 'accepted' }).ok).toBe(false)
  })
})

describe('POST quote', () => {
  it('maps lines, target, date, note and external id; names what it ignored', () => {
    const r = mapQuoteCreate({
      externalId: 'PO-1', description: 'Routers', requestedQuoteCompletionDate: '2026-12-20T00:00:00Z',
      note: [{ text: 'Two sites' }, { text: 'second' }], billingAccount: { id: 'x' },
      quoteItem: [{ quantity: 3, productOffering: { id: 'SKU-1' }, quoteItemPrice: [{ name: 'Target', price: { taxIncludedAmount: { unit: 'INR', value: 99 } } }], product: {} }],
    })
    expect(r.ok).toBe(true)
    if (!r.ok) return
    expect(r.value).toEqual({
      subject: 'Routers', neededBy: '2026-12-20', note: 'Two sites', externalId: 'PO-1',
      lines: [{ product_id: 'SKU-1', quantity: 3, target_unit_price: 99 }],
      ignored: ['billingAccount', 'quoteItem[0].product', 'note[1]'],
    })
  })
  it('refuses a quote with no items, a bad quantity, or too many lines', () => {
    expect(mapQuoteCreate({}).ok).toBe(false)
    expect(mapQuoteCreate({ quoteItem: [{ quantity: 0, productOffering: { id: 'a' } }] }).ok).toBe(false)
    expect(mapQuoteCreate({ quoteItem: [{ quantity: 1 }] }).ok).toBe(false)
    expect(mapQuoteCreate({ quoteItem: Array.from({ length: 101 }, () => ({ quantity: 1, productOffering: { id: 'a' } })) }).ok).toBe(false)
  })
})

describe('hub query', () => {
  it('parses eventType and whitelisted filters', () => {
    const r = parseHubQuery('AP-QUO', 'eventType=QuoteStateChangeEvent&state=approved,accepted')
    expect(r.ok && r.value).toEqual({ eventTypes: ['QuoteStateChangeEvent'], filters: { state: ['approved', 'accepted'] } })
    expect(parseHubQuery('AP-CAT', null)).toEqual({ ok: true, value: { eventTypes: [], filters: {} } })
  })
  it('refuses another API\'s event and an unknown filter', () => {
    expect(parseHubQuery('AP-CAT', 'eventType=QuoteStateChangeEvent').ok).toBe(false)
    const r = parseHubQuery('AP-PSH', 'gate=x')
    expect(!r.ok && r.error.body.message).toContain('Supported: eventType, onboardingState')
  })
  it('matches filters on the resource as the listener sees it', () => {
    const offering = { lifecycleStatus: 'Launched', place: [{ id: 'KE' }, { id: 'IN' }], category: [{ id: 'iot' }] }
    expect(matchesFilters(offering, { 'place.id': ['KE'] })).toBe(true)
    expect(matchesFilters(offering, { 'place.id': ['AE'] })).toBe(false)
    expect(matchesFilters(offering, { lifecycleStatus: ['Launched'], 'category.id': ['iot'] })).toBe(true)
    expect(matchesFilters(offering, {})).toBe(true)
  })
  it('callbacks are public https only', () => {
    expect(callbackProblem('https://example.com/hook')).toBeNull()
    expect(callbackProblem('http://example.com/hook')).toMatch(/https/)
    expect(callbackProblem('https://127.0.0.1/x')).not.toBeNull()
    expect(callbackProblem('https://10.1.2.3/x')).not.toBeNull()
    expect(callbackProblem('https://localhost/x')).not.toBeNull()
    expect(callbackProblem('https://user:pw@example.com/')).not.toBeNull()
    expect(callbackProblem('https://[::1]/x')).not.toBeNull()
  })
})

describe('retries', () => {
  it('after 1, 5, 30, 120 and 720 minutes, then failed', () => {
    expect(RETRY_MINUTES).toEqual([1, 5, 30, 120, 720])
    expect([1, 2, 3, 4, 5].map(retryDelayMinutes)).toEqual([1, 5, 30, 120, 720])
    expect(retryDelayMinutes(6)).toBeNull()
  })
})

describe('signing', () => {
  it('HMAC-SHA256 of the exact body, verified in constant time', async () => {
    // RFC 4231 test case 2.
    expect(await signBody('Jefe', 'what do ya want for nothing?'))
      .toBe('sha256=5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843')
    const sig = await signBody('s3cret', '{"a":1}')
    expect(await verifySignature('s3cret', '{"a":1}', sig)).toBe(true)
    expect(await verifySignature('s3cret', '{"a":2}', sig)).toBe(false)
    expect(await verifySignature('s3cret', '{"a":1}', null)).toBe(false)
    expect(timingSafeEqual('abc', 'abc')).toBe(true)
    expect(timingSafeEqual('abc', 'abd')).toBe(false)
    expect(timingSafeEqual('abc', 'abcd')).toBe(false)
    expect(await sha256Hex('abc')).toBe('ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad')
  })
  it('builds the envelope around the resource', () => {
    const env = buildEnvelope({ event_id: 'e1', event_type: 'QuoteStateChangeEvent', event_time: '2026-12-22T10:00:00Z',
                                correlation_id: 'ENQ-1', resource_kind: 'quote', api_id: 'AP-QUO' }, { id: 'ENQ-1' })
    expect(env).toEqual({ eventId: 'e1', eventTime: '2026-12-22T10:00:00.000Z', eventType: 'QuoteStateChangeEvent',
                          correlationId: 'ENQ-1', domain: 'quoteManagement', event: { quote: { id: 'ENQ-1' } } })
  })
})

describe('token request', () => {
  const form = 'application/x-www-form-urlencoded'
  it('takes HTTP Basic', () => {
    const r = parseTokenRequest('Basic ' + btoa('cid_1:sec ret'), form, 'grant_type=client_credentials&scope=quote:read%20quote:write')
    expect(r).toEqual({ ok: true, value: { clientId: 'cid_1', clientSecret: 'sec ret', scopes: ['quote:read', 'quote:write'] } })
  })
  it('takes the form', () => {
    const r = parseTokenRequest(null, form, 'grant_type=client_credentials&client_id=cid_2&client_secret=s')
    expect(r).toEqual({ ok: true, value: { clientId: 'cid_2', clientSecret: 's', scopes: null } })
  })
  it('refuses another grant, both ways at once, a missing secret and JSON', () => {
    expect(parseTokenRequest(null, form, 'grant_type=password').ok).toBe(false)
    expect(parseTokenRequest('Basic ' + btoa('a:b'), form, 'grant_type=client_credentials&client_secret=c').ok).toBe(false)
    const missing = parseTokenRequest(null, form, 'grant_type=client_credentials&client_id=a')
    expect(!missing.ok && missing.error.status).toBe(401)
    expect(parseTokenRequest(null, 'application/json', '{}').ok).toBe(false)
  })
  it('turns the database answer into OAuth responses', () => {
    expect(tokenResponse({ access_token: 't', expires_in: 3600, scope: 'quote:read' }).status).toBe(200)
    expect(tokenResponse({ error: 'invalid_client' }).status).toBe(401)
    const locked = tokenResponse({ error: 'invalid_client', locked: true, retry_after: 42 })
    expect([locked.status, locked.headers['Retry-After']]).toEqual([429, '42'])
    expect(tokenResponse({ error: 'invalid_scope' }).status).toBe(400)
  })
})

describe('routes', () => {
  it('serves reads, quote writes, hubs and the token', () => {
    expect(matchRoute('POST', '/oauth2/token').kind).toBe('token')
    const po = matchRoute('GET', '/productCatalogManagement/v5/productOffering')
    expect(po.kind === 'collection' && [po.view, po.scope]).toEqual(['tmf620_product_offering', 'catalogue:read'])
    const q = matchRoute('PATCH', '/quoteManagement/v4/quote/ENQ-1')
    expect(q.kind === 'item' && [q.id, q.scope, q.write]).toEqual(['ENQ-1', 'quote:write', true])
    const hub = matchRoute('DELETE', '/partnershipManagement/v4/hub/HUB-1')
    expect(hub.kind === 'hub' && [hub.id, hub.scope]).toEqual(['HUB-1', 'partnership:read'])
  })
  it('405 with Allow for operations not offered, 404 for unknown paths', () => {
    const del = matchRoute('DELETE', '/quoteManagement/v4/quote/ENQ-1')
    expect(del).toEqual({ kind: 'notAllowed', allow: ['GET', 'PATCH'] })
    expect(matchRoute('POST', '/productCatalogManagement/v5/productOffering')).toEqual({ kind: 'notAllowed', allow: ['GET'] })
    expect(matchRoute('PATCH', '/partnershipManagement/v4/partnership/P1')).toEqual({ kind: 'notAllowed', allow: ['GET'] })
    expect(matchRoute('GET', '/productCatalogManagement/v4/productOffering').kind).toBe('notFound')
    expect(matchRoute('GET', '/tmf650/whatever').kind).toBe('notFound')
  })
  it('reads the path after the function name', () => {
    expect(apiPath('/functions/v1/tmf-api/quoteManagement/v4/quote')).toBe('/quoteManagement/v4/quote')
    expect(apiPath('/tmf-api/oauth2/token')).toBe('/oauth2/token')
  })
})

describe('screens', () => {
  const hub = (over: Partial<Listener> = {}): Listener => ({
    id: 'HUB-1', application_id: 'APP-1', api_id: 'AP-QUO', environment: 'sandbox', callback: 'https://x', query: null,
    owner_kind: 'account', partner_id: null, account_id: 'ENT-1', state: 'active', disabled_reason: null,
    created_at: '2026-12-22', last_success_at: '2026-12-22T10:00:00Z', last_failure_at: null, failing_since: null, last_error: null, ...over,
  })
  const row = (state: OutboxEntry['state'], hub_id = 'HUB-1'): OutboxEntry => ({
    id: 1, hub_id, event_type: 'QuoteStateChangeEvent', resource_kind: 'quote', resource_id: 'ENQ-1', state, attempts: 6,
    next_attempt_at: '', last_http_status: 500, last_error: 'The listener answered 500.', created_at: '', sent_at: null,
  })
  it('summarises a listener', () => {
    expect(listenerSummary(hub(), [row('failed'), row('failed', 'HUB-2'), row('pending')]))
      .toMatchObject({ status: 'active', failed: 1, pending: 1 })
    expect(listenerSummary(hub({ state: 'disabled' }), []).status).toBe('disabled')
    expect(listenerSummary(hub({ failing_since: '2026-12-22' }), []).status).toBe('failing')
  })
  it('lists lockouts: five failures inside ten minutes', () => {
    const now = new Date('2026-12-22T10:10:00Z')
    const fail = (min: number, id = 'cid_a') => ({ id: min, client_id: id, ok: false, outcome: 'invalid_client', attempted_at: `2026-12-22T10:0${min}:00Z` })
    expect(lockouts([1, 2, 3, 4, 5].map(m => fail(m)), now)).toEqual([{ client_id: 'cid_a', failures: 5, until: '2026-12-22T10:11:00.000Z' }])
    expect(lockouts([1, 2, 3, 4].map(m => fail(m)), now)).toEqual([])
  })
  it('knows a missing table from a real error', () => {
    expect(isMissing({ code: '42P01' })).toBe(true)
    expect(isMissing({ code: 'PGRST205', message: 'Could not find the table' })).toBe(true)
    expect(isMissing({ code: '42501', message: 'permission denied' })).toBe(false)
  })
})

describe('fix round 1', () => {
  it('refuses every private, shared, link-local and reserved address', async () => {
    const { ipProblem } = await import('./tmf')
    for (const ip of ['127.0.0.1', '10.0.0.1', '172.16.0.1', '192.168.1.1', '169.254.169.254', '100.64.0.1', '0.0.0.0',
                      '198.18.0.1', '192.0.0.1', '224.0.0.1', '::1', '::', 'fd00::1', 'fe80::1', '::ffff:127.0.0.1', '::7f00:1', '64:ff9b::7f00:1']) {
      expect(ipProblem(ip), ip).not.toBeNull()
    }
    for (const ip of ['8.8.8.8', '2606:4700::1111']) expect(ipProblem(ip), ip).toBeNull()
    expect(callbackProblem('https://2130706433/')).not.toBeNull()
    expect(callbackProblem('https://0x7f000001/')).not.toBeNull()
    expect(callbackProblem('https://metadata.google.internal/')).not.toBeNull()
  })
  it('a malformed percent escape is a 400, not a 500', () => {
    expect(matchRoute('GET', '/quoteManagement/v4/quote/%E0%A4%A')).toEqual({ kind: 'badRequest', message: 'The path has a malformed percent escape.' })
  })
})
