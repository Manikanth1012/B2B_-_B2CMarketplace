/* Choosing the market, which is really choosing what you pay in.
 *
 * It sits in the utility bar where "India · UAE · Kenya" used to be printed as
 * a plain span — three markets named and none of them selectable, above a site
 * whose every price was in dollars.
 *
 * The currency is shown next to the market name rather than left implied.
 * Switching from India to Kenya changes ₹1,099 to KSh 1,599, and a shopper who
 * cannot see which currency they are looking at has to work that out from the
 * magnitude.
 */
import { useState, useRef, useEffect } from 'react'
import { Globe, ChevronDown, Check } from 'lucide-react'
import { useMarket } from '../lib/MarketContext'
import { currenciesOf, marketProse } from '../lib/money'

export function MarketPicker({ tone = 'dark' }: { tone?: 'dark' | 'light' }) {
  const { book, market, currency, choices, setMarket, setCurrency, ready, home } = useMarket()
  const [open, setOpen] = useState(false)
  const box = useRef<HTMLDivElement>(null)

  useEffect(() => {
    if (!open) return
    const close = (e: MouseEvent) => {
      if (!box.current?.contains(e.target as Node)) setOpen(false)
    }
    /* Bound on the document so a click anywhere else dismisses it, and removed
       on close so a shut menu is not still listening. */
    document.addEventListener('mousedown', close)
    return () => document.removeEventListener('mousedown', close)
  }, [open])

  const ink = tone === 'dark' ? 'rgba(255,255,255,0.7)' : 'var(--text-secondary)'

  /* Before the tables load there is no market to name. Showing the three
     markets as static text keeps the bar the same height and says the same
     thing the old span did, rather than collapsing and pushing the page up. */
  if (!ready || !market) {
    /* The book has not loaded. Name whatever it does know rather than three
       markets typed in when there were three. */
    return <span style={{ color: ink }}>{marketProse(book.markets, { conjunction: '', separator: ' · ' })}</span>
  }

  return (
    <div ref={box} className="sx-MarketPicker-1">
      <button
        onClick={() => setOpen(v => !v)}
        aria-haspopup="listbox"
        aria-expanded={open}
        aria-label={`Market: ${market.name}, paying in ${currency?.name ?? market.currency}`}
        className="sx-MarketPicker-2" style={{ color: ink, /* WCAG 2.5.8: the text alone was a 14px-tall target. */
          minHeight: '24px' }}
      >
        <Globe size={13} />
        <span>{market.name}</span>
        {/* Same ink as the market name, at full strength: dimmed to 0.75 it fell
           to 4.03:1 on the white console header, and the header can be navy
           (public) or white (consoles), so it inherits rather than naming a colour. */}
        <span>· {currency?.code ?? market.currency}</span>
        <ChevronDown size={12} style={{ opacity: 0.6 }} />
      </button>

      {open && (
        <div
          role="listbox"
          className="sx-MarketPicker-3"
        >
          {/* Where the buyer is registered, once they are. A customer in India
              is billed under Indian GST by an Indian entity and does not become
              a Kenyan customer by changing a dropdown — `guard_order_currency`
              refuses the order either way, so offering the switch would be
              offering something checkout rejects. */}
          {home && (
            <div className="sx-MarketPicker-4">
              You are registered in <strong>{market?.name}</strong>, so that is where you buy
              and whose tax you pay. Your account details are where this changes.
            </div>
          )}

          {(home ? book.markets.filter(m => m.code === home) : book.markets).map(m => {
            const cur = book.currencies.find(c => c.code === m.currency)
            const active = m.code === market.code
            return (
              <button
                key={m.code}
                role="option"
                aria-selected={active}
                onClick={() => { if (!home) { setMarket(m.code); setOpen(false) } }}
                disabled={!!home}
                className="sx-MarketPicker-5" style={{ background: active ? 'var(--bg-alt)' : 'var(--surface)', cursor: home ? 'default' : 'pointer' }}
              >
                <span className="sx-MarketPicker-6">
                  {active && <Check size={14} />}
                </span>
                <span className="sx-MarketPicker-7">
                  <span className="sx-MarketPicker-8">
                    {m.name}
                  </span>
                  {/* The tax is named because it is charged, and because it is
                      not the same tax in each of these three places. */}
                  <span className="sx-MarketPicker-9">
                    {currenciesOf(m.code, book.accepted).join(' · ') || m.currency} · {m.tax_label} {m.tax_rate}%
                  </span>
                </span>
              </button>
            )
          })}
          {/* A market may take more than one currency — Kenya trades in
              shillings and dollars — so the currency is a second choice rather
              than a consequence of the first. The tax is not: it follows the
              market, so this changes what you pay in and never what rate. */}
          {choices.length > 1 && (
            <div className="sx-MarketPicker-10">
              <div className="sx-MarketPicker-11">
                {market.name} trades in
              </div>
              <div className="sx-MarketPicker-12">
                {choices.map(c => {
                  const cur = book.currencies.find(x => x.code === c)
                  const on = (currency?.code ?? market.currency) === c
                  return (
                    <button
                      key={c}
                      onClick={() => { setCurrency(c); setOpen(false) }}
                      className="sx-MarketPicker-13" style={{ border: `1px solid ${on ? 'var(--brand-navy)' : 'var(--border)'}`, background: on ? 'var(--brand-navy)' : 'var(--surface)', color: on ? 'var(--surface)' : 'var(--text)' }}
                    >
                      {cur?.symbol ?? c} {c}
                    </button>
                  )
                })}
              </div>
            </div>
          )}

          <p className="sx-MarketPicker-14">
            Prices are set for each market, not converted at checkout.{' '}
            {home
              ? `${market?.name} charges ${market?.tax_label} at ${market?.tax_rate}% whichever currency you pay in.`
              : 'Changing market changes what you are charged and the tax you are charged it under; changing currency changes only what you pay in.'}
          </p>
        </div>
      )}
    </div>
  )
}
