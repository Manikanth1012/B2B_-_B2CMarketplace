import { ArrowRight } from 'lucide-react'
import type { PromoSlide } from '../../lib/storefront'
import { bannerDestination } from '../../lib/storefront'
import type { PublicPage } from '../../types/view'

/* The promo strip. The artwork is decoration; the words are the operator's, straight
   from the Banners section of their console. Pausing a banner there removes it here. */

export function PromoStrip({ slides, onNavigate }: {
  slides: readonly PromoSlide[]
  onNavigate: (p: PublicPage) => void
}) {
  /* No banners live right now is a legitimate state — the operator has paused them
     all, or they are outside their date window. An empty strip beats an empty box. */
  if (slides.length === 0) return <></>

  return (
    <section
      className="container home-band sx-PromoStrip-1"
      aria-label="Marketplace offers"
      
    >
      <div className="promo-row">
      {slides.map(({ banner, image }) => (
        <button
          key={banner.id}
          onClick={() => onNavigate(bannerDestination(banner))}
          className="promo-tile"
        >
          <img
            src={image}
            alt=""
            loading="lazy"
            className="sx-PromoStrip-2"
          />

          {/* The artwork behind this is arbitrary — the operator writes the copy, not
              the picture — so the text needs a floor it can rely on rather than a
              tint that happens to work on today's image. Opaque enough at the left
              that white stays past 4.5:1 even over the palest banner. */}
          <div className="sx-PromoStrip-3" />

          <div className="sx-PromoStrip-4">
            <div className="sx-PromoStrip-5">
              {banner.title}
            </div>

            {banner.subtitle && (
              <div className="sx-PromoStrip-6">
                {banner.subtitle}
              </div>
            )}

            {/* Rendered as text, not a nested <button> — the whole tile is already the
                control, and a button inside a button is invalid and unreachable. */}
            <span className="sx-PromoStrip-7">
              {banner.cta} <ArrowRight size={14} />
            </span>
          </div>
        </button>
      ))}
      </div>
    </section>
  )
}
