/* Filtering, paging, sorting and `fields` (decision 7). Pure: the function
   turns the result into SQL with bound parameters; columns come only from the
   whitelist, never from the request. */

import { tmfError, type ErrorResponse } from './errors.ts'

export type FilterKind = 'scalar' | 'array' | 'bool' | 'gt' | 'lt'

export interface FilterSpec {
  column: string
  kind: FilterKind
}

export type ResourceName =
  | 'catalog' | 'category' | 'productOffering' | 'productSpecification' | 'productOfferingPrice'
  | 'quote' | 'partnershipSpecification' | 'partnership'

/* The whitelist per resource. The TMF attribute on the left, the view column
   on the right. */
export const FILTERS: Record<ResourceName, Record<string, FilterSpec>> = {
  catalog: {},
  category: {},
  productSpecification: {},
  partnershipSpecification: {},
  productOffering: {
    lifecycleStatus: { column: 'lifecycle_status', kind: 'scalar' },
    name: { column: 'name', kind: 'scalar' },
    'category.id': { column: 'category_ids', kind: 'array' },
    'place.id': { column: 'place_ids', kind: 'array' },
    marketSegment: { column: 'market_segments', kind: 'array' },
    isBundle: { column: 'is_bundle', kind: 'bool' },
  },
  productOfferingPrice: {
    priceType: { column: 'price_type', kind: 'scalar' },
    'place.id': { column: 'place_ids', kind: 'array' },
  },
  quote: {
    state: { column: 'state', kind: 'scalar' },
    externalId: { column: 'external_id', kind: 'scalar' },
    'quoteDate.gt': { column: 'quote_date', kind: 'gt' },
    'quoteDate.lt': { column: 'quote_date', kind: 'lt' },
  },
  partnership: {
    onboardingState: { column: 'onboarding_state', kind: 'scalar' },
  },
}

export const RESERVED = new Set(['fields', 'offset', 'limit', 'sort'])

export interface ParsedFilter {
  attribute: string
  column: string
  kind: FilterKind
  values: string[]
}

export interface ParsedQuery {
  filters: ParsedFilter[]
  fields: string[] | null
  offset: number
  limit: number
}

export interface PageSettings {
  pageDefault: number
  pageMax: number
}

export const DEFAULT_PAGE: PageSettings = { pageDefault: 50, pageMax: 200 }

const INT = /^\d+$/
const ISO = /^\d{4}-\d{2}-\d{2}(T\d{2}:\d{2}(:\d{2}(\.\d+)?)?(Z|[+-]\d{2}:?\d{2})?)?$/

export function supportedFilters(resource: ResourceName): string[] {
  return Object.keys(FILTERS[resource])
}

export function parseQuery(resource: ResourceName, params: URLSearchParams, page: PageSettings = DEFAULT_PAGE):
  { ok: true; value: ParsedQuery } | { ok: false; error: ErrorResponse } {
  const whitelist = FILTERS[resource]
  const filters: ParsedFilter[] = []
  let fields: string[] | null = null
  let offset = 0
  let limit = page.pageDefault
  const unknown: string[] = []

  for (const [key, raw] of params.entries()) {
    if (key === 'fields') {
      fields = raw.split(',').map(s => s.trim()).filter(Boolean)
      if (fields.some(f => !/^[@A-Za-z][A-Za-z0-9_]*$/.test(f))) {
        return { ok: false, error: tmfError(400, 'fields takes a comma-separated list of top-level attributes.') }
      }
      continue
    }
    if (key === 'offset') {
      if (!INT.test(raw)) return { ok: false, error: tmfError(400, 'offset is a whole number, 0 or more.') }
      offset = Number(raw)
      continue
    }
    if (key === 'limit') {
      if (!INT.test(raw) || Number(raw) < 1) return { ok: false, error: tmfError(400, `limit is a whole number from 1 to ${page.pageMax}.`) }
      limit = Math.min(Number(raw), page.pageMax)
      continue
    }
    if (key === 'sort') {
      if (raw !== 'id') return { ok: false, error: tmfError(400, 'Results are sorted by id only (sort=id).') }
      continue
    }
    const spec = whitelist[key]
    if (!spec) { unknown.push(key); continue }
    const values = raw.split(',').map(s => s.trim()).filter(s => s !== '')
    if (values.length === 0) return { ok: false, error: tmfError(400, `${key} needs a value.`) }
    if (spec.kind === 'bool' && values.some(v => v !== 'true' && v !== 'false')) {
      return { ok: false, error: tmfError(400, `${key} is true or false.`) }
    }
    if ((spec.kind === 'gt' || spec.kind === 'lt') && (values.length !== 1 || !ISO.test(values[0]))) {
      return { ok: false, error: tmfError(400, `${key} takes one ISO 8601 date-time.`) }
    }
    filters.push({ attribute: key, column: spec.column, kind: spec.kind, values })
  }

  if (unknown.length > 0) {
    const supported = supportedFilters(resource)
    return {
      ok: false,
      error: tmfError(400, `Unsupported filter${unknown.length > 1 ? 's' : ''}: ${unknown.join(', ')}. ` +
        (supported.length ? `Supported: ${supported.join(', ')}` : 'This resource takes no attribute filters') +
        ', plus fields, offset, limit and sort=id.'),
    }
  }
  return { ok: true, value: { filters, fields, offset, limit } }
}

/* `where` clause and parameters, numbered from `start` ($1 by default). */
export function buildWhere(filters: ParsedFilter[], start = 1): { sql: string; params: unknown[] } {
  const parts: string[] = []
  const params: unknown[] = []
  let n = start
  for (const f of filters) {
    const col = `"${f.column.replace(/"/g, '')}"`
    switch (f.kind) {
      case 'scalar':
        parts.push(`${col} = any ($${n}::text[])`); params.push(f.values); break
      case 'array':
        parts.push(`${col} && $${n}::text[]`); params.push(f.values); break
      case 'bool':
        parts.push(`${col} = any ($${n}::boolean[])`); params.push(f.values.map(v => v === 'true')); break
      case 'gt':
        parts.push(`${col} > $${n}::timestamptz`); params.push(f.values[0]); break
      case 'lt':
        parts.push(`${col} < $${n}::timestamptz`); params.push(f.values[0]); break
    }
    n++
  }
  return { sql: parts.length ? ' where ' + parts.join(' and ') : '', params }
}

/* 200 when complete, 206 while more remain (decision 7). */
export function pageResult(total: number, count: number, offset: number): { status: 200 | 206; headers: Record<string, string> } {
  const more = offset + count < total
  return {
    status: more ? 206 : 200,
    headers: { 'X-Total-Count': String(total), 'X-Result-Count': String(count) },
  }
}

/* `fields=`: top-level attributes only; id, href and @type always kept. */
export function projectFields<T extends Record<string, unknown>>(resource: T, fields: string[] | null): Partial<T> {
  if (!fields || fields.length === 0) return resource
  const keep = new Set(['id', 'href', '@type', ...fields])
  const out: Record<string, unknown> = {}
  for (const [k, v] of Object.entries(resource)) if (keep.has(k)) out[k] = v
  return out as Partial<T>
}

export function withHref<T extends Record<string, unknown>>(resource: T, base: string): T & { href: string } {
  const id = String(resource.id ?? '')
  return { ...resource, href: `${base.replace(/\/$/, '')}/${encodeURIComponent(id)}` }
}
