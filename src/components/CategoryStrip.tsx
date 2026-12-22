import { useState, useEffect, useId, useRef, type CSSProperties } from 'react'
import { supabase } from '../lib/supabase'
import type { Category, Product } from '../types'
import { categoryVisual } from '../lib/home'
import { SectionHeader, CategoryTile, categoryIcon } from './ui'
import { categoriesFor } from '../lib/storefront'
import { loadCatalogue, countByCategory } from '../lib/storefrontRepo'
import { useMarket } from '../lib/MarketContext'

import type { View } from '../types/view'

interface CategoryStripProps {
  onNavigate: (view: View, opts?: { category?: string }) => void
}

export function CategoryStrip({ onNavigate }: CategoryStripProps) {
  const [categories, setCategories] = useState<Category[]>([])
  const [counts, setCounts] = useState<Record<string, number>>({})
  const headingId = useId()
  const { market, ready } = useMarket()
  const marketRef = useRef(market)
  marketRef.current = market
  const marketCode = market?.code ?? null

  /* Only the shelves a retail customer can actually buy from. Partner sells
     white-label storefronts and wholesale packs of 500 lines to resellers; it
     was on this grid with a Browse button, which is an invitation to a page
     nothing on it can be bought from. */
  useEffect(() => {
    supabase.from('categories').select('*').order('sort_order').then(({ data }) => {
      if (data) setCategories(categoriesFor(data as Category[], 'consumer'))
    })
  }, [])

  /* Live rows only, and only what this market may be sold: the count under a
     tile is a promise about what is behind it. Not before the market is known. */
  useEffect(() => {
    if (!marketCode && !ready) return
    let live = true
    loadCatalogue(marketRef.current).then((rows: Product[]) => { if (live) setCounts(countByCategory(rows)) })
    return () => { live = false }
  }, [marketCode, ready])

  return (
    <section className="container home-band" aria-labelledby={headingId}>
      <SectionHeader
        id={headingId}
        title="Shop by category"
        subtitle={`${categories.length} marketplaces, one checkout. Find exactly what you need.`}
      />
      <div className="cat-row" style={{ '--cat-cols': Math.min(categories.length, 6) } as CSSProperties}>
        {categories.map((cat) => (
          <CategoryTile
            key={cat.id}
            name={cat.name}
            description={cat.blurb}
            count={counts[cat.id] || 0}
            visual={categoryVisual(cat.id)}
            icon={categoryIcon(cat.id)}
            onClick={() => onNavigate('category', { category: cat.id })}
          />
        ))}
      </div>
    </section>
  )
}
