import { useState, useEffect } from 'react'
import { Search, ShoppingCart, Menu, X, ChevronDown, User, Bell, Shield, LogOut, Star, BookOpen, Wallet as WalletIcon } from 'lucide-react'
import type { Category } from '../types'
import { supabase } from '../lib/supabase'
import { piiSource } from '../lib/piiRepo'
import { MarketPicker } from './MarketPicker'
import { categoriesFor } from '../lib/storefront'
import { ContextualHelp } from './ContextualHelp'

import type { View } from '../types/view'

interface HeaderProps {
  cartCount: number
  onCartClick: () => void
  onNavigate: (view: View, opts?: { category?: string; tab?: string }) => void
  onSignOut?: () => void
  currentView?: View
}

export function Header({ cartCount, onCartClick, onNavigate, onSignOut, currentView }: HeaderProps) {
  const [categories, setCategories] = useState<Category[]>([])
  const [search, setSearch] = useState('')
  const [mobileOpen, setMobileOpen] = useState(false)
  const [scrolled, setScrolled] = useState(false)
  const [acctOpen, setAcctOpen] = useState(false)
  /* The menu used to name the customer, their tier and their points in the
     markup. The points were 3,180 and the ledger was reconciled to 2,500 in
     `20260801820000_one_points_balance_per_customer.sql`, so the header said
     one number and the rewards page said another — the kind of contradiction
     nobody reports because each screen looks right on its own.

     That reconciliation moved the copy in `consumer_profile` rather than
     removing it, so the second customer arrived with 0 in the profile and 760
     in the ledger and the menu said "Silver member · 0 pts". The copy is gone;
     the tier and the balance come from `loyalty_members`, which is where
     `rebalance_member` computes them. */
  const [me, setMe] = useState<{ name: string; tier: string; points: number } | null>(null)

  /* The nav is a retail customer's nav, so it lists the shelves a retail
     customer can buy from. Partner is reseller enablement and was on it. */
  useEffect(() => {
    supabase.from('categories').select('*').order('sort_order').then(({ data }) => {
      if (data) setCategories(categoriesFor(data as Category[], 'consumer'))
    })
    /* No `.eq('id', 'me')`. That id belongs to the demo customer's row, and RLS
       on this table is already `user_id = auth.uid()` — so the filter was both
       redundant for her and wrong for everybody else. A registered shopper got
       no row at all and the avatar read "MA", for "My account". */
    void Promise.all([
      piiSource('consumer_profile').then(src => supabase.from(src).select('name').maybeSingle()),
      /* RLS narrows this to their own membership, the same way it narrows the
         profile — no id filter, because the demo customer's id is not
         everybody's. */
      supabase.from('loyalty_members').select('tier,balance').eq('kind', 'consumer').maybeSingle(),
    ]).then(([prof, mem]) => {
      if (!prof.data) return
      const rewards = mem.data as { tier: string; balance: number } | null
      setMe({
        name: (prof.data as { name: string }).name,
        /* `loyalty_members.tier` is the rung's id — 'silver' — where the
           profile held the display name. Capitalised here rather than stored
           twice. */
        tier: rewards ? rewards.tier.charAt(0).toUpperCase() + rewards.tier.slice(1) : '',
        points: Number(rewards?.balance ?? 0),
      })
    })
    const onScroll = () => setScrolled(window.scrollY > 10)
    window.addEventListener('scroll', onScroll)
    return () => window.removeEventListener('scroll', onScroll)
  }, [])

  useEffect(() => {
    if (!acctOpen) return
    const close = () => setAcctOpen(false)
    window.addEventListener('click', close)
    return () => window.removeEventListener('click', close)
  }, [acctOpen])

  const handleSearch = (e: React.FormEvent) => {
    e.preventDefault()
    if (search.trim()) {
      onNavigate('category')
    }
  }

  return (
    <>
      {/* Top utility bar */}
      <div className="hd-util">
        <div className="container hd-util__row">
          <MarketPicker />
          <div className="hd-util__right">
            <button onClick={() => onNavigate('account', { tab: 'support' })} className="hide-mobile hd-util__link">Help & Support</button>
            <span>EN</span>
          </div>
        </div>
      </div>

      {/* Main header */}
      <header className={`hd${scrolled ? ' hd--scrolled' : ''}`}>
        <div className="container hd__row">
          {/* Logo */}
          <button onClick={() => onNavigate('home')} className="hd__logo">
            <img className="consumer-header__logo" src="/assets/brand/6d-logo-white.png" alt="6D Marketplace" />
          </button>

          {/* Search */}
          <form onSubmit={handleSearch} className="hide-mobile hd__search">
            <div className="hd__search-box">
              <input
                type="text"
                value={search}
                onChange={(e) => setSearch(e.target.value)}
                placeholder="Search for add-ons, devices, services..."
                className="hd__input hd__input--pill"
              />
              <span className="hd__search-icon"><Search size={18} aria-hidden="true" /></span>
            </div>
          </form>

          {/* Actions */}
          <div className="hd__actions">
            <HeaderNavBtn label="My Orders" onClick={() => onNavigate('orders')} />
            <HeaderNavBtn label="Subscriptions" onClick={() => onNavigate('subscriptions')} />
            <HeaderNavBtn label="Rewards" onClick={() => onNavigate('rewards')} />
            {currentView && <ContextualHelp persona="consumer" view={currentView} onOpenCatalogue={() => onNavigate('kb')} onDark />}
            {/* Account avatar */}
            <div className="hd__acct" onClick={(e) => e.stopPropagation()}>
              <button
                onClick={() => setAcctOpen(!acctOpen)}
                className={`hd__acct-btn${acctOpen ? ' hd__acct-btn--open' : ''}`}
              >
                <div className="sf-avatar">
                  {(me?.name ?? 'My account').split(/\s+/).map(w => w[0]).join('').slice(0, 2).toUpperCase()}
                </div>
                <span className="hd__chev"><ChevronDown size={14} aria-hidden="true" /></span>
              </button>
              {acctOpen && (
                <div className="hd__menu">
                  <div className="hd__menu-head">
                    <div className="hd__menu-name">
                      {me?.name ?? 'My account'}
                    </div>
                    {me && (
                      <div className="hd__menu-sub">
                        {me.tier} member · {me.points.toLocaleString('en-US')} pts
                      </div>
                    )}
                  </div>
                  <div className="hd__menu-group">
                    {/* Every one of these used to call onNavigate('account') with no
                        tab, so all four landed on My details and three of them looked
                        broken. Each now names the tab it means. */}
                    <AcctItem icon={<User size={16} />} label="My details" onClick={() => { onNavigate('account', { tab: 'profile' }); setAcctOpen(false) }} />
                    <AcctItem icon={<Bell size={16} />} label="Notification preferences" onClick={() => { onNavigate('account', { tab: 'notifications' }); setAcctOpen(false) }} />
                    <AcctItem icon={<Shield size={16} />} label="Sign-in & security" onClick={() => { onNavigate('account', { tab: 'security' }); setAcctOpen(false) }} />
                    {/* Money the marketplace is holding for them. It belongs in
                        this menu rather than three clicks into a settings page:
                        it is the customer's own money. */}
                    <AcctItem icon={<WalletIcon size={16} />} label="Wallet" onClick={() => { onNavigate('account', { tab: 'wallet' }); setAcctOpen(false) }} />
                    {/* Household is where this account's roles and spend caps live —
                        what this person may and may not do. */}
                    <AcctItem icon={<Star size={16} />} label="My permissions" onClick={() => { onNavigate('account', { tab: 'household' }); setAcctOpen(false) }} />
                    {/* The agreement, the mandate, the cover certificate. A
                        customer asked for one of these is asked at short notice
                        and by somebody else, so it is one click rather than a
                        tab found by accident. */}
                    <AcctItem icon={<BookOpen size={16} />} label="How things work" onClick={() => { onNavigate('kb'); setAcctOpen(false) }} />
                  </div>
                  <div className="hd__menu-group hd__menu-group--last">
                    {onSignOut && <AcctItem icon={<LogOut size={16} />} label="Sign out" onClick={() => { onSignOut(); setAcctOpen(false) }} />}
                  </div>
                </div>
              )}
            </div>
            <button
              onClick={onCartClick}
              className="hd__cart"
              /* The badge is a visual-only count — folding it into the label is the
                 only way a screen reader hears how much is in the basket. */
              aria-label={cartCount === 1 ? 'Shopping cart, 1 item' : `Shopping cart, ${cartCount} items`}
            >
              <ShoppingCart size={22} aria-hidden="true" />
              {cartCount > 0 && (
                <span className="sf-count-badge" aria-hidden="true">
                  {cartCount}
                </span>
              )}
            </button>
            <button
              onClick={() => setMobileOpen(!mobileOpen)}
              className="show-mobile hd__burger"
              aria-label="Menu"
            >
              {mobileOpen ? <X size={22} aria-hidden="true" /> : <Menu size={22} aria-hidden="true" />}
            </button>
          </div>
        </div>

        {/* Category nav bar */}
        <nav className="hide-mobile hd__nav">
          <div className="container hd__nav-row">
            <button onClick={() => onNavigate('home')} className="hd__navbtn">
              All Products
            </button>
            {categories.map((cat) => (
              <button
                key={cat.id}
                onClick={() => onNavigate('category', { category: cat.id })}
                className="hd__navbtn hd__navbtn--cat"
              >
                {cat.name}
                <span className="hd__chev hd__chev--dim"><ChevronDown size={14} aria-hidden="true" /></span>
              </button>
            ))}
          </div>
        </nav>

        {/* Mobile menu */}
        {mobileOpen && (
          <div className="show-mobile hd__mobile">
            <form onSubmit={handleSearch} className="hd__mobile-search">
              <input
                type="text"
                value={search}
                onChange={(e) => setSearch(e.target.value)}
                placeholder="Search..."
                className="hd__input"
              />
            </form>
            <button onClick={() => { onNavigate('home'); setMobileOpen(false) }} className="hd__mlink">All Products</button>
            {categories.map((cat) => (
              <button key={cat.id} onClick={() => { onNavigate('category', { category: cat.id }); setMobileOpen(false) }} className="hd__mlink">
                {cat.name}
              </button>
            ))}
            <div className="hd__mobile-group">
              <button onClick={() => { onNavigate('orders'); setMobileOpen(false) }} className="hd__mlink">My Orders</button>
              <button onClick={() => { onNavigate('subscriptions'); setMobileOpen(false) }} className="hd__mlink">Subscriptions</button>
              <button onClick={() => { onNavigate('rewards'); setMobileOpen(false) }} className="hd__mlink">Rewards</button>
              <button onClick={() => { onNavigate('account'); setMobileOpen(false) }} className="hd__mlink">My Account</button>
            </div>
          </div>
        )}
      </header>
    </>
  )
}

/* Nav buttons sit on the dark navy header, so they cannot use .btn-ghost —
   that class is built for light surfaces. Hover and keyboard focus are CSS
   (.hd__navbtn, .hd__nav-link), tinting the background on the dark chrome. */
function HeaderNavBtn({ label, onClick }: { label: string; onClick: () => void }) {
  return (
    <button onClick={onClick} className="hide-mobile hd__nav-link">
      {label}
    </button>
  )
}

function AcctItem({ icon, label, onClick }: { icon: React.ReactNode; label: string; onClick: () => void }) {
  return (
    <button onClick={onClick} className="hd__item">
      <span className="hd__item-icon" aria-hidden="true">{icon}</span>
      {label}
    </button>
  )
}
