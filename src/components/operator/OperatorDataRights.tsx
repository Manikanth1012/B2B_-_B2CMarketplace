import { useCallback, useEffect, useState } from 'react'
import { ShieldCheck } from 'lucide-react'
import { StatusBadge } from '../ui/StatusBadge'
import { Btn, EmptyState, FormField, Modal, RowActions, Select, Table, Td, TextInput, fmtDateTime } from './shared'
import { Callout } from '../OnboardingJourney'
import { decideRequest, eraseCustomer, loadRequests, loadRetention, saveRetentionPolicy } from '../../lib/dataRightsRepo'
import type { RequestsBook, RetentionBook } from '../../lib/dataRightsRepo'
import { ERASURE_KIND, intervalDays, keptFor } from '../../lib/dataRights'
import type { DataRequest, RequestStatus, RetentionPolicy } from '../../lib/dataRights'

/* Governance › Data protection, spec 38 part 8: the shoppers' requests
   (approve, refuse, and Erase on an approved erasure) and Retention (the
   policies and last night's counts). The database decides who may act
   (compliance in full); the screen offers the buttons only to them. Each tab
   reads only when it is opened. */

type Said = { ok: boolean; text: string } | null

const STATUS_TONE: Record<RequestStatus, 'warning' | 'info' | 'danger' | 'success'> = {
  open: 'warning', approved: 'info', refused: 'danger', completed: 'success',
}
const STATUS_LABEL: Record<RequestStatus, string> = {
  open: 'Waiting for a decision', approved: 'Approved', refused: 'Refused', completed: 'Done',
}
export const kindLabel = (k: string) => (k === ERASURE_KIND ? 'Erase my personal data' : k)

export function RequestsTab({ onSaid }: { onSaid: (s: Said) => void }) {
  const [book, setBook] = useState<RequestsBook | null>(null)
  const [deciding, setDeciding] = useState<{ req: DataRequest; decision: 'approve' | 'refuse' } | null>(null)
  const [erasing, setErasing] = useState<DataRequest | null>(null)
  const [note, setNote] = useState('')
  const [typed, setTyped] = useState('')
  const [busy, setBusy] = useState(false)
  const [problem, setProblem] = useState<string | null>(null)

  const reload = useCallback(async () => { setBook(await loadRequests()) }, [])
  useEffect(() => { void reload() }, [reload])

  if (!book) return <p role="status" className="op-dp__note">Loading requests…</p>
  if (!book.available) {
    return (
      <Callout tone="info" title="Erasure is not switched on yet">
        This database has no erasure requests yet (migration 20261231300000 is not applied).
      </Callout>
    )
  }

  const decide = async () => {
    if (!deciding) return
    setBusy(true); setProblem(null)
    const res = await decideRequest(deciding.req.id, deciding.decision, note)
    setBusy(false)
    if (!res.ok) { setProblem(res.reason); return }
    onSaid({ ok: true, text: `${deciding.req.id} is ${deciding.decision === 'approve' ? 'approved' : 'refused'}.` })
    setDeciding(null); setNote('')
    void reload()
  }

  const erase = async () => {
    if (!erasing?.user_id) return
    setBusy(true); setProblem(null)
    const res = await eraseCustomer(erasing.user_id, erasing.id)
    setBusy(false)
    if (!res.ok) { setProblem(res.reason); return }
    onSaid({ ok: true, text: res.value.loginClosed
      ? `${erasing.id}: the customer is erased (${res.value.erasedAs ?? 'Erased customer'}) and their login is closed.`
      : `${erasing.id}: the customer is erased; closing their login did not finish. Press Erase again.` })
    setErasing(null); setTyped('')
    void reload()
  }

  return (
    <>
      {book.loadError && <div role="alert" className="op-dp__error">{book.loadError}</div>}
      <p className="op-dp__note">
        A shopper asks on their Privacy card. Approving an erasure does not erase anything: Erase does, once, and keeps
        every amount and reference. Their name on orders, refunds and units becomes “Erased customer” and a short code.
      </p>
      {book.requests.length === 0
        ? <EmptyState icon={<ShieldCheck size={28} />} message="No shopper has asked for anything yet." />
        : (
          <section aria-label="Data requests" className="op-dp__area">
            <Table headers={['Raised', 'Request', 'Who', 'Asked for', 'Due', 'State', 'Actions']}>
              {book.requests.map(r => (
                <tr key={r.id}>
                  <Td kind="date">{r.raised}</Td>
                  <Td kind="id"><span className="c-mono">{r.id}</span></Td>
                  <Td kind="text">{r.who ?? (r.user_id ? r.user_id.slice(0, 8) : '—')}</Td>
                  <Td kind="text">{kindLabel(r.kind)}</Td>
                  <Td kind="date">{r.due}</Td>
                  <Td kind="status">
                    <StatusBadge tone={STATUS_TONE[r.status] ?? 'neutral'}>{STATUS_LABEL[r.status] ?? r.status}</StatusBadge>
                  </Td>
                  <Td>
                    <RowActions label={r.id} actions={[
                      book.canCompliance && r.status === 'open' && { id: 'approve', label: 'Approve', variant: 'primary', srOnly: r.id,
                        onClick: () => { setProblem(null); setNote(''); setDeciding({ req: r, decision: 'approve' }) } },
                      book.canCompliance && r.status === 'open' && { id: 'refuse', label: 'Refuse', variant: 'danger', srOnly: r.id,
                        onClick: () => { setProblem(null); setNote(''); setDeciding({ req: r, decision: 'refuse' }) } },
                      book.canCompliance && r.kind === ERASURE_KIND && !!r.user_id
                        && (r.status === 'approved' || (r.status === 'completed' && !r.auth_done_at))
                        && { id: 'erase', label: 'Erase', variant: 'danger', srOnly: r.id,
                          onClick: () => { setProblem(null); setTyped(''); setErasing(r) } },
                    ]} />
                  </Td>
                </tr>
              ))}
            </Table>
          </section>
        )}

      <Modal open={deciding !== null} onClose={() => setDeciding(null)}
        title={deciding?.decision === 'approve' ? 'Approve the request' : 'Refuse the request'}
        footer={
          <>
            <Btn variant="secondary" size="sm" onClick={() => setDeciding(null)}>Cancel</Btn>
            <Btn variant={deciding?.decision === 'approve' ? 'primary' : 'danger'} size="sm" disabled={busy}
              onClick={() => { void decide() }}>
              {busy ? 'Working…' : deciding?.decision === 'approve' ? 'Approve' : 'Refuse'}
            </Btn>
          </>
        }>
        {deciding && (
          <p className="op-dp__note">
            {deciding.req.id}: {kindLabel(deciding.req.kind).toLowerCase()}, raised {deciding.req.raised}, due {deciding.req.due}.
          </p>
        )}
        <FormField label={deciding?.decision === 'refuse' ? 'Why (the shopper is told)' : 'Note'} required={deciding?.decision === 'refuse'}>
          <TextInput aria-label="Note" value={note} onChange={e => setNote(e.target.value)} />
        </FormField>
        {problem && <p role="alert" className="op-dp__refused">{problem}</p>}
      </Modal>

      <Modal open={erasing !== null} onClose={() => setErasing(null)}
        title="Erase this customer"
        footer={
          <>
            <Btn variant="secondary" size="sm" onClick={() => setErasing(null)}>Cancel</Btn>
            <Btn variant="danger" size="sm" disabled={busy || typed.trim() !== erasing?.id}
              onClick={() => { void erase() }}>{busy ? 'Erasing…' : 'Erase'}</Btn>
          </>
        }>
        <ul className="op-dp__note">
          <li>Their profile, address book, household, saved payment methods and messages are cleared.</li>
          <li>Orders, refunds, bills and the ledger keep every amount and reference; only the name goes.</li>
          <li>Identity documents and device-plan applications are kept under their own retention.</li>
          <li>Their login is signed out everywhere and closed. This cannot be undone.</li>
        </ul>
        <FormField label={`Type ${erasing?.id ?? ''} to confirm`} required>
          <TextInput aria-label="Type the request to confirm" value={typed} onChange={e => setTyped(e.target.value)} />
        </FormField>
        {problem && <p role="alert" className="op-dp__refused">{problem}</p>}
      </Modal>
    </>
  )
}

/* --------------------------------------------------------------- retention -- */

const ACTION_LABEL: Record<RetentionPolicy['action'], string> = {
  null_column: 'Clear the column', delete_row: 'Delete the rows', keep: 'Kept (statutory)',
}

export function RetentionTab({ onSaid }: { onSaid: (s: Said) => void }) {
  const [book, setBook] = useState<RetentionBook | null>(null)
  const [editing, setEditing] = useState<RetentionPolicy | null>(null)
  const [days, setDays] = useState('')
  const [enabled, setEnabled] = useState('on')
  const [busy, setBusy] = useState(false)
  const [problem, setProblem] = useState<string | null>(null)

  const reload = useCallback(async () => { setBook(await loadRetention()) }, [])
  useEffect(() => { void reload() }, [reload])

  if (!book) return <p role="status" className="op-dp__note">Loading retention…</p>
  if (!book.available) {
    return (
      <Callout tone="info" title="Retention is not switched on yet">
        This database keeps personal data until it is deleted by hand (migration 20261231300000 is not applied).
      </Callout>
    )
  }

  const countOf = (p: RetentionPolicy) => {
    const run = book.last?.runs.find(r => r.policy === p.id)
    if (!run) return '—'
    if (run.skipped) return run.skipped
    return String(run.count ?? 0)
  }

  const save = async () => {
    if (!editing) return
    const n = days.trim() === '' ? null : Number(days)
    if (n !== null && (!Number.isInteger(n) || n < 7 || n > 3650)) { setProblem('Keep it between 7 and 3650 days.'); return }
    setBusy(true); setProblem(null)
    const res = await saveRetentionPolicy(editing.id, n, enabled === 'on')
    setBusy(false)
    if (!res.ok) { setProblem(res.reason); return }
    onSaid({ ok: true, text: `${editing.id} is saved.` })
    setEditing(null)
    void reload()
  }

  const acting = book.policies.filter(p => p.action !== 'keep')
  const kept = book.policies.filter(p => p.action === 'keep')
  return (
    <>
      {book.loadError && <div role="alert" className="op-dp__error">{book.loadError}</div>}
      <section aria-label="Last night" className="op-dp__area">
        <h3 className="op-dp__h">Last night</h3>
        {!book.last
          ? <p className="op-dp__note">The retention job has not run yet. It runs last every night.</p>
          : book.last.ok
            ? (
              <p className="op-dp__note">
                {book.last.skipped
                  ? `${book.last.ranOn}: skipped (${book.last.skipped})`
                  : `${book.last.ranOn}: ${book.last.deleted ?? 0} rows deleted, ${book.last.cleared ?? 0} values cleared.`}
              </p>
            )
            : <p role="alert" className="op-dp__refused">{book.last.ranOn}: the retention job failed ({book.last.error ?? 'no reason given'}).</p>}
      </section>

      <section aria-label="Policies" className="op-dp__area">
        <h3 className="op-dp__h">Policies</h3>
        <Table headers={['Table', 'Column', 'What happens', 'After', 'On', 'Last night', 'Why', 'Actions']}>
          {acting.map(p => (
            <tr key={p.id}>
              <Td kind="id"><span className="c-mono">{p.table_name}</span></Td>
              <Td kind="id"><span className="c-mono">{p.column_name ?? '—'}</span></Td>
              <Td kind="text">{ACTION_LABEL[p.action]}</Td>
              <Td kind="text">{keptFor(p.after)}</Td>
              <Td kind="status"><StatusBadge tone={p.enabled ? 'success' : 'neutral'}>{p.enabled ? 'On' : 'Off'}</StatusBadge></Td>
              <Td kind="num">{countOf(p)}</Td>
              <Td kind="text" clamp={2} title={p.why}>{p.why}</Td>
              <Td>
                <RowActions label={p.id} actions={[
                  book.canCompliance && { id: 'change', label: 'Change', srOnly: p.id, onClick: () => {
                    setProblem(null); setDays(String(intervalDays(p.after) ?? '')); setEnabled(p.enabled ? 'on' : 'off'); setEditing(p)
                  } },
                ]} />
              </Td>
            </tr>
          ))}
        </Table>
      </section>

      <section aria-label="Statutory records" className="op-dp__area">
        <h3 className="op-dp__h">Statutory records</h3>
        <p className="op-dp__note">Kept for their statutory period and never purged by the retention job. An erasure replaces the name only.</p>
        <Table headers={['Table', 'Kept for', 'Why']}>
          {kept.map(p => (
            <tr key={p.id}>
              <Td kind="id"><span className="c-mono">{p.table_name}</span></Td>
              <Td kind="text">{keptFor(p.after)}</Td>
              <Td kind="text" clamp={2} title={p.why}>{p.why}</Td>
            </tr>
          ))}
        </Table>
      </section>

      <Modal open={editing !== null} onClose={() => setEditing(null)}
        title={`Change ${editing?.id ?? ''}`}
        footer={
          <>
            <Btn variant="secondary" size="sm" onClick={() => setEditing(null)}>Cancel</Btn>
            <Btn size="sm" disabled={busy} onClick={() => { void save() }}>{busy ? 'Saving…' : 'Save'}</Btn>
          </>
        }>
        <p className="op-dp__note">{editing ? `${ACTION_LABEL[editing.action]} of ${editing.table_name} after this many days. The change is audited.` : ''}</p>
        <FormField label="After (days)">
          <TextInput aria-label="After (days)" inputMode="numeric" value={days} onChange={e => setDays(e.target.value)} />
        </FormField>
        <FormField label="On">
          <Select aria-label="On" value={enabled} onChange={e => setEnabled(e.target.value)}>
            <option value="on">On</option>
            <option value="off">Off</option>
          </Select>
        </FormField>
        {problem && <p role="alert" className="op-dp__refused">{problem}</p>}
      </Modal>
      {/* Updated by and when, for the audit-minded. */}
      <p className="op-dp__note">
        {book.policies.length ? `Last change: ${fmtDateTime(book.policies.reduce((m, p) => (p.updated_at > m ? p.updated_at : m), book.policies[0].updated_at))}` : ''}
      </p>
    </>
  )
}
