/* Commission by category (spec 23): one seller's agreed plan per category, and
 * what is waiting. The same table on three screens:
 *
 *   operator  Partners › a seller: propose, withdraw, confirm on the seller's
 *             behalf (with a note), history.
 *   desk      the Agreements gate of the onboarding journey: the same, plus
 *             what keeps the gate from clearing and the waiver.
 *   seller    Settlement plan and the onboarding view: Accept.
 *
 * Before 20261213100000 is applied the reads come back missing and the panel
 * renders nothing, so each screen is as it was.
 *
 * "Rate now" is what this category's lines settle at today: the agreed
 * plan's ladder rate under an agreement, the recorded rate for a carried-over
 * or fallback category. Every proposal shows its rate effect at the seller's
 * trailing twelve-month gross.
 */
import { useCallback, useEffect, useState } from 'react'
import {
  SectionCard, Table, Td, RowActions, Btn, Modal, FormField, TextArea, TextInput, Select, FieldRow,
  ConfirmDialog, EmptyState, toast, fmtDate, fmtDateTime,
} from './operator/shared'
import { Drawer } from './ui/Drawer'
import { StatusBadge } from './ui/StatusBadge'
import { Callout } from './OnboardingJourney'
import {
  loadCategoryPlans, proposePlan, withdrawProposal, acceptProposal, waiveAgreements, confirmWaiver, revokeWaiver,
} from '../lib/commissionRepo'
import type { CategoryPlansBook, Got } from '../lib/commissionRepo'
import { categoryLines, stateLabel, missingAgreements, plansFor, ladderText, round2 } from '../lib/commissionPlans'
import { rateAt } from '../lib/partnerCommerce'
import { acceptResellerPlan, loadResellerPlans } from '../lib/resellerRepo'
import type { ResellerPlanRow } from '../lib/resellerRepo'
import type { CategoryLine, CategoryPlanRow } from '../lib/commissionPlans'

export type PanelMode = 'operator' | 'desk' | 'seller'

export function CategoryPlansPanel({ partnerId, mode, onChanged }: {
  partnerId: string
  mode: PanelMode
  /** Called after a write, for screens that show something derived from it. */
  onChanged?: () => void
}) {
  const [book, setBook] = useState<Got<CategoryPlansBook> | null>(null)
  const [proposing, setProposing] = useState<{ categoryId: string | null } | null>(null)
  const [history, setHistory] = useState<string | null>(null)
  const [withdrawing, setWithdrawing] = useState<CategoryPlanRow | null>(null)
  const [behalf, setBehalf] = useState<CategoryPlanRow | null>(null)
  const [accepting, setAccepting] = useState<CategoryPlanRow | null>(null)
  const [waiving, setWaiving] = useState(false)
  const [revoking, setRevoking] = useState(false)

  const load = useCallback(async () => { setBook(await loadCategoryPlans(partnerId)) }, [partnerId])
  useEffect(() => {
    let live = true
    void loadCategoryPlans(partnerId).then(b => { if (live) setBook(b) })
    return () => { live = false }
  }, [partnerId])

  if (!book) return <p role="status" className="c-sub">Loading commission by category…</p>
  if (!book.ok) {
    if (book.missing) return null
    return <Callout tone="danger" title="Commission by category did not load">{book.error}</Callout>
  }

  const b = book.value
  const catName = (id: string) => b.categories.find(c => c.id === id)?.name ?? id
  const planName = (id: string | null | undefined) => (id ? b.plans.find(p => p.id === id)?.name ?? id : '—')
  const lines = categoryLines({
    requested: b.requested, rows: b.rows, plans: b.plans,
    order: b.categories.map(c => ({ id: c.id, sort_order: c.sort_order ?? 0 })),
    ownPlanId: b.ownPlanId, volume: b.volume, recorded: b.recorded,
  })
  const gross = b.volume === null ? null : `$${Math.round(b.volume).toLocaleString('en-US')}`
  /** "11% now → 9% at $250,000 trailing gross": what a proposal does to this category. */
  const effect = (l: CategoryLine) => l.pendingRate === null ? ''
    : `${l.rateNow === null ? '—' : `${l.rateNow}%`} now → ${l.pendingRate}%${gross ? ` at ${gross} trailing twelve-month gross` : ''}`
  const missing = missingAgreements(lines, b.requested)
  const waiting = lines.filter(l => l.pending).length
  const operator = mode !== 'seller'

  const after = async (res: Got<unknown>, ok: string) => {
    if (!res.ok) { toast(res.error, 'error'); return false }
    toast(ok)
    await load()
    onChanged?.()
    return true
  }

  const actionsFor = (l: CategoryLine) => {
    const label = catName(l.categoryId)
    if (!operator) {
      return l.pending
        ? [{ id: 'accept', label: 'Accept', variant: 'primary' as const, srOnly: label, onClick: () => setAccepting(l.pending) }]
        : []
    }
    return [
      { id: 'propose', label: l.pending ? 'Propose another' : 'Propose', variant: 'secondary' as const, srOnly: label,
        onClick: () => setProposing({ categoryId: l.categoryId }) },
      l.pending && { id: 'withdraw', label: 'Withdraw proposal', srOnly: label, onClick: () => setWithdrawing(l.pending) },
      l.pending && { id: 'behalf', label: 'Accept on the seller\'s behalf', srOnly: label, onClick: () => setBehalf(l.pending) },
      { id: 'history', label: 'History', srOnly: label, onClick: () => setHistory(l.categoryId) },
    ]
  }
  const showActions = operator || waiting > 0

  return (
    <>
    <SectionCard
      title="Commission by category"
      subtitle={mode === 'seller'
        ? 'The plan agreed for each category you sell in. A category without one settles on your plan.'
        : 'One agreed plan per category. A category without one settles on the seller\'s own plan.'}
      action={operator ? <Btn size="sm" variant="secondary" onClick={() => setProposing({ categoryId: null })}>Propose a plan</Btn> : undefined}
    >
      <div className="c-comm__body">
        {mode === 'seller' && waiting > 0 && (
          <Callout tone="warning" title={`${waiting} proposal${waiting === 1 ? '' : 's'} waiting for you`}>
            The marketplace has proposed a commission plan. Your current plan carries on until you accept; nothing
            changes if you do not.
          </Callout>
        )}
        {operator && b.unmatched.length > 0 && (
          <Callout tone="danger" title="The application names a category that does not exist">
            It asks for {b.unmatched.map(u => `“${u}”`).join(', ')}, which matches no category on the marketplace.
            Agreements cannot clear until the application's categories are corrected.
          </Callout>
        )}
        {mode === 'desk' && (b.waiver ? (
          <Callout tone={b.waiver.confirmed_at ? 'info' : 'warning'}
            title={b.waiver.confirmed_at ? 'The commission agreement was waived' : 'A waiver is waiting for a second operator'}>
            {b.waiver.reason} · asked for by {b.waiver.waived_by}, {fmtDateTime(b.waiver.waived_at)}
            {b.waiver.confirmed_at && ` · confirmed by ${b.waiver.confirmed_by}, ${fmtDateTime(b.waiver.confirmed_at)}`}
          </Callout>
        ) : missing.length > 0 ? (
          <Callout tone="warning" title="Agreements cannot clear yet">
            No plan is accepted for {missing.map(catName).join(', ')}. Propose one for each category and have the
            seller accept it, or accept on their behalf with a note. A waiver needs a reason and a second operator
            to confirm it, and is audited.
          </Callout>
        ) : b.requested.length > 0 ? (
          <Callout tone="success">Every requested category has an accepted plan.</Callout>
        ) : null)}

        {lines.length === 0 ? (
          <EmptyState message={mode === 'seller' ? 'No category has a plan of its own yet' : 'No category is requested or agreed yet'} />
        ) : (
          <Table headers={['Category', 'Plan', 'Rate now', 'State', 'Agreed', 'Pending proposal', ...(showActions ? ['Actions'] : [])]}>
            {lines.map(l => {
              const s = stateLabel(l)
              return (
                <tr key={l.categoryId}>
                  <Td kind="text"><strong>{catName(l.categoryId)}</strong></Td>
                  <Td kind="text">
                    {l.plan ? <>{l.plan.name}<div className="c-sub">
                      {l.plan.id}{l.fallback ? ' · seller\'s plan' : ''}
                      {l.planIsFor && ` · carried over; the plan is for ${catName(l.planIsFor)}`}
                    </div></> : '—'}
                  </Td>
                  <Td kind="num">
                    {l.rateNow === null ? '—' : `${l.rateNow}%`}
                    {l.rateNow !== null && <div className="c-sub">{l.agreed ? 'agreed ladder' : 'as recorded'}</div>}
                  </Td>
                  <Td kind="status"><StatusBadge tone={s.tone}>{s.text}</StatusBadge></Td>
                  <Td kind="text">
                    {l.current?.accepted_at
                      ? <>{fmtDate(l.current.accepted_at)}<div className="c-sub">{l.current.accepted_by}{l.current.accepted_on_behalf ? ' (on the seller\'s behalf)' : ''}</div></>
                      : '—'}
                  </Td>
                  <Td kind="text">
                    {l.pending && l.pendingPlan
                      ? <>{l.pendingPlan.name}
                          <div className="c-sub">{effect(l)}</div>
                          <div className="c-sub">{ladderText(l.pendingPlan)} · {l.pending.effective_from ? `from ${fmtDate(l.pending.effective_from)}` : 'from the day Agreements clears'}</div></>
                      : '—'}
                  </Td>
                  {showActions && <Td><RowActions label={catName(l.categoryId)} actions={actionsFor(l)} /></Td>}
                </tr>
              )
            })}
          </Table>
        )}

        {mode === 'desk' && (
          <div className="c-comm__row">
            {!b.waiver && missing.length > 0 && (
              <Btn size="sm" variant="tertiary" onClick={() => setWaiving(true)}>Record a waiver</Btn>
            )}
            {b.waiver && !b.waiver.confirmed_at && (
              <Btn size="sm" variant="secondary"
                title="A second operator confirms it; the operator who asked cannot."
                onClick={() => { void confirmWaiver(partnerId).then(r => after(r, 'Waiver confirmed')) }}>
                Confirm the waiver
              </Btn>
            )}
            {b.waiver && <Btn size="sm" variant="tertiary" onClick={() => setRevoking(true)}>Revoke the waiver</Btn>}
          </div>
        )}
      </div>

      {proposing && (
        <ProposeDrawer book={b} categoryId={proposing.categoryId} catName={catName}
          rateNowOf={id => lines.find(l => l.categoryId === id)?.rateNow
            ?? (b.recorded[id] ?? b.plans.find(p => p.id === b.ownPlanId)?.base_rate ?? null)}
          onClose={() => setProposing(null)}
          onDone={async (res, text) => { if (await after(res, text)) setProposing(null) }} />
      )}
      {history && (
        <HistoryDrawer rows={b.rows.filter(r => r.category_id === history)} title={`History of ${catName(history)}`}
          planName={planName} onClose={() => setHistory(null)} />
      )}
      {withdrawing && (
        <NoteModal title={`Withdraw the proposal for ${catName(withdrawing.category_id)}`}
          intro={`${planName(withdrawing.plan_id)} is no longer offered. The seller sees your note.`}
          label="Why" confirm="Withdraw proposal"
          onClose={() => setWithdrawing(null)}
          onSubmit={async note => { if (await after(await withdrawProposal(withdrawing.id, note), 'Proposal withdrawn')) setWithdrawing(null) }} />
      )}
      {behalf && (
        <NoteModal title={`Accept ${planName(behalf.plan_id)} for the seller`}
          intro="For a plan the seller agreed offline. Your note says how and is kept with the agreement and in the audit log."
          label="How the seller agreed" confirm="Accept on their behalf"
          placeholder="e.g. Countersigned commission schedule received by email on 4 Dec 2026."
          onClose={() => setBehalf(null)}
          onSubmit={async note => { if (await after(await acceptProposal(behalf.id, note), 'Accepted on the seller\'s behalf')) setBehalf(null) }} />
      )}
      {waiving && (
        <NoteModal title="Waive the commission agreement"
          intro="Once a second operator confirms it, Agreements can clear without an accepted plan for every category. Categories without one settle on the seller's own plan."
          label="Reason" confirm="Record the waiver"
          onClose={() => setWaiving(false)}
          onSubmit={async reason => { if (await after(await waiveAgreements(partnerId, reason), 'Waiver recorded; a second operator confirms it')) setWaiving(false) }} />
      )}
      {revoking && (
        <NoteModal title="Revoke the commission waiver"
          intro="Agreements then needs an accepted plan for every requested category again."
          label="Why" confirm="Revoke the waiver"
          onClose={() => setRevoking(false)}
          onSubmit={async reason => { if (await after(await revokeWaiver(partnerId, reason), 'Waiver revoked')) setRevoking(false) }} />
      )}
      <ConfirmDialog open={accepting !== null} onClose={() => setAccepting(null)}
        onConfirm={() => { if (accepting) void acceptProposal(accepting.id, null).then(r => after(r, 'Plan accepted')) }}
        title={`Accept ${planName(accepting?.plan_id)}?`}
        message={accepting
          ? `${catName(accepting.category_id)} will settle on ${planName(accepting.plan_id)} (${ladderText(b.plans.find(p => p.id === accepting.plan_id) ?? { tiers: [], base_rate: 0 })}) ${accepting.effective_from ? `from ${fmtDate(accepting.effective_from)}, or today if that has passed` : 'from the day your Agreements gate clears'}. ${(() => { const l = lines.find(x => x.categoryId === accepting.category_id); return l ? `At your current volume: ${effect(l)}. ` : '' })()}Your acceptance is recorded with your name and the time.`
          : ''}
        confirmLabel="Accept plan" />
    </SectionCard>
    <ResellerCommissionTable partnerId={partnerId} operator={operator} />
    </>
  )
}

/* Spec 35: the payout plans agreed with a partner that holds the reseller
   role, beside its take plans. Nothing shows for a partner without the role,
   or before the migration. */
function ResellerCommissionTable({ partnerId, operator }: { partnerId: string; operator: boolean }) {
  const [rows, setRows] = useState<ResellerPlanRow[] | null>(null)
  const load = useCallback(async () => { setRows(await loadResellerPlans(partnerId)) }, [partnerId])
  useEffect(() => { void load() }, [load])
  if (!rows || rows.length === 0) return null
  return (
    <SectionCard title="Reseller commission"
      subtitle={operator ? 'What the marketplace pays this partner on sales it brings, out of its own commission.' : 'What you earn on sales you bring. Your seller plans above are unchanged.'}>
      <Table headers={['Category', 'Plan', 'From', 'State', 'Actions']}>
        {rows.map(r => (
          <tr key={r.id}>
            <Td kind="text">{r.category_id ?? 'All categories'}</Td>
            <Td kind="id">{r.plan_id}</Td>
            <Td kind="date">{r.effective_from ? fmtDate(r.effective_from) : '—'}</Td>
            <Td kind="status"><StatusBadge tone={r.state === 'accepted' ? 'success' : r.state === 'proposed' ? 'warning' : 'neutral'}>{r.state}{r.accepted_on_behalf ? ' (on behalf)' : ''}</StatusBadge></Td>
            <Td>{!operator && r.state === 'proposed'
              ? <RowActions label={r.plan_id} actions={[{ id: 'accept', label: 'Accept', variant: 'primary', onClick: async () => {
                  const res = await acceptResellerPlan(r.id)
                  if (res.ok) { toast('Plan accepted'); await load() } else toast(res.reason, 'error')
                } }]} />
              : null}</Td>
          </tr>
        ))}
      </Table>
    </SectionCard>
  )
}

/* ------------------------------------------------------------ propose -- */

function ProposeDrawer({ book, categoryId, catName, rateNowOf, onClose, onDone }: {
  book: CategoryPlansBook
  categoryId: string | null
  catName: (id: string) => string
  /** What the category settles at today, for the rate effect. */
  rateNowOf: (categoryId: string) => number | null
  onClose: () => void
  onDone: (res: Got<unknown>, text: string) => Promise<void>
}) {
  const [category, setCategory] = useState(categoryId ?? book.categories[0]?.id ?? '')
  const fitting = plansFor(category, book.plans)
  const [planId, setPlanId] = useState(fitting[0]?.id ?? '')
  const [effective, setEffective] = useState(new Date().toISOString().slice(0, 10))
  const [note, setNote] = useState('')
  const [saving, setSaving] = useState(false)
  const chosen = fitting.find(p => p.id === planId) ?? null

  const pickCategory = (id: string) => {
    setCategory(id)
    setPlanId(plansFor(id, book.plans)[0]?.id ?? '')
  }

  const submit = async () => {
    if (!chosen) return
    setSaving(true)
    const res = await proposePlan({ partnerId: book.partnerId, categoryId: category, planId: chosen.id, effective, note })
    setSaving(false)
    await onDone(res, `${chosen.name} proposed for ${catName(category)}`)
  }

  return (
    <Drawer open onClose={onClose} title="Propose a commission plan"
      description="The seller accepts it in their console. Until they do, the current plan carries on."
      footer={<>
        <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
        <Btn size="sm" loading={saving} disabled={!chosen} onClick={() => { void submit() }}>Propose</Btn>
      </>}>
      <FormField label="Category" required>
        <Select value={category} disabled={categoryId !== null} onChange={e => pickCategory(e.target.value)}>
          {book.categories.map(c => <option key={c.id} value={c.id}>{c.name}</option>)}
        </Select>
      </FormField>
      {fitting.length === 0 ? (
        <Callout tone="warning">No plan fits {catName(category)}. Add one under Partners › Commission plans first.</Callout>
      ) : (
        <FormField label="Plan" required hint="Plans for this category and plans for every category. Retired plans and older versions are not offered.">
          <Select value={planId} onChange={e => setPlanId(e.target.value)}>
            {fitting.map(p => <option key={p.id} value={p.id}>{p.name} ({p.id})</option>)}
          </Select>
        </FormField>
      )}
      {chosen && (
        <div className="c-comm__ladder" aria-label="Rate ladder">
          <div className="c-field__label">{chosen.model}</div>
          <ul>
            {chosen.tiers.map(t => (
              <li key={t.from}>{t.from === 0 ? 'From the first sale' : `From $${t.from.toLocaleString('en-US')} trailing twelve-month gross`}: <strong>{t.rate}%</strong></li>
            ))}
          </ul>
          <p className="c-sub">Fees: {chosen.fees} · {chosen.cycle} · hold {chosen.hold}</p>
          <p className="c-sub" aria-label="Rate effect">
            At this seller's trailing twelve-month gross{book.volume === null ? '' : ` ($${Math.round(book.volume).toLocaleString('en-US')})`}:{' '}
            {rateNowOf(category) === null ? '—' : `${rateNowOf(category)}%`} now → <strong>{round2(rateAt(chosen, book.volume ?? 0))}%</strong>
          </p>
        </div>
      )}
      <FieldRow className="c-field-row--form">
        <FormField label="Effective from" compact>
          <TextInput type="date" value={effective} min={new Date().toISOString().slice(0, 10)} onChange={e => setEffective(e.target.value)} />
        </FormField>
      </FieldRow>
      <p className="c-field__hint">Today or later. During onboarding the plan takes effect the day Agreements clears instead.</p>
      <FormField label="Note" hint="Optional. Shown to the seller with the proposal.">
        <TextArea rows={3} value={note} onChange={e => setNote(e.target.value)} />
      </FormField>
    </Drawer>
  )
}

/* ------------------------------------------------------------ history -- */

function HistoryDrawer({ rows, title, planName, onClose }: {
  rows: CategoryPlanRow[]
  title: string
  planName: (id: string) => string
  onClose: () => void
}) {
  return (
    <Drawer open onClose={onClose} title={title} description="Every proposal for this category, newest first.">
      {rows.length === 0 ? <p className="c-sub">Nothing has been proposed for this category.</p> : (
        <ul className="c-comm__history">
          {rows.map(r => (
            <li key={r.id}>
              <strong>{planName(r.plan_id)}</strong> · {r.state}
              <div className="c-sub">
                Proposed {fmtDateTime(r.proposed_at)}{r.proposed_by ? ` by ${r.proposed_by}` : ''}
                {r.accepted_at && ` · accepted ${fmtDateTime(r.accepted_at)} by ${r.accepted_by ?? '—'}${r.accepted_on_behalf ? ' on the seller\'s behalf' : ''}`}
                {r.effective_from && ` · effective ${fmtDate(r.effective_from)}`}
                {r.ended_at && ` · ended ${fmtDate(r.ended_at)}`}
                {r.withdrawn_at && ` · withdrawn ${fmtDateTime(r.withdrawn_at)}`}
              </div>
              {(r.note || r.accept_note || r.withdraw_note) && (
                <div className="c-sub">{[r.note, r.accept_note, r.withdraw_note].filter(Boolean).join(' · ')}</div>
              )}
            </li>
          ))}
        </ul>
      )}
    </Drawer>
  )
}

/* -------------------------------------------------------- note modal -- */

function NoteModal({ title, intro, label, confirm, placeholder, onClose, onSubmit }: {
  title: string; intro: string; label: string; confirm: string; placeholder?: string
  onClose: () => void; onSubmit: (note: string) => Promise<void>
}) {
  const [note, setNote] = useState('')
  const [busy, setBusy] = useState(false)
  return (
    <Modal open onClose={onClose} title={title}
      footer={<>
        <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
        <Btn size="sm" loading={busy} disabled={!note.trim()}
          onClick={() => { setBusy(true); void onSubmit(note.trim()).finally(() => setBusy(false)) }}>{confirm}</Btn>
      </>}>
      <p className="c-modal__message">{intro}</p>
      <FormField label={label} required>
        <TextArea rows={3} value={note} placeholder={placeholder} onChange={e => setNote(e.target.value)} />
      </FormField>
    </Modal>
  )
}
