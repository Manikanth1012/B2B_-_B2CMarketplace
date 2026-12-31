import { useId, useState } from 'react'
import { MapPin } from 'lucide-react'
import { BentoCard } from '../ui'
import { Btn } from '../ui/Btn'
import { ConfirmDialog } from '../ui/ConfirmDialog'
import { useMarket } from '../../lib/MarketContext'
import { changeMyMarket } from '../../lib/ownFieldsRepo'

/* Where the shopper is registered, and moving it (spec 38 part 4).

   The market decides the price book, the tax and the currency a shopper is
   billed in, so it is not a field of the profile form: the database moves it
   through change_my_market, which keeps the currency when the new market takes
   it, else uses the market's own, and refuses while a subscription bills in
   money the new market does not take or a bill is still open. The screen says
   that before the shopper confirms, and shows the server's own refusal if it
   comes. */
export function MarketCard({ market, currency, showToast, onChanged }: {
  market: string | null
  currency: string | null
  showToast: (m: string) => void
  onChanged?: () => void
}) {
  const { book, refreshHome } = useMarket()
  const selectId = useId()
  const [choice, setChoice] = useState(market ?? '')
  const [confirming, setConfirming] = useState(false)
  const [saving, setSaving] = useState(false)
  const [error, setError] = useState('')

  const nameOf = (code: string | null) => book.markets.find(m => m.code === code)?.name ?? code ?? 'no market'
  const target = book.markets.find(m => m.code === choice) ?? null
  const unchanged = !choice || choice === market

  const move = async () => {
    setSaving(true)
    setError('')
    const r = await changeMyMarket(choice)
    setSaving(false)
    if (!r.ok) { setError(r.reason); return }
    if (!r.value.changed) { showToast(`You are already registered in ${nameOf(r.value.market)}`); return }
    await refreshHome()
    onChanged?.()
    showToast(`You are now registered in ${nameOf(r.value.market)}, billed in ${r.value.currency}`)
  }

  return (
    <BentoCard className="av-card" headingLevel={2}
      title={<><span className="av-card__icon" aria-hidden="true"><MapPin size={18} /></span><span>Market</span></>}
      text="Where you shop and are billed">
      <div className="av-col">
        <div className="av-list">
          <div className="av-summary-row">
            <span className="av-body">Registered in</span>
            <span className="av-strong">{nameOf(market)}</span>
          </div>
          <div className="av-summary-row">
            <span className="av-body">Billed in</span>
            <span className="av-strong">{currency ?? '—'}</span>
          </div>
        </div>
        <div>
          <label htmlFor={selectId} className="av-field-label">
            <span aria-hidden="true" className="av-field-label__icon"><MapPin size={14} /></span> Move to
          </label>
          <select id={selectId} className="c-input" value={choice}
                  onChange={(e) => { setChoice(e.target.value); setError('') }}>
            {book.markets.map(m => <option key={m.code} value={m.code}>{m.name}</option>)}
          </select>
        </div>
        <p className="av-hint">
          Your market sets your prices, your tax and the currency you are billed in. Subscriptions billed in a
          different currency from the one you would be billed in there, and open bills, have to be settled first.
          Money in your wallet stays in the currency it was paid in.
        </p>
        {error && <p role="alert" className="av-error av-error--md">{error}</p>}
        <Btn className="av-self-start" variant="secondary" onClick={() => setConfirming(true)} disabled={unchanged || saving}>
          {saving ? 'Moving…' : 'Change market'}
        </Btn>
      </div>
      <ConfirmDialog
        open={confirming}
        onClose={() => setConfirming(false)}
        onConfirm={() => { void move() }}
        title={`Move to ${target?.name ?? choice}?`}
        message={`From now on you shop in ${target?.name ?? choice}, at its prices and ${target?.tax_label ?? 'tax'}`
          + `${target ? ` (${target.tax_rate}%)` : ''}. Orders already placed keep the market they were placed in.`}
        confirmLabel="Change market"
        cancelLabel="Stay where I am"
      />
    </BentoCard>
  )
}
