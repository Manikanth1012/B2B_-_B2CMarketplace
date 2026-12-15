import { useId } from 'react'
import type { ProductTile } from '../../lib/assets'

export function ProductRail({ title, subtitle, tiles }: {
  title: string
  subtitle?: string
  tiles: readonly ProductTile[]
}) {
  const headingId = useId()

  return (
    <section className="container cs-section" >
      <h2 id={headingId} className="c-text-2xl c-text-ink c-w-800">{title}</h2>
      {subtitle && <p className="c-text-sm c-text-subtle c-mt-1">{subtitle}</p>}

      {/* A div that scrolls is not reachable with a keyboard unless it can hold
          focus, which strands anyone who cannot use a pointer at the first few
          tiles. Focusable, named, and given a role so it is announced as the
          region it already is. */}
      <div
        tabIndex={0}
        role="region"
        aria-labelledby={headingId}
        className="rail-track"
      >
        {tiles.map(t => (
          <div key={t.src} className="card card-hover rail-item" >
            <img src={t.src} alt={t.alt} loading="lazy" className="rail-img" />
            <div className="c-p-3">
              <div className="c-text-sm c-text-ink c-w-600">{t.alt}</div>
            </div>
          </div>
        ))}
      </div>
    </section>
  )
}
