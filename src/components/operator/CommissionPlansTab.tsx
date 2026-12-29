/* Operator › Partners › Commission plans (spec 23). Every plan by category,
 * with its rate ladder and how many sellers are on it. New plan and Edit open
 * a drawer. A change to the base rate, the ladder or the model of a plan in
 * use is saved as a new version, which the sellers on the old one are
 * offered; any other change is made in place. "In use" is the database's own
 * rule (`commission_plan_in_use`: a seller's plan, any agreement, or a
 * statement settled on it). Retire, never delete.
 */
import { useCallback, useEffect, useState } from 'react'
import {
  Btn, Table, Td, RowActions, FormField, TextInput, TextArea, Select, FieldRow, Modal, EmptyState, FilterBar,
  toast, fmtDateTime,
} from './shared'
import { Drawer } from '../ui/Drawer'
import { StatusBadge } from '../ui/StatusBadge'
import { Callout } from '../OnboardingJourney'
import { loadPlansBook, savePlan, retirePlan, planInUse } from '../../lib/commissionRepo'
import type { PlansBook, Got } from '../../lib/commissionRepo'
import { formFrom, readPlanForm, ladderText, sellersOnPlan, newerVersion, rateAffecting, kindOf, KIND_LABEL } from '../../lib/commissionPlans'
import type { ManagedPlan, PlanForm, PlanKind } from '../../lib/commissionPlans'

export function CommissionPlansTab() {
  const [book, setBook] = useState<Got<PlansBook> | null>(null)
  const [editing, setEditing] = useState<{ plan: ManagedPlan | null } | null>(null)
  const [retiring, setRetiring] = useState<ManagedPlan | null>(null)
  const [showOld, setShowOld] = useState(false)
  /* Spec 35: take plans (sellers) and payout plans (resellers). */
  const [kind, setKind] = useState<'' | PlanKind>('')

  const load = useCallback(async () => { setBook(await loadPlansBook()) }, [])
  useEffect(() => {
    let live = true
    void loadPlansBook().then(b => { if (live) setBook(b) })
    return () => { live = false }
  }, [])

  if (!book) return <p role="status" className="c-sub">Loading the commission plans…</p>
  if (!book.ok) {
    return book.missing
      ? <Callout tone="info" title="Commission plans are not managed here yet">
          The migration that lets the operator add, version and retire plans (20261213100000) has not been applied.
          Each seller's plan still shows on their record.
        </Callout>
      : <Callout tone="danger" title="The commission plans did not load">{book.error}</Callout>
  }

  const b = book.value
  const catName = (id: string | null) => (id ? b.categories.find(c => c.id === id)?.name ?? id : 'Every category')
  const rank = (id: string | null) => (id ? b.categories.find(c => c.id === id)?.sort_order ?? 998 : 999)
  const current = (p: ManagedPlan) => !p.retired_at && !newerVersion(p, b.plans)
  const shown = b.plans
    .filter(p => showOld || current(p))
    .filter(p => kind === '' || kindOf(p) === kind)
    .sort((x, y) => rank(x.category_id) - rank(y.category_id) || x.sort_order - y.sort_order || x.id.localeCompare(y.id))
  const hidden = b.plans.length - b.plans.filter(current).length

  return (
    <>
      <FilterBar ariaLabel="Plan actions"
        summary={`${b.plans.filter(current).length} offered${hidden ? ` · ${hidden} retired or superseded` : ''}`}
        actions={<>
          {hidden > 0 && <Btn variant="tertiary" size="sm" onClick={() => setShowOld(v => !v)}>{showOld ? 'Hide retired and old versions' : 'Show retired and old versions'}</Btn>}
          <Btn onClick={() => setEditing({ plan: null })}>New plan</Btn>
        </>}>
        <Select aria-label="Kind" value={kind} onChange={e => setKind(e.target.value as '' | PlanKind)}>
          <option value="">Every kind</option>
          <option value="take">{KIND_LABEL.take}</option>
          <option value="payout">{KIND_LABEL.payout}</option>
        </Select>
      </FilterBar>

      {shown.length === 0 ? <EmptyState message="No commission plan yet" /> : (
        <Table headers={['Plan', 'Kind', 'Category', 'Model', 'Rate ladder', 'Sellers', 'State', 'Actions']}>
          {shown.map(p => {
            const newer = newerVersion(p, b.plans)
            const n = sellersOnPlan(p.id, b.rows, b.partners)
            return (
              <tr key={p.id}>
                <Td kind="text">
                  <strong>{p.name}</strong>
                  <div className="c-sub">{p.id}{p.supersedes ? ` · replaces ${p.supersedes}` : ''}</div>
                </Td>
                <Td kind="text" nowrap>{kindOf(p) === 'payout' ? `Payout · ${p.recurring_months ?? 12} months` : 'Take'}</Td>
                <Td kind="text" nowrap>{catName(p.category_id)}</Td>
                <Td kind="text" clamp>{p.model}</Td>
                <Td kind="text">{ladderText(p)}</Td>
                <Td kind="num">{n}</Td>
                <Td kind="status">
                  {p.retired_at ? <StatusBadge tone="neutral">Retired</StatusBadge>
                    : newer ? <StatusBadge tone="info">Superseded by {newer.id}</StatusBadge>
                    : <StatusBadge tone="success">Offered</StatusBadge>}
                  {p.retired_at && <div className="c-sub">{fmtDateTime(p.retired_at)}</div>}
                </Td>
                <Td>
                  <RowActions label={p.name} actions={current(p) ? [
                    { id: 'edit', label: 'Edit', variant: 'secondary', srOnly: p.name, onClick: () => setEditing({ plan: p }) },
                    { id: 'retire', label: 'Retire', variant: 'danger', srOnly: p.name, onClick: () => setRetiring(p) },
                  ] : []} />
                </Td>
              </tr>
            )
          })}
        </Table>
      )}

      {editing && (
        <PlanDrawer key={editing.plan?.id ?? 'new'} plan={editing.plan} book={b}
          onClose={() => setEditing(null)}
          onSaved={async text => { setEditing(null); toast(text); await load() }} />
      )}
      {retiring && (
        <RetireModal plan={retiring} sellers={sellersOnPlan(retiring.id, b.rows, b.partners)}
          onClose={() => setRetiring(null)}
          onDone={async text => { setRetiring(null); toast(text); await load() }} />
      )}
    </>
  )
}

function PlanDrawer({ plan, book, onClose, onSaved }: {
  plan: ManagedPlan | null; book: PlansBook
  onClose: () => void; onSaved: (text: string) => Promise<void>
}) {
  const [form, setForm] = useState<PlanForm>(() => formFrom(plan))
  const [tried, setTried] = useState(false)
  const [saving, setSaving] = useState(false)
  const [refusal, setRefusal] = useState<string | null>(null)
  /* The database's own rule, asked rather than guessed (it also counts
     statements). Until it answers, assume in use: the cautious wording. */
  const [inUse, setInUse] = useState<boolean>(plan !== null)
  useEffect(() => {
    if (!plan) return
    let live = true
    void planInUse(plan.id).then(r => { if (live && r.ok) setInUse(r.value === true) })
    return () => { live = false }
  }, [plan])
  const read = readPlanForm(form)
  /* A new version only when the rate moves on a plan in use. */
  const versions = plan !== null && inUse && read.ok && rateAffecting(plan, read.draft)

  const set = (patch: Partial<PlanForm>) => { setRefusal(null); setForm(f => ({ ...f, ...patch })) }
  const setTier = (i: number, patch: Partial<PlanForm['tiers'][number]>) =>
    set({ tiers: form.tiers.map((t, j) => (j === i ? { ...t, ...patch } : t)) })

  const save = async () => {
    setTried(true)
    if (!read.ok) return
    setSaving(true)
    const res = await savePlan(read.draft)
    setSaving(false)
    if (!res.ok) { setRefusal(res.error); return }
    const v = res.value
    await onSaved(v.unchanged ? 'Nothing changed.'
      : v.versioned ? `Saved as ${v.id}, a new version of ${v.from}. Offered to ${v.proposed} seller${v.proposed === 1 ? '' : 's'} on the old one.`
      : plan ? `${read.draft.name} was saved.` : `${read.draft.name} was added as ${v.id}.`)
  }

  return (
    <Drawer open onClose={onClose} title={plan ? `Edit ${plan.name}` : 'New commission plan'}
      description={plan && inUse
        ? 'This plan is in use. Changing the base rate, the ladder or the model makes a new version, offered to the sellers on this one, who stay on it until they accept. A change to the name, fees, cycle or hold is made in place.'
        : 'Offered to sellers in its category once saved.'}
      footer={<>
        <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
        <Btn size="sm" loading={saving} onClick={() => { void save() }}>{plan ? (versions ? 'Save as new version' : 'Save plan') : 'Add plan'}</Btn>
      </>}>
      <FormField label="Name" required>
        <TextInput value={form.name} maxLength={80} onChange={e => set({ name: e.target.value })} />
      </FormField>
      <FormField label="Kind" required hint={plan ? 'A plan keeps its kind.' : 'Take: what the marketplace takes from a seller. Payout: what it pays a reseller, out of its own commission.'}>
        <Select aria-label="Kind" value={form.kind ?? 'take'} disabled={plan !== null}
          onChange={e => set(e.target.value === 'payout' ? { kind: 'payout', recurring_months: form.recurring_months ?? '12' } : { kind: 'take', recurring_months: undefined })}>
          <option value="take">{KIND_LABEL.take}</option>
          <option value="payout">{KIND_LABEL.payout}</option>
        </Select>
      </FormField>
      {form.kind === 'payout' && (
        <FormField label="Recurring months" required hint="How many billed months of an attributed subscription earn, from its first (1 to 36).">
          <TextInput aria-label="Recurring months" type="number" inputMode="numeric" min={1} max={36} value={form.recurring_months ?? '12'}
            onChange={e => set({ recurring_months: e.target.value })} />
        </FormField>
      )}
      <FormField label="Category" required
        hint={plan && inUse
          ? 'Fixed while the plan is in use: sellers agreed to it for this category. Add a new plan for another category.'
          : undefined}>
        <Select value={form.category_id} disabled={plan !== null && inUse}
          onChange={e => set({ category_id: e.target.value })}>
          <option value="">Every category</option>
          {book.categories.map(c => <option key={c.id} value={c.id}>{c.name}</option>)}
        </Select>
      </FormField>
      <FormField label="Model" required hint='How the split works, in the seller’s words, for example "Commission on sale" or "Wholesale discount off list".'>
        <TextInput value={form.model} onChange={e => set({ model: e.target.value })} />
      </FormField>

      <div className="c-comm__ladder">
        <div className="c-field__label">Rate ladder</div>
        <p className="c-field__hint">The first step is the base rate. Each later step starts at a higher trailing twelve-month gross.</p>
        {form.tiers.map((t, i) => (
          <FieldRow key={i} className="c-field-row--form">
            <FormField label={i === 0 ? 'From (first sale)' : `From (step ${i + 1})`} compact>
              <TextInput type="number" inputMode="decimal" min={0} value={t.from} disabled={i === 0}
                onChange={e => setTier(i, { from: e.target.value })} />
            </FormField>
            <FormField label={i === 0 ? 'Base rate %' : 'Rate %'} compact>
              <TextInput type="number" inputMode="decimal" min={0} max={100} step="0.1" value={t.rate}
                onChange={e => setTier(i, { rate: e.target.value })} />
            </FormField>
            {i > 0 && (
              <Btn variant="tertiary" size="sm" onClick={() => set({ tiers: form.tiers.filter((_, j) => j !== i) })}>
                Remove<span className="sr-only"> step {i + 1}</span>
              </Btn>
            )}
          </FieldRow>
        ))}
        <Btn variant="secondary" size="sm" onClick={() => set({ tiers: [...form.tiers, { from: '', rate: '' }] })}>Add a step</Btn>
      </div>

      <FormField label="Fees" required hint="As the seller reads them, for example “Payment processing 1.9% + $0.20”.">
        <TextInput value={form.fees} onChange={e => set({ fees: e.target.value })} />
      </FormField>
      <FieldRow className="c-field-row--form">
        <FormField label="Payment fee %" compact>
          <TextInput type="number" inputMode="decimal" min={0} max={20} step="0.1" value={form.payment_fee_pct}
            onChange={e => set({ payment_fee_pct: e.target.value })} />
        </FormField>
        <FormField label="Flat fee per order" compact>
          <TextInput type="number" inputMode="decimal" min={0} max={100} step="0.01" value={form.payment_fee_flat}
            onChange={e => set({ payment_fee_flat: e.target.value })} />
        </FormField>
      </FieldRow>
      <FieldRow className="c-field-row--form">
        <FormField label="Cycle" required compact>
          <TextInput value={form.cycle} onChange={e => set({ cycle: e.target.value })} />
        </FormField>
        <FormField label="Hold" required compact>
          <TextInput value={form.hold} onChange={e => set({ hold: e.target.value })} />
        </FormField>
      </FieldRow>

      {tried && !read.ok && (
        <div role="alert"><Callout tone="danger" title="This cannot be saved yet">{read.error}</Callout></div>
      )}
      {refusal && (
        <div role="alert"><Callout tone="danger" title="The plan was not saved">{refusal}</Callout></div>
      )}
    </Drawer>
  )
}

function RetireModal({ plan, sellers, onClose, onDone }: {
  plan: ManagedPlan; sellers: number; onClose: () => void; onDone: (text: string) => Promise<void>
}) {
  const [note, setNote] = useState('')
  const [busy, setBusy] = useState(false)
  const [refusal, setRefusal] = useState<string | null>(null)
  const go = async () => {
    setBusy(true)
    const res = await retirePlan(plan.id, note.trim())
    setBusy(false)
    if (!res.ok) { setRefusal(res.error); return }
    await onDone(`${plan.name} retired${res.value.withdrawn ? `; ${res.value.withdrawn} waiting proposal${res.value.withdrawn === 1 ? '' : 's'} withdrawn` : ''}.`)
  }
  return (
    <Modal open onClose={onClose} title={`Retire ${plan.name}?`}
      footer={<>
        <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
        <Btn variant="danger" size="sm" loading={busy} disabled={!note.trim()} onClick={() => { void go() }}>Retire plan</Btn>
      </>}>
      <p className="c-modal__message">
        A retired plan is never offered again and any proposal still waiting on it is withdrawn.
        {sellers > 0 ? ` The ${sellers} seller${sellers === 1 ? '' : 's'} already on it keep it.` : ''}
      </p>
      <FormField label="Why" required>
        <TextArea rows={3} value={note} onChange={e => setNote(e.target.value)} />
      </FormField>
      {refusal && <div role="alert"><Callout tone="danger">{refusal}</Callout></div>}
    </Modal>
  )
}
