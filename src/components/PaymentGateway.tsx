/**
 * The payment provider's page.
 *
 * One component for every rail and both things you can pay for, a wallet
 * top-up and a basket, because they are the same trip.
 *
 * Spec 38 (SEC-01, SEC-13): this page never decides a payment.
 *   - Live mode: the card is typed into the provider's hosted fields (or the
 *     shopper is redirected to the provider's page), through `CardEntry`.
 *     Nothing card-shaped is ever an input of ours.
 *   - Sandbox mode: `SandboxCardForm`, under a banner that says it is not a
 *     real card form; it sends nothing that is typed, and asks the sandbox
 *     (`payment_sandbox_simulate`) for the outcome.
 * Either way the page then waits for the server's outcome of the attempt and
 * shows only that. The browser may cancel, and nothing else.
 *
 * It does not look like the marketplace on purpose. A payment page that looks
 * exactly like the site you came from is the thing customers are told to be
 * suspicious of, and a demo that blurs the handoff teaches the wrong shape.
 */
import { useEffect, useRef, useState } from 'react'
import { ShieldCheck } from 'lucide-react'
import { Btn, toast } from './operator/shared'
import { Callout } from './OnboardingJourney'
import { Spinner } from './ui/Spinner'
import { settledAs } from '../lib/gateway'
import type { PaymentMethod, PaymentAttempt } from '../lib/gateway'
import { settle } from '../lib/gatewayRepo'
import { loadPaymentMode, simulateSandbox, waitForOutcome as waitForServer } from '../lib/payments/paymentsRepo'
import type { PaymentMode } from '../lib/payments/paymentsRepo'
import { liveCardEntry } from '../lib/payments/cardEntry'
import type { CardEntry } from '../lib/payments/cardEntry'
import { SandboxCardForm, SANDBOX_BANNER } from './payments/SandboxCardForm'

export function PaymentGateway({ attempt, method, savedLabel, merchant, money, onSettled, mode: givenMode, waitForOutcome = waitForServer, entry: givenEntry }: {
  attempt: PaymentAttempt
  method: PaymentMethod
  /* A card already on the account, so the provider asks for the CVV alone. */
  savedLabel: string | null
  merchant: string
  money: (n: number) => string
  /* Called once, with the attempt as the server decided it. */
  onSettled: (settled: PaymentAttempt) => Promise<void>
  /* The payment mode; read from payment_settings when not given. */
  mode?: PaymentMode | null
  /* The server's outcome. Injected by tests. */
  waitForOutcome?: (id: string) => Promise<PaymentAttempt | null>
  /* The live card entry. Injected by tests. */
  entry?: CardEntry
}) {
  const [mode, setMode] = useState<PaymentMode | null | undefined>(givenMode)
  const [busy, setBusy] = useState(false)
  const [waiting, setWaiting] = useState(false)
  const [stillOpen, setStillOpen] = useState(false)
  const [hostedError, setHostedError] = useState<string | null>(null)
  const hosted = useRef<HTMLDivElement | null>(null)
  const entryRef = useRef<CardEntry | null>(null)

  useEffect(() => {
    if (givenMode !== undefined) return
    let live = true
    void loadPaymentMode().then(m => { if (live) setMode(m) })
    return () => { live = false }
  }, [givenMode])

  /* Live: the provider's hosted fields in their container. */
  useEffect(() => {
    if (mode !== 'live' || !hosted.current) return
    const e = givenEntry ?? liveCardEntry(null)
    entryRef.current = e
    e.mount(hosted.current, {
      attempt: { id: attempt.id, reference: attempt.reference, amount: attempt.amount, currency: attempt.currency },
      purpose: 'payment',
      onReady: () => setHostedError(null),
      onError: m => setHostedError(m),
    })
    return () => { e.unmount(); entryRef.current = null }
  }, [mode, givenEntry, attempt.id, attempt.reference, attempt.amount, attempt.currency])

  /* What the server says, and only that. */
  const awaitServer = async () => {
    setWaiting(true)
    setStillOpen(false)
    try {
      const decided = await waitForOutcome(attempt.id)
      if (!decided || decided.state === 'initiated') { setStillOpen(true); return }
      await onSettled({ ...attempt, ...decided })
    } finally { setWaiting(false) }
  }

  const paySandbox = async (outcome: 'succeeded' | 'failed', tenure: number | null) => {
    setBusy(true)
    try {
      const r = await simulateSandbox({ attemptId: attempt.id, outcome, tenure })
      if (!r.ok) { toast(r.reason, 'error'); return }
      await awaitServer()
    } finally { setBusy(false) }
  }

  const payLive = async () => {
    if (!entryRef.current) return
    setBusy(true)
    try {
      const r = await entryRef.current.confirm()
      if (r.status === 'cancelled') return
      await awaitServer()
    } finally { setBusy(false) }
  }

  const cancel = async () => {
    setBusy(true)
    try {
      const res = await settle({ attemptId: attempt.id, outcome: 'cancelled' })
      if (!res.ok) { toast(res.reason, 'error'); return }
      const { state, failure_reason } = settledAs('cancelled', res)
      await onSettled({ ...attempt, state, failure_reason, decided_at: new Date().toISOString() })
    } finally { setBusy(false) }
  }

  const answering = waiting || stillOpen

  return (
    <div className="pgw-page">
      <div className="pgw-card">
        <div className="pgw-head">
          <div className="c-row">
            <ShieldCheck size={16} />
            <strong className="c-text-sm">{attempt.provider}</strong>
          </div>
          <div className="pgw-sub">Secure payment page · {attempt.reference}</div>
        </div>

        <div className="pgw-body">
          <div className="pgw-amount">
            <div>
              <div className="pgw-eyebrow">Paying</div>
              <div className="c-text-sm c-w-700">{merchant}</div>
              {attempt.order_ref && <div className="c-text-xs c-text-muted">Order {attempt.order_ref}</div>}
            </div>
            <div className="c-text-2xl c-w-800">{money(attempt.amount)}</div>
          </div>

          {mode === undefined && (
            <div role="status" className="c-row c-text-xs c-text-subtle"><Spinner size={14} /> Checking how payments are taken…</div>
          )}

          {answering && (
            <div role="status" aria-live="polite">
              {stillOpen ? (
                <Callout tone="warning" title="No answer yet">
                  {attempt.provider ?? 'The provider'} has not answered yet. Do not pay again: quote {attempt.reference} if you contact support.
                  <div className="c-mt-2"><Btn size="sm" variant="secondary" onClick={() => void awaitServer()}>Check again</Btn></div>
                </Callout>
              ) : (
                <Callout tone="info" title="Waiting for the provider">
                  The payment is decided by {attempt.provider ?? 'the provider'}, not by this page. This takes a moment.
                </Callout>
              )}
            </div>
          )}

          {mode === 'sandbox' && !answering && (
            <>
              <Callout tone="warning" title="Sandbox">{SANDBOX_BANNER}</Callout>
              <SandboxCardForm attempt={attempt} method={method} savedLabel={savedLabel} money={money} busy={busy}
                onPay={(o, _r, t) => void paySandbox(o, t)} onCancel={() => void cancel()} />
            </>
          )}

          {(mode === 'live' || mode === null) && !answering && (
            <>
              {/* The provider's hosted fields go here: their document, not ours. */}
              <div ref={hosted} className="pgw-hosted" data-testid="hosted-fields"
                   aria-label={`${attempt.provider ?? 'Provider'} card entry`} />
              {mode === null && <Callout tone="danger">The payment settings could not be read, so no payment can be taken here.</Callout>}
              {hostedError && <Callout tone="warning">{hostedError}</Callout>}
              <Btn disabled={busy || !!hostedError || mode === null} onClick={() => void payLive()}>Pay {money(attempt.amount)}</Btn>
              <div className="c-flex c-gap-2">
                <Btn variant="secondary" size="sm" disabled={busy} style={{ flex: 1 }} onClick={() => void cancel()}>
                  Cancel and go back
                </Btn>
              </div>
            </>
          )}

          <div className="pgw-foot">
            {mode === 'sandbox'
              ? `This stands in for ${attempt.provider ?? 'the provider'}’s page so the handoff can be walked end to end. Nothing typed here leaves your browser, and nothing is charged.`
              : `Your card details go to ${attempt.provider ?? 'the provider'}, never to Aventa.`}
            {' '}{attempt.order_ref
              ? 'The order is placed only when the provider says the payment succeeded.'
              : 'The wallet is credited only when the provider says the payment succeeded.'}
          </div>
        </div>
      </div>
    </div>
  )
}
