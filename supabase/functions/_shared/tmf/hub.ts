/* Hubs: the `query` parser, the send-time filter, the callback check, the
   retry schedule, the event envelope and HMAC signing. Web Crypto only, so
   it runs in Deno and in Vitest alike. */

import { tmfError, type ErrorResponse } from './errors.ts'

export type HubApi = 'AP-CAT' | 'AP-QUO' | 'AP-PSH'

export const HUB_EVENTS: Record<HubApi, string[]> = {
  'AP-CAT': ['ProductOfferingCreateEvent', 'ProductOfferingStateChangeEvent',
             'ProductOfferingAttributeValueChangeEvent', 'ProductOfferingPriceAttributeValueChangeEvent'],
  'AP-QUO': ['QuoteCreateEvent', 'QuoteStateChangeEvent'],
  'AP-PSH': ['PartnershipCreateEvent', 'PartnershipAttributeValueChangeEvent'],
}

/* The same whitelist as the resource filters (tmf_hub_filters_allowed). */
export const HUB_FILTERS: Record<HubApi, string[]> = {
  'AP-CAT': ['lifecycleStatus', 'name', 'category.id', 'place.id', 'marketSegment', 'isBundle', 'priceType'],
  'AP-QUO': ['state', 'externalId'],
  'AP-PSH': ['onboardingState'],
}

export const MAX_HUBS = 10

export interface HubQuery {
  eventTypes: string[]
  filters: Record<string, string[]>
}

export function parseHubQuery(api: HubApi, query: string | null | undefined): { ok: true; value: HubQuery } | { ok: false; error: ErrorResponse } {
  const out: HubQuery = { eventTypes: [], filters: {} }
  const q = (query ?? '').trim().replace(/^\?/, '')
  if (!q) return { ok: true, value: out }
  const unknown: string[] = []
  for (const part of q.split('&')) {
    if (!part) continue
    const eq = part.indexOf('=')
    if (eq <= 0) return { ok: false, error: tmfError(400, `The query part "${part}" is not name=value.`) }
    const key = decodeURIComponent(part.slice(0, eq).trim())
    const values = decodeURIComponent(part.slice(eq + 1)).split(',').map(s => s.trim()).filter(Boolean)
    if (values.length === 0) return { ok: false, error: tmfError(400, `${key} needs a value.`) }
    if (key === 'eventType') {
      const bad = values.filter(v => !HUB_EVENTS[api].includes(v))
      if (bad.length) return { ok: false, error: tmfError(400, `This API publishes no ${bad.join(', ')}. Events: ${HUB_EVENTS[api].join(', ')}.`) }
      out.eventTypes = [...new Set([...out.eventTypes, ...values])]
    } else if (HUB_FILTERS[api].includes(key)) {
      out.filters[key] = values
    } else {
      unknown.push(key)
    }
  }
  if (unknown.length) {
    return { ok: false, error: tmfError(400, `Unsupported filter: ${unknown.join(', ')}. Supported: eventType, ${HUB_FILTERS[api].join(', ')}.`) }
  }
  return { ok: true, value: out }
}

function valuesAt(resource: Record<string, unknown>, path: string): string[] {
  const [head, tail] = path.split('.')
  const v = resource[head]
  const list = Array.isArray(v) ? v : v === undefined || v === null ? [] : [v]
  return list.flatMap(x => {
    if (tail) return typeof x === 'object' && x !== null && (x as Record<string, unknown>)[tail] !== undefined ? [String((x as Record<string, unknown>)[tail])] : []
    if (typeof x === 'object' && x !== null && 'id' in (x as Record<string, unknown>)) return [String((x as Record<string, unknown>).id)]
    return [String(x)]
  })
}

/* Equality, comma values OR, every filter must match. */
export function matchesFilters(resource: Record<string, unknown>, filters: Record<string, string[]> | null | undefined): boolean {
  for (const [key, wanted] of Object.entries(filters ?? {})) {
    const have = valuesAt(resource, key)
    if (!have.some(h => wanted.includes(h))) return false
  }
  return true
}

const PRIVATE_HOST = /^(localhost|.*\.(localhost|local|internal|home|lan))\.?$/i

/* Why an address may not be called back (null when it may): loopback,
   private, shared, link-local (the cloud metadata address), benchmarking,
   documentation, multicast and reserved IPv4; IPv6 loopback, unspecified,
   unique-local, link-local, multicast, mapped, compatible and NAT64. The same
   ranges as tmf_callback_problem in SQL. Used on literal hosts at
   registration and on every resolved address at send time. */
export function ipProblem(ip: string): string | null {
  const h = ip.trim().toLowerCase().replace(/^\[|\]$/g, '')
  const v4 = h.match(/^(\d+)\.(\d+)\.(\d+)\.(\d+)$/)
  if (v4) {
    const [a, b, c] = [Number(v4[1]), Number(v4[2]), Number(v4[3])]
    if (a === 0 || a === 10 || a === 127 || a >= 224 || (a === 100 && b >= 64 && b <= 127) || (a === 169 && b === 254) ||
        (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168) || (a === 192 && b === 0 && (c === 0 || c === 2)) ||
        (a === 198 && (b === 18 || b === 19)) || (a === 198 && b === 51 && c === 100) || (a === 203 && b === 0 && c === 113)) {
      return 'callback must be a public address.'
    }
    return null
  }
  if (h.includes(':')) {
    if (h === '::' || h === '::1' || /^(fc|fd|fe[89ab]|ff)/.test(h) || h.startsWith('::') || h.startsWith('64:ff9b:') ||
        h.startsWith('2001:db8:') || h.startsWith('100::')) {
      return 'callback must be a public address.'
    }
  }
  return null
}

/* https only, a real host name or public address, no credentials, at most
   2,000 characters. The URL parser turns decimal and hex spellings
   (https://2130706433/) into dotted addresses, so those are judged too. */
export function callbackProblem(url: unknown): string | null {
  if (typeof url !== 'string' || url.length > 2000) return 'callback is an https URL of at most 2,000 characters.'
  let u: URL
  try { u = new URL(url) } catch { return 'callback is not a URL.' }
  if (u.protocol !== 'https:') return 'callback must be https.'
  if (u.username || u.password) return 'callback cannot carry credentials.'
  const host = u.hostname.replace(/^\[|\]$/g, '')
  if (!host) return 'callback has no host.'
  if (PRIVATE_HOST.test(host)) return 'callback must be a public host.'
  return ipProblem(host)
}

/* After the 1st..5th failure; a 6th failure is final. */
export const RETRY_MINUTES = [1, 5, 30, 120, 720]

export function retryDelayMinutes(attempts: number): number | null {
  if (attempts < 1) return 0
  return attempts <= RETRY_MINUTES.length ? RETRY_MINUTES[attempts - 1] : null
}

export const RESOURCE_VIEW: Record<string, string> = {
  productOffering: 'tmf620_product_offering',
  productOfferingPrice: 'tmf620_product_offering_price',
  quote: 'tmf648_quote',
  partnership: 'tmf668_partnership',
}

export const API_DOMAIN: Record<HubApi, string> = {
  'AP-CAT': 'productCatalogManagement',
  'AP-QUO': 'quoteManagement',
  'AP-PSH': 'partnershipManagement',
}

export interface OutboxRow {
  event_id: string
  event_type: string
  event_time: string | Date
  correlation_id: string | null
  resource_kind: string
  api_id: string
}

export function buildEnvelope(row: OutboxRow, resource: Record<string, unknown>) {
  const at = row.event_time instanceof Date ? row.event_time.toISOString() : new Date(row.event_time).toISOString()
  return {
    eventId: row.event_id,
    eventTime: at,
    eventType: row.event_type,
    correlationId: row.correlation_id ?? undefined,
    domain: API_DOMAIN[row.api_id as HubApi] ?? row.api_id,
    event: { [row.resource_kind]: resource },
  }
}

const enc = new TextEncoder()

function hex(buf: ArrayBuffer): string {
  return [...new Uint8Array(buf)].map(b => b.toString(16).padStart(2, '0')).join('')
}

export async function sha256Hex(text: string): Promise<string> {
  return hex(await crypto.subtle.digest('SHA-256', enc.encode(text)))
}

/* X-Aventa-Signature: sha256=<HMAC-SHA256 of the exact body, hex>. */
export async function signBody(secret: string, body: string): Promise<string> {
  const key = await crypto.subtle.importKey('raw', enc.encode(secret), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign'])
  return 'sha256=' + hex(await crypto.subtle.sign('HMAC', key, enc.encode(body)))
}

/* Constant time for equal lengths; a length difference is not secret. */
export function timingSafeEqual(a: string, b: string): boolean {
  const x = enc.encode(a)
  const y = enc.encode(b)
  let diff = x.length ^ y.length
  const n = Math.max(x.length, y.length)
  for (let i = 0; i < n; i++) diff |= (x[i] ?? 0) ^ (y[i] ?? 0)
  return diff === 0
}

export async function verifySignature(secret: string, body: string, header: string | null): Promise<boolean> {
  if (!header) return false
  return timingSafeEqual(await signBody(secret, body), header.trim())
}
