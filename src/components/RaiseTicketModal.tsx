import { useState } from 'react'
import { LifeBuoy } from 'lucide-react'
import { supabase } from '../lib/supabase'
import type { Order } from '../types'
import {
  TICKET_CATEGORIES, buildTicket, validateNote, severityFor, slaFor,
  type TicketCategory,
} from '../lib/orderTickets'
import { attachFile } from '../lib/attachmentRepo'
import { AttachmentPicker } from './AttachmentPicker'
import { Dialog } from './ui/Dialog'
import { Btn } from './ui/Btn'
import { FormField, TextArea } from './operator/shared'

/* Raising a ticket against an order. The rules — which categories exist, what
   severity each carries, what counts as a usable description, what may be
   attached — live in lib/orderTickets and lib/attachments so they can be
   tested without a DOM or a file picker.

   The files go up after the ticket exists, not before: an attachment belongs to
   a ticket, and uploading first would mean holding bytes for a complaint that
   might never be filed. */

export function RaiseTicketModal({ order, raisedBy, onClose, onRaised }: {
  order: Order
  raisedBy: string
  onClose: () => void
  onRaised: (ref: string) => void
}) {
  const [category, setCategory] = useState<TicketCategory>('delivery')
  const [note, setNote] = useState('')
  const [error, setError] = useState('')
  const [saving, setSaving] = useState(false)
  const [files, setFiles] = useState<File[]>([])
  const [stage, setStage] = useState('')

  const severity = severityFor(category)
  const slaHours = Math.round(slaFor(severity) / 60)

  const submit = async () => {
    const check = validateNote(note)
    if (!check.ok) { setError(check.reason); return }

    setSaving(true)
    setError('')
    const draft = buildTicket(order, category, note, raisedBy)
    /* `support_tickets` has no default on user_id — the shared queue holds
       tickets from four personas, so who raised it has to be stated rather
       than assumed from the connection. */
    const { data: session } = await supabase.auth.getUser()
    /* The insert policy requires user_id to match the caller, so a ticket
       cannot be filed against somebody else's account even if this payload
       said so — and `guard_ticket` overwrites the SLA fields with the ones the
       policy sets, so a client cannot give itself a longer target either. */
    const { error: writeError } = await supabase.from('support_tickets').insert({ ...draft, user_id: session.user?.id ?? null })
    if (writeError) {
      setSaving(false)
      setError('We could not raise that just now. Please try again.')
      return
    }

    /* The ticket is filed. A file that will not go up now is worth saying so
       about, but it is not worth losing the complaint over — so this reports
       and carries on rather than unwinding a ticket somebody has written. */
    const failed: string[] = []
    for (const [i, f] of files.entries()) {
      setStage(`Attaching ${f.name} (${i + 1} of ${files.length})…`)
      const res = await attachFile({ ticketId: draft.id, file: f })
      if (!res.ok) failed.push(`${f.name} — ${res.reason}`)
    }

    setSaving(false)
    setStage('')
    if (failed.length) {
      setError(`${draft.id} was raised, but ${failed.length === 1 ? 'this file did not attach' : 'these files did not attach'}: ${failed.join('; ')}. Reply on the ticket to send ${failed.length === 1 ? 'it' : 'them'} again.`)
      return
    }
    onRaised(draft.id)
  }

  return (
    <Dialog
      open onClose={onClose}
      title={<span className="rt-title"><span className="rt-title__icon"><LifeBuoy size={20} aria-hidden="true" /></span>Get help with this order</span>}
      description={<>{order.order_ref}{order.seller && ` · ${order.seller}`}</>}
      footer={<>
        <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
        <Btn size="sm" onClick={submit} disabled={saving}>
          {saving ? 'Raising…' : files.length ? `Raise ticket with ${files.length} file${files.length === 1 ? '' : 's'}` : 'Raise ticket'}
        </Btn>
      </>}
    >
      <div className="av-form">
        <div role="group" aria-labelledby="ticket-category">
          <div id="ticket-category" className="c-field__label">What is this about?</div>
          <div className="av-chips">
            {TICKET_CATEGORIES.map(c => (
              <button key={c} type="button" className="c-chip" onClick={() => setCategory(c)} aria-pressed={category === c}>
                {c}
              </button>
            ))}
          </div>
        </div>

        <FormField label="Tell us what happened" compact>
          <TextArea
            id="ticket-note"
            value={note}
            onChange={e => { setNote(e.target.value); setError('') }}
            rows={4}
            placeholder="The parcel was marked delivered but nothing arrived."
          />
        </FormField>

        {/* Attachments. A photograph of a damaged parcel says in one glance
            what a paragraph says badly, and the desk used to have to ask for
            it by email. The markup was written here first; it now lives in
            AttachmentPicker because the four other forms that ask for
            evidence were offering a text box instead. */}
        <AttachmentPicker
          files={files}
          onChange={setFiles}
          disabled={saving}
          onError={setError}
        />

        {/* The promise being made, before it is made. */}
        <div className="rt-promise">
          Raised as <strong>{severity}</strong> — we aim to respond within {slaHours} hours.
        </div>

        {error && <div role="alert" className="av-error av-error--md">{error}</div>}

        {stage && <div role="status" className="av-hint">{stage}</div>}
      </div>
    </Dialog>
  )
}
