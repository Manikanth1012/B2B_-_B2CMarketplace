import { useState, useEffect } from 'react'
import { ShoppingBag, Settings, Store, Building2, ArrowRight, Mail, Lock, Eye, EyeOff, Loader as Loader2 } from 'lucide-react'
import type { Persona, Session } from '../types/view'
import { signIn, requestPasswordReset, SignInError } from '../lib/authRepo'
import { looksLikeEmail, RESET_SENT_MESSAGE } from '../lib/password'
import { useMarket } from '../lib/MarketContext'
import { shoppersFor, shopperForMarket } from '../lib/demoShoppers'
import { Btn } from './ui/Btn'
import { TextInput } from './operator/shared'

interface LoginScreenProps {
  onLogin: (session: Session) => void
  /* The audience the visitor came from. In demo mode it preselects the card and
     fills its credentials in; in real mode it only decides what the heading
     calls them. Neither decides which console opens. */
  prefill?: Persona
  /* Why the visitor is here, when they did not come looking for the login screen
     — adding to the basket sends them through it. Without this the redirect looks
     like the site lost their click. */
  notice?: string
  /* The tour: four persona cards with their passwords typed in. Reached only
     from "Demo sign-in" in the header.

     Everywhere else — the seller console link on Partners, the Retail and
     Enterprise sign-in buttons, the redirect after adding to the basket — is
     the real thing, where somebody types their own address and their own
     password. Those two used to be one screen, so a seller who had just been
     onboarded was shown four demo accounts with somebody else's password
     already in the box, and no way to sign in as themselves. */
  demo?: boolean
  /* Back to where they came from. A sign-in screen with no way out is a dead
     end for the visitor who only wanted to look at the catalogue. */
  onBack?: () => void
  /* How somebody without an account gets one. A password box is the wrong place
     to discover you cannot use it, and the right next step differs by audience:
     a seller applies, a business asks for an account, a shopper registers. */
  onNewAccount?: () => void
  /* The second door. Only the consumer card offers it: a seller or a business
     is never a telco subscriber in the sense that has a 360 record to assert
     against, and the operator is staff. */
  onSso?: () => void
}

/* What the real sign-in calls each audience. Not "Consumer Sign-In" — nobody
   arriving from the Retail page thinks of themselves as a consumer, and the
   word is an internal one. */
const REAL_HEADING: Record<Persona, string> = {
  consumer: 'Sign in',
  operator: 'Marketplace sign-in',
  partner: 'Seller sign-in',
  enterprise: 'Business sign-in',
}

const REAL_SUB: Record<Persona, string> = {
  consumer: 'To your account, orders and rewards',
  operator: 'To the marketplace console',
  partner: 'To your seller console',
  enterprise: 'To your company account',
}

/* The way in for somebody who has no account. The operator has none on purpose
   — marketplace staff are issued accounts, and offering a sign-up link would
   say otherwise. */
const NEW_ACCOUNT: Record<Persona, { lead: string; cta: string }> = {
  consumer: { lead: 'New here?', cta: 'Create an account' },
  operator: { lead: 'Marketplace accounts are issued by your administrator.', cta: 'Back to the marketplace' },
  partner: { lead: 'Not selling with us yet?', cta: 'Apply to sell' },
  enterprise: { lead: 'No account for your company yet?', cta: 'Ask for one' },
}

const DEMO_CREDENTIALS: Record<Persona, { email: string; password: string }> = {
  consumer: { email: 'priya.raman@example.com', password: 'demo1234' },
  operator: { email: 'anika.sharma@aventa.com', password: 'operator123' },
  partner: { email: 'rajesh.kumar@nimbussensors.com', password: 'partner123' },
  enterprise: { email: 'vikram.shah@smartbuild.in', password: 'enterprise123' },
}

const PERSONA_META: Record<Persona, { label: string; sub: string; user: string; icon: React.ReactNode; accentBg: string; accentFg: string; accentColor: string }> = {
  consumer: {
    label: 'Consumer',
    sub: 'Browse add-ons, devices & services',
    user: 'Priya Raman · Gold member',
    icon: <ShoppingBag size={24} />,
    accentBg: 'var(--indigo-tint-on-dark)',
    accentFg: 'var(--accent-on-dark)',
    accentColor: 'var(--brand-accent-dark)',
  },
  operator: {
    label: 'Operator Admin',
    sub: 'Manage marketplace operations',
    user: 'Anika Sharma · Aventa Communications',
    icon: <Settings size={24} />,
    accentBg: 'rgba(245,166,35,0.15)',
    accentFg: 'var(--brand-gold)',
    accentColor: 'var(--brand-gold)',
  },
  partner: {
    label: 'Partner / Seller',
    sub: 'Onboard products, manage orders & settlement',
    user: 'Rajesh Kumar · Nimbus Sensors',
    icon: <Store size={24} />,
    accentBg: 'rgba(94,75,155,0.2)',
    accentFg: 'var(--accent-on-dark-2)',
    accentColor: 'var(--chart-5)',
  },
  enterprise: {
    label: 'Enterprise Buyer',
    sub: 'Procure IoT, security & devices with approvals',
    user: 'Vikram Shah · SmartBuild Ltd',
    icon: <Building2 size={24} />,
    accentBg: 'rgba(0,107,107,0.25)',
    accentFg: 'var(--info-border)',
    accentColor: 'var(--teal-700)',
  },
}

export function LoginScreen(
  { onLogin, prefill, notice, demo = false, onBack, onNewAccount, onSso }: LoginScreenProps,
) {
  /* In real mode there is nothing to select — the form is the screen. `selected`
     still carries the audience, so the heading and its icon are the right ones. */
  const [selected, setSelected] = useState<Persona | null>(demo ? prefill ?? null : prefill ?? 'consumer')
  /* Empty in real mode. Filling a stranger's password into a live sign-in box is
     the whole thing this separation exists to stop. */
  const [email, setEmail] = useState(demo && prefill ? DEMO_CREDENTIALS[prefill].email : '')
  const [password, setPassword] = useState(demo && prefill ? DEMO_CREDENTIALS[prefill].password : '')
  const [showPassword, setShowPassword] = useState(false)
  const [error, setError] = useState('')
  const [loading, setLoading] = useState(false)
  /* The reset flow replaces the form in place rather than opening a modal — the
     visitor is already looking at the one field it needs. */
  const [resetting, setResetting] = useState(false)
  const [resetNotice, setResetNotice] = useState('')
  /* Which country's account the card is filled with, or null while it is still
     following the market picker. Null rather than a number so that changing the
     market in the header keeps moving it, and clicking one of the chips pins
     it. */
  const [shopper, setShopper] = useState<number | null>(null)

  /* The market the visitor chose in the header. A demo that offers a market
     picker and then signs everybody in as the same Indian account has not
     offered a choice, it has offered a decoration. */
  const { market } = useMarket()
  /* Three of the four personas are registered somewhere. The operator runs all
     three markets and is registered in none, so their card has no picker. */
  const cardShoppers = shoppersFor(selected ?? '')
  const suggested = shopperForMarket(market?.code, cardShoppers)
  const activeShopper = shopper ?? suggested

  /* Keep the boxes in step with whichever account is active — the market
     resolving after mount, or one of the chips being clicked. Demo mode only:
     filling a stranger's password into a live sign-in box is the thing this
     separation exists to stop. */
  useEffect(() => {
    if (!demo || !cardShoppers.length) return
    const pick = cardShoppers[activeShopper]
    if (!pick) return
    setEmail(pick.email)
    setPassword(pick.password)
  }, [demo, selected, activeShopper, cardShoppers])

  const pickPersona = (p: Persona) => {
    setSelected(p)
    /* Back to following the picker rather than to the Indian account, so coming
       back from another card in a Kenyan demo does not quietly reset the
       country. */
    setShopper(null)
    const list = shoppersFor(p)
    const pick = list[shopperForMarket(market?.code, list)]
    setEmail(pick?.email ?? DEMO_CREDENTIALS[p].email)
    setPassword(pick?.password ?? DEMO_CREDENTIALS[p].password)
    setError('')
  }

  /* The card selects which credentials to prefill. It does NOT decide which
     console opens — that comes back from the server with the JWT. Deriving it
     from the card would hand an operator a consumer session for signing in from
     the wrong tile. */
  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault()
    setError('')
    setLoading(true)
    try {
      onLogin(await signIn(email, password, demo))
    } catch (err) {
      setError(err instanceof SignInError ? err.message : 'Could not reach the sign-in service. Try again.')
      setLoading(false)
    }
  }

  const personaCards: Persona[] = ['consumer', 'operator', 'partner', 'enterprise']

  /* Whose wording the form wears. In demo mode a card has been picked by now; in
     real mode it is whichever page they came from, and the shopper's is the
     sensible default for somebody who arrived directly. */
  const audience: Persona = selected ?? 'consumer'

  return (
    <div className="lg">
      <div className="lg__brand">
        <img src="/assets/brand/6d-logo-white.png" alt="6D Marketplace" className="lg__logo" />
        <p className="lg__tag">
          TELECOM MARKETPLACE PLATFORM
        </p>
      </div>

      <div className="lg__col">
        {notice && (
          <div
            /* Announced, because arriving here is the consequence of a click the
               visitor made somewhere else. */
            role="status"
            className="lg__notice"
          >
            {notice}
          </div>
        )}
        {demo && !selected ? (
          <>
            <div className="lg__welcome">
              <h1 className="lg__welcome-title">
                Welcome back
              </h1>
              <p className="lg__welcome-sub">
                Choose how you'd like to sign in
              </p>
            </div>

            <div className="lg__cards">
              {personaCards.map((p) => {
                const meta = PERSONA_META[p]
                return (
                  <button
                    key={p}
                    onClick={() => pickPersona(p)}
                    className="lg__card"
                  >
                    {/* The persona's own accent is data, so it stays a value. */}
                    <div className="lg__card-icon" style={{ background: meta.accentBg, color: meta.accentFg }}>
                      {meta.icon}
                    </div>
                    <div className="lg__card-text">
                      <div className="lg__card-label">{meta.label}</div>
                      <div className="lg__card-sub">
                        {meta.sub}
                      </div>
                    </div>
                    <span className="lg__card-go"><ArrowRight size={20} aria-hidden="true" /></span>
                  </button>
                )
              })}
            </div>
          </>
        ) : (
          <>
            <div className="lg__panel">
              {/* In demo mode this goes back to the four cards. In real mode
                  there are no cards to go back to, so it leaves the sign-in
                  screen entirely — otherwise a visitor who only wanted to look
                  at the catalogue is stranded on a password box. */}
              {(demo || onBack) && (
                <button
                  onClick={() => (demo ? setSelected(null) : onBack?.())}
                  className="lg__back"
                >
                  {demo ? '← Back to persona selection' : '← Back to the marketplace'}
                </button>
              )}

              <div className="lg__who">
                <div className="lg__who-icon" style={{ background: PERSONA_META[audience].accentBg, color: PERSONA_META[audience].accentColor }}>
                  {PERSONA_META[audience].icon}
                </div>
                <div>
                  <h2 className="lg__who-title">
                    {demo ? `${PERSONA_META[audience].label} Sign-In` : REAL_HEADING[audience]}
                  </h2>
                  <p className="lg__who-sub">
                    {/* The demo screen names the person whose password is in the
                        box. The real one has no idea who is about to sign in and
                        does not pretend to. */}
                    {!demo ? REAL_SUB[audience]
                      : cardShoppers[activeShopper]
                        ? `${cardShoppers[activeShopper].who} · ${cardShoppers[activeShopper].where}`
                        : PERSONA_META[audience].user}
                  </p>
                </div>
              </div>

              {/* Which country's account to be. A marketplace that trades in
                  three countries is worth little in a demo that can only ever
                  open the first — and the point is not presentational: four
                  faults in the Kenyan market had been live for weeks purely
                  because no Kenyan screen could be opened. Demo mode only; the
                  real sign-in has no business prefilling anybody. */}
              {demo && cardShoppers.length > 1 && (
                <div className="lg__shoppers">
                  {cardShoppers.map((c, i) => (
                    <button
                      key={c.email}
                      type="button"
                      onClick={() => { setShopper(i); setEmail(c.email); setPassword(c.password); setError('') }}
                      className={`lg__shopper${i === activeShopper ? ' lg__shopper--on' : ''}`}
                    >
                      <div className="lg__shopper-where">{c.where}</div>
                      <div className="lg__shopper-money">{c.money}</div>
                    </button>
                  ))}
                </div>
              )}

              <form onSubmit={handleSubmit}>
                <div className="lg__field">
                  <label htmlFor="login-email" className="c-field__label">
                    Email address
                  </label>
                  <div className="lg__control">
                    <span className="lg__control-icon lg__control-icon--left"><Mail size={18} aria-hidden="true" /></span>
                    <TextInput
                      id="login-email"
                      type="email"
                      value={email}
                      onChange={(e) => setEmail(e.target.value)}
                      placeholder="you@example.com"
                      required
                      className="lg__input"
                    />
                  </div>
                </div>

                <div className="lg__field lg__field--roomy">
                  <label htmlFor="login-password" className="c-field__label">
                    Password
                  </label>
                  <div className="lg__control">
                    <span className="lg__control-icon lg__control-icon--left"><Lock size={18} aria-hidden="true" /></span>
                    <TextInput
                      id="login-password"
                      type={showPassword ? 'text' : 'password'}
                      value={password}
                      onChange={(e) => setPassword(e.target.value)}
                      placeholder="Enter your password"
                      required
                      className="lg__input lg__input--both"
                    />
                    <button
                      type="button"
                      onClick={() => setShowPassword(!showPassword)}
                      className="lg__control-icon lg__control-icon--right lg__eye"
                    >
                      {showPassword ? <EyeOff size={18} /> : <Eye size={18} />}
                    </button>
                  </div>
                </div>

                {error && (
                  <div className="lg__error">
                    {error}
                  </div>
                )}

                {/* Reset lives with the password field, which is where somebody
                    realises they have forgotten it. */}
                <div className="lg__forgot">
                  <button
                    type="button"
                    onClick={async () => {
                      setError('')
                      if (!looksLikeEmail(email)) { setError('Enter your email address first, then choose Forgot password.'); return }
                      setResetting(true)
                      await requestPasswordReset(email)
                      setResetting(false)
                      /* Always the same words, whether or not that address has an
                         account — saying otherwise tells a stranger who is registered. */
                      setResetNotice(RESET_SENT_MESSAGE)
                    }}
                    className="lg__link"
                  >
                    {resetting ? 'Sending…' : 'Forgot password?'}
                  </button>
                </div>

                {resetNotice && (
                  <div role="status" className="lg__reset-notice">
                    {resetNotice}
                  </div>
                )}

                <Btn type="submit" disabled={loading} className="lg__submit">
                  {loading ? (
                    <><Loader2 size={20} className="spin" /> Signing in…</>
                  ) : (
                    <>Sign In <ArrowRight size={18} /></>
                  )}
                </Btn>
              </form>

              <div className="lg__hint">
                {demo
                  ? 'Demo credentials are pre-filled — just click Sign In'
                  : /* Which console opens is the account's business, not this
                       page's. Somebody who both sells and buys holds two
                       accounts and signs in to whichever they meant. */
                    'Sign in with the address and password on your account. Whichever console it belongs to is the one that opens.'}
              </div>

              {/* Above "create an account", because a returning customer who
                  came in through Aventa ID has no marketplace password to type
                  into the boxes above and would otherwise be stuck looking at
                  them. */}
              {!demo && onSso && audience === 'consumer' && (
                <div className="lg__sso">
                  <div className="lg__or">
                    <div className="lg__or-line" />
                    or
                    <div className="lg__or-line" />
                  </div>
                  <Btn type="button" variant="secondary" onClick={onSso} className="lg__block">
                    Continue with Aventa ID
                  </Btn>
                </div>
              )}

              {!demo && onNewAccount && (
                <div className="lg__new">
                  {NEW_ACCOUNT[audience].lead}{' '}
                  <button
                    type="button"
                    onClick={onNewAccount}
                    className="lg__link lg__link--strong"
                  >{NEW_ACCOUNT[audience].cta}</button>
                </div>
              )}
            </div>
          </>
        )}
      </div>

      <p className="lg__foot">
        © 2026 6D Marketplace. All rights reserved.
      </p>
    </div>
  )
}