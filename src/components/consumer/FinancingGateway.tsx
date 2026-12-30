/**
 * The device-plan step (spec 36): consent, apply, wait, and the financier's
 * answer. Takes the place of the payment page for a `financing` method.
 *
 * The financier is the lender. This page says so, names exactly what will be
 * sent, and asks for consent before anything goes. The decision is theirs:
 * approved (the binding offer, accepted here), referred (the order is held),
 * declined (in adverse-action words) or expired.
 */
import { useCallback, useEffect, useRef, useState } from 'react'
import { ShieldCheck } from 'lucide-react'
import { Btn, toast } from '../operator/shared'
import { StatusBadge } from '../ui/StatusBadge'
import { Callout } from '../OnboardingJourney'
import {
  financingQuote, declineText, referralText, pollDelay, applicationStatus, financierLink,
} from '../../lib/financing'
import type { RateCardRow } from '../../lib/financing'
import { apply, acceptOffer, loadApplication, loadProvider } from '../../lib/financingRepo'
import type { FinancingApplication, Provider } from '../../lib/financingRepo'
import { settle } from '../../lib/gatewayRepo'
import type { PaymentAttempt } from '../../lib/gateway'

const SENT = ['Your name', 'Your email', 'Your mobile number', 'Your delivery city', 'The order’s lines and amount']

const hhmm = (iso: string | null) => {
  if (!iso) return ''
  const d = new Date(iso)
  return Number.isNaN(d.getTime()) ? iso : d.toLocaleString(undefined, { dateStyle: 'medium', timeStyle: 'short' })
}

export function FinancingGateway({ attempt, term, money, onSettled }: {
  attempt: PaymentAttempt
  term: RateCardRow
  money: (n: number) => string
  onSettled: (settled: PaymentAttempt) => Promise<void>
}) {
  const provider = term.provider
  const [consent, setConsent] = useState(false)
  const [busy, setBusy] = useState(false)
  const [app, setApp] = useState<FinancingApplication | null>(null)
  const started = useRef<number>(0)
  const quote = financingQuote(attempt.amount, term)
  /* The provider's own row, so the browser derives its hosts from manage_url
     and complaints_url as the Edge Functions do (spec 38 part 9, M2). Until it
     loads, the rate card's complaints_url stands in. */
  const [providerRow, setProviderRow] = useState<Provider | null>(null)
  useEffect(() => {
    let live = true
    void loadProvider(term.provider_id).then(p => { if (live) setProviderRow(p) }).catch(() => {})
    return () => { live = false }
  }, [term.provider_id])
  const redirect = financierLink(app?.redirect_url, providerRow ?? term)

  const refresh = useCallback(async (id: string) => {
    const a = await loadApplication(id)
    if (a) setApp(a)
    return a
  }, [])

  /* Ask again every 5 seconds, then every minute, while the financier decides. */
  useEffect(() => {
    if (!app || !['submitted', 'pending', 'referred'].includes(app.state)) return
    const t = window.setTimeout(() => { void refresh(app.id) }, pollDelay(Date.now() - started.current))
    return () => window.clearTimeout(t)
  }, [app, refresh])

  const begin = async () => {
    setBusy(true)
    const r = await apply(attempt.id, term.id, consent)
    if (!r.ok) { setBusy(false); toast(r.reason, 'error'); return }
    started.current = Date.now()
    await refresh(r.application)
    setBusy(false)
  }

  const accept = async () => {
    if (!app) return
    setBusy(true)
    const r = await acceptOffer(app.id)
    if (!r.ok) { setBusy(false); toast(r.reason, 'error'); return }
    const a = await refresh(app.id)
    setBusy(false)
    if (a?.state === 'accepted') {
      const offer = (a.offer ?? {}) as { monthly?: number; term?: number }
      await onSettled({
        ...attempt, state: 'succeeded', decided_at: new Date().toISOString(),
        tenure_months: Number(offer.term ?? a.term_months), instalment: Number(offer.monthly ?? quote?.monthly ?? 0),
        financier: provider,
      })
    }
  }

  const leave = async (state: 'failed' | 'expired' | 'cancelled', reason: string | null) => {
    setBusy(true)
    if (!app || app.state === 'submitted' || app.state === 'pending' || app.state === 'referred' || app.state === 'approved') {
      await settle({ attemptId: attempt.id, outcome: 'cancelled' })
    }
    setBusy(false)
    await onSettled({ ...attempt, state, failure_reason: reason, decided_at: new Date().toISOString() })
  }

  const status = app ? applicationStatus(app.state) : null
  const offer = (app?.offer ?? null) as null | { monthly?: number; apr?: number; total_payable?: number; term?: number; cost_of_credit?: number; upfront_fee?: number }
  const differs = (k: 'monthly' | 'apr' | 'total_payable') => offer && quote && offer[k] != null && Number(offer[k]) !== quote[k]

  return (
    <div className="pgw-page">
      <div className="pgw-card">
        <div className="pgw-head">
          <div className="c-row">
            <ShieldCheck size={16} />
            <strong className="c-text-sm">{provider}</strong>
          </div>
          <div className="pgw-sub">Device plan · {attempt.reference}</div>
        </div>

        <div className="pgw-body">
          {term.sandbox && <StatusBadge tone="warning">Sandbox: simulated financier</StatusBadge>}
          <div className="pgw-amount">
            <div>
              <div className="pgw-eyebrow">Financing</div>
              <div className="c-text-sm c-w-700">{term.term_months} months with {provider}</div>
            </div>
            <div className="c-text-2xl c-w-800">{money(attempt.amount)}</div>
          </div>

          {!app && (
            <>
              <Callout tone="info" title={`The lender is ${provider}, not Aventa.`}>
                {provider} decides whether to approve you, signs the credit agreement with you, owns the loan and collects the instalments.
              </Callout>
              {quote && (
                <div className="pgw-facts">
                  <div className="pgw-fact"><span className="c-text-muted">Monthly</span><span className="c-w-600">{money(quote.monthly)}</span></div>
                  <div className="pgw-fact"><span className="c-text-muted">APR (nominal)</span><span className="c-w-600">{quote.apr.toFixed(1)}%</span></div>
                  <div className="pgw-fact"><span className="c-text-muted">Total payable</span><span className="c-w-600">{money(quote.total_payable)}</span></div>
                  <div className="pgw-fact"><span className="c-text-muted">Term</span><span className="c-w-600">{term.term_months} months</span></div>
                </div>
              )}
              <div>
                <div className="c-text-sm c-w-700 c-mb-1">What is sent to {provider}</div>
                <ul className="c-text-sm">
                  {SENT.map(s => <li key={s}>{s}</li>)}
                </ul>
                <div className="pgw-note">Identity documents, date of birth and income are given on {provider}&rsquo;s own page and never reach Aventa.</div>
              </div>
              <label className="c-row c-text-sm">
                <input type="checkbox" checked={consent} onChange={e => setConsent(e.target.checked)} />
                I agree that Aventa sends these details to {provider} for this application.
              </label>
              <Btn disabled={!consent || busy} loading={busy} onClick={() => void begin()}>Continue to {provider}</Btn>
              <Btn variant="secondary" size="sm" disabled={busy} onClick={() => void leave('cancelled', null)}>Cancel and go back</Btn>
            </>
          )}

          {app && status && <div><StatusBadge tone={status.tone}>{status.label}</StatusBadge></div>}

          {app && (app.state === 'submitted' || app.state === 'pending') && (
            <Callout tone="info" title={`Waiting for ${provider}'s decision`}>This usually takes a moment. Keep this page open.</Callout>
          )}

          {app?.state === 'referred' && (
            <>
              <Callout tone="warning" title="Referred">{referralText(provider, hhmm(app.hold_until))}</Callout>
              <div className="pgw-note">You can leave this page: their decision arrives in your notifications and in My account, Plans.</div>
              <Btn variant="secondary" size="sm" disabled={busy} onClick={() => void leave('cancelled', null)}>Cancel the application and pay another way</Btn>
            </>
          )}

          {/* Only a link on the financier's own host (spec 38 part 9). */}
          {app && !term.sandbox && redirect && ['submitted', 'pending'].includes(app.state) && (
            <a className="c-btn c-btn--primary" href={redirect} target="_blank" rel="noopener noreferrer">Open {provider}&rsquo;s application page</a>
          )}

          {app?.state === 'approved' && offer && (
            <>
              <Callout tone="success" title={`${provider} approved your plan`}>
                These are the binding figures. Anything different from what checkout showed is marked.
              </Callout>
              <div className="pgw-facts">
                <div className="pgw-fact"><span className="c-text-muted">Monthly{differs('monthly') ? ' (changed)' : ''}</span><span className="c-w-600">{money(Number(offer.monthly))}</span></div>
                <div className="pgw-fact"><span className="c-text-muted">APR (nominal){differs('apr') ? ' (changed)' : ''}</span><span className="c-w-600">{Number(offer.apr).toFixed(1)}%</span></div>
                <div className="pgw-fact"><span className="c-text-muted">Total payable{differs('total_payable') ? ' (changed)' : ''}</span><span className="c-w-600">{money(Number(offer.total_payable))}</span></div>
                <div className="pgw-fact"><span className="c-text-muted">Term</span><span className="c-w-600">{Number(offer.term ?? app.term_months)} months</span></div>
                {app.offer_expires_at && <div className="pgw-fact"><span className="c-text-muted">Offer valid until</span><span className="c-w-600">{hhmm(app.offer_expires_at)}</span></div>}
              </div>
              <Btn disabled={busy} loading={busy} onClick={() => void accept()}>Accept {provider}&rsquo;s offer</Btn>
              <Btn variant="secondary" size="sm" disabled={busy} onClick={() => void leave('cancelled', null)}>Pay another way</Btn>
            </>
          )}

          {app?.state === 'declined' && (
            <>
              <Callout tone="danger" title="Not approved">{declineText(provider, term.complaints_url, app.decision_category)}</Callout>
              <Btn variant="secondary" onClick={() => void leave('failed', declineText(provider, term.complaints_url, app.decision_category))}>Pay another way</Btn>
            </>
          )}

          {app && ['expired', 'cancelled', 'error'].includes(app.state) && (
            <>
              <Callout tone="warning" title={app.state === 'expired' ? 'The application expired' : 'The application closed'}>
                {app.closed_reason ?? 'Nothing was charged.'} You can pay another way.
              </Callout>
              <Btn variant="secondary" onClick={() => void leave(app.state === 'expired' ? 'expired' : 'cancelled', app.closed_reason)}>Back to checkout</Btn>
            </>
          )}

          <div className="pgw-foot">
            {term.sandbox
              ? 'This is a demonstration. The sandbox financier gives no credit and makes no credit check: it approves any amount except one ending in .13 (declined) or .77 (referred).'
              : `${provider}'s own page asks for anything else it needs. Aventa makes no credit decision.`}
          </div>
        </div>
      </div>
    </div>
  )
}
