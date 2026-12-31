import { useState, useEffect } from 'react'
import { RefreshCw, Pause, Play, X } from 'lucide-react'
import { supabase } from '../lib/supabase'
import type { Subscription } from '../types'
import { statusLine, monthlyTotal, billingCurrency, actionsFor, isActive } from '../lib/subscriptions'
import { useMarket } from '../lib/MarketContext'
import { StatusBadge } from './ui'
import { Spinner } from './ui/Spinner'
import { AccountPage } from './account/AccountPage'
import { statusTone } from '../lib/consoleTone'
import { cancelMySubscription, resumeMySubscription } from '../lib/ownFieldsRepo'

export function SubscriptionsView() {
  const [subs, setSubs] = useState<Subscription[]>([])
  const [loading, setLoading] = useState(true)
  /* Formatted in the currency the rows carry, not in the one the visitor has
     chosen in the market picker: this is what the account is billed, and it
     does not change because somebody is browsing in dollars. */
  const { fmtIn } = useMarket()

  useEffect(() => {
    supabase.from('subscriptions').select('*').order('started_at', { ascending: false }).then(({ data }) => {
      if (data) setSubs(data as Subscription[])
      setLoading(false)
    })
  }, [])

  const [error, setError] = useState('')

  /* Every change asks the server, then mirrors what the server answered
     rather than refetching: the row is small and the screen should not
     flicker. Since spec 38 part 4 the only column a shopper writes is
     auto_renew; status and dates move through the subscription functions,
     which work them out. */
  const mirror = (id: string, change: Partial<Subscription>) =>
    setSubs(prev => prev.map(s => s.id === id ? { ...s, ...change } : s))

  const toggleAutoRenew = async (s: Subscription) => {
    setError('')
    const { error: e } = await supabase.from('subscriptions').update({ auto_renew: !s.auto_renew }).eq('id', s.id)
    if (e) { setError(`Auto-renew could not be changed: ${e.message}`); return }
    mirror(s.id, { auto_renew: !s.auto_renew })
  }

  /* Cancelling keeps the access already paid for rather than cutting it off
     today: the server ends it on the renewal date that will now not happen. */
  const cancel = async (s: Subscription) => {
    setError('')
    const r = await cancelMySubscription(s.id)
    if (!r.ok) { setError(r.reason); return }
    mirror(s.id, r.value as Partial<Subscription>)
  }

  const resume = async (s: Subscription) => {
    setError('')
    const r = await resumeMySubscription(s.id)
    if (!r.ok) { setError(r.reason); return }
    mirror(s.id, r.value as Partial<Subscription>)
  }

  if (loading) {
    return (
      <AccountPage title="My Subscriptions">
        <div className="av-loading-block"><Spinner size={24} /></div>
      </AccountPage>
    )
  }

  if (subs.length === 0) {
    return (
      <AccountPage title="My Subscriptions">
        <div className="acct-empty">
          <RefreshCw size={48} aria-hidden="true" className="acct-empty__icon" />
          <h2 className="acct-empty__title">No subscriptions</h2>
          <p className="acct-empty__text">Your active recurring services will appear here.</p>
        </div>
      </AccountPage>
    )
  }

  const activeCount = subs.filter(isActive).length
  const total = monthlyTotal(subs)
  /* Null when the rows disagree, which the guard now prevents — but a total
     labelled with a currency picked from the first row would be a lie in
     exactly the case that matters. */
  const currency = billingCurrency(subs)

  return (
    <AccountPage
      title="My Subscriptions"
      subtitle="Manage your recurring services — pause, resume, or cancel anytime."
    >
      {/* What the consumer is actually committed to. Counts only what is billing:
          a paused or cancelled row is not part of the monthly figure. */}
      <div className="sub-summary">
        <span>{activeCount} active of {subs.length}</span>
        <span>
          Billing <strong className="sub-summary__total">
            {currency ? fmtIn(total, currency) : total.toFixed(2)}
          </strong>/mo
        </span>
      </div>

      {error && <p role="alert" className="av-error av-error--md">{error}</p>}

      <div className="sub-list">
        {subs.map((sub) => {
          const can = actionsFor(sub)
          const showActions = can.canToggleRenew || can.canCancel || can.canResume
          return (
            <article key={sub.id} className="sub-card">
              <div className="sub-card__info">
                <h2 className="sub-card__name">{sub.product_name}</h2>
                {sub.seller && <div className="sub-card__meta">{sub.seller}</div>}
                <div className="sub-card__meta">{statusLine(sub)}</div>
              </div>
              <div className="sub-card__price">
                <div className="sub-card__amount">
                  {fmtIn(sub.price, sub.currency)}
                  <span className="sub-card__cycle">
                    /{(sub.cycle ?? 'Monthly').toLowerCase() === 'monthly' ? 'mo' : sub.cycle}
                  </span>
                </div>
                <StatusBadge tone={statusTone(sub.status.toLowerCase())}>{sub.status}</StatusBadge>
              </div>

              {showActions && (
                <div className="sub-card__actions">
                  {can.canToggleRenew && (
                    <button type="button" onClick={() => toggleAutoRenew(sub)} className="acct-btn">
                      {sub.auto_renew ? <><Pause size={16} aria-hidden="true" /> Pause auto-renew</> : <><Play size={16} aria-hidden="true" /> Resume auto-renew</>}
                    </button>
                  )}
                  {can.canResume && (
                    <button type="button" onClick={() => resume(sub)} className="acct-btn">
                      <Play size={16} aria-hidden="true" /> Resume now
                    </button>
                  )}
                  {can.canCancel && (
                    <button type="button" onClick={() => cancel(sub)} className="acct-btn acct-btn--danger">
                      <X size={16} aria-hidden="true" /> Cancel
                    </button>
                  )}
                </div>
              )}
            </article>
          )
        })}
      </div>
    </AccountPage>
  )
}
