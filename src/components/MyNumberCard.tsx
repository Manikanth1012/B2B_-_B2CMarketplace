import { useState, useEffect } from 'react'
import { Smartphone } from 'lucide-react'
import { StatusBadge } from './ui/StatusBadge'
import { supabase } from '../lib/supabase'
import { loadHeldBy, onNetwork } from '../lib/numbersRepo'
import {
  STATE_LABEL, ESIM_ORDER, ESIM_LABEL, formatMsisdn,
} from '../lib/numbers'
import type { HeldNumber, EsimProfile } from '../lib/numbers'

/* The customer's own number.
 *
 * The profile screen has been showing an MSISDN since it was written, typed
 * into `consumer_profile` as a display string with nothing behind it. This is
 * the allocation: the number, the SIM it is paired with, the plan it is on, and
 * for an eSIM how far the profile has got.
 *
 * Read-only on purpose. Releasing a number puts it into a ninety-day quarantine
 * and is not something to offer beside a name and an email address.
 */

export function MyNumberCard({ userId }: { userId: string | null }) {
  const [rows, setRows] = useState<HeldNumber[] | null>(null)
  const [profiles, setProfiles] = useState<EsimProfile[]>([])
  /* A marketplace account is not a network subscription. Somebody can sign up,
     buy a router and never be a telco customer, and this card vanishing without
     a word leaves them wondering where their number went. */
  const [subscriber, setSubscriber] = useState<boolean | null>(null)

  useEffect(() => {
    if (!userId) { setRows([]); setSubscriber(false); return }
    void loadHeldBy({ user_id: userId }).then(setRows)
    void onNetwork(userId).then(setSubscriber)
    void supabase.from('esim_profile').select('*').then(({ data }) =>
      setProfiles((data ?? []) as EsimProfile[]))
  }, [userId])

  if (rows === null || subscriber === null) return null

  /* Said rather than hidden. The marketplace sells connectivity, so "you have
     not got any" is an answer somebody may want to act on. */
  if (!subscriber) {
    return (
      <div className="av-panel">
        <h2 style={{
          fontSize: 'var(--text-base)', fontWeight: 700, color: 'var(--text)',
          display: 'flex', gap: '8px', alignItems: 'center',
        }}>
          <Smartphone size={16} style={{ color: 'var(--text-tertiary)' }} />
          No mobile number or SIM
        </h2>
        <p style={{ fontSize: 'var(--text-sm)', color: 'var(--text-secondary)', marginTop: '6px', lineHeight: 1.5 }}>
          This is a marketplace account. You can buy from any seller here without being an Aventa mobile
          customer, and a number and a SIM come with a network subscription rather than with the account —
          which starts with an identity check the marketplace does not do. The number on your details above
          is how we contact you, not a line with us.
        </p>
      </div>
    )
  }

  if (rows.length === 0) return null

  /* The personal line only. A sensor's M2M SIM is also a number in this
     customer's name, and listing it here made the screen show three mobile
     numbers where the customer has one — with the device's activation date
     standing in for the date their line started. Device connectivity is a
     property of the thing they bought, and it gets its own list below. */
  const msisdn = rows.filter(r => r.kind === 'msisdn' && r.purpose === 'retail')
  const sims = rows.filter(r => r.kind === 'iccid' && r.purpose === 'retail')
  const devices = rows.filter(r => r.kind === 'iccid' && r.stock_serial)

  return (
    <div className="av-panel av-panel--flush">
      <div className="av-panel__head">
        <h2 className="av-head__title av-head__title--sm">
          <span className="av-head__icon"><Smartphone size={16} aria-hidden="true" /></span>
          Your number and SIM
        </h2>
        <p className="av-hint">
          What the network has allocated to you.
        </p>
      </div>

      <div className="av-panel__body av-list">
        {msisdn.map(m => {
          const sim = sims.find(s => s.id === m.paired_with) ?? sims[0]
          const profile = sim ? profiles.find(p => p.iccid === sim.value) : undefined
          return (
            <div key={m.id} className="av-item av-item--stack">
              <div className="av-item__head av-item__head--baseline">
                {/* With its country code, the way the customer knows it. The
                    bare national number beside their own contact number reads
                    as two numbers rather than one. */}
                <span className="av-number">
                  {formatMsisdn(m.value, m.market)}
                </span>
                <StatusBadge tone={m.state === 'assigned' ? 'success' : 'warning'}>{STATE_LABEL[m.state]}</StatusBadge>
                {m.plan && (
                  <span className="av-item__title av-item__title--plain">{m.plan}</span>
                )}
              </div>

              <Row label="SIM" value={sim?.value ?? null} mono />
              <Row label="In service since" value={m.activated_on} />
              {/* The reference the network gave back. Support asks for it. */}
              <Row label="Network reference" value={m.bss_ref} />

              {profile && (
                <div>
                  <div className="av-item__sub av-item__sub--tertiary">
                    eSIM profile
                  </div>
                  <div className="av-dots">
                    {ESIM_ORDER.filter(s => s !== 'deleted').map(s => (
                      <span key={s} title={ESIM_LABEL[s]}
                        className={`av-dot${ESIM_ORDER.indexOf(s) <= ESIM_ORDER.indexOf(profile.state) ? ' av-dot--on' : ''}`} />
                    ))}
                    <span className="av-dots__label">
                      {ESIM_LABEL[profile.state]}
                    </span>
                  </div>
                  {profile.state === 'released' && profile.activation_code && (
                    <div className="av-code">
                      {profile.activation_code}
                    </div>
                  )}
                  {profile.note && (
                    <div className="av-item__sub av-item__sub--tertiary">
                      {profile.note}
                    </div>
                  )}
                </div>
              )}
            </div>
          )
        })}

        {/* A SIM with no number on it is worth showing rather than hiding —
            a customer holding a card that does nothing will ring about it. */}
        {sims.filter(s => !msisdn.some(m => m.paired_with === s.id)).map(s => (
          <div key={s.id} className="av-item av-item--text">
            SIM <span className="av-mono">{s.value}</span> — not yet paired
            with a number.
          </div>
        ))}

        {/* What is in the things they bought. Named separately because it is
            not their phone number and reading it as one is what the screen
            used to invite. */}
        {devices.length > 0 && (
          <div className="av-section">
            <div className="av-section__title">
              Connectivity in devices you bought
            </div>
            {devices.map(d => {
              const line = rows.find(r => r.kind === 'msisdn' && r.stock_serial === d.stock_serial)
              return (
                <div key={d.id} className="av-line">
                  {d.device ?? 'A device'}
                  {' — '}
                  <span className="av-mono">{d.stock_serial}</span>
                  {line && (
                    <>
                      {' · '}
                      <span className="av-mono">{formatMsisdn(line.value, line.market)}</span>
                    </>
                  )}
                  {d.device_order && (
                    <span className="av-item__sub--tertiary">{' · from '}{d.device_order}</span>
                  )}
                </div>
              )
            })}
          </div>
        )}

        <p className="av-hint">
          Changing or giving up a number is done through support. A number that is given back is held for
          ninety days before anybody else can have it, so that calls meant for you do not reach somebody else.
        </p>
      </div>
    </div>
  )
}

function Row({ label, value, mono }: { label: string; value: string | null; mono?: boolean }) {
  return (
    <div className="av-kv">
      <span className="av-kv__label">{label}</span>
      {/* Declared, never blank. */}
      <span className={`av-kv__value${!value ? ' av-kv__value--none' : ''}${mono && value ? ' av-mono' : ''}`}>
        {value ?? 'Not recorded'}
      </span>
    </div>
  )
}
