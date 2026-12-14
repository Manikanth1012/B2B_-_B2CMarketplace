import { useEffect, useRef, useState } from 'react'
import { Menu, Search, X } from 'lucide-react'
import type { PublicPage } from '../../types/view'
import { DiscoverMenu } from './DiscoverMenu'
import { hasOpenTrap } from '../ui/useFocusTrap'
import { AventaWordmark } from '../ui/AventaWordmark'
import { MarketPicker } from '../MarketPicker'
import { useMarket } from '../../lib/MarketContext'
import { marketProse } from '../../lib/money'
import { searchTarget } from '../../lib/listing'

const NAV: { id: PublicPage; label: string }[] = [
  { id: 'partner', label: 'Partners' },
  { id: 'retail', label: 'Retail' },
  { id: 'enterprise', label: 'Enterprise' },
]

/* The footer menu is the header's, plus Home — which the header carries on the
   logo, and a logo is not a menu item to everyone. */
const FOOTER_MENU: { id: PublicPage; label: string }[] = [
  { id: 'landing', label: 'Home' },
  ...NAV,
]

function FooterGroup({ heading, items, page, onNavigate }: {
  heading: string
  items: { id: PublicPage; label: string }[]
  page: PublicPage
  onNavigate: (p: PublicPage) => void
}) {
  return (
    <div>
      <h2 className="site-footer__heading">
        {heading}
      </h2>
      <ul className="ps-list">
        {items.map(n => (
          <li key={n.id}>
            <button
              onClick={() => onNavigate(n.id)}
              aria-current={page === n.id ? 'page' : undefined}
              className="ps-link"
            >
              {n.label}
            </button>
          </li>
        ))}
      </ul>
    </div>
  )
}

export function PublicShell({ page, onNavigate, onDemoSignIn, onSearch, children }: {
  page: PublicPage
  onNavigate: (p: PublicPage) => void
  onDemoSignIn: () => void
  onSearch: (q: string) => void
  children: React.ReactNode
}) {
  /* Sorted the way the markets table orders them, so the footer, the storefront
     picker and the operator's own screen list them in one order. */
  const { book } = useMarket()
  const regions = [...book.markets].sort((a, b) => a.sort_order - b.sort_order)
  const [menuOpen, setMenuOpen] = useState(false)
  const [query, setQuery] = useState('')
  const submitSearch = (e: React.FormEvent) => {
    e.preventDefault()
    const t = searchTarget(query)
    if (t) { setMenuOpen(false); onSearch(t.q) }
  }
  const go = (p: PublicPage) => { setMenuOpen(false); onNavigate(p) }
  const navRef = useRef<HTMLElement>(null)
  const menuBtn = useRef<HTMLButtonElement>(null)

  /* The nav precedes the header's end cluster in the DOM, so below 1024px Tab
     from the menu button would skip past the opened menu into the page. Move
     focus into the menu when it opens; Escape closes it and returns to the
     button. */
  useEffect(() => {
    if (!menuOpen) return
    navRef.current?.querySelector<HTMLElement>('button, a[href]')?.focus()
    const onKey = (e: KeyboardEvent) => {
      /* A dialog open over the menu takes its own Escape. */
      if (e.key !== 'Escape' || hasOpenTrap()) return
      /* One layer at a time: while the Discover panel is open, its own Escape
         handler closes it and the menu stays. */
      if (navRef.current?.querySelector('.discover__panel')) return
      setMenuOpen(false)
      menuBtn.current?.focus()
    }
    document.addEventListener('keydown', onKey)
    return () => document.removeEventListener('keydown', onKey)
  }, [menuOpen])

  return (
    <div className="ps">
      <header className="site-header">
        <div className="container site-header__bar">
          <button className="site-header__brand" onClick={() => go('landing')} aria-label="Aventa marketplace — home">
            <img src="/assets/brand/6d-logo-white.png" alt="" className="site-header__6d ps-logo" />
            <span className="site-header__divider" aria-hidden />
            <AventaWordmark size={26} />
          </button>

          <nav ref={navRef} className={`site-nav${menuOpen ? ' is-open' : ''}`} aria-label="Marketplace">
            {/* Phones hide the header field; the open menu carries its own. */}
            <form className="site-search site-search--menu" role="search" onSubmit={submitSearch}>
              <Search size={16} aria-hidden />
              <input type="search" value={query} onChange={e => setQuery(e.target.value)}
                placeholder="Search products, services…" aria-label="Search the marketplace" />
            </form>
            <DiscoverMenu onNavigate={go} onDone={() => setMenuOpen(false)} />
            {NAV.map(n => (
              <button key={n.id} className="site-nav__item" onClick={() => go(n.id)}
                aria-current={page === n.id ? 'page' : undefined}>
                {n.label}
              </button>
            ))}
          </nav>

          <form className="site-search" role="search" onSubmit={submitSearch}>
            <Search size={16} aria-hidden />
            <input type="search" value={query} onChange={e => setQuery(e.target.value)}
              placeholder="Search products, services…" aria-label="Search the marketplace" />
          </form>

          <div className="site-header__end">
            {/* A visitor has no account and so no home market — this is the one
                surface where the choice is genuinely free, and it is the surface
                most people meet first. */}
            <MarketPicker />
            <button className="btn btn-sm btn-outline-light" onClick={onDemoSignIn}>Sign in</button>
            <button ref={menuBtn} className="site-header__menu-btn" aria-label={menuOpen ? 'Close menu' : 'Open menu'}
              aria-expanded={menuOpen} onClick={() => setMenuOpen(o => !o)}>
              {menuOpen ? <X size={20} /> : <Menu size={20} />}
            </button>
          </div>
        </div>
      </header>

      <main className="ps__main">{children}</main>

      {/* The site menu repeats here so someone who has read to the bottom of a long
          page can move on without scrolling back up. Sign-in is deliberately not
          among them — it lives in the header, and one way in is enough. */}
      <footer className="site-footer">
        <div className="container ps-foot">
          <div className="ps-foot__brand">
            <div className="ps-foot__logos">
              <img src="/assets/brand/6d-logo-white.png" alt="" className="ps-foot__logo" />
              <span className="site-header__divider" aria-hidden />
              <AventaWordmark size={22} />
            </div>
            <p className="ps-foot__blurb">
              One connected marketplace — devices, connectivity, security and IoT from verified
              partners, one checkout, one settlement cycle.
            </p>
          </div>

          <nav aria-label="Site menu" className="ps-foot__nav">
            <FooterGroup heading="Marketplace" items={FOOTER_MENU} page={page} onNavigate={go} />
            <div>
              <h2 className="site-footer__heading">Regions</h2>
              <ul className="ps-list">
                {/* Read from the markets table, not typed. */}
                {regions.map(r => (
                  <li key={r.code} className="ps-foot__region">{r.name}</li>
                ))}
              </ul>
            </div>
          </nav>
        </div>

        <div className="container ps-foot__base">
          <span className="ps-foot__copy">
            © 2026 6D Technologies · Aventa{regions.length > 0 && ` · ${marketProse(regions, { conjunction: '', separator: ' · ' })}`}
          </span>
        </div>
      </footer>
    </div>
  )
}
