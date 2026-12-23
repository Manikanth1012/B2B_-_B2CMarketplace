/* Buyer protection on one order, for the shopper (OrdersView) and the business
 * buyer (EnterpriseOrders): the badge, the line, "Received as described" and
 * "Report a problem" (spec 33). Shared design system only. With no protection
 * (or before the migration) it renders nothing. */
import { useState } from 'react'
import { Btn, ConfirmDialog, Dialog, StatusBadge } from './ui'
import {
  buyerBadge, canAct, canReport, confirmLabel, detailProblem, reasonsFor, REASON_LABEL, longDate,
} from '../lib/protection'
import type { ProblemReason, Protection } from '../lib/protection'
import { confirmProtection, raiseProtectionDispute, withdrawProtectionDispute } from '../lib/protectionRepo'

const todayIso = () => new Date().toISOString().slice(0, 10)

export function ProtectionPanel({ protections, canWrite = true, onChanged, today = todayIso() }: {
  protections: Protection[]
  /** False for a business member who cannot raise requisitions: badge only. */
  canWrite?: boolean
  onChanged?: () => void
  today?: string
}) {
  const [confirming, setConfirming] = useState<Protection | null>(null)
  const [reporting, setReporting] = useState<Protection | null>(null)
  const [reason, setReason] = useState<ProblemReason>('faulty')
  const [detail, setDetail] = useState('')
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState<string | null>(null)
  const [said, setSaid] = useState<string | null>(null)

  if (protections.length === 0) return null

  const seller = (p: Protection) => p.partner_name ?? 'the seller'

  async function doConfirm() {
    if (!confirming) return
    setBusy(true); setError(null)
    const r = await confirmProtection(confirming.id)
    setBusy(false)
    if (!r.ok) { setError(r.error); return }
    setSaid(`Thank you. ${seller(confirming)} is paid for ${confirming.order_ref}.`)
    setConfirming(null)
    onChanged?.()
  }

  async function doReport() {
    if (!reporting) return
    const problem = detailProblem(detail)
    if (problem) { setError(problem); return }
    setBusy(true); setError(null)
    const r = await raiseProtectionDispute(reporting.id, reason, detail.trim())
    setBusy(false)
    if (!r.ok) { setError(r.error); return }
    setSaid(`Reported as ${r.value.dispute_id}. The marketplace decides by ${longDate(r.value.due_on)}, and ${seller(reporting)} is not paid until then.`)
    setReporting(null); setDetail('')
    onChanged?.()
  }

  async function doWithdraw(p: Protection) {
    setBusy(true); setError(null)
    const r = await withdrawProtectionDispute(p.id)
    setBusy(false)
    if (!r.ok) { setError(r.error); return }
    setSaid(`Withdrawn. ${seller(p)} is paid for ${p.order_ref}.`)
    onChanged?.()
  }

  return (
    <section className="c-vstack c-vstack--tight" aria-label="Buyer protection">
      {protections.map(p => {
        const b = buyerBadge(p)
        return (
          <div key={p.id} className="c-cluster c-items-center c-justify-between">
            <div className="c-vstack c-vstack--tight">
              <StatusBadge tone={b.tone}>{b.label}</StatusBadge>
              <span className="c-text-sm c-text-muted">
                {protections.length > 1 ? `${seller(p)}: ` : ''}{b.line ?? `${p.currency} ${p.amount.toFixed(2)}`}
              </span>
            </div>
            {canWrite && (
              <div className="c-cluster">
                {canAct(p, today) && (
                  <Btn size="sm" variant="primary" onClick={() => { setError(null); setConfirming(p) }}>
                    {confirmLabel(p.kind)}
                  </Btn>
                )}
                {canReport(p, today) && (
                  <Btn size="sm" variant="secondary"
                    onClick={() => { setError(null); setReason(reasonsFor(p.kind)[0]); setDetail(''); setReporting(p) }}>
                    Report a problem
                  </Btn>
                )}
                {p.state === 'disputed' && p.dispute_status !== 'resolved' && (
                  <Btn size="sm" variant="tertiary" loading={busy} onClick={() => void doWithdraw(p)}>
                    Withdraw the problem
                  </Btn>
                )}
              </div>
            )}
          </div>
        )
      })}
      {said && <p role="status" className="c-text-sm c-text-success">{said}</p>}
      {error && !confirming && !reporting && <p role="alert" className="c-text-sm c-text-danger">{error}</p>}

      <ConfirmDialog
        open={!!confirming}
        onClose={() => setConfirming(null)}
        onConfirm={() => void doConfirm()}
        title={confirming ? confirmLabel(confirming.kind) : ''}
        message={confirming
          ? `Confirm that ${confirming.order_ref} from ${seller(confirming)} ${confirming.kind === 'shipped' ? 'arrived' : 'is working'} as described. ${seller(confirming)} will then be paid, and a later problem goes through a refund request.${error ? ` ${error}` : ''}`
          : ''}
        confirmLabel="Yes, pay the seller"
      />

      <Dialog
        open={!!reporting}
        onClose={() => setReporting(null)}
        title="Report a problem"
        description={reporting ? `${reporting.order_ref} from ${seller(reporting)}. The marketplace decides, and the seller is not paid until it does.` : undefined}
        footer={
          <div className="c-cluster c-justify-end">
            <Btn variant="secondary" onClick={() => setReporting(null)}>Cancel</Btn>
            <Btn variant="primary" loading={busy} onClick={() => void doReport()}>Report it</Btn>
          </div>
        }
      >
        {reporting && (
          <div className="c-stack">
            <fieldset className="c-field">
              <legend className="c-field__label">What is wrong</legend>
              <div className="c-vstack c-vstack--tight">
                {reasonsFor(reporting.kind).map(r => (
                  <label key={r} className="c-cluster c-items-center">
                    <input type="radio" name="protection-reason" value={r} checked={reason === r}
                      onChange={() => setReason(r)} />
                    {REASON_LABEL[r]}
                  </label>
                ))}
              </div>
              <div className="c-field__hint">A change of mind or a duplicate charge is a refund request instead.</div>
            </fieldset>
            <div className="c-field">
              <label className="c-field__label" htmlFor="protection-detail">Say what happened</label>
              <textarea id="protection-detail" className="c-input" rows={3} value={detail}
                onChange={e => setDetail(e.target.value)} />
              <div className="c-field__hint">At least six words. You can add photos to the case once it is raised.</div>
              {error && <span role="alert" className="c-field__error">{error}</span>}
            </div>
          </div>
        )}
      </Dialog>
    </section>
  )
}
