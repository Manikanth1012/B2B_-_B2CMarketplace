import { useState } from 'react'
import { StatusBadge } from '../ui/StatusBadge'
import { Btn, FieldRow, FormField, Modal, Select, TextArea } from './shared'
import {
  MINUTES_LABEL, UNMASK_MINUTES, isMasked, needsApproval, unmaskProblem,
} from '../../lib/pii'
import type { PiiClass, SubjectKind, UnmaskMinutes, UnmaskScope } from '../../lib/pii'
import { requestUnmask } from '../../lib/piiRepo'
import type { PiiTable } from '../../lib/piiRepo'

/* Spec 25. A value the database masked, with "Show" beside it: a reason, a
   scope (this field or the person's whole record) and how long. PI is shown at
   once; PII, and a whole record, waits for a second operator. A value that is
   not masked renders as itself, with nothing added — so before the migration,
   and for an operator whose role sees it, the screen is exactly as it was. */

export interface MaskedSubject {
  kind: SubjectKind
  id: string | null | undefined
  /** Who it is, for the dialog title ("Show the buyer's email"). */
  label?: string
}

/** Whose an order or a ticket is: the business account when it has one, else
    the seller, else the shopper — the same rule as `pii_tables` in the database. */
export function subjectOf(r: { account_id?: string | null; partner_id?: string | null; user_id?: string | null }, label?: string): MaskedSubject {
  if (r.account_id) return { kind: 'business', id: r.account_id, label }
  if (r.partner_id) return { kind: 'seller', id: r.partner_id, label }
  return { kind: 'shopper', id: r.user_id ?? null, label }
}

export function MaskedValue({ value, subject, field, cls, initials, onRevealed, children }: {
  value: unknown
  subject: MaskedSubject
  /** The tagged column, for a field-scoped request. */
  field?: { table: PiiTable; column: string; label?: string }
  /** The column's class when known; a record request is always treated as PII. */
  cls?: PiiClass
  /** The column is masked as initials ("A. S."), which only then reads as masked. */
  initials?: boolean
  /** Called once a request is active, so the screen reads again. */
  onRevealed?: () => void
  /** How to show the value; the raw value as text otherwise. */
  children?: React.ReactNode
}) {
  const [open, setOpen] = useState(false)
  const [waiting, setWaiting] = useState(false)
  /* Granted where the screen has no way to read again: said, and shown on the next load. */
  const [granted, setGranted] = useState(false)
  const masked = isMasked(value, { initials })
  const shown = children ?? (value == null ? '' : typeof value === 'string' ? value : JSON.stringify(value))

  if (!masked || !subject.id) return <>{shown}</>

  return (
    <span className="c-masked">
      <span className="c-masked__value">{shown}</span>
      {waiting && <StatusBadge tone="warning">Waiting for approval</StatusBadge>}
      {granted && <StatusBadge tone="success">Shown when the screen next loads</StatusBadge>}
      {!waiting && !granted && (
          <button type="button" className="c-masked__show" onClick={() => setOpen(true)}
            aria-label={`Show ${field?.label ?? 'this value'}${subject.label ? ` for ${subject.label}` : ''}`}>
            Show
          </button>
        )}
      {open && (
        <UnmaskDialog subject={subject} field={field} cls={cls}
          onClose={() => setOpen(false)}
          onDone={status => {
            setOpen(false)
            if (status === 'pending') setWaiting(true)
            else if (onRevealed) onRevealed()
            else setGranted(true)
          }} />
      )}
    </span>
  )
}

export function UnmaskDialog({ subject, field, cls, onClose, onDone }: {
  subject: MaskedSubject
  field?: { table: PiiTable; column: string; label?: string }
  cls?: PiiClass
  onClose: () => void
  onDone: (status: 'pending' | 'active') => void
}) {
  const [reason, setReason] = useState('')
  const [scope, setScope] = useState<UnmaskScope>(field ? 'field' : 'record')
  const [minutes, setMinutes] = useState<UnmaskMinutes>(15)
  const [problem, setProblem] = useState<string | null>(null)
  const [busy, setBusy] = useState(false)

  const send = async () => {
    const p = unmaskProblem({ reason, scope, minutes })
    if (p) { setProblem(p); return }
    if (!subject.id) return
    setBusy(true)
    setProblem(null)
    const res = await requestUnmask({
      subjectKind: subject.kind, subjectId: subject.id, scope, reason, minutes,
      table: field?.table, column: field?.column,
    })
    setBusy(false)
    if (!res.ok) { setProblem(res.reason); return }
    onDone(res.value.status)
  }

  const approval = needsApproval(scope, cls ?? null)
  const what = scope === 'field' && field?.label ? field.label : 'this person’s record'

  return (
    <Modal open onClose={onClose} title={`Show ${what}${subject.label ? ` for ${subject.label}` : ''}`}
      footer={
        <>
          <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
          <Btn size="sm" disabled={busy} onClick={() => { void send() }}>
            {busy ? 'Asking…' : approval ? 'Ask for approval' : 'Show'}
          </Btn>
        </>
      }>
      <p className="c-masked__note">
        {approval
          ? 'Sensitive personal data, or a whole record, is shown only after a second operator who sees sensitive data approves it.'
          : 'Shown to you only, for the time you choose. The request and its reason are in the audit trail.'}
      </p>
      <FormField label="Reason" required hint="At least 10 characters. Kept with the request.">
        <TextArea aria-label="Reason" rows={3} value={reason} onChange={e => setReason(e.target.value)} />
      </FormField>
      <FieldRow className="c-field-row--form">
        <FormField label="Scope">
          <Select aria-label="Scope" value={scope} onChange={e => setScope(e.target.value as UnmaskScope)}>
            {field && <option value="field">This field</option>}
            <option value="record">This person’s record</option>
          </Select>
        </FormField>
        <FormField label="For">
          <Select aria-label="For" value={String(minutes)} onChange={e => setMinutes(Number(e.target.value) as UnmaskMinutes)}>
            {UNMASK_MINUTES.map(m => <option key={m} value={m}>{MINUTES_LABEL[m]}</option>)}
          </Select>
        </FormField>
      </FieldRow>
      {problem && <p role="alert" className="c-masked__problem">{problem}</p>}
    </Modal>
  )
}
