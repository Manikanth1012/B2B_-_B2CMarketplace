// Spec 34 contract: each resource's mandatory attributes (the conformance
// profiles and the swagger `required` lists) are built by its view, and a
// resource shaped as the view builds it passes, with @type everywhere.
import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'
import { MANDATORY, NESTED, contractProblems, withHref, RESOURCES } from './tmf'

const sql = readFileSync(new URL('../../supabase/migrations/20261222100000_tmf_open_apis.sql', import.meta.url), 'utf8')
  .replace(/\r\n/g, '\n')

const VIEW: Record<string, string> = {}
for (const api of Object.values(RESOURCES)) for (const r of Object.values(api)) if (r) VIEW[r.name] = r.view

function viewSql(view: string): string {
  const start = sql.indexOf(`create or replace view public.${view} `)
  expect(start, view).toBeGreaterThan(-1)
  const next = sql.indexOf('create or replace', start + 10)
  return sql.slice(start, next < 0 ? undefined : next)
}

describe('each view builds the mandatory attributes', () => {
  for (const [resource, keys] of Object.entries(MANDATORY)) {
    it(resource, () => {
      const body = viewSql(VIEW[resource])
      for (const k of keys.filter(k => k !== 'href')) expect(body, `${resource}.${k}`).toContain(`'${k}',`)
      for (const [path, nested] of Object.entries(NESTED[resource] ?? {})) {
        for (const k of nested) expect(body, `${resource} ${path}.${k}`).toContain(`'${k}'`)
      }
    })
  }
})

/* Resources as the views build them for seeded rows. */
const base = 'https://ref.supabase.co/functions/v1/tmf-api'
const samples: Record<string, Record<string, unknown>> = {
  catalog: { id: 'CAT-KE', '@type': 'Catalog', name: 'Aventa Kenya', lifecycleStatus: 'Launched', category: [{ id: 'iot', name: 'IoT', '@referredType': 'Category' }] },
  category: { id: 'iot', '@type': 'Category', name: 'IoT', isRoot: true, lifecycleStatus: 'Launched' },
  productOffering: { id: 'SKU-1', '@type': 'ProductOffering', name: 'Router', lifecycleStatus: 'Launched', isSellable: true, isBundle: false,
                     productSpecification: { id: 'PS-SKU-1', '@referredType': 'ProductSpecification' } },
  productSpecification: { id: 'PS-SKU-1', '@type': 'ProductSpecification', name: 'Router', lifecycleStatus: 'Launched', brand: 'Volta' },
  productOfferingPrice: { id: 'POP-SKU-1-KES', '@type': 'MarketplaceProductOfferingPrice', '@baseType': 'ProductOfferingPrice',
                          name: 'Router (KES)', priceType: 'oneTime', price: { unit: 'KES', value: 10 }, priceIncludesTax: true },
  quote: { id: 'ENQ-1', '@type': 'Quote', state: 'inProgress', quoteDate: '2026-12-22T10:00:00Z',
           relatedParty: [{ '@type': 'RelatedParty', id: 'ENT-1', role: 'customer', '@referredType': 'Organization' }],
           note: [{ id: 'n1', '@type': 'Note', author: 'buyer', text: 'Hi' }],
           quoteItem: [{ id: 'l1', '@type': 'QuoteItem', quantity: 2, action: 'add', state: 'inProgress', productOffering: { id: 'SKU-1' } }] },
  partnershipSpecification: { id: 'PSP-KE-v1', '@type': 'MarketplacePartnershipSpecification', '@baseType': 'PartnershipSpecification',
                              name: 'Selling on Aventa: Kenya', roleSpecification: [{ name: 'seller' }, { name: 'marketplace' }] },
  partnership: { id: 'PTR-1', '@type': 'MarketplacePartnership', '@baseType': 'Partnership', name: 'Volta',
                 specification: { id: 'PSP-KE-v1' }, partner: [{ name: 'seller', engagedParty: { id: 'PTR-1' } }], onboardingState: 'live' },
}

describe('a resource shaped as its view builds it is conformant', () => {
  for (const [resource, body] of Object.entries(samples)) {
    it(resource, () => {
      expect(contractProblems(resource, withHref(body, `${base}/x/${resource}`))).toEqual([])
    })
  }
  it('names what is missing or carried', () => {
    expect(contractProblems('quote', { id: 'x', '@type': 'Quote', href: 'h', state: 'approved', quoteItem: [{ id: 'a' }] }))
      .toEqual(['missing quoteItem[0].quantity', 'missing quoteItem[0].action', 'missing quoteItem[0].state'])
    expect(contractProblems('productOffering', { ...samples.productOffering, href: 'h', cost: 1 })).toEqual(['carries cost'])
    expect(contractProblems('partnership', { id: 'x', href: 'h', '@type': 'Partnership', name: 'n' })).toEqual(['missing specification'])
  })
})
