// Which products a shelf in a market may offer (`offeredIn`), and the business
// shelf's own-currency rule (`businessShelf`). Pure; no database.
import { describe, it, expect } from 'vitest'
import { offeredIn, businessShelf } from './marketPricing'
import type { MarketReach, PartnerMarket } from './marketPricing'
import type { Market, MarketCurrency } from './money'

const IN: Market = { code: 'IN', name: 'India', currency: 'INR', tax_label: 'GST', tax_rate: 18, tax_note: '', is_default: true, sort_order: 1 } as Market
const KE: Market = { code: 'KE', name: 'Kenya', currency: 'KES', tax_label: 'VAT', tax_rate: 16, tax_note: '', is_default: false, sort_order: 3 } as Market

const grant = (partner_id: string, market_code: string, state: PartnerMarket['state'] = 'approved'): PartnerMarket =>
  ({ partner_id, market_code, state, approved_at: null, approved_by: null, note: '' })
const accepted: MarketCurrency[] = [
  { market_code: 'IN', currency: 'INR', is_default: true, sort_order: 1 },
  { market_code: 'KE', currency: 'KES', is_default: true, sort_order: 1 },
  { market_code: 'KE', currency: 'USD', is_default: false, sort_order: 2 },
] as MarketCurrency[]

/* Beacon (PTR-1009) trades in Kenya only and its SKUs name no markets; Nimbus
   (PTR-1004) trades in India and Kenya; SKU-NB-1 says it is sold in India only. */
const products = [
  { id: 'SKU-7009', partner_id: 'PTR-1009' },
  { id: 'SKU-7010', partner_id: 'PTR-1009' },
  { id: 'SKU-NB-1', partner_id: 'PTR-1004' },
  { id: 'SKU-NB-2', partner_id: 'PTR-1004' },
  { id: 'FP-1', partner_id: null },
]
const price = (product_id: string, currency: string) => ({ product_id, currency })
const reach: MarketReach = {
  listed: [{ product_id: 'SKU-NB-1', market_code: 'IN' }],
  grants: [grant('PTR-1009', 'KE'), grant('PTR-1004', 'IN'), grant('PTR-1004', 'KE')],
  prices: [
    price('SKU-7009', 'INR'), price('SKU-7009', 'KES'), price('SKU-7010', 'INR'), price('SKU-7010', 'KES'),
    price('SKU-NB-1', 'INR'), price('SKU-NB-1', 'KES'),
    price('SKU-NB-2', 'INR'), price('SKU-NB-2', 'KES'), price('SKU-NB-2', 'USD'),
    price('FP-1', 'INR'),
  ],
  accepted,
}
const ids = (xs: { id: string }[]) => xs.map(x => x.id)

describe('offeredIn', () => {
  it('keeps a Kenya-only seller’s listings off an Indian shelf, even when they carry a rupee price', () => {
    expect(ids(offeredIn(products, IN, reach))).toEqual(['SKU-NB-1', 'SKU-NB-2', 'FP-1'])
  })

  it('offers a listing only in the markets it names', () => {
    expect(ids(offeredIn(products, KE, reach))).toEqual(['SKU-7009', 'SKU-7010', 'SKU-NB-2'])
  })

  it('leaves a listing with no market rows to sellableIn: a suspended seller is not offered', () => {
    const r = { ...reach, grants: [grant('PTR-1009', 'KE', 'suspended'), ...reach.grants.slice(1)] }
    expect(ids(offeredIn(products, KE, r))).toEqual(['SKU-NB-2'])
  })

  it('needs a price in the market’s default currency', () => {
    const r = { ...reach, prices: reach.prices.filter(p => !(p.product_id === 'SKU-7010' && p.currency === 'KES')) }
    expect(ids(offeredIn(products, KE, r))).toEqual(['SKU-7009', 'SKU-NB-2'])
  })
})

describe('businessShelf', () => {
  it('shows a business account only what is priced in its own currency', () => {
    // A Kenyan account shopping in dollars: only SKU-NB-2 has a USD price.
    expect(ids(businessShelf(products, KE, 'USD', reach))).toEqual(['SKU-NB-2'])
  })

  it('applies the market rule first', () => {
    expect(ids(businessShelf(products, IN, 'INR', reach))).toEqual(['SKU-NB-1', 'SKU-NB-2', 'FP-1'])
  })

  it('with no market known, still never shows another currency', () => {
    expect(ids(businessShelf(products, null, 'USD', reach))).toEqual(['SKU-NB-2'])
  })
})
