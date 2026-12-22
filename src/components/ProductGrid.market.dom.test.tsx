/* The signed-in storefront grid offers only what the shopper's market may buy
   (`offeredIn`): a listing from a seller suspended in India is not on an Indian
   shelf even though it carries a rupee price. No network. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen } from '@testing-library/react'

function query(result: unknown) {
  const q: Record<string, unknown> = {}
  for (const m of ['select', 'eq', 'in', 'contains', 'order']) q[m] = () => q
  q.then = (ok: (v: unknown) => unknown, bad?: (e: unknown) => unknown) => Promise.resolve(result).then(ok, bad)
  return q
}

const CATEGORY = { id: 'iot', name: 'IoT', audiences: ['consumer'], sort_order: 1 }
const base = { category_id: 'iot', sub_category: 'Sensors', status: 'live', audiences: ['consumer'], price: 1000, currency: 'INR', stock: 'in_stock' }
const PRODUCTS = [
  { ...base, id: 'SKU-OWN', name: 'Marketplace Gateway', seller: 'Aventa', partner_id: null },
  { ...base, id: 'SKU-7011', name: 'Suspended Seller Tracker', seller: 'Beacon', partner_id: 'PTR-1009' },
]

vi.mock('../lib/supabase', () => ({
  supabase: { from: (table: string) => query({ data: table === 'categories' ? [CATEGORY] : PRODUCTS, error: null }) },
}))
vi.mock('../lib/moneyRepo', () => ({
  loadPriceBookResult: async () => ({ ok: true, value: new Map() }),
  loadCopyBookResult: async () => ({ ok: true, value: new Map() }),
  repriceAll: (products: unknown[]) => products,
  loadMarketReach: async () => ({
    listed: [],
    grants: [{ partner_id: 'PTR-1009', market_code: 'IN', state: 'suspended', approved_at: null, approved_by: null, note: '' }],
    prices: [{ product_id: 'SKU-OWN', currency: 'INR' }, { product_id: 'SKU-7011', currency: 'INR' }],
    accepted: [{ market_code: 'IN', currency: 'INR', is_default: true, sort_order: 1 }],
  }),
}))
vi.mock('../lib/MarketContext', () => ({
  useMarket: () => ({
    market: { code: 'IN', name: 'India', currency: 'INR' },
    currency: { code: 'INR' }, ready: true,
    fmtIn: (n: number) => `₹${n}`, fmt: (n: number) => `₹${n}`,
  }),
}))
vi.mock('./bundles/BundleCard', () => ({ BundleCards: () => null }))
vi.mock('../lib/storefront', async (importOriginal) => {
  const real = await importOriginal<typeof import('../lib/storefront')>()
  return { ...real, categoriesFor: (rows: unknown[]) => rows }
})

import { ProductGrid } from './ProductGrid'

afterEach(cleanup)

describe('ProductGrid market filter', () => {
  it('leaves off a listing whose seller is suspended in the shopper’s market', async () => {
    render(<ProductGrid onNavigate={() => {}} onAddToCart={() => {}} />)
    expect(await screen.findByText('Marketplace Gateway')).toBeTruthy()
    expect(screen.queryByText('Suspended Seller Tracker')).toBeNull()
  })
})
