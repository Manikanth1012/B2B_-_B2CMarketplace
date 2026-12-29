import { useState, useEffect } from 'react'
import {
  Star,
  LayoutDashboard, Route, Package, MessageSquareQuote, ShoppingCart, ShoppingBag, Wallet, FileText,
  BarChart3, Plug, LifeBuoy, Users, History, User,
  Search, Bell as BellIcon, LogOut, Menu, X, Store, BookOpen, RotateCcw, Gift,
  KeyRound, Monitor, Code2, CalendarClock, FileBarChart, Gauge, Handshake,
} from 'lucide-react'
import type { PartnerView } from '../../types/view'
import { ContextualHelp } from '../ContextualHelp'
import { AccountMenu } from '../AccountMenu'
import { AventaWordmark } from '../ui'

interface PartnerShellProps {
  view: PartnerView
  /* `anchor` names a card on the destination screen — "Sign-in & security"
     is a section of My details rather than a screen of its own. */
  onNavigate: (v: PartnerView, anchor?: string) => void
  onSignOut: () => void
  children: React.ReactNode
}

const NAV_SECTIONS: { label: string; items: { id: PartnerView; label: string; icon: React.ReactNode }[] }[] = [
  {
    label: 'Overview',
    items: [
      { id: 'pt-dashboard', label: 'Dashboard', icon: <LayoutDashboard size={18} /> },
      { id: 'pt-onboarding', label: 'Onboarding', icon: <Route size={18} /> },
    ]
  },
  {
    label: 'Catalogue',
    items: [
      { id: 'pt-listings', label: 'My Listings', icon: <Package size={18} /> },
      { id: 'pt-newlisting', label: 'New Listing', icon: <Store size={18} /> },
    ]
  },
  {
    label: 'Trade',
    items: [
      { id: 'pt-orders', label: 'Orders', icon: <ShoppingCart size={18} /> },
      { id: 'pt-enquiries', label: 'Enquiries', icon: <MessageSquareQuote size={18} /> },
      { id: 'pt-wholesale', label: 'Wholesale', icon: <ShoppingBag size={18} /> },
      /* Spec 35: bring customers, earn commission; beside wholesale, its money picture. */
      { id: 'pt-reseller', label: 'Reseller programme', icon: <Handshake size={18} /> },
      /* Yours to maintain: the marketplace bills its own lines and reports
         nothing on your behalf. */
      { id: 'pt-renewals', label: 'Renewals', icon: <CalendarClock size={18} /> },
      /* Spec 32: metered pricing, records and corrections, beside renewals. */
      { id: 'pt-usage', label: 'Usage', icon: <Gauge size={18} /> },
      { id: 'pt-refunds', label: 'Refunds', icon: <RotateCcw size={18} /> },
      { id: 'pt-rewards', label: 'Rewards', icon: <Gift size={18} /> },
      { id: 'pt-settlement', label: 'Settlement', icon: <Wallet size={18} /> },
      { id: 'pt-plan', label: 'Settlement Plan', icon: <FileText size={18} /> },
    ]
  },
  {
    label: 'Insight',
    items: [
      { id: 'pt-performance', label: 'Performance', icon: <BarChart3 size={18} /> },
      /* Beside performance: the same business, as figures to filter and export. */
      { id: 'pt-reports', label: 'Reports', icon: <FileBarChart size={18} /> },
      { id: 'pt-integrations', label: 'Integrations', icon: <Plug size={18} /> },
      { id: 'pt-developer', label: 'Developer', icon: <Code2 size={18} /> },
      { id: 'pt-reviews', label: 'Reviews', icon: <Star size={18} /> },
      { id: 'pt-support', label: 'Disputes & Support', icon: <LifeBuoy size={18} /> },
    ]
  },
  {
    label: 'Account',
    items: [
      { id: 'pt-notifications', label: 'Notifications', icon: <BellIcon size={18} /> },
      { id: 'pt-team', label: 'Your Team', icon: <Users size={18} /> },
      { id: 'pt-audit', label: 'Audit Log', icon: <History size={18} /> },
      { id: 'pt-profile', label: 'My Details', icon: <User size={18} /> },
      { id: 'pt-kb', label: 'Knowledge base', icon: <BookOpen size={18} /> },
    ]
  },
]

export function PartnerShell({ view, onNavigate, onSignOut, children }: PartnerShellProps) {
  const [mobileNavOpen, setMobileNavOpen] = useState(false)

  return (
    <div style={{ minHeight: '100vh', background: 'var(--bg-alt)', display: 'flex' }}>
      {/* Sidebar */}
      <aside className="op-sidebar cpe-side" style={{ display: mobileNavOpen ? 'flex' : 'none' }}>
        {/* The approved 6D mark, then the Aventa wordmark beside it. */}
        <div className="cpe-side__brand">
          <div className="cpe-side__logos">
            <img src="/assets/brand/6d-logo-white.png" alt="6D" />
            <span className="cpe-side__divider" aria-hidden />
            <AventaWordmark size={20} />
          </div>
          <button onClick={() => setMobileNavOpen(false)} className="show-mobile" aria-label="Close menu" style={{ color: 'white' }}>
            <X size={20} aria-hidden="true" />
          </button>
        </div>

        <nav className="cpe-side__nav" aria-label="Console">
          {NAV_SECTIONS.map((section) => (
            <div key={section.label} className="cpe-side__group">
              <div className="cpe-side__heading">{section.label}</div>
              {section.items.map((item) => {
                const active = view === item.id
                return (
                  <button
                    key={item.id}
                    onClick={() => { onNavigate(item.id); setMobileNavOpen(false) }}
                    className={`cpe-side__item${active ? ' is-active' : ''}`}
                    aria-current={active ? 'page' : undefined}
                  >
                    <span className="cpe-side__icon">{item.icon}</span>
                    {item.label}
                  </button>
                )
              })}
            </div>
          ))}
        </nav>

        <div className="cpe-side__foot">
          <button onClick={onSignOut} className="cpe-side__item">
            <span className="cpe-side__icon"><LogOut size={18} aria-hidden="true" /></span> Sign out
          </button>
        </div>
      </aside>

      {/* Main content area */}
      <div style={{ flex: 1, display: 'flex', flexDirection: 'column', minWidth: 0 }} className="op-main">
        {/* Top bar */}
        <header style={{
          background: 'var(--surface)',
          borderBottom: '1px solid var(--border)',
          height: 'var(--header-height)',
          display: 'flex', alignItems: 'center', gap: '16px',
          padding: '0 24px',
          position: 'sticky', top: 0, zIndex: 100,
        }}>
          <button onClick={() => setMobileNavOpen(true)} className="show-mobile" style={{ color: 'var(--text)' }}>
            <Menu size={22} aria-hidden="true" />
          </button>

          <div style={{ flex: 1, maxWidth: '400px', position: 'relative' }} className="hide-mobile">
            <input
              type="text"
              placeholder="Search your listings and orders..."
              style={{
                width: '100%', padding: '8px 12px 8px 36px',
                borderRadius: 'var(--radius)', border: '1px solid var(--border)',
                fontSize: 'var(--text-sm)', outline: 'none',
                background: 'var(--bg-alt)', color: 'var(--text)',
              }}
            />
            <Search size={16} aria-hidden="true" style={{ position: 'absolute', left: '10px', top: '50%', transform: 'translateY(-50%)', color: 'var(--text-tertiary)' }} />
          </div>

          <div style={{ flex: 1 }} />

          <div style={{ display: 'flex', alignItems: 'center', gap: '8px' }}>
            {/* It goes to Notifications. It had no onClick at all, so the one
                control in the header that looks like it leads somewhere led
                nowhere on every screen of this console.

                The red dot went with the fix. There is no read/unread state on
                a notification anywhere in the schema, so a permanently lit dot
                announced something new forever — which teaches people to
                ignore the one indicator that would matter if it were ever
                real. */}
            <button
              onClick={() => onNavigate('pt-notifications')}
              aria-label="Notifications"
              title="Notifications"
              style={{ padding: '8px', borderRadius: 'var(--radius)', color: 'var(--text-secondary)', position: 'relative', background: 'none', border: 'none', cursor: 'pointer' }}
            >
              <BellIcon size={20} aria-hidden="true" />
            </button>
            <ContextualHelp persona="partner" view={view} onOpenCatalogue={() => onNavigate('pt-kb')} />
            <AccountMenu
              initials="RK" name="Rajesh Kumar" role="Seller Operations" org="Nimbus Sensors"
              colour="var(--brand-navy)"
              onSignOut={onSignOut} signOutIcon={<LogOut size={16} aria-hidden="true" />}
              items={[
                { icon: <User size={16} aria-hidden="true" />, label: 'My details', onClick: () => onNavigate('pt-profile') },
                /* The card is on My details, and it lists the active sessions
                   too — so one item rather than two that land in the same
                   place. It had no name to aim at until `SectionCard` grew an
                   anchor, which is why it did nothing at all. */
                { icon: <KeyRound size={16} aria-hidden="true" />, label: 'Sign-in & security', onClick: () => onNavigate('pt-profile', 'security') },
                { icon: <BellIcon size={16} aria-hidden="true" />, label: 'Notifications', onClick: () => onNavigate('pt-notifications') },
                { icon: <BookOpen size={16} aria-hidden="true" />, label: 'Knowledge base', onClick: () => onNavigate('pt-kb') },
              ]}
            />
          </div>
        </header>

        {/* Content */}
        <div style={{ flex: 1, padding: '24px', overflow: 'auto' }}>
          {children}
        </div>
      </div>

      {/* Mobile overlay */}
      {mobileNavOpen && <div onClick={() => setMobileNavOpen(false)} className="show-mobile" style={{ position: 'fixed', inset: 0, background: 'rgba(0,0,0,0.4)', zIndex: 150 }} />}
    </div>
  )
}


