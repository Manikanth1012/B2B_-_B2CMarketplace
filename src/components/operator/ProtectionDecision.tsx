/* The decision on a dispute raised under buyer protection (spec 33): the items,
 * the refund per item (default full), the four outcomes and a required note.
 * Opened from Buyer protection › Disputed and from the Disputes desk, so a
 * protection case is only ever closed with its money. */
import { useEffect, useState } from 'react'
import { Btn, Drawer } from '../ui'
import { PageLoading } from '../ui/PageLoading'
import { Callout } from '../OnboardingJourney'
import { defaultRefunds, effectiveOutcome, OUTCOME_LABEL, refundPayload, refundProblem } from '../../lib/protection'
import type { Outcome, ScopeItem } from '../../lib/protection'
import { decideProtection, loadScopeItems } from '../../lib/protectionRepo'

const OUTCOMES: Outcome[] = ['upheld_seller', 'refunded', 'partial', 'redelivered']

const EFFECT: Record<Outcome, string> = {
  upheld_seller: 'The case is resolved and the sale is released to the seller: written and posted.',
  refunded: 'Every item is refunded in full to the way the buyer paid. Nothing is sold, so no commission and nothing posted.',
  partial: 'The amounts below are refunded; the sale is released with them applied, and commission is taken only on what the seller keeps.',
  redelivered: 'The seller sends it again and the buyer gets a fresh window. The payout stays held.',
}

export function ProtectionDecision({ protectionId, title, currency, onClose, onDecided }: {
  protectionId: string | null
  title: string
  currency: string
  onClose: () => void
  onDecided: () => void
}) {
  const [items, setItems] = useState<ScopeItem[] | null>(null)
  const [loadError, setLoadError] = useState<string | null>(null)
  const [outcome, setOutcome] = useState<Outcome>('upheld_seller')
  const [amounts, setAmounts] = useState<Record<string, number>>({})
  const [note, setNote] = useState('')
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState<string | null>(null)

  useEffect(() => {
    if (!protectionId) return
    let live = true
    setItems(null); setLoadError(null); setOutcome('upheld_seller'); setNote(''); setError(null)
    void loadScopeItems(protectionId).then(r => {
      if (!live) return
      if (r.ok) { setItems(r.value); setAmounts(defaultRefunds(r.value)) } else setLoadError(r.error)
    })
    return () => { live = false }
  }, [protectionId])

  const problem = items ? refundProblem(outcome, items, amounts) : null
  /* Every item in full is a refund in full (the database routes it so too). */
  const sent = items ? effectiveOutcome(outcome, items, amounts) : outcome

  async function decide() {
    if (!protectionId || !items) return
    if (!note.trim()) { setError('Say why. The buyer and the seller both read the decision.'); return }
    if (problem) { setError(problem); return }
    setBusy(true); setError(null)
    const r = await decideProtection(protectionId, sent, sent === 'partial' ? refundPayload(items, amounts) : null, note.trim())
    setBusy(false)
    if (!r.ok) { setError(r.error); return }
    onDecided()
  }

  return (
    <Drawer open={!!protectionId} onClose={onClose} title={title}
      description="Decide it here, so the money moves with the decision."
      footer={
        <div className="c-cluster c-justify-end">
          <Btn variant="secondary" onClick={onClose}>Cancel</Btn>
          <Btn variant="primary" loading={busy} disabled={!items} onClick={() => void decide()}>Record the decision</Btn>
        </div>
      }>
      {loadError ? <Callout tone="danger" title="The items did not load">{loadError}</Callout>
        : !items ? <PageLoading label="Loading the items…" />
        : (
          <div className="c-stack">
            <fieldset className="c-field">
              <legend className="c-field__label">Outcome</legend>
              <div className="c-vstack c-vstack--tight">
                {OUTCOMES.map(o => (
                  <label key={o} className="c-cluster c-items-center">
                    <input type="radio" name="protection-outcome" value={o} checked={outcome === o}
                      onChange={() => { setOutcome(o); setError(null) }} />
                    {OUTCOME_LABEL[o]}
                  </label>
                ))}
              </div>
              <div className="c-field__hint">{EFFECT[outcome]}</div>
            </fieldset>

            <div className="c-table-wrap">
              <table className="c-table">
                <thead><tr><th>Item</th><th className="c-right">Paid</th>{outcome === 'partial' && <th className="c-right">Refund</th>}</tr></thead>
                <tbody>
                  {items.map(i => (
                    <tr key={i.item_id}>
                      <td className="c-td">{i.product_name} × {i.quantity}</td>
                      <td className="c-td c-td--num">{currency} {i.total.toFixed(2)}</td>
                      {outcome === 'partial' && (
                        <td className="c-td c-td--num">
                          <input className="c-input" type="number" min={0} max={i.total} step="0.01"
                            aria-label={`Refund for ${i.product_name}`}
                            value={amounts[i.item_id] ?? 0}
                            onChange={e => setAmounts(a => ({ ...a, [i.item_id]: Number(e.target.value) }))} />
                        </td>
                      )}
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
            {outcome === 'partial' && problem && <span role="alert" className="c-field__error">{problem}</span>}
            {outcome === 'partial' && !problem && sent === 'refunded' && (
              <span role="status" className="c-field__hint">Every item is refunded in full, so this is recorded as a refund in full: nothing is sold and nothing is posted.</span>
            )}

            <div className="c-field">
              <label className="c-field__label" htmlFor="protection-note">Why <span className="c-field__req">*</span></label>
              <textarea id="protection-note" className="c-input" rows={3} value={note} onChange={e => setNote(e.target.value)} />
              <div className="c-field__hint">The buyer and the seller are both told.</div>
            </div>
            {error && <span role="alert" className="c-field__error">{error}</span>}
          </div>
        )}
    </Drawer>
  )
}
