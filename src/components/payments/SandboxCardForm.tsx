/**
 * The sandbox's stand-in for a provider's payment page (spec 38, SEC-13).
 *
 * Shown only when the project is in sandbox mode, inside the banner that says
 * it is not a real card form. What is typed here stays in this component: it
 * is checked the way a provider would check it (a card number's digits, an
 * expiry, the one-time code) and then thrown away. Nothing typed is sent
 * anywhere. "Pay" asks the sandbox (`payment_sandbox_simulate`) for the
 * outcome, and the page then waits for the server's answer like any payment.
 */
import { useState } from 'react'
import { ArrowLeft, Smartphone } from 'lucide-react'
import { Btn, FormField, TextInput, Select } from '../operator/shared'
import { fieldsFor, validateFields, confirmFor, validateConfirm, isFinanced, tenureOf } from '../../lib/gateway'
import type { PaymentMethod, PaymentAttempt } from '../../lib/gateway'

export const SANDBOX_BANNER = 'Sandbox: this is not a real card form. Do not type a real card number.'

export function SandboxCardForm({ attempt, method, savedLabel, money, busy, onPay, onCancel }: {
  attempt: PaymentAttempt
  method: PaymentMethod
  savedLabel: string | null
  money: (n: number) => string
  busy: boolean
  /* The outcome to ask the sandbox for, and the plan chosen on a financed
     method (a number of months, not card data). */
  onPay: (outcome: 'succeeded' | 'failed', reason: string | undefined, tenure: number | null) => void
  onCancel: () => void
}) {
  const [values, setValues] = useState<Record<string, string>>(savedLabel ? { __saved: savedLabel } : {})
  const [answer, setAnswer] = useState<Record<string, string>>({})
  const [step, setStep] = useState<'details' | 'confirm'>('details')

  const fields = fieldsFor(method, savedLabel)
  const detailsCheck = validateFields(method, values)
  const confirm = confirmFor({ method, values, reference: attempt.reference, amount: attempt.amount, savedLabel, money })
  const confirmCheck = validateConfirm(confirm, answer, attempt.reference)
  const touched = Object.keys(values).filter(k => k !== '__saved').length > 0
  const tenure = isFinanced(method) ? tenureOf(values.tenure) : null

  if (step === 'details') {
    return (
      <>
        <div className="c-text-xs c-text-subtle">{method.label} · {method.asks_for}</div>
        {fields.map(f => (
          <FormField key={f.key} label={f.label} required hint={f.hint}>
            {f.kind === 'select' ? (
              <Select value={values[f.key] ?? ''} onChange={e => setValues({ ...values, [f.key]: e.target.value })}>
                <option value="">Choose…</option>
                {(f.options ?? []).map(o => <option key={o} value={o}>{o}</option>)}
              </Select>
            ) : (
              /* No name and no autocomplete: a browser must not offer to fill
                 a real card into a form that is not one. */
              <TextInput type={f.kind === 'password' ? 'password' : 'text'} autoComplete="off"
                         data-sandbox-field={f.key}
                         value={values[f.key] ?? ''}
                         onChange={e => setValues({ ...values, [f.key]: e.target.value })} />
            )}
          </FormField>
        ))}
        {!detailsCheck.ok && touched && <div className="c-text-xs c-text-danger">{detailsCheck.reason}</div>}
        <Btn disabled={!detailsCheck.ok || busy} onClick={() => setStep('confirm')}>Continue</Btn>
        <div className="c-flex c-gap-2">
          <Btn variant="secondary" size="sm" disabled={busy} style={{ flex: 1 }} onClick={onCancel}>
            Cancel and go back
          </Btn>
        </div>
      </>
    )
  }

  return (
    <>
      <div>
        <div className="c-text-base c-w-700 c-mb-1">{confirm.title}</div>
        <div className="pgw-note">{confirm.blurb}</div>
      </div>
      <div className="pgw-facts">
        {confirm.facts.map((f, i) => (
          <div key={f.label} className="pgw-fact" style={{ borderTop: i === 0 ? 'none' : '1px solid var(--border-light)' }}>
            <span className="c-text-muted">{f.label}</span>
            <span className="c-w-600 c-right">{f.value}</span>
          </div>
        ))}
      </div>
      {confirm.shown && (
        <div className="pgw-otp">
          <Smartphone size={15} style={{ color: 'var(--warning)', flexShrink: 0 }} />
          <div className="c-text-xs c-text-subtle">
            Nothing is really sent, so here it is: <strong className="pgw-code">{confirm.shown}</strong>
          </div>
        </div>
      )}
      {confirm.fields.map(f => (
        <FormField key={f.key} label={f.label} required hint={f.hint}>
          <TextInput type={f.kind === 'password' ? 'password' : 'text'} autoComplete="off"
                     data-sandbox-field={f.key}
                     value={answer[f.key] ?? ''}
                     onChange={e => setAnswer({ ...answer, [f.key]: e.target.value })} />
        </FormField>
      ))}
      {!confirmCheck.ok && Object.keys(answer).length > 0 && <div className="c-text-xs c-text-danger">{confirmCheck.reason}</div>}
      <Btn disabled={!confirmCheck.ok || busy} onClick={() => onPay('succeeded', undefined, tenure)}>
        {busy ? 'Waiting for the provider…' : confirm.action}
      </Btn>
      <div className="c-flex c-gap-2">
        <Btn variant="secondary" size="sm" disabled={busy} style={{ flex: 1 }}
             onClick={() => { setStep('details'); setAnswer({}) }}>
          <ArrowLeft size={13} /> Back
        </Btn>
        {/* The refusal path, reachable. */}
        <Btn variant="secondary" size="sm" disabled={busy} style={{ flex: 1 }}
             onClick={() => onPay('failed', undefined, null)}>
          Decline it
        </Btn>
      </div>
    </>
  )
}
