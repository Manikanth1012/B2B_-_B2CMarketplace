import { supabase } from './supabase'
import type { Category, Product } from '../types'
import type { PublicBanner } from './storefront'
import { isSellable, soldTo } from './storefront'
import { offeredIn } from './marketPricing'
import { loadMarketReach } from './moneyRepo'
import type { Market } from './money'
import type { Shopper } from './storefront'

/* Everything the signed-out storefront reads. Three tables, all of them readable
   without a session by design — `categories` and `products` carry an anon SELECT
   policy, and `public_banners` is a view over the operator's banners with the
   commercial columns dropped. Nothing else on the public front touches Supabase. */

/** The operator's live storefront promos. Empty is a valid answer: it means every
    banner is paused or out of its date window, and the strip should disappear. */
export async function loadPromoBanners(): Promise<PublicBanner[]> {
  const { data, error } = await supabase
    .from('public_banners')
    .select('id,slot,title,subtitle,cta,audience,destination,weight,sort_order')
  if (error) return []
  return (data ?? []) as PublicBanner[]
}

export async function loadCategories(): Promise<Category[]> {
  const { data, error } = await supabase
    .from('categories').select('*').order('sort_order')
  if (error) return []
  return (data ?? []) as Category[]
}

/** The catalogue rows the public pages show. The audience split and the live-row
    filter are applied in `storefront.ts`, so this stays a plain read. */
/** The catalogue, and with a market only what may be sold there
    (`offeredIn`: the listing's own markets, the seller's approval, a price in
    the market's currency). A Kenya-only seller's listings are not on an Indian
    shelf. If where things may be sold cannot be read, nothing is offered
    rather than everything. */
export async function loadCatalogue(market?: Market | null): Promise<Product[]> {
  const { data, error } = await supabase
    .from('products').select('*').order('sort_order')
  if (error) return []
  return offeredInMarket((data ?? []) as Product[], market)
}

/** Rows narrowed to what a market may be sold (`offeredIn`). No market, no
    narrowing; an unreadable reach, nothing rather than everything. */
export async function offeredInMarket<T extends { id: string; partner_id: string | null }>(
  rows: readonly T[], market?: Market | null,
): Promise<T[]> {
  if (!market) return [...rows]
  try {
    return offeredIn(rows, market, await loadMarketReach())
  } catch {
    return []
  }
}

/** How many live products sit in each category — the "N products" line on a category
    tile. Counts only what a visitor could actually be offered: a tile claiming eight
    when one is suspended is advertising a listing nobody can buy, and a retail tile
    claiming ten when six of them are sold by the twenty-five-seat bundle is the same
    mistake one level down. Pass the shopper on a page written for one. Counted here
    rather than in SQL because the public front already has the catalogue in hand. */
export function countByCategory(
  products: readonly Product[], who?: Shopper,
): Record<string, number> {
  const out: Record<string, number> = {}
  for (const p of products) {
    if (!isSellable(p)) continue
    if (who && !soldTo(p, who)) continue
    out[p.category_id] = (out[p.category_id] ?? 0) + 1
  }
  return out
}

/* Which shelf each product sits on, for the pictures on order lines. The answer
   for a product does not change while the page is open, so each id is asked once
   and remembered; ids already known are not sent again. */
const shelfOf = new Map<string, string>()

export async function loadProductShelves(ids: readonly string[]): Promise<Record<string, string>> {
  const wanted = [...new Set(ids)].filter(id => id && !shelfOf.has(id))
  if (wanted.length > 0) {
    const { data, error } = await supabase.from('products').select('id,category_id').in('id', wanted)
    if (!error) {
      for (const r of (data ?? []) as { id: string; category_id: string }[]) shelfOf.set(r.id, r.category_id)
    }
  }
  return Object.fromEntries(ids.filter(id => shelfOf.has(id)).map(id => [id, shelfOf.get(id)!]))
}
