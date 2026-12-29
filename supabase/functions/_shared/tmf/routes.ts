/* Which route a path is, which scope it needs and which view serves it. */

import type { ResourceName } from './query.ts'
import type { HubApi } from './hub.ts'

export interface ApiBase {
  api: HubApi
  versionId: string
  prefix: string
  readScope: string
  writeScope?: string
}

export const APIS: ApiBase[] = [
  { api: 'AP-CAT', versionId: 'AP-CAT@5.0.0', prefix: '/productCatalogManagement/v5', readScope: 'catalogue:read' },
  { api: 'AP-QUO', versionId: 'AP-QUO@4.0.0', prefix: '/quoteManagement/v4', readScope: 'quote:read', writeScope: 'quote:write' },
  { api: 'AP-PSH', versionId: 'AP-PSH@4.0.0', prefix: '/partnershipManagement/v4', readScope: 'partnership:read' },
]

export const RESOURCES: Record<HubApi, Partial<Record<string, { name: ResourceName; view: string; writable: boolean }>>> = {
  'AP-CAT': {
    catalog: { name: 'catalog', view: 'tmf620_catalog', writable: false },
    category: { name: 'category', view: 'tmf620_category', writable: false },
    productOffering: { name: 'productOffering', view: 'tmf620_product_offering', writable: false },
    productSpecification: { name: 'productSpecification', view: 'tmf620_product_specification', writable: false },
    productOfferingPrice: { name: 'productOfferingPrice', view: 'tmf620_product_offering_price', writable: false },
  },
  'AP-QUO': {
    quote: { name: 'quote', view: 'tmf648_quote', writable: true },
  },
  'AP-PSH': {
    partnershipSpecification: { name: 'partnershipSpecification', view: 'tmf668_partnership_specification', writable: false },
    partnership: { name: 'partnership', view: 'tmf668_partnership', writable: false },
  },
}

export type Route =
  | { kind: 'token' }
  | { kind: 'collection' | 'item'; base: ApiBase; resource: ResourceName; view: string; id?: string; scope: string; write: boolean }
  | { kind: 'hub'; base: ApiBase; id?: string; scope: string }
  | { kind: 'notAllowed'; allow: string[] }
  | { kind: 'notFound' }
  | { kind: 'badRequest'; message: string }

/* `path` is what follows /functions/v1/tmf-api (or a custom domain). */
export function matchRoute(method: string, rawPath: string): Route {
  const path = rawPath.replace(/\/+$/, '') || '/'
  const m = method.toUpperCase()
  if (path === '/oauth2/token') return m === 'POST' ? { kind: 'token' } : { kind: 'notAllowed', allow: ['POST'] }

  const base = APIS.find(a => path === a.prefix || path.startsWith(a.prefix + '/'))
  if (!base) return { kind: 'notFound' }
  let rest: string[]
  try {
    rest = path.slice(base.prefix.length).split('/').filter(Boolean).map(s => decodeURIComponent(s))
  } catch {
    return { kind: 'badRequest', message: 'The path has a malformed percent escape.' }
  }
  if (rest.length === 0 || rest.length > 2) return { kind: 'notFound' }

  if (rest[0] === 'hub') {
    if (rest.length === 1) return m === 'POST' ? { kind: 'hub', base, scope: base.readScope } : { kind: 'notAllowed', allow: ['POST'] }
    return m === 'DELETE' ? { kind: 'hub', base, id: rest[1], scope: base.readScope } : { kind: 'notAllowed', allow: ['DELETE'] }
  }

  const res = RESOURCES[base.api][rest[0]]
  if (!res) return { kind: 'notFound' }
  if (rest.length === 1) {
    if (m === 'GET') return { kind: 'collection', base, resource: res.name, view: res.view, scope: base.readScope, write: false }
    if (m === 'POST' && res.writable && base.writeScope) {
      return { kind: 'collection', base, resource: res.name, view: res.view, scope: base.writeScope, write: true }
    }
    return { kind: 'notAllowed', allow: res.writable ? ['GET', 'POST'] : ['GET'] }
  }
  const id = rest[1]
  if (m === 'GET') return { kind: 'item', base, resource: res.name, view: res.view, id, scope: base.readScope, write: false }
  if (m === 'PATCH' && res.writable && base.writeScope) {
    return { kind: 'item', base, resource: res.name, view: res.view, id, scope: base.writeScope, write: true }
  }
  return { kind: 'notAllowed', allow: res.writable ? ['GET', 'PATCH'] : ['GET'] }
}

/* The part of the request path after the function's name. */
export function apiPath(pathname: string): string {
  const i = pathname.indexOf('/tmf-api')
  return i >= 0 ? pathname.slice(i + '/tmf-api'.length) || '/' : pathname
}
