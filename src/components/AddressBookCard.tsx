import { useState, useEffect, useCallback } from 'react'
import { MapPin, Plus, Trash2, Check } from 'lucide-react'
import { supabase } from '../lib/supabase'
import { piiSource } from '../lib/piiRepo'
import {
  orderedAddresses, validateAddress, canDelete, formatAddress,
  type Address, type AddressDraft,
} from '../lib/addresses'
import { StatusBadge } from './ui/StatusBadge'
import { Btn } from './ui/Btn'
import { ConfirmDialog } from './ui/ConfirmDialog'
import { FormField, TextInput } from './operator/shared'

const EMPTY: AddressDraft = { label: '', line1: '', city: '', pin: '', phone: null, notes: null }

export function AddressBookCard({ showToast }: { showToast: (m: string) => void }) {
  const [addresses, setAddresses] = useState<Address[]>([])
  const [adding, setAdding] = useState(false)
  const [draft, setDraft] = useState<AddressDraft>(EMPTY)
  const [errors, setErrors] = useState<Record<string, string>>({})
  const [removingId, setRemovingId] = useState<string | null>(null)

  const load = useCallback(async () => {
    const { data } = await supabase.from(await piiSource('consumer_addresses')).select('*')
    if (data) setAddresses(data as Address[])
  }, [])

  useEffect(() => { load() }, [load])

  const add = async () => {
    const problems = validateAddress(draft)
    if (problems.length > 0) {
      setErrors(Object.fromEntries(problems.map(p => [p.field, p.reason])))
      return
    }
    setErrors({})
    const { error } = await supabase.from('consumer_addresses').insert({
      id: 'AD-' + Date.now().toString().slice(-8),
      ...draft,
      /* The first address saved is the default, because a book with no default
         leaves Checkout with nothing to start on. */
      is_default: addresses.length === 0,
    })
    if (error) { showToast('We could not save that address'); return }
    setDraft(EMPTY)
    setAdding(false)
    await load()
    showToast('Address saved')
  }

  const makeDefault = async (id: string) => {
    /* Clear then set. A unique index allows only one default per customer, so both
       writes are needed and the order matters — setting first would collide. */
    await supabase.from('consumer_addresses').update({ is_default: false }).eq('is_default', true)
    await supabase.from('consumer_addresses').update({ is_default: true }).eq('id', id)
    await load()
    showToast('Default delivery address updated')
  }

  const remove = async (a: Address) => {
    if (!canDelete(a, addresses)) {
      showToast('Make another address the default first')
      return
    }
    await supabase.from('consumer_addresses').delete().eq('id', a.id)
    await load()
    showToast('Address removed')
  }

  const removing = addresses.find(a => a.id === removingId) ?? null

  return (
    <div className="av-panel">
      <div className="av-head">
        <span className="av-head__icon"><MapPin size={18} aria-hidden="true" /></span>
        <h2 className="av-head__title">Delivery addresses</h2>
      </div>
      <p className="av-lede">
        Where physical orders go. The default is filled in at checkout.
      </p>

      <div className="av-list">
        {orderedAddresses(addresses).map(a => (
          <div key={a.id} className={`av-item${a.is_default ? ' av-item--selected' : ''}`}>
            <div className="av-item__main">
              <div className="av-item__head">
                <span className="av-item__title">{a.label}</span>
                {a.is_default && <StatusBadge tone="success" icon={null}>Default</StatusBadge>}
              </div>
              <div className="av-item__sub">
                {formatAddress(a)}
              </div>
              {a.phone && <div className="av-item__sub">{a.phone}</div>}
              {/* The line that actually gets a parcel delivered. */}
              {a.notes && <div className="av-item__sub av-item__sub--note">{a.notes}</div>}
            </div>
            <div className="av-item__actions">
              {!a.is_default && (
                <Btn variant="secondary" size="sm" onClick={() => makeDefault(a.id)}>
                  <Check size={13} aria-hidden="true" /> Default
                </Btn>
              )}
              <Btn
                variant="secondary" size="sm"
                onClick={() => setRemovingId(a.id)}
                aria-label={`Remove ${a.label}`}
                disabled={!canDelete(a, addresses)}
                title={canDelete(a, addresses) ? undefined : 'Make another address the default first'}
                aria-describedby={canDelete(a, addresses) ? undefined : `addr-why-${a.id}`}
                className="av-danger-btn"
              >
                <Trash2 size={13} aria-hidden="true" />
              </Btn>
              {!canDelete(a, addresses) && <span id={`addr-why-${a.id}`} className="av-hint av-hint--inline">Make another address the default first</span>}
            </div>
          </div>
        ))}

        {addresses.length === 0 && !adding && (
          <p className="av-hint">
            No addresses saved yet. Add one and checkout will fill it in for you.
          </p>
        )}

        {adding ? (
          <div className="av-form av-item">
            <AddrField label="Name (Home, Work…)" value={draft.label} error={errors.label}
              onChange={v => setDraft({ ...draft, label: v })} />
            <AddrField label="Street address" value={draft.line1} error={errors.line1}
              onChange={v => setDraft({ ...draft, line1: v })} />
            <div className="av-two">
              <AddrField label="City" value={draft.city} error={errors.city}
                onChange={v => setDraft({ ...draft, city: v })} />
              <AddrField label="Postcode" value={draft.pin} error={errors.pin}
                onChange={v => setDraft({ ...draft, pin: v })} />
            </div>
            <AddrField label="Phone (optional)" value={draft.phone ?? ''}
              onChange={v => setDraft({ ...draft, phone: v || null })} />
            <AddrField label="Delivery note (optional)" value={draft.notes ?? ''}
              onChange={v => setDraft({ ...draft, notes: v || null })} />
            <div className="av-form__actions">
              <Btn size="sm" onClick={add}>Save address</Btn>
              <Btn variant="secondary" size="sm" onClick={() => { setAdding(false); setErrors({}) }}>Cancel</Btn>
            </div>
          </div>
        ) : (
          <Btn variant="secondary" size="sm" className="av-self-start" onClick={() => setAdding(true)}>
            <Plus size={14} aria-hidden="true" /> Add an address
          </Btn>
        )}
      </div>

      <ConfirmDialog
        open={removing !== null} onClose={() => setRemovingId(null)} danger
        onConfirm={() => { if (removing) void remove(removing) }}
        title="Remove this address?"
        message={removing ? `Remove ${removing.label} (${formatAddress(removing)}) from your delivery addresses?` : ''}
        confirmLabel="Remove"
      />
    </div>
  )
}

function AddrField({ label, value, error, onChange }: {
  label: string; value: string; error?: string; onChange: (v: string) => void
}) {
  return (
    <div>
      <FormField label={label} compact>
        <TextInput
          value={value}
          onChange={e => onChange(e.target.value)}
          aria-label={label}
          aria-invalid={error ? true : undefined}
        />
      </FormField>
      {error && <span className="c-field__error">{error}</span>}
    </div>
  )
}
