import { useState } from 'react'
import { Bell, X } from 'lucide-react'
import { supabase } from '../lib/supabase'
import type { Product, ConsumerProfile } from '../types'
import {
  CHANNELS, defaultAddressFor, validateDestination, WATCH_CAVEAT, type Channel,
} from '../lib/stockWatch'

/* Asks how to reach them rather than assuming. The prototype does the same, and the
   reason is that the channel is part of the promise being made. */

export function NotifyMeModal({ product, profile, onClose, onWatched }: {
  product: Product
  profile: Pick<ConsumerProfile, 'email' | 'msisdn'> | null
  onClose: () => void
  onWatched: (product: Product) => void
}) {
  const [channel, setChannel] = useState<Channel>('Email')
  const [to, setTo] = useState(() => defaultAddressFor('Email', profile ?? {}))
  const [error, setError] = useState<string | null>(null)
  const [saving, setSaving] = useState(false)

  const pickChannel = (c: Channel) => {
    setChannel(c)
    setTo(defaultAddressFor(c, profile ?? {}))
    setError(null)
  }

  const submit = async () => {
    const problem = validateDestination(channel, to)
    if (problem) { setError(problem); return }

    setSaving(true)
    const { error: writeError } = await supabase.from('stock_watch').insert({
      id: `WCH-${Date.now().toString().slice(-8)}`,
      product_id: product.id,
      channel,
      to_address: to.trim(),
    })
    setSaving(false)

    if (writeError) {
      /* The unique index refuses a second open watch on the same product, which is
         the same request twice rather than an error worth alarming anyone about. */
      setError(/duplicate|unique/i.test(writeError.message)
        ? 'You are already on the list for this one.'
        : 'We could not set that up just now.')
      return
    }
    onWatched(product)
  }

  return (
    <div
      onClick={onClose}
      className="sx-NotifyMeModal-1"
    >
      <div
        onClick={e => e.stopPropagation()}
        role="dialog"
        aria-modal="true"
        aria-label={`Tell me when ${product.name} is back`}
        className="sx-NotifyMeModal-2"
      >
        <div className="sx-NotifyMeModal-3">
          <div className="sx-NotifyMeModal-4">
            <Bell size={18} style={{ color: 'var(--brand-accent-dark)' }} />
            <div>
              <h2 className="sx-NotifyMeModal-5">Tell me when it is back</h2>
              <div className="sx-NotifyMeModal-6">{product.name}</div>
            </div>
          </div>
          <button onClick={onClose} aria-label="Close" className="sx-NotifyMeModal-7">
            <X size={20} />
          </button>
        </div>

        <div className="sx-NotifyMeModal-8">
          <div>
            <label className="sx-NotifyMeModal-9">How should we tell you?</label>
            <div className="sx-NotifyMeModal-10">
              {CHANNELS.map(c => (
                <button
                  key={c}
                  onClick={() => pickChannel(c)}
                  aria-pressed={channel === c}
                  className="sx-NotifyMeModal-11" style={{ border: `1px solid ${channel === c ? 'var(--brand-accent-dark)' : 'var(--border)'}`, background: channel === c ? 'var(--brand-accent-dark)' : 'var(--surface)', color: channel === c ? 'var(--surface)' : 'var(--text-secondary)' }}
                >
                  {c}
                </button>
              ))}
            </div>
          </div>

          <div>
            <label htmlFor="watch-to" className="sx-NotifyMeModal-9">
              {channel === 'SMS' ? 'Mobile number' : 'Email address'}
            </label>
            <input
              id="watch-to"
              value={to}
              onChange={e => { setTo(e.target.value); setError(null) }}
              className="sx-NotifyMeModal-12" style={{ border: `1px solid ${error ? 'var(--danger)' : 'var(--border)'}` }}
            />
          </div>

          {/* Said before the promise is made, not after. */}
          <div className="sx-NotifyMeModal-13">
            {WATCH_CAVEAT} We will tell you once, and you can cancel it from your account at any time.
          </div>

          {error && <div role="alert" className="sx-NotifyMeModal-14">{error}</div>}
        </div>

        <div className="sx-NotifyMeModal-15">
          <button onClick={onClose} className="btn btn-secondary btn-sm">Cancel</button>
          <button onClick={submit} disabled={saving} className="btn btn-primary btn-sm">
            {saving ? 'Setting up…' : 'Tell me when it is back'}
          </button>
        </div>
      </div>
    </div>
  )
}
