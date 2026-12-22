import { useState, useEffect, useCallback, useRef } from 'react'
import { PromoStrip } from './PromoStrip'
import { PublicProductModal } from './PublicProductModal'
import { HomeHero } from './home/HomeHero'
import { CategorySection } from './home/CategorySection'
import { FeaturedSection } from './home/FeaturedSection'
import { WhyAventa } from './home/WhyAventa'
import { EcosystemStrip } from './home/EcosystemStrip'
import { BANNERS } from '../../lib/assets'
import { loadPromoBanners, loadCategories, loadCatalogue } from '../../lib/storefrontRepo'
import { loadPriceBook, loadCopyBook, repriceAll } from '../../lib/moneyRepo'
import { useMarket } from '../../lib/MarketContext'
import { promoStrip, type PromoSlide } from '../../lib/storefront'
import { featuredProducts, ecosystemSellers } from '../../lib/home'
import type { Category, Product } from '../../types'
import type { PublicPage } from '../../types/view'
import { marketProse } from '../../lib/money'

export function LandingPage({ onNavigate, onAddToBasket, onNotifyMe }: {
  onNavigate: (p: PublicPage) => void
  onAddToBasket: (p: Product) => void
  onNotifyMe?: (p: Product) => void
}) {
  const { book, market, currency, ready } = useMarket()
  /* The market through a ref and its code as the dependency: the object is
     rebuilt on every context render. Nothing loads until the market is known,
     so a shelf never shows another market's listings first. */
  const marketRef = useRef(market)
  marketRef.current = market
  const marketCode = market?.code ?? null
  const markets = marketProse(book.markets)
  /* The chosen currency, not the market's default. Reading the default here
     while the formatter reads the choice is how a shilling price ends up under
     a dollar sign — the same relabelling the bills migration had to undo. */
  const currencyCode = currency?.code ?? market?.currency ?? 'USD'
  const [slides, setSlides] = useState<PromoSlide[]>([])
  const [categories, setCategories] = useState<Category[]>([])
  const [catalogue, setCatalogue] = useState<Product[]>([])
  const [open, setOpen] = useState<Product | null>(null)
  const close = useCallback(() => setOpen(null), [])

  useEffect(() => {
    let live = true
    /* Three independent reads. Any of them coming back empty degrades one band of
       the page rather than failing the page, which is why none of them throws. */
    loadPromoBanners().then(b => { if (live) setSlides(promoStrip(b, BANNERS)) })
    loadCategories().then(c => { if (live) setCategories(c) })
    /* Priced for the market too. A shopper who sees $18.00 before signing in
       and ₹1,599.00 after has been shown two different shops. */
    if (marketCode || ready) {
      Promise.all([loadCatalogue(marketRef.current), loadPriceBook(currencyCode), loadCopyBook()])
        .then(([rows, prices, copy]) => {
          if (live) setCatalogue(repriceAll(rows, prices, currencyCode, copy))
        })
    }
    /* The currency is a dependency: without it this closes over the first one
       it saw and the page keeps showing that market's prices forever. */
    return () => { live = false }
  }, [currencyCode, marketCode, ready])

  return (
    <>
      <HomeHero markets={markets} onNavigate={onNavigate} />
      {/* The operator's live banners. Pausing one in their console takes it off this page. */}
      <PromoStrip slides={slides} onNavigate={onNavigate} />
      <CategorySection categories={categories} catalogue={catalogue} onNavigate={onNavigate} />
      <FeaturedSection products={featuredProducts(catalogue, categories, 4, currencyCode)} onOpen={setOpen} onNavigate={onNavigate} />
      <WhyAventa />
      <EcosystemStrip sellers={ecosystemSellers(catalogue, 8)} />
      <PublicProductModal product={open} onClose={close} onAddToBasket={onAddToBasket} onNotifyMe={onNotifyMe} />
    </>
  )
}
