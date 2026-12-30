import { useState } from 'react'
import { ArrowLeft, ShieldCheck, Check, Info } from 'lucide-react'
import { FormField, TextInput, Btn, toast } from '../operator/shared'
import { Callout } from '../OnboardingJourney'
import { beginSso, openFromSso, linkToSso, signInWithSso } from '../../lib/ssoRepo'
import { nextStep, carried, stillNeeded, canBind } from '../../lib/sso'
import type { Begun } from '../../lib/sso'
import { demoModule } from '../../demo/registry'
import { signIn } from '../../lib/authRepo'
import type { Session } from '../../types/view'

/* The second door.
 *
 * Somebody who already has an Aventa account has already given the telco their
 * name, number, address and identity documents, and the telco has already
 * verified them. This carries that across instead of asking again.
 *
 * Four things can happen, and the third is the one the screen is built around:
 * an account already exists on the asserted address, and the marketplace will
 * not bind to it until somebody signs into it. A matching email is not proof.
 */

type Stage =
  | { at: 'pick' }
  | { at: 'outcome'; begun: Begun; secret: string }
  | { at: 'password'; begun: Begun; secret: string }

export function ContinueWithAventaId({ onLeave, onRegisterInstead, onDone }: {
  onLeave: () => void
  onRegisterInstead: () => void
  onDone: (session: Session) => void
}) {
  const [stage, setStage] = useState<Stage>({ at: 'pick' })
  const [busy, setBusy] = useState(false)
  const [password, setPassword] = useState('')

  const choose = async (subject: string, secret: string) => {
    setBusy(true)
    const res = await beginSso(subject, secret)
    setBusy(false)
    if (!res.ok) { toast(res.reason, 'error'); return }
    setStage({ at: 'outcome', begun: res.begun, secret })
  }

  const proceed = async () => {
    if (stage.at !== 'outcome') return
    const { begun, secret } = stage

    if (begun.outcome === 'provision') {
      setBusy(true)
      const res = await openFromSso(begun.assertion, secret)
      setBusy(false)
      if (!res.ok) { toast(res.reason, 'error'); return }
      toast(`Welcome. You are customer ${res.customer_id}.`)
      onDone(res.session)
      return
    }

    if (begun.outcome === 'signin') {
      setBusy(true)
      const res = await signInWithSso(begun.assertion.subject, secret)
      setBusy(false)
      if (!res.ok) { toast(res.reason, 'error'); return }
      onDone(res.session)
      return
    }

    /* The confirmation. Nothing is bound until a password on that account has
       been typed, which is the entire point of this branch. */
    setStage({ at: 'password', begun, secret })
  }

  const confirmAndLink = async () => {
    if (stage.at !== 'password') return
    const { begun, secret } = stage
    const email = begun.assertion.email

    setBusy(true)
    /* Sign in first. Proving the password is what makes the binding safe, so
       the binding cannot come first and cannot be conditional on anything the
       client decides. `signIn` throws on a bad credential and says the same
       thing either half was wrong — naming which would tell a stranger whether
       the address is registered. */
    let session: Session
    try {
      session = await signIn(email, password)
    } catch (e) {
      setBusy(false)
      toast(e instanceof Error ? e.message : 'That password did not work.', 'error')
      return
    }

    /* Belt and braces against a session that is not the one just asked for —
       `sso_link` refuses this too, and refusing here means the message arrives
       before the round trip rather than as a Postgres error after it. */
    const allowed = canBind(email, begun.assertion)
    if (!allowed.ok) { setBusy(false); toast(allowed.reason, 'error'); return }

    const link = await linkToSso(begun.assertion.subject, secret)
    setBusy(false)
    if (!link.ok) { toast(link.reason, 'error'); return }

    toast('Linked. Either your Aventa ID or your password will sign you in from now on.')
    onDone(session)
  }

  return (
    <div className="pub-page">
      <div className="container pub-shell--sm" >
        <button onClick={stage.at === 'pick' ? onLeave : () => setStage({ at: 'pick' })}
          className="pub-back">
          <ArrowLeft size={15} /> {stage.at === 'pick' ? 'Back' : 'Use a different Aventa ID'}
        </button>

        {stage.at === 'pick' && <Pick busy={busy} onChoose={choose} onRegisterInstead={onRegisterInstead} />}

        {stage.at === 'outcome' && (
          <Outcome begun={stage.begun} busy={busy}
            onProceed={proceed} onRegisterInstead={onRegisterInstead} />
        )}

        {stage.at === 'password' && (
          <Confirm begun={stage.begun} busy={busy} password={password}
            onPassword={setPassword} onConfirm={confirmAndLink} />
        )}
      </div>
    </div>
  )
}

/* ------------------------------------------------------------- the picker */

function Pick({ busy, onChoose, onRegisterInstead }: {
  busy: boolean
  onChoose: (subject: string, secret: string) => void
  onRegisterInstead: () => void
}) {
  const identities = demoModule()?.DEMO_IDENTITIES ?? []
  return (
    <>
      <h1 className="c-text-3xl c-text-ink c-w-800">
        Continue with Aventa ID
      </h1>
      <p className="pub-lede">
        If you already have an Aventa account, the marketplace can open one from it. Your name, number,
        address and verified identity come across — there is nothing to fill in.
      </p>

      {/* Said plainly rather than left for somebody to work out. A real provider
          holds its own session and there is no list at all; this stands in for
          having one. */}
      <Callout tone="info" title="This stands in for the Aventa ID sign-in page">
        In a real deployment you would already be signed in to Aventa ID, or would sign in there and come
        straight back. Pick a subscriber below to see what the marketplace does with what it is told.
      </Callout>

      {/* The stand-in subscribers exist only in a demo build (spec 38 part 9).
          Without them there is nobody to pick, and saying so beats an empty list. */}
      {identities.length === 0 && (
        <Callout tone="warning" title="Aventa ID is not connected here yet">
          Sign in with your marketplace address and password, or create an account.
        </Callout>
      )}

      <div className="pub-choices">
        {identities.map(d => (
          <button key={d.subject} type="button" disabled={busy}
            onClick={() => onChoose(d.subject, d.secret)}
            className="pub-choice" style={{ cursor: busy ? 'wait' : 'pointer' }}>
            <div className="c-text-sm c-text-ink c-w-700">{d.who}</div>
            <div className="cmp-note">
              {d.shows}
            </div>
          </button>
        ))}
      </div>

      <p className="c-text-sm c-text-muted c-mt-5">
        No Aventa account?{' '}
        <button onClick={onRegisterInstead} style={link}>Create one here instead</button> — it takes a minute.
      </p>
    </>
  )
}

/* ------------------------------------------------- what it decided, and why */

function Outcome({ begun, busy, onProceed, onRegisterInstead }: {
  begun: Begun; busy: boolean; onProceed: () => void; onRegisterInstead: () => void
}) {
  const step = nextStep(begun)
  const rows = carried(begun.assertion)

  return (
    <>
      <h1 className="c-text-2xl c-text-ink c-w-800">{step.title}</h1>
      <p className="pub-lede">
        {step.detail}
      </p>

      {step.step === 'stop' ? (
        <div className="pub-mt-22">
          {/* A refusal here is about a fact the telco holds, so there is nothing
              to retry. The way on is the ordinary form. */}
          <Btn onClick={onRegisterInstead}>Create an account instead</Btn>
        </div>
      ) : (
        <>
          {step.step !== 'enter' && (
            <div className="pub-card">
              <h2 className="pub-card__title">
                What Aventa is telling the marketplace
              </h2>
              {rows.map(r => (
                <div key={r.label} className="pub-kv">
                  <span className="c-text-sm c-text-muted">{r.label}</span>
                  <span className="c-text-sm c-w-600 c-right">
                    {r.value}
                    {/* Which of these the telco actually verified, rather than
                        letting a plan name sit beside a checked address and
                        imply both were. */}
                    {r.verified && (
                      <ShieldCheck size={13} style={{ marginLeft: 6, verticalAlign: '-2px', color: 'var(--success)' }} />
                    )}
                  </span>
                </div>
              ))}
              <p className="pub-fine">
                <ShieldCheck size={11} style={{ verticalAlign: '-1px', color: 'var(--success)' }} /> verified by Aventa
                on {begun.assertion.kyc_verified_on}. The rest is held by Aventa but not verified.
              </p>
            </div>
          )}

          {step.step === 'open' && (
            <div className="c-mt-4">
              <h3 className="pub-card__title--sm">
                What you will still be asked for
              </h3>
              {/* "Nothing to fill in" followed by a payment form at checkout is
                  a promise that was not quite true. */}
              {stillNeeded().map(s => (
                <div key={s} className="pub-bullet">
                  <Info size={14} style={{ marginTop: 2, flexShrink: 0, color: 'var(--text-tertiary)' }} /> {s}
                </div>
              ))}
            </div>
          )}

          <div className="pub-mt-22">
            <Btn disabled={busy} onClick={onProceed}>{busy ? 'Working…' : step.action}</Btn>
          </div>
        </>
      )}
    </>
  )
}

/* ------------------------------------------------------- proving it is theirs */

function Confirm({ begun, busy, password, onPassword, onConfirm }: {
  begun: Begun; busy: boolean; password: string
  onPassword: (v: string) => void; onConfirm: () => void
}) {
  return (
    <>
      <h1 className="c-text-2xl c-text-ink c-w-800">
        Sign in once to link them
      </h1>
      <p className="pub-lede">
        This proves the marketplace account on <strong>{begun.assertion.email}</strong> is yours. After this,
        either your Aventa ID or your password will sign you in.
      </p>

      {/* The reason the step exists, said out loud. Somebody asked for a
          password in the middle of a "no fuss" journey is owed an explanation,
          and the explanation is the security property. */}
      <Callout tone="info" title="Why you are being asked">
        A matching email address is not proof the account is yours. Anyone who could make Aventa assert your
        address would otherwise be handed whatever sits on it — your orders, your wallet and your points.
        This is asked once and never again.
      </Callout>

      <div className="pub-card--lg">
        <FormField label="Marketplace password for this account" required>
          <TextInput type="password" value={password} autoFocus
            onChange={e => onPassword(e.target.value)}
            onKeyDown={e => { if (e.key === 'Enter' && password) onConfirm() }} />
        </FormField>
        <Btn disabled={busy || !password} onClick={onConfirm}>
          {busy ? 'Linking…' : 'Sign in and link'}
        </Btn>
      </div>
    </>
  )
}

const link: React.CSSProperties = {
  background: 'none', border: 'none', padding: 0, cursor: 'pointer',
  color: 'var(--brand-accent-dark)', fontSize: 'inherit', fontWeight: 600,
  textDecoration: 'underline', textUnderlineOffset: '3px',
}
