import { useMarket } from '../../lib/MarketContext'
import { useId } from 'react'
import type { Category, Product } from '../../types'
import { getCategoryImage } from '../../lib/images'
import { exampleProducts } from '../../lib/storefront'

/* "What sells here", for the partner page. A prospective seller wants to know which
   marketplaces they can list into and what already sells in each — so this is the
   six categories with real listings underneath them, not a rail of stock imagery. */



export function CategoryShowcase({ title, subtitle, categories, products, counts }: {
  title: string
  subtitle?: string
  categories: readonly Category[]
  products: readonly Product[]
  counts: Record<string, number>
}) {
  /* The product carries the currency it was priced in — these pages reprice
     for the market like every other surface. Printing a dollar sign over a
     rupee amount is worse than either mistake alone: the number is right and
     the label says it is something else. */
  const { fmt } = useMarket()
  const money = (n: number) => fmt(n)
  const headingId = useId()
  if (categories.length === 0) return <></>

  return (
    <section className="container cs-section"  aria-labelledby={headingId}>
      <h2 id={headingId} className="c-text-2xl c-text-ink c-w-800">{title}</h2>
      {subtitle && <p className="c-text-sm c-text-subtle c-mt-1">{subtitle}</p>}

      <div className="cs-grid">
        {categories.map(cat => {
          const examples = exampleProducts(products, cat.id)
          return (
            <article key={cat.id} className="card cs-card" >
              <div className="cs-media">
                <img
                  src={getCategoryImage(cat.id)}
                  alt=""
                  loading="lazy"
                  className="cs-media__img"
                />
                <span className="cs-tag">
                  {cat.audience}
                </span>
              </div>

              <div className="c-col c-grow c-p-4">
                <div className="c-spread c-items-baseline c-gap-2">
                  <h3 className="c-text-base c-text-ink c-w-700 c-m-0">
                    {cat.name}
                  </h3>
                  {counts[cat.id] > 0 && (
                    <span className="cs-meta">
                      {counts[cat.id]} listed
                    </span>
                  )}
                </div>

                <p className="cs-blurb">
                  {cat.blurb}
                </p>

                {examples.length > 0 && (
                  <div className="cs-more">
                    <div className="cs-more__title">
                      Selling now
                    </div>
                    <ul className="cs-list">
                      {examples.map(p => (
                        <li key={p.id} className="c-spread c-text-xs c-gap-3">
                          <span className="c-ellipsis c-text-ink c-min-0">
                            {p.name}
                            <span className="c-text-muted"> · {p.seller}</span>
                          </span>
                          <span className="cs-strong">{money(p.price)}</span>
                        </li>
                      ))}
                    </ul>
                  </div>
                )}
              </div>
            </article>
          )
        })}
      </div>
    </section>
  )
}
