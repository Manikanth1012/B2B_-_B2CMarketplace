import { useId } from 'react'
import type { ProductTile } from '../../lib/assets'

export function ProductRail({ title, subtitle, tiles }: {
  title: string
  subtitle?: string
  tiles: readonly ProductTile[]
}) {
  const headingId = useId()

  return (
    <section className="container sx-ProductRail-1" >
      <h2 id={headingId} className="sx-ProductRail-2">{title}</h2>
      {subtitle && <p className="sx-ProductRail-3">{subtitle}</p>}

      {/* A div that scrolls is not reachable with a keyboard unless it can hold
          focus, which strands anyone who cannot use a pointer at the first few
          tiles. Focusable, named, and given a role so it is announced as the
          region it already is. */}
      <div
        tabIndex={0}
        role="region"
        aria-labelledby={headingId}
        className="sx-ProductRail-4"
      >
        {tiles.map(t => (
          <div key={t.src} className="card card-hover sx-ProductRail-5" >
            <img src={t.src} alt={t.alt} loading="lazy" className="sx-ProductRail-6" />
            <div className="sx-ProductRail-7">
              <div className="sx-ProductRail-8">{t.alt}</div>
            </div>
          </div>
        ))}
      </div>
    </section>
  )
}
