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
      className="nm-scrim"
    >
      <div
        onClick={e => e.stopPropagation()}
        role="dialog"
        aria-modal="true"
        aria-label={`Tell me when ${product.name} is back`}
        className="nm-sheet"
      >
        <div className="nm-head">
          <div className="nm-title">
            <Bell size={18} style={{ color: 'var(--brand-accent-dark)' }} />
            <div>
              <h2 className="c-text-base c-w-700 c-m-0">Tell me when it is back</h2>
              <div className="c-text-xs c-text-muted">{product.name}</div>
            </div>
          </div>
          <button onClick={onClose} aria-label="Close" className="nm-close">
            <X size={20} />
          </button>
        </div>

        <div className="nm-body">
          <div>
            <label className="pd-mid c-block">How should we tell you?</label>
            <div className="c-flex c-gap-2">
              {CHANNELS.map(c => (
                <button
                  key={c}
                  onClick={() => pickChannel(c)}
                  aria-pressed={channel === c}
                  className="nm-channel" style={{ border: `1px solid ${channel === c ? 'var(--brand-accent-dark)' : 'var(--border)'}`, background: channel === c ? 'var(--brand-accent-dark)' : 'var(--surface)', color: channel === c ? 'var(--surface)' : 'var(--text-secondary)' }}
                >
                  {c}
                </button>
              ))}
            </div>
          </div>

          <div>
            <label htmlFor="watch-to" className="pd-mid c-block">
              {channel === 'SMS' ? 'Mobile number' : 'Email address'}
            </label>
            <input
              id="watch-to"
              value={to}
              onChange={e => { setTo(e.target.value); setError(null) }}
              className="nm-input" style={{ border: `1px solid ${error ? 'var(--danger)' : 'var(--border)'}` }}
            />
          </div>

          {/* Said before the promise is made, not after. */}
          <div className="nm-note">
            {WATCH_CAVEAT} We will tell you once, and you can cancel it from your account at any time.
          </div>

          {error && <div role="alert" className="c-text-sm c-text-danger">{error}</div>}
        </div>

        <div className="nm-foot">
          <button onClick={onClose} className="btn btn-secondary btn-sm">Cancel</button>
          <button onClick={submit} disabled={saving} className="btn btn-primary btn-sm">
            {saving ? 'Setting up…' : 'Tell me when it is back'}
          </button>
        </div>
      </div>
    </div>
  )
}
