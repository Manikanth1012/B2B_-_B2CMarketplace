import { useState, useEffect } from 'react'
import { Star, Minus, Plus, Shield, Truck, Zap, Check } from 'lucide-react'
import type { Product } from '../types'
import { getProductImage } from '../lib/images'
import { supabase } from '../lib/supabase'
import {
  aggregate, orderForDisplay, stars, provenanceOf, PROVENANCE_BADGE, verifiedShare,
  type Review,
} from '../lib/reviews'
import { useMarket } from '../lib/MarketContext'
import { stockLabel } from '../lib/compare'
import { StatusBadge, stockTone } from './ui'

import type { View } from '../types/view'

interface ProductDetailProps {
  product: Product
  onAddToCart: (product: Product, quantity?: number) => void
  /* Optional, because this page is shown on the public storefront too, where
     there is no consumer router to navigate — the public surface is its own
     state machine and knows nothing about `View`. Everything else this page
     renders comes from the product row and published reviews, both of which
     `anon` may read, so the same component serves signed-in and signed-out
     rather than there being a second one to keep in step. */
  onNavigate?: (view: View, opts?: { category?: string; product?: Product }) => void
  /* Trims the page chrome for the modal the public pages open it in. */
  compact?: boolean
  /* Opens the app's existing NotifyMeModal (the one the grid cards use). Absent on the
     public storefront, where there is no signed-in shopper to notify. */
  onNotifyMe?: (product: Product) => void
}

export function ProductDetail({ product, onAddToCart, onNavigate, compact = false, onNotifyMe }: ProductDetailProps) {
  /* The product arrived already priced in the market's currency — `repriceAll`
     did that at load, and it stamped the currency on the row. So this page
     formats what it was given rather than converting anything, the same way the
     card the shopper clicked to get here does. */
  const { fmtIn } = useMarket()
  const price = (n: number) => fmtIn(n, product.currency ?? 'USD')
  const [quantity, setQuantity] = useState(1)
  const [reviews, setReviews] = useState<Review[]>([])
  /* The photographs this product actually has, and which one is showing.

     The strip used to be `[1, 2, 3, 4].map` over one image: four identical
     thumbnails, the first ringed as selected, none of them clickable. It looked
     like a gallery and was decoration. `product_media` holds the real rows —
     every product has two, 38 of the 47 are genuinely different pictures, and
     each carries its own alt text. */
  const [media, setMedia] = useState<{ url: string; alt: string }[]>([])
  const [shown, setShown] = useState(0)

  /* Published reviews only — the read policy allows nothing else to anyone but the
     author and the operator, so this is the public view by construction. */
  useEffect(() => {
    supabase.from('product_reviews').select('*').eq('product_id', product.id)
      .then(({ data }) => setReviews(orderForDisplay((data ?? []) as Review[])))
  }, [product.id])

  useEffect(() => {
    /* Back to the first shot when the product changes, or the second picture of
       the last one is still selected on a product that may not have two. */
    setShown(0)
    supabase.from('product_media').select('url, alt, sort_order')
      .eq('product_id', product.id).order('sort_order')
      .then(({ data }) => setMedia(((data ?? []) as { url: string; alt: string | null }[])
        .map(r => ({ url: r.url, alt: r.alt ?? '' }))))
  }, [product.id])

  /* The card's picture first, then anything else this product has.

     Leading with `getProductImage` rather than the media table's own hero keeps
     the detail opening on the photograph that was clicked — the two sources
     disagree on about half the catalogue, and a card that shows one picture and
     opens on another reads as the wrong product. Duplicates are dropped, so a
     product whose rows are all the same photograph gets one shot and no strip:
     one picture is not a gallery. */
  const shots: { url: string; alt: string }[] = []
  for (const shot of [{ url: getProductImage(product.id), alt: product.name }, ...media]) {
    if (!shots.some(s => s.url === shot.url)) shots.push(shot)
  }
  const active = shots[Math.min(shown, shots.length - 1)]

  const agg = aggregate(reviews)
  const backing = verifiedShare(reviews)
  const hasDiscount = product.was_price && product.was_price > product.price
  const outOfStock = product.stock === 'out'
  const specEntries = Object.entries(product.specs ?? {})

  const fulfilLabels: Record<string, { label: string; icon: React.ReactNode }> = {
    instant: { label: 'Instant delivery', icon: <Zap size={16} /> },
    esim: { label: 'eSIM activation', icon: <Zap size={16} /> },
    shipped: { label: 'Physical delivery', icon: <Truck size={16} /> },
    provisioned: { label: 'Provisioned activation', icon: <Shield size={16} /> },
    activation: { label: 'Activation required', icon: <Shield size={16} /> },
  }

  const fulfilInfo = fulfilLabels[product.fulfil] || fulfilLabels.instant

  return (
    <section style={{ padding: compact ? '0' : '32px 0 64px' }}>
      <div className={compact ? undefined : 'container'}>
        {/* Breadcrumb. Plain text where there is nowhere to navigate to — a
            crumb that looks like a link and does nothing is worse than one that
            does not look like a link. */}
        <div className="sx-ProductDetail-1">
          {onNavigate ? (
            <>
              <button onClick={() => onNavigate('home')} className="sx-ProductDetail-2">Home</button>
              <span>/</span>
              <button onClick={() => onNavigate('category', { category: product.category_id })} className="sx-ProductDetail-3">
                {product.category_id}
              </button>
            </>
          ) : (
            <span className="sx-ProductDetail-4">{product.category_id}</span>
          )}
          <span>/</span>
          <span className="sx-ProductDetail-5">{product.name}</span>
        </div>

        <div className={`pd${compact ? ' pd--compact' : ''}`}>
          <div className="pd__gallery">
            <div className="pd__media sx-ProductDetail-6" >
              <img src={active.url} alt={active.alt || product.name} />
              {product.badge && (
                <span
                  className={`badge badge-${product.badge.toLowerCase().includes('best') ? 'bestseller' : 'bundle'}`}
                  style={{ position: 'absolute', top: '16px', left: '16px' }}
                >
                  {product.badge}
                </span>
              )}
            </div>
            {/* Thumbnails. Only where there is more than one photograph, and
                each one is a real button: it changes the picture above, says
                which is showing, and can be reached with a keyboard. */}
            {shots.length > 1 && (
              <div className="sx-ProductDetail-7" role="group" aria-label={`${product.name} photographs`}>
                {shots.map((shot, i) => (
                  <button
                    key={shot.url}
                    type="button"
                    onClick={() => setShown(i)}
                    aria-label={shot.alt || `${product.name} photograph ${i + 1}`}
                    aria-current={i === shown}
                    className="sx-ProductDetail-8" style={{ border: i === shown ? '2px solid var(--brand-accent-dark)' : '1px solid var(--border)' }}
                  >
                    <img
                      src={shot.url}
                      alt=""
                      className="sx-ProductDetail-9"
                    />
                  </button>
                ))}
              </div>
            )}
          </div>

          {/* The buying decision: held in view beside the page on a desktop. */}
          <aside className="pd__buy" aria-label="Buy this product">
            <div>
              <div className="sx-ProductDetail-10">
                {product.seller}
              </div>
              <h1 className="sx-ProductDetail-11">
                {product.name}
              </h1>
            </div>

            {product.rating && product.reviews > 0 && (
              <div className="sx-ProductDetail-12">
                <div className="sx-ProductDetail-13">
                  {[1, 2, 3, 4, 5].map((n) => (
                    <Star
                      key={n}
                      size={18}
                      fill={n <= Math.round(product.rating!) ? 'var(--star)' : 'none'}
                      color={n <= Math.round(product.rating!) ? 'var(--star)' : 'var(--gray-300)'}
                    />
                  ))}
                </div>
                <span className="sx-ProductDetail-14">
                  {product.rating.toFixed(1)} · {product.reviews} reviews
                </span>
              </div>
            )}

            {/* Price */}
            <div className="sx-ProductDetail-15">
              <span className="pd__price">{price(product.price)}</span>
              {product.unit && (
                <span className="sx-ProductDetail-16">{product.unit}</span>
              )}
              {hasDiscount && (
                <>
                  <span className="sx-ProductDetail-17">
                    {price(product.was_price!)}
                  </span>
                  <StatusBadge tone="danger" icon={null}>
                    Save {price(product.was_price! - product.price)}
                  </StatusBadge>
                </>
              )}
              <span className="sx-ProductDetail-14">
                {product.model === 'monthly' ? '/month' : product.model === 'annual' ? '/year' : 'one-time'}
              </span>
            </div>

            {/* Stock */}
            <div>
              <StatusBadge tone={stockTone(product.stock)}>{stockLabel(product.stock)}</StatusBadge>
              {product.stock === 'in' && (
                <span className="sx-ProductDetail-18">Ready to ship</span>
              )}
              {product.stock === 'low' && (
                <span className="sx-ProductDetail-18">Order soon</span>
              )}
              {product.stock === 'out' && (
                <div className="sx-ProductDetail-19">
                  {onNotifyMe
                    ? <button type="button" className="sx-ProductDetail-20" onClick={() => onNotifyMe(product)}>Notify me when available</button>
                    : 'Notify me when available'}
                </div>
              )}
            </div>

            {/* Fulfilment */}
            <div className="sx-ProductDetail-21">
              <span className="sx-ProductDetail-22">{fulfilInfo.icon}</span>
              <span className="sx-ProductDetail-23">{fulfilInfo.label}</span>
            </div>

            {/* Quantity + Add to cart */}
            {!outOfStock && (
              <>
                <div className="sx-ProductDetail-24">
                  <button
                    onClick={() => setQuantity(Math.max(1, quantity - 1))}
                    className="sx-ProductDetail-25"
                    aria-label="Decrease quantity"
                  >
                    <Minus size={16} />
                  </button>
                  <span className="sx-ProductDetail-26">
                    {quantity}
                  </span>
                  <button
                    onClick={() => setQuantity(quantity + 1)}
                    className="sx-ProductDetail-25"
                    aria-label="Increase quantity"
                  >
                    <Plus size={16} />
                  </button>
                </div>
                <button
                  onClick={() => onAddToCart(product, quantity)}
                  className="btn btn-cyan btn-lg sx-ProductDetail-27"
                  
                >
                  Add to Cart — {price(product.price * quantity)}
                </button>
              </>
            )}

            {/* Trust badges */}
            <div className="sx-ProductDetail-28">
              {[
                { icon: <Shield size={16} />, label: 'Secure checkout' },
                { icon: <Truck size={16} />, label: 'Free delivery' },
                { icon: <Check size={16} />, label: '30-day returns' },
              ].map((item) => (
                <div key={item.label} className="sx-ProductDetail-29">
                  {item.icon}
                  {item.label}
                </div>
              ))}
            </div>
          </aside>

          {/* What the product is: picture, overview, specifications, seller, reviews. */}
          <div className="pd__main">

            <div className="pd__section">
              <h2>Overview</h2>
              <p className="sx-ProductDetail-30">
                {product.description}
              </p>
              {product.tags.length > 0 && (
                <div className="sx-ProductDetail-31">
                  {product.tags.map((tag) => (
                    <span key={tag} className="pill">{tag}</span>
                  ))}
                </div>
              )}
            </div>

            {specEntries.length > 0 && (
              <div className="pd__section">
                <details className="pd-acc">
                  <summary>Specifications</summary>
                  <dl>
                    {specEntries.map(([k, v]) => (
                      <div key={k} className="sx-ProductDetail-32">
                        <dt>{k}</dt>
                        <dd>{v}</dd>
                      </div>
                    ))}
                  </dl>
                </details>
              </div>
            )}

            <div className="pd__section">
              <h2>Seller</h2>
              <div className="pd-acc">
                <dl className="sx-ProductDetail-33">
                  <dt>Seller</dt><dd>{product.seller}</dd>
                  <dt>Category</dt><dd className="sx-ProductDetail-4">{product.sub_category || product.category_id}</dd>
                  <dt>Pricing model</dt><dd className="sx-ProductDetail-4">{product.model}</dd>
                  <dt>Fulfilment</dt><dd>{fulfilInfo.label}</dd>
                  {product.listed && (<><dt>Listed since</dt><dd>{product.listed}</dd></>)}
                </dl>
              </div>
            </div>

            <div className="pd__section">
              <h2>Reviews ({product.reviews})</h2>
              <div className="sx-ProductDetail-34">
                {/* The catalogue's all-time figure, kept as-is. The bars beside it used
                    to be invented — 65% for the modal star, 20% below it, 5% for the
                    rest, computed from nothing. They now come from published reviews,
                    and say so, because two numbers that disagree are better than one
                    that is made up. */}
                {product.rating !== null && product.reviews > 0 && (
                  <div className="sx-ProductDetail-35">
                    <div className="sx-ProductDetail-36">
                      <div className="sx-ProductDetail-37">
                        {product.rating.toFixed(1)}
                      </div>
                      <div className="sx-ProductDetail-38">
                        {[1, 2, 3, 4, 5].map((n) => (
                          <Star key={n} size={20} fill={n <= Math.round(product.rating!) ? 'var(--star)' : 'none'} color={n <= Math.round(product.rating!) ? 'var(--star)' : 'var(--gray-300)'} />
                        ))}
                      </div>
                      <div className="sx-ProductDetail-39">
                        {product.reviews.toLocaleString()} all-time
                      </div>
                    </div>

                    <div className="sx-ProductDetail-40">
                      {agg.count > 0 ? (
                        <>
                          <div className="sx-ProductDetail-41">
                            {agg.average} from {agg.count} review{agg.count === 1 ? '' : 's'} on the marketplace
                          </div>
                          {[5, 4, 3, 2, 1].map((star) => {
                            const c = agg.distribution[star - 1]
                            const pct = agg.count > 0 ? Math.round((c / agg.count) * 100) : 0
                            return (
                              <div key={star} className="sx-ProductDetail-42">
                                <span className="sx-ProductDetail-43">{star}★</span>
                                <div className="sx-ProductDetail-44">
                                  <div className="sx-ProductDetail-45" style={{ width: `${pct}%` }} />
                                </div>
                                <span className="sx-ProductDetail-46">{c}</span>
                              </div>
                            )
                          })}
                          {/* Counted, not converted to a percentage: "2 of 3 backed by an
                              order" and "200 of 300" are different facts about a product,
                              and 67% hides which one you are reading. */}
                          <div className="sx-ProductDetail-47">
                            {backing.verified} of {backing.published} backed by an order on file
                          </div>
                        </>
                      ) : (
                        <p className="sx-ProductDetail-48">
                          No reviews written on the marketplace yet.
                        </p>
                      )}
                    </div>
                  </div>
                )}

                {reviews.length === 0 ? (
                  <p className="sx-ProductDetail-49">No reviews yet. Buy this and you can be the first.</p>
                ) : (
                  <div className="sx-ProductDetail-50">
                    {reviews.map(r => (
                      <div key={r.id} className="sx-ProductDetail-51">
                        <div className="sx-ProductDetail-52">
                          <span className="sx-ProductDetail-53">{stars(r.rating)}</span>
                          <span className="sx-ProductDetail-54">{r.title}</span>
                          {/* Badged when the order is on file, silent otherwise. There is no
                              "unverified" badge on purpose — it reads as an accusation against
                              someone who may simply have bought the thing before this
                              marketplace existed. */}
                          {PROVENANCE_BADGE[provenanceOf(r)] && (
                            <span className="sx-ProductDetail-55">
                              {PROVENANCE_BADGE[provenanceOf(r)]}
                            </span>
                          )}
                          <span className="sx-ProductDetail-56">
                            {r.author} · {r.submitted}
                          </span>
                        </div>
                        <p className="sx-ProductDetail-57">{r.body}</p>
                        {r.reply_text && (
                          <div className="sx-ProductDetail-58">
                            <div className="sx-ProductDetail-59">{r.reply_by} replied</div>
                            <p className="sx-ProductDetail-60">{r.reply_text}</p>
                          </div>
                        )}
                      </div>
                    ))}
                  </div>
                )}
              </div>
            </div>
          </div>
        </div>
      </div>

      {/* On a phone the price and the button follow the shopper down the page.
          Not in the modal, which has its own footing. */}
      {!compact && !outOfStock && (
        <div className="pd__bar">
          <span className="pd__price sx-ProductDetail-61" >{price(product.price * quantity)}</span>
          <button onClick={() => onAddToCart(product, quantity)} className="btn btn-cyan btn-lg">
            Add to Cart
          </button>
        </div>
      )}
    </section>
  )
}
