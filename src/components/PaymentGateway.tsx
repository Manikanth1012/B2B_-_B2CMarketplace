/**
 * The payment provider's own page.
 *
 * One component for every rail and both things you can pay for — a wallet
 * top-up and a basket — because they are the same trip. What differs is what
 * the provider asks for, and that comes from `gateway.ts` rather than from
 * branches in here.
 *
 * Two steps, deliberately. Every one of these rails has a second act and it is
 * the act that decides whether the payment happens: the bank's one-time code,
 * the wallet's PIN, the approval that arrives in a UPI app, the code texted to
 * the number the bill belongs to. A page that takes a card number and
 * immediately says "paid" is not a payment page, it is a form.
 *
 * It does not look like the marketplace on purpose. A payment page that looks
 * exactly like the site you came from is the thing customers are told to be
 * suspicious of, and a demo that blurs the handoff teaches the wrong shape.
 */
import { useState } from 'react'
import { ShieldCheck, ArrowLeft, Smartphone } from 'lucide-react'
import { Btn, FormField, TextInput, Select, toast } from './operator/shared'
import {
  fieldsFor, validateFields, instrumentLabel, confirmFor, validateConfirm,
  isFinanced, tenureOf, longestTenure, instalmentOf, settledAs,
} from '../lib/gateway'
import type { PaymentMethod, PaymentAttempt } from '../lib/gateway'
import { settle } from '../lib/gatewayRepo'

export function PaymentGateway({ attempt, method, savedLabel, merchant, money, onSettled }: {
  attempt: PaymentAttempt
  method: PaymentMethod
  /* A card already on the account, so the provider asks for the CVV alone. */
  savedLabel: string | null
  merchant: string
  money: (n: number) => string
  onSettled: (settled: PaymentAttempt) => Promise<void>
}) {
  /* What the customer typed on each screen. Kept apart so going back to the
     first does not lose the second, and so the code the provider checks is
     never mixed up with the card number it was issued against. */
  const [values, setValues] = useState<Record<string, string>>(
    savedLabel ? { __saved: savedLabel } : {})
  const [answer, setAnswer] = useState<Record<string, string>>({})
  const [step, setStep] = useState<'details' | 'confirm'>('details')
  const [busy, setBusy] = useState(false)

  const fields = fieldsFor(method, savedLabel)
  const detailsCheck = validateFields(method, values)
  const confirm = confirmFor({
    method, values, reference: attempt.reference, amount: attempt.amount, savedLabel, money,
  })
  const confirmCheck = validateConfirm(confirm, answer, attempt.reference)

  const finish = async (outcome: 'succeeded' | 'failed' | 'cancelled', reason?: string) => {
    setBusy(true)
    try {
      const instrument = outcome === 'cancelled'
        ? undefined
        : instrumentLabel(method, values, savedLabel)
      /* The plan the financier approved travels back with the answer. Only on
         a success — a declined application has no plan, and sending one would
         record an agreement nobody entered into. */
      const months = isFinanced(method) && outcome === 'succeeded'
        ? tenureOf(values.tenure) ?? longestTenure(method)
        : null
      const each = months ? instalmentOf(attempt.amount, months) : null
      const res = await settle({
        attemptId: attempt.id, outcome, instrument,
        gatewayRef: `${(attempt.provider ?? 'PSP').replace(/\W/g, '').slice(0, 4).toUpperCase()}-${attempt.id.slice(-6)}`,
        reason,
        tenure: months, instalment: each,
        financier: months ? (attempt.provider ?? null) : null,
      })
      if (!res.ok) { toast(res.reason, 'error'); return }
      /* What the database made of it, not what this page asked for: a success
         from the provider can be refused when it settles (a bundle not bought
         whole), and then nothing was charged and the shopper must be told. */
      const { state, failure_reason } = settledAs(outcome, res, reason)
      const kept = state === 'succeeded'
      await onSettled({
        ...attempt,
        state,
        instrument: instrument ?? attempt.instrument,
        failure_reason,
        decided_at: new Date().toISOString(),
        tenure_months: kept ? months : null,
        instalment: kept ? each : null,
        financier: kept && months ? (attempt.provider ?? null) : null,
      })
    } finally { setBusy(false) }
  }

  const touched = Object.keys(values).filter(k => k !== '__saved').length > 0

  return (
    <div className="sx-PaymentGateway-1">
      <div className="sx-PaymentGateway-2">
        <div className="sx-PaymentGateway-3">
          <div className="sx-PaymentGateway-4">
            <ShieldCheck size={16} />
            <strong className="sx-PaymentGateway-5">{attempt.provider}</strong>
          </div>
          <div className="sx-PaymentGateway-6">
            Secure payment page · {attempt.reference}
          </div>
        </div>

        <div className="sx-PaymentGateway-7">
          <div className="sx-PaymentGateway-8">
            <div>
              <div className="sx-PaymentGateway-9">
                Paying
              </div>
              <div className="sx-PaymentGateway-10">{merchant}</div>
              {attempt.order_ref && (
                <div className="sx-PaymentGateway-11">Order {attempt.order_ref}</div>
              )}
            </div>
            <div className="sx-PaymentGateway-12">{money(attempt.amount)}</div>
          </div>

          {step === 'details' ? (
            <>
              <div className="sx-PaymentGateway-13">
                {method.label} · {method.asks_for}
              </div>

              {fields.map(f => (
                <FormField key={f.key} label={f.label} required hint={f.hint}>
                  {f.kind === 'select' ? (
                    <Select value={values[f.key] ?? ''} onChange={e => setValues({ ...values, [f.key]: e.target.value })}>
                      <option value="">Choose…</option>
                      {(f.options ?? []).map(o => <option key={o} value={o}>{o}</option>)}
                    </Select>
                  ) : (
                    <TextInput type={f.kind === 'password' ? 'password' : 'text'}
                               value={values[f.key] ?? ''}
                               onChange={e => setValues({ ...values, [f.key]: e.target.value })} />
                  )}
                </FormField>
              ))}

              {!detailsCheck.ok && touched && (
                <div className="sx-PaymentGateway-14">{detailsCheck.reason}</div>
              )}

              <Btn disabled={!detailsCheck.ok || busy} onClick={() => setStep('confirm')}>Continue</Btn>

              <div className="sx-PaymentGateway-15">
                <Btn variant="secondary" size="sm" disabled={busy} style={{ flex: 1 }}
                     onClick={() => void finish('cancelled')}>
                  Cancel and go back
                </Btn>
              </div>
            </>
          ) : (
            <>
              <div>
                <div className="sx-PaymentGateway-16">{confirm.title}</div>
                <div className="sx-PaymentGateway-17">
                  {confirm.blurb}
                </div>
              </div>

              {/* What the provider knows about this payment and would show back:
                  the card it is against, the balance it leaves, the bill it
                  lands on. This is the part a customer reads before deciding. */}
              <div className="sx-PaymentGateway-18">
                {confirm.facts.map((f, i) => (
                  <div key={f.label} className="sx-PaymentGateway-19" style={{ borderTop: i === 0 ? 'none' : '1px solid var(--border-light)' }}>
                    <span className="sx-PaymentGateway-20">{f.label}</span>
                    <span className="sx-PaymentGateway-21">{f.value}</span>
                  </div>
                ))}
              </div>

              {/* There is no SMS and no bank, so the code is shown. This is the
                  one place the flow admits mid-way that it is a stand-in, and
                  it beats a code field nobody can fill. */}
              {confirm.shown && (
                <div className="sx-PaymentGateway-22">
                  <Smartphone size={15} style={{ color: 'var(--warning)', flexShrink: 0 }} />
                  <div className="sx-PaymentGateway-13">
                    Nothing is really sent, so here it is:{' '}
                    <strong className="sx-PaymentGateway-23">
                      {confirm.shown}
                    </strong>
                  </div>
                </div>
              )}

              {confirm.fields.map(f => (
                <FormField key={f.key} label={f.label} required hint={f.hint}>
                  <TextInput type={f.kind === 'password' ? 'password' : 'text'}
                             value={answer[f.key] ?? ''}
                             onChange={e => setAnswer({ ...answer, [f.key]: e.target.value })} />
                </FormField>
              ))}

              {!confirmCheck.ok && Object.keys(answer).length > 0 && (
                <div className="sx-PaymentGateway-14">{confirmCheck.reason}</div>
              )}

              <Btn disabled={!confirmCheck.ok || busy} onClick={() => void finish('succeeded')}>
                {busy ? 'Talking to your bank…' : confirm.action}
              </Btn>

              <div className="sx-PaymentGateway-15">
                <Btn variant="secondary" size="sm" disabled={busy} style={{ flex: 1 }}
                     onClick={() => { setStep('details'); setAnswer({}) }}>
                  <ArrowLeft size={13} /> Back
                </Btn>
                {/* The refusal path, reachable. A payment screen that can only
                    succeed is a payment screen nobody has ever seen fail. */}
                <Btn variant="secondary" size="sm" disabled={busy} style={{ flex: 1 }}
                     onClick={() => void finish('failed', declineFor(method.kind))}>
                  Decline it
                </Btn>
              </div>
            </>
          )}

          <div className="sx-PaymentGateway-24">
            This stands in for {attempt.provider}’s hosted page so the handoff can be walked end to end.
            Nothing typed here leaves your browser, and nothing is charged. {attempt.order_ref
              ? 'The order is placed only when a payment succeeds, which is the whole point of the trip.'
              : 'The wallet is credited only when a payment succeeds, which is the whole point of the trip.'}
          </div>
        </div>
      </div>
    </div>
  )
}

/* What each rail says when it refuses. A generic "declined" tells the customer
   nothing about who to ring, and who to ring is different for every one of
   these. */
function declineFor(kind: PaymentMethod['kind']): string {
  switch (kind) {
    case 'card':
      return 'Your bank declined the payment. They did not say why — your bank can tell you.'
    case 'netbanking':
      return 'Your bank refused the transfer. There may not be enough in the account, or the daily limit is reached.'
    case 'upi':
      return 'The collect request was declined in your UPI app, or it expired before it was approved.'
    case 'mobile_money':
      return 'M-Pesa refused the payment. The PIN prompt may have timed out, or the balance is short.'
    case 'mobile_wallet':
      return 'The wallet refused the payment. The balance may be short of the amount.'
    case 'carrier_billing':
      return 'Aventa billing refused the charge. The account may be past due, or this month’s billing limit is reached.'
    case 'bank_transfer':
      return 'The transfer was not authorised.'
    /* A credit decline is not a payment decline, and telling somebody their
       card failed when they were turned down for a loan sends them to the
       wrong phone number — and to try the same card again. */
    case 'emi':
      return 'Your bank did not offer an instalment plan on this card. It may not be a credit card, or the available limit is short of the purchase. The card may still work as an ordinary payment.'
    case 'bnpl':
      return 'The provider did not approve this plan. That decision is theirs and they can tell you why; it says nothing about your card or your Aventa account.'
  }
}
