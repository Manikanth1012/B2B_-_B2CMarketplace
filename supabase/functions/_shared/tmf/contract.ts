/* The mandatory attributes per resource, from the TMF conformance profiles
   and the swagger `required` lists, plus `@type` everywhere (spec 34 tests,
   "Contract"). The contract test runs these against the views' JSON shape. */

export const MANDATORY: Record<string, string[]> = {
  catalog: ['id', 'href', '@type', 'name'],
  category: ['id', 'href', '@type', 'name'],
  productOffering: ['id', 'href', '@type', 'name', 'lifecycleStatus'],
  productSpecification: ['id', 'href', '@type', 'name', 'lifecycleStatus'],
  productOfferingPrice: ['id', 'href', '@type', 'name', 'priceType'],
  quote: ['id', 'href', '@type', 'quoteItem', 'state'],
  partnershipSpecification: ['id', 'href', '@type', 'name'],
  partnership: ['id', 'href', '@type', 'name', 'specification'],
}

/* Nested mandatory attributes, as `path: keys`. */
export const NESTED: Record<string, Record<string, string[]>> = {
  quote: { 'quoteItem[]': ['id', 'quantity', 'action', 'state'], 'note[]': ['id', 'text'], 'relatedParty[]': ['id', '@referredType'] },
  partnership: { specification: ['id'], 'partner[]': ['name', 'engagedParty'] },
  partnershipSpecification: { 'roleSpecification[]': ['name'] },
}

/* Keys that must never appear anywhere in a TMF620 resource. */
export const NEVER_SENT = ['cost', 'floor_price', 'comm', 'was_price', 'list_price', 'stock', 'rating', 'reviews', 'tags']

function at(obj: Record<string, unknown>, path: string): unknown[] {
  if (path.endsWith('[]')) {
    const v = obj[path.slice(0, -2)]
    return Array.isArray(v) ? v : []
  }
  const v = obj[path]
  return v === undefined ? [] : [v]
}

function deepKeys(v: unknown, out: Set<string>): Set<string> {
  if (Array.isArray(v)) v.forEach(x => deepKeys(x, out))
  else if (v && typeof v === 'object') for (const [k, x] of Object.entries(v)) { out.add(k); deepKeys(x, out) }
  return out
}

/* What a resource lacks, or carries that it must not: empty means conformant. */
export function contractProblems(resource: string, body: Record<string, unknown>): string[] {
  const problems: string[] = []
  for (const k of MANDATORY[resource] ?? []) if (body[k] === undefined || body[k] === null) problems.push(`missing ${k}`)
  for (const [path, keys] of Object.entries(NESTED[resource] ?? {})) {
    at(body, path).forEach((item, i) => {
      for (const k of keys) {
        if (!item || typeof item !== 'object' || (item as Record<string, unknown>)[k] === undefined) problems.push(`missing ${path.replace('[]', `[${i}]`)}.${k}`)
      }
    })
  }
  if (resource.startsWith('product') || resource === 'catalog' || resource === 'category') {
    const keys = deepKeys(body, new Set())
    for (const k of NEVER_SENT) if (keys.has(k)) problems.push(`carries ${k}`)
  }
  return problems
}
