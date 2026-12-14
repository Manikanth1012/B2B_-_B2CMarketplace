/* Becoming a shopper.
 *
 * The retail page offered "Start shopping", which goes to the catalogue — and
 * the moment somebody tried to put something in a basket they met a sign-in
 * screen with four demo accounts on it and no way to make a fifth.
 *
 * Unlike the seller application this makes a real account on the first screen,
 * because everything a shopper does is owner-scoped and there is nothing to
 * hang a basket on until an auth user exists. So it is one form, and the thing
 * it has to get right is the moment somebody commits a password.
 *
 * Where they register is asked for and explained rather than inferred. It
 * decides the currency they are quoted in and the tax they pay, it does not
 * change afterwards with the storefront picker, and a shopper who finds that
 * out at checkout has been misled by omission.
 */
import { useState, useEffect } from 'react'
import { ArrowLeft, Check, Eye, EyeOff, UserPlus } from 'lucide-react'
import { Btn, FormField, TextInput, Select, toast } from '../operator/shared'
import { Callout } from '../OnboardingJourney'
import { validateSignUp, passwordStrength, marketNote, MIN_PASSWORD, BLANK_SIGNUP } from '../../lib/register'
import type { SignUpDraft, Strength } from '../../lib/register'
import { registerShopper, emailTaken } from '../../lib/registerRepo'
import { loadMoneyBook } from '../../lib/moneyRepo'
import type { MoneyBook } from '../../lib/moneyRepo'
import type { Session } from '../../types/view'

const BAND: Record<Strength, { label: string; colour: string; fill: string }> = {
  weak: { label: 'Too weak', colour: 'var(--danger)', fill: '25%' },
  fair: { label: 'Fair', colour: 'var(--warning)', fill: '50%' },
  good: { label: 'Good', colour: 'var(--info)', fill: '75%' },
  strong: { label: 'Strong', colour: 'var(--success)', fill: '100%' },
}

export function RegisterShopper({ onLeave, onSignIn, onSso, onRegistered }: {
  onLeave: () => void
  onSignIn: () => void
  onSso: () => void
  onRegistered: (session: Session, customerId: string) => void
}) {
  const [draft, setDraft] = useState<SignUpDraft>(BLANK_SIGNUP)
  const [book, setBook] = useState<MoneyBook | null>(null)
  const [busy, setBusy] = useState(false)
  const [show, setShow] = useState(false)
  const [taken, setTaken] = useState(false)

  useEffect(() => { void loadMoneyBook().then(setBook) }, [])

  const markets = book?.markets ?? []
  const set = (over: Partial<SignUpDraft>) => setDraft({ ...draft, ...over })
  const strength = passwordStrength(draft.password, { name: draft.name, email: draft.email })
  const note = book ? marketNote(draft.market, book.markets, book.accepted) : null
  const check = validateSignUp(draft, markets)

  /* Asked once, when they leave the box, rather than on every keystroke — a
     lookup per character is a lookup that says "taken" while somebody is still
     typing the address that is not. */
  const checkEmail = async () => {
    if (!draft.email.includes('@')) { setTaken(false); return }
    setTaken(await emailTaken(draft.email))
  }

  const submit = async () => {
    if (!check.ok) { toast(check.reason, 'error'); return }
    setBusy(true)
    const res = await registerShopper(draft, markets)
    setBusy(false)
    if (!res.ok) { toast(res.reason, 'error'); return }
    toast(`Welcome. You are customer ${res.customer_id}.`)
    onRegistered(res.session, res.customer_id)
  }

  return (
    <div className="sx-RegisterShopper-1">
      <div className="container sx-RegisterShopper-2" >
        <button onClick={onLeave} className="sx-RegisterShopper-3">
          <ArrowLeft size={15} /> Back to retail
        </button>

        <h1 className="sx-RegisterShopper-4">
          Create your account
        </h1>
        <p className="sx-RegisterShopper-5">
          One account for plans, devices, entertainment and home — one basket, one bill and one
          support queue. It takes a minute and you can shop straight afterwards.
        </p>

        {/* Offered above the form rather than below it. Somebody who already
            has an Aventa account has answered all of this once and had it
            verified; finding that out after typing it again is finding out too
            late. The form stays for everybody else, which is most people. */}
        <div className="sx-RegisterShopper-6">
          <div>
            <div className="sx-RegisterShopper-7">
              Already an Aventa customer?
            </div>
            <div className="sx-RegisterShopper-8">
              Your details and verified identity come across. Nothing to fill in.
            </div>
          </div>
          <button onClick={onSso} className="btn btn-secondary">Continue with Aventa ID</button>
        </div>

        <div className="sx-RegisterShopper-9">
          <div className="sx-RegisterShopper-10" />
          or fill this in
          <div className="sx-RegisterShopper-10" />
        </div>

        <div className="sx-RegisterShopper-11">
          <div className="sx-RegisterShopper-12">
            <FormField label="Your name" required>
              <TextInput value={draft.name} onChange={e => set({ name: e.target.value })}
                         placeholder="As it should appear on your bill" />
            </FormField>
            <FormField label="Mobile number" required hint="What plans and top-ups are attached to">
              <TextInput value={draft.msisdn} onChange={e => set({ msisdn: e.target.value })}
                         placeholder="+91 98860 41127" />
            </FormField>
            <FormField label="Email" required hint="This is how you sign in">
              <TextInput type="email" value={draft.email}
                         onChange={e => { set({ email: e.target.value }); setTaken(false) }}
                         onBlur={() => void checkEmail()} />
            </FormField>
            <FormField label="City" required hint="Where deliveries go">
              <TextInput value={draft.city} onChange={e => set({ city: e.target.value })} />
            </FormField>
          </div>

          {taken && (
            <div className="sx-RegisterShopper-13">
              <Callout tone="warning" title="That address already has an account">
                <button onClick={onSignIn} className="sx-RegisterShopper-14">Sign in instead</button>, or use the password reset on that screen if you
                cannot get in.
              </Callout>
            </div>
          )}

          <FormField label="Password" required
                     hint={`At least ${MIN_PASSWORD} characters. Three ordinary words beat one clever one.`}>
            <div className="sx-RegisterShopper-15">
              <TextInput
                type={show ? 'text' : 'password'}
                value={draft.password}
                onChange={e => set({ password: e.target.value })}
                style={{ paddingRight: '40px' }}
              />
              <button
                type="button" onClick={() => setShow(v => !v)}
                aria-label={show ? 'Hide password' : 'Show password'}
                className="sx-RegisterShopper-16">
                {show ? <EyeOff size={15} /> : <Eye size={15} />}
              </button>
            </div>
          </FormField>

          {/* Only once there is something to judge. A meter that says "too weak"
              at the first keystroke is telling somebody off for typing. */}
          {draft.password.length > 0 && (
            <div className="sx-RegisterShopper-17">
              <div className="sx-RegisterShopper-18">
                <div className="sx-RegisterShopper-19" style={{ width: BAND[strength].fill, background: BAND[strength].colour }} />
              </div>
              <div className="sx-RegisterShopper-20" style={{ color: BAND[strength].colour }}>
                {BAND[strength].label}
              </div>
            </div>
          )}

          <FormField label="Where you are" required
                     hint="Decides what you are quoted in and the tax you pay. It does not change with the storefront picker.">
            <Select value={draft.market} onChange={e => set({ market: e.target.value })}>
              <option value="">Choose one</option>
              {markets.map(m => <option key={m.code} value={m.code}>{m.name}</option>)}
            </Select>
          </FormField>

          {note && (
            <div className="sx-RegisterShopper-21">
              <Callout tone="info" title="What that means">{note}</Callout>
            </div>
          )}

          <div className="sx-RegisterShopper-22">
            <Btn variant="primary" onClick={submit} disabled={busy}>
              <UserPlus size={14} /> {busy ? 'Creating your account…' : 'Create account and start shopping'}
            </Btn>
            {!check.ok && draft.name !== '' && (
              <span className="sx-RegisterShopper-23">
                {check.reason}
              </span>
            )}
          </div>
        </div>

        <div className="sx-RegisterShopper-24">
          <Callout tone="info" title="What you get straight away">
            <ul className="sx-RegisterShopper-25">
              <li>A basket that survives signing out, and one bill across everything you buy.</li>
              <li>Reward points from your first order — you start at Bronze and earn up from there.</li>
              <li>One support queue, whoever the seller is.</li>
            </ul>
          </Callout>
        </div>

        <p className="sx-RegisterShopper-26">
          Already have an account?{' '}
          <button onClick={onSignIn} className="sx-RegisterShopper-14">Sign in</button>.
        </p>
      </div>
    </div>
  )
}
