/* Approving a category for a trading seller needs an agreed commission plan
 * for it (spec 23; the database refuses otherwise). So Approve asks for the
 * plan to propose first, and sends nothing to approve. Accepting the plan does
 * not open the category: once the seller accepts (or the operator accepts on
 * their behalf), the operator can approve it.
 */
import { useEffect, useState } from 'react'
import { Btn, Modal, FormField, Select, TextArea } from './shared'
import { Callout } from '../OnboardingJourney'
import { loadPlansBook, proposePlan } from '../../lib/commissionRepo'
import type { Got } from '../../lib/commissionRepo'
import { plansFor, ladderText } from '../../lib/commissionPlans'
import type { ManagedPlan } from '../../lib/commissionPlans'

export function ProposeBeforeApprove({ partnerId, partnerName, categoryId, categoryName, onClose, onDone }: {
  partnerId: string
  partnerName: string
  categoryId: string
  categoryName: string
  onClose: () => void
  onDone: (res: Got<unknown>, text: string) => Promise<void>
}) {
  const [plans, setPlans] = useState<ManagedPlan[] | null>(null)
  const [error, setError] = useState<string | null>(null)
  const [planId, setPlanId] = useState('')
  const [note, setNote] = useState('')
  const [busy, setBusy] = useState(false)

  useEffect(() => {
    let live = true
    void loadPlansBook().then(b => {
      if (!live) return
      if (!b.ok) { setError(b.error); return }
      const fit = plansFor(categoryId, b.value.plans)
      setPlans(fit)
      setPlanId(fit[0]?.id ?? '')
    })
    return () => { live = false }
  }, [categoryId])

  const chosen = plans?.find(p => p.id === planId) ?? null

  const submit = async () => {
    if (!chosen) return
    setBusy(true)
    const res = await proposePlan({ partnerId, categoryId, planId: chosen.id, effective: null, note })
    setBusy(false)
    await onDone(res, `${chosen.name} proposed for ${categoryName}. Once ${partnerName} accepts it (or you accept it on their behalf with a note), you can approve ${categoryName}.`)
  }

  return (
    <Modal open onClose={onClose} title={`Approve ${categoryName} for ${partnerName}`}
      footer={<>
        <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
        <Btn size="sm" loading={busy} disabled={!chosen} onClick={() => { void submit() }}>Propose the plan</Btn>
      </>}>
      <Callout tone="info">
        {partnerName} trades, so {categoryName} can be approved only with a commission plan agreed for it. Choose
        the plan to propose. Nothing is approved now: once the seller accepts the plan (or you accept it on their
        behalf), come back and approve {categoryName}. Accepting does not open it by itself.
      </Callout>
      {error && <Callout tone="danger" title="The plans did not load">{error}</Callout>}
      {plans && plans.length === 0 && (
        <Callout tone="warning">No plan fits {categoryName}. Add one under Partners › Commission plans first.</Callout>
      )}
      {plans && plans.length > 0 && (
        <FormField label="Commission plan to propose" required hint={chosen ? ladderText(chosen) : undefined}>
          <Select value={planId} onChange={e => setPlanId(e.target.value)}>
            {plans.map(p => <option key={p.id} value={p.id}>{p.name} ({p.id})</option>)}
          </Select>
        </FormField>
      )}
      <FormField label="Note" hint="Optional. Shown to the seller with the proposal.">
        <TextArea rows={3} value={note} onChange={e => setNote(e.target.value)} />
      </FormField>
    </Modal>
  )
}
