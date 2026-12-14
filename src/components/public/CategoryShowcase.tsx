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
    <section className="container sx-CategoryShowcase-1"  aria-labelledby={headingId}>
      <h2 id={headingId} className="sx-CategoryShowcase-2">{title}</h2>
      {subtitle && <p className="sx-CategoryShowcase-3">{subtitle}</p>}

      <div className="sx-CategoryShowcase-4">
        {categories.map(cat => {
          const examples = exampleProducts(products, cat.id)
          return (
            <article key={cat.id} className="card sx-CategoryShowcase-5" >
              <div className="sx-CategoryShowcase-6">
                <img
                  src={getCategoryImage(cat.id)}
                  alt=""
                  loading="lazy"
                  className="sx-CategoryShowcase-7"
                />
                <span className="sx-CategoryShowcase-8">
                  {cat.audience}
                </span>
              </div>

              <div className="sx-CategoryShowcase-9">
                <div className="sx-CategoryShowcase-10">
                  <h3 className="sx-CategoryShowcase-11">
                    {cat.name}
                  </h3>
                  {counts[cat.id] > 0 && (
                    <span className="sx-CategoryShowcase-12">
                      {counts[cat.id]} listed
                    </span>
                  )}
                </div>

                <p className="sx-CategoryShowcase-13">
                  {cat.blurb}
                </p>

                {examples.length > 0 && (
                  <div className="sx-CategoryShowcase-14">
                    <div className="sx-CategoryShowcase-15">
                      Selling now
                    </div>
                    <ul className="sx-CategoryShowcase-16">
                      {examples.map(p => (
                        <li key={p.id} className="sx-CategoryShowcase-17">
                          <span className="sx-CategoryShowcase-18">
                            {p.name}
                            <span className="sx-CategoryShowcase-19"> · {p.seller}</span>
                          </span>
                          <span className="sx-CategoryShowcase-20">{money(p.price)}</span>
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
