import { useState } from 'react'
import { Trash2 } from 'lucide-react'
import { Table, Td, StatusPill, EmptyState, RowActions, ConfirmDialog, fmtDateTime, toast } from '../operator/shared'
import { listenerSummary, TMF_API_LABEL } from '../../lib/tmf'
import type { Listener, OutboxEntry } from '../../lib/tmf'
import { deleteListener } from '../../lib/tmfRepo'

/* Spec 34: the TM Forum listeners (hubs) one owner registered with POST /hub,
   shared by the seller's Developer screen, the business Integrations screen
   and the operator's TM Forum tab. Callback, API, created, last delivery,
   state, failed deliveries with the last error, and Delete behind a confirm. */
export function TmfListeners({ listeners, outbox, appNames, onChanged, canDelete = true, showOwner = false }: {
  listeners: Listener[]
  outbox: OutboxEntry[]
  appNames?: Map<string, string>
  onChanged: () => void
  canDelete?: boolean
  showOwner?: boolean
}) {
  const [deleting, setDeleting] = useState<Listener | null>(null)
  const [busy, setBusy] = useState(false)

  if (listeners.length === 0) {
    return <EmptyState title="No listeners"
      message="A client registers one with POST /hub on the API, with an https callback. Events are signed with the secret it is given then." />
  }

  const confirm = async () => {
    if (!deleting) return
    setBusy(true)
    const r = await deleteListener(deleting.id)
    setBusy(false)
    setDeleting(null)
    if (!r.ok) { toast(r.reason, 'error'); return }
    if (!r.data) { toast('That listener is no longer there.', 'info') } else { toast('Listener deleted. Nothing more is sent to it.') }
    onChanged()
  }

  const headers = ['Callback', 'API', ...(showOwner ? ['Owner'] : []), 'Application', 'Created', 'Last delivery', 'State', 'Failed', 'Actions']
  return (
    <>
      <Table headers={headers}>
        {listeners.map(l => {
          const s = listenerSummary(l, outbox)
          return (
            <tr key={l.id}>
              <Td clamp title={l.callback}>{l.callback}{l.query ? <div className="c-text-muted">{l.query}</div> : null}</Td>
              <Td>{TMF_API_LABEL[l.api_id] ?? l.api_id}<div className="c-text-muted">{l.environment}</div></Td>
              {showOwner && <Td>{l.owner_kind === 'partner' ? l.partner_id : l.owner_kind === 'account' ? l.account_id : 'Marketplace'}</Td>}
              <Td>{appNames?.get(l.application_id) ?? l.application_id}</Td>
              <Td kind="date">{fmtDateTime(l.created_at)}</Td>
              <Td kind="date">{s.lastDelivery ? fmtDateTime(s.lastDelivery) : 'Not yet'}</Td>
              <Td kind="status">
                <StatusPill status={s.status} />
                {l.state === 'disabled' && l.disabled_reason ? <div className="c-text-muted">{l.disabled_reason}</div> : null}
              </Td>
              <Td kind="num">{s.failed}{s.lastError ? <div className="c-text-muted" title={s.lastError}>{s.lastError}</div> : null}</Td>
              <Td>
                <RowActions label={l.callback} actions={[
                  canDelete && { label: 'Delete', variant: 'danger', icon: <Trash2 size={14} />, onClick: () => setDeleting(l) },
                ]} />
              </Td>
            </tr>
          )
        })}
      </Table>
      <ConfirmDialog open={deleting !== null} onClose={() => { if (!busy) setDeleting(null) }} onConfirm={() => void confirm()}
        title="Delete this listener?" danger confirmLabel="Delete listener"
        message={deleting ? `${deleting.callback} stops receiving ${TMF_API_LABEL[deleting.api_id] ?? deleting.api_id} events. Events already waiting for it are dropped.` : ''} />
    </>
  )
}
