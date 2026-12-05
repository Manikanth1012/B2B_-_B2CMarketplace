import { useCallback, useEffect, useMemo, useState } from 'react'
import { ShieldAlert } from 'lucide-react'
import { BentoCard } from '../ui/BentoCard'
import { StatusBadge } from '../ui/StatusBadge'
import {
  Btn, ConfirmDialog, EmptyState, FieldRow, FilterBar, FormField, Modal, PageHeader, RowActions, Select, Table, Td,
  TextArea, TextInput, fmtDateTime,
} from './shared'
import { Tabs } from '../ui/Tabs'
import { Drawer } from '../ui/Drawer'
import { Toggle } from '../ui/Toggle'
import { Callout } from '../OnboardingJourney'
import { useMarket } from '../../lib/MarketContext'
import {
  decideHeldOrder, loadRiskBook, rescoreAccounts, restoreRiskRule, retireRiskRule, ruleHistory, saveRiskRule,
  setRiskBands, updateRiskRule,
} from '../../lib/riskRepo'
import type { AccountRiskRow, FlaggedRow, HeldRow, RiskBook, RuleChange, RuleRow, UnscoredRow } from '../../lib/riskRepo'
import {
  BAND_LABEL, CAP_MAX, COMPARATORS, COMPARATOR_LABEL, bandTone, capitalise, bandsProblem, changeLine, parseRuleValue, readRuleForm,
  reasonsLine, ruleEditProblem, rulePreview, ruleValueText,
} from '../../lib/risk'
import type { Bands, Comparator, RiskSignal, RuleForm } from '../../lib/risk'

/* Fraud and risk scoring (spec 13). Orders and accounts are scored by rules the
   marketplace tunes here. A risky order is held before it is fulfilled; this is
   where the marketplace releases it or cancels and refunds it. A buyer or seller
   is only ever told the order is being checked: never a score, never a rule.
   Before the migration the screen says it is not set up yet. */

type Tab = 'held' | 'flagged' | 'unscored' | 'accounts' | 'rules'
type Said = { ok: boolean; text: string } | null

const TAB_LABEL: Record<Tab, string> = {
  held: 'Held', flagged: 'Flagged', unscored: 'Not scored', accounts: 'Accounts', rules: 'Rules',
}

export function OperatorRisk() {
  const { fmtIn } = useMarket()
  const [book, setBook] = useState<RiskBook | null>(null)
  const [problem, setProblem] = useState<{ missing: boolean; error: string } | null>(null)
  const [tab, setTab] = useState<Tab>('held')
  const [said, setSaid] = useState<Said>(null)

  const reload = useCallback(async () => {
    const r = await loadRiskBook()
    if (r.ok) { setBook(r.value); setProblem(null) } else setProblem({ missing: r.missing, error: r.error })
  }, [])
  useEffect(() => { void reload() }, [reload])

  const counts: Record<Tab, number | null> = {
    held: book?.held.length ?? null,
    flagged: book?.flagged.length ?? null,
    unscored: book?.unscored?.length ?? null,
    accounts: book?.accounts.length ?? null,
    rules: book ? book.rules.filter(r => !r.retired_at).length : null,
  }

  return (
    <div className="op-risk">
      <PageHeader title="Risk"
        description="Orders and accounts are scored by the rules below. An order scoring at the hold threshold is held before it is fulfilled until the marketplace releases it or cancels and refunds it. Buyers and sellers are only told an order is being checked." />

      {problem?.missing && (
        <Callout tone="info" title="Risk scoring is not set up yet">
          This database does not score orders or accounts yet (the risk migration is not applied), so nothing is held and
          there is nothing to show.
        </Callout>
      )}
      {problem && !problem.missing && (
        <div role="alert" className="op-risk__error">Risk could not be read: {problem.error}</div>
      )}
      {!problem && !book && <p role="status" className="op-risk__note">Loading risk…</p>}

      {book && (
        <BentoCard as="article" headingLevel={2} title={tab === 'flagged' ? 'Flagged and decided' : TAB_LABEL[tab]}>
          <Tabs ariaLabel="Risk" panelIdPrefix="op-risk-panel-" value={tab}
            onChange={id => { setTab(id as Tab); setSaid(null) }}
            tabs={(Object.keys(TAB_LABEL) as Tab[]).map(t => ({ id: t, label: TAB_LABEL[t], count: counts[t] ?? undefined }))} />
          <div id={`op-risk-panel-${tab}`} role="tabpanel" aria-labelledby={`op-risk-panel-${tab}-tab`}>
            {said && (
              <p role={said.ok ? 'status' : 'alert'} className={said.ok ? 'op-risk__sent' : 'op-risk__refused'}>{said.text}</p>
            )}
            {tab === 'held' && <HeldTab rows={book.held} fmt={fmtIn} onSaid={setSaid} onChanged={reload} />}
            {tab === 'flagged' && <FlaggedTab rows={book.flagged} fmt={fmtIn} />}
            {tab === 'unscored' && <UnscoredTab rows={book.unscored ?? []} fmt={fmtIn} />}
            {tab === 'accounts' && <AccountsTab rows={book.accounts} onSaid={setSaid} onChanged={reload} />}
            {tab === 'rules' && <RulesTab book={book} onSaid={setSaid} onChanged={reload} />}
          </div>
        </BentoCard>
      )}
    </div>
  )
}

/* ------------------------------------------------------------------- held -- */

function HeldTab({ rows, fmt, onSaid, onChanged }: {
  rows: HeldRow[]; fmt: (n: number, c: string) => string
  onSaid: (s: Said) => void; onChanged: () => Promise<void>
}) {
  const [asking, setAsking] = useState<{ row: HeldRow; decision: 'release' | 'cancel' } | null>(null)
  const [note, setNote] = useState('')
  const [busy, setBusy] = useState(false)
  const [refusal, setRefusal] = useState<string | null>(null)
  /* Decided from this screen: gone from the list at once, before the re-read. */
  const [gone, setGone] = useState<Set<string>>(new Set())

  const close = () => { setAsking(null); setNote(''); setRefusal(null) }

  const confirm = async () => {
    if (!asking) return
    const text = note.trim()
    if (!text) { setRefusal('Say why. A decision on a held order needs a note.'); return }
    setBusy(true)
    setRefusal(null)
    const { row, decision } = asking
    const res = await decideHeldOrder(row.order_ref, decision, text)
    setBusy(false)
    if (!res.ok) {
      setRefusal(res.error)
      return
    }
    setGone(g => new Set(g).add(row.order_ref))
    onSaid({
      ok: true,
      text: decision === 'release' ? `${row.order_ref} was released.` : `${row.order_ref} was cancelled and refunded.`,
    })
    close()
    void onChanged()
  }

  const shown = rows.filter(r => !gone.has(r.order_ref))
  if (shown.length === 0) return <EmptyState icon={<ShieldAlert size={28} />} message="No order is being held." />

  return (
    <>
      <Table headers={['Order', 'Buyer', 'Amount', 'Score', 'Why', 'Scored', 'Actions']}>
        {shown.map(r => (
          <tr key={r.order_ref}>
            <Td kind="id"><strong className="c-mono">{r.order_ref}</strong></Td>
            <Td kind="text" clamp={2} title={r.buyer}>{r.buyer}</Td>
            <Td kind="num">{fmt(r.total, r.currency)}</Td>
            <Td kind="num"><StatusBadge tone={bandTone(r.band)}>{r.score}</StatusBadge></Td>
            <Td kind="text" clamp={2} style={{ maxWidth: '40ch' }} title={reasonsLine(r.reasons)}>{reasonsLine(r.reasons)}</Td>
            <Td kind="date">{fmtDateTime(r.scored_at)}</Td>
            <Td>
              <RowActions label={r.order_ref} actions={[
                { id: 'release', label: 'Release', variant: 'primary', srOnly: r.order_ref, onClick: () => setAsking({ row: r, decision: 'release' }) },
                { id: 'cancel', label: 'Cancel and refund', variant: 'danger', srOnly: r.order_ref, onClick: () => setAsking({ row: r, decision: 'cancel' }) },
              ]} />
            </Td>
          </tr>
        ))}
      </Table>

      <Modal open={asking !== null} onClose={close}
        title={asking?.decision === 'cancel' ? `Cancel and refund ${asking.row.order_ref}` : `Release ${asking?.row.order_ref ?? ''}`}
        footer={
          <>
            <Btn variant="secondary" size="sm" onClick={close}>Keep it held</Btn>
            <Btn variant={asking?.decision === 'cancel' ? 'danger' : 'primary'} size="sm"
              disabled={busy} onClick={() => { void confirm() }}>
              {busy ? 'Working…' : asking?.decision === 'cancel' ? 'Cancel and refund' : 'Release order'}
            </Btn>
          </>
        }>
        <p className="op-risk__sub op-risk__sub--flush">
          {asking?.decision === 'cancel'
            ? 'The order is cancelled and the buyer is refunded in full. The note is shown to the buyer on the refund, so it must not name a rule or a score. The seller never sees this order or its refunds.'
            : 'The order goes on to be fulfilled as if it had never been held. The note is kept with the decision.'}
        </p>
        <FormField label="Note" required>
          <TextArea rows={3} value={note} onChange={e => setNote(e.target.value)} />
        </FormField>
        {refusal && <p role="alert" className="op-risk__refused">{refusal}</p>}
      </Modal>
    </>
  )
}

/* ---------------------------------------------------------------- flagged -- */

function FlaggedTab({ rows, fmt }: { rows: FlaggedRow[]; fmt: (n: number, c: string) => string }) {
  if (rows.length === 0) return <EmptyState icon={<ShieldAlert size={28} />} message="No order was flagged or decided in the last 30 days." />
  return (
    <>
      <p className="op-risk__sub">
        Orders scored for review in the last 30 days, and held orders decided in the last 30 days (counted from the
        decision), with the decision.
      </p>
      <Table headers={['Order', 'Buyer', 'Amount', 'Score', 'Why', 'Scored', 'Order status', 'Decision']}>
        {rows.map(r => (
          <tr key={r.order_ref}>
            <Td kind="id"><strong className="c-mono">{r.order_ref}</strong></Td>
            <Td kind="text" clamp={2} title={r.buyer}>{r.buyer}</Td>
            <Td kind="num">{fmt(r.total, r.currency)}</Td>
            <Td kind="num"><StatusBadge tone={bandTone(r.band)}>{r.score}</StatusBadge></Td>
            <Td kind="text" clamp={2} style={{ maxWidth: '40ch' }} title={reasonsLine(r.reasons)}>{reasonsLine(r.reasons)}</Td>
            <Td kind="date">{fmtDateTime(r.scored_at)}</Td>
            <Td kind="text" nowrap>{r.status}</Td>
            <Td kind="text" style={{ maxWidth: '36ch' }}>
              {r.decision ? (
                <>
                  <strong>{r.decision === 'released' ? 'Released' : 'Cancelled and refunded'}</strong>
                  <div className="c-sub">
                    {r.decided_by ?? 'Marketplace'}{r.decided_at ? ` · ${fmtDateTime(r.decided_at)}` : ''}
                  </div>
                  {r.note && <div className="c-sub">{r.note}</div>}
                </>
              ) : <span className="c-sub">Not held</span>}
            </Td>
          </tr>
        ))}
      </Table>
    </>
  )
}

/* --------------------------------------------------------------- unscored -- */

/* A scoring fault never stops a paid checkout: the order is placed unscored
   and the fault is kept with it (20261128100000), so somebody can look. */
function UnscoredTab({ rows, fmt }: { rows: UnscoredRow[]; fmt: (n: number, c: string) => string }) {
  if (rows.length === 0) return <EmptyState icon={<ShieldAlert size={28} />} message="Every order paid for in the last 30 days was scored." />
  return (
    <>
      <p className="op-risk__sub">
        Orders paid for in the last 30 days that could not be scored. They were placed without a check; look at each
        one and at the fault.
      </p>
      <Table headers={['Order', 'Buyer', 'Amount', 'Order status', 'Fault', 'When']}>
        {rows.map(r => (
          <tr key={r.order_ref}>
            <Td kind="id"><strong className="c-mono">{r.order_ref}</strong></Td>
            <Td kind="text" clamp={2} title={r.buyer}>{r.buyer}</Td>
            <Td kind="num">{fmt(r.total, r.currency)}</Td>
            <Td kind="text" nowrap>{r.status}</Td>
            <Td kind="text" style={{ maxWidth: '48ch' }}><StatusBadge tone="danger">Not scored</StatusBadge> {r.fault}</Td>
            <Td kind="date">{fmtDateTime(r.at)}</Td>
          </tr>
        ))}
      </Table>
    </>
  )
}

/* --------------------------------------------------------------- accounts -- */

function AccountsTab({ rows, onSaid, onChanged }: {
  rows: AccountRiskRow[]; onSaid: (s: Said) => void; onChanged: () => Promise<void>
}) {
  const [filter, setFilter] = useState<'all' | 'review' | 'high'>('all')
  const [busy, setBusy] = useState(false)
  const sorted = useMemo(() => [...rows].sort((a, b) => b.score - a.score), [rows])
  const shown = sorted.filter(r => filter === 'all' || r.band === filter)
  const n = (b: 'review' | 'high') => rows.filter(r => r.band === b).length

  const rescore = async () => {
    setBusy(true)
    onSaid(null)
    const res = await rescoreAccounts()
    setBusy(false)
    if (!res.ok) { onSaid({ ok: false, text: res.error }); return }
    const failed = res.value.failed ?? 0
    onSaid({ ok: true, text: `${res.value.scored} accounts scored, ${res.value.review} to review, ${res.value.high} high.`
      + (failed > 0 ? ` ${failed} could not be scored and keep their last score.` : '') })
    await onChanged()
  }

  return (
    <>
      <FilterBar ariaLabel="Account filters"
        actions={
          <Btn variant="secondary" disabled={busy} onClick={() => { void rescore() }}>
            {busy ? 'Scoring…' : 'Rescore now'}
          </Btn>
        }>
        <div role="group" aria-label="Show" className="c-chips">
          {([['all', `All (${rows.length})`], ['review', `Review (${n('review')})`], ['high', `High (${n('high')})`]] as const).map(([f, label]) => (
            <button key={f} type="button" aria-pressed={filter === f} className="c-chip" onClick={() => setFilter(f)}>{label}</button>
          ))}
        </div>
      </FilterBar>
      {shown.length === 0 ? (
        <EmptyState icon={<ShieldAlert size={28} />} message={rows.length === 0 ? 'No account has been scored yet.' : 'No account in that band.'} />
      ) : (
        <Table headers={['Account', 'Kind', 'Score', 'Band', 'Why', 'Scored']}>
          {shown.map(r => (
            <tr key={`${r.kind}:${r.id}`}>
              <Td kind="text" clamp={2} title={r.name}><strong>{r.name}</strong></Td>
              <Td kind="text" nowrap>{r.kind === 'business' ? 'Business' : 'Shopper'}</Td>
              <Td kind="num">{r.score}</Td>
              <Td kind="status"><StatusBadge tone={bandTone(r.band)}>{BAND_LABEL[r.band]}</StatusBadge></Td>
              <Td kind="text" clamp={2} style={{ maxWidth: '40ch' }} title={reasonsLine(r.reasons)}>{reasonsLine(r.reasons)}</Td>
              <Td kind="date">{fmtDateTime(r.scored_at)}</Td>
            </tr>
          ))}
        </Table>
      )}
    </>
  )
}

/* ------------------------------------------------------------------ rules -- */

/* Spec 22. A rule's switch saves at once; points and threshold save with the
   row's Save (built-in rules); a custom rule is added and edited in a drawer.
   Rules are retired, never deleted: reasons and the audit name them. Before
   20261205100000 the tab tunes the built-in rules as it always did, with no
   Add, Retire or History. */
function RulesTab({ book, onSaid, onChanged }: {
  book: RiskBook; onSaid: (s: Said) => void; onChanged: () => Promise<void>
}) {
  const editor = book.editor === true
  const signals = book.signals ?? []
  const live = book.rules.filter(r => !r.retired_at)
  const retired = book.rules.filter(r => !!r.retired_at)
  /* `rule` null: adding one. */
  const [editing, setEditing] = useState<{ rule: RuleRow | null } | null>(null)
  const [retiring, setRetiring] = useState<RuleRow | null>(null)
  const [history, setHistory] = useState<RuleRow | null>(null)
  const labelOf = (id: string) => book.rules.find(r => r.id === id)?.label ?? id

  const retire = async (rule: RuleRow) => {
    onSaid(null)
    const res = await retireRiskRule(rule.id, null)
    if (!res.ok) { onSaid({ ok: false, text: `${rule.label} was not retired: ${res.error}` }); return }
    onSaid({ ok: true, text: `${rule.label} was retired. It is off and no longer scores.` })
    await onChanged()
  }

  const restore = async (rule: RuleRow) => {
    onSaid(null)
    const res = await restoreRiskRule(rule.id)
    if (!res.ok) { onSaid({ ok: false, text: `${rule.label} was not restored: ${res.error}` }); return }
    onSaid({ ok: true, text: `${rule.label} was restored, switched off. Switch it on when it should score again.` })
    await onChanged()
  }

  return (
    <>
      {editor && (
        <FilterBar ariaLabel="Rule actions"
          actions={<Btn onClick={() => setEditing({ rule: null })}>Add rule</Btn>} />
      )}

      {(['order', 'account'] as const).map(kind => {
        const rows = live.filter(r => r.applies === kind)
        const on = rows.filter(r => r.enabled).length
        return (
          <section key={kind} aria-label={kind === 'order' ? 'Order rules' : 'Account rules'} className="op-risk__section">
            <h3 className="op-risk__h">{kind === 'order' ? 'Order rules' : 'Account rules'}</h3>
            <p className="op-risk__sub op-risk__sub--flush">{on} on, {rows.length - on} off</p>
            <Table headers={['Rule', 'Points', 'On', 'Threshold', 'Actions']}>
              {rows.map(r => (
                <RuleRowEditor key={r.id} rule={r} editor={editor} signal={signals.find(s => s.id === r.signal)}
                  onSaid={onSaid} onChanged={onChanged}
                  onEdit={() => setEditing({ rule: r })} onRetire={() => setRetiring(r)} onHistory={() => setHistory(r)} />
              ))}
            </Table>
            <BandsForm kind={kind} bands={book.bands[kind]} onSaid={onSaid} onChanged={onChanged} />
          </section>
        )
      })}

      {editor && retired.length > 0 && (
        <section aria-label="Retired rules" className="op-risk__section">
          <h3 className="op-risk__h">Retired rules</h3>
          <p className="op-risk__sub op-risk__sub--flush">
            Off and never scored. Scores they already gave still name them. A restored rule comes back switched off.
          </p>
          <Table headers={['Rule', 'Applies to', 'Retired', 'Actions']}>
            {retired.map(r => (
              <tr key={r.id}>
                <Td kind="text">
                  <strong>{r.label}</strong>
                  <div className="c-sub">{r.id}</div>
                </Td>
                <Td kind="text" nowrap>{r.applies === 'order' ? 'Orders' : 'Accounts'}</Td>
                <Td kind="date">
                  {fmtDateTime(r.retired_at ?? null)}
                  {r.retired_by && <div className="c-sub">{r.retired_by}</div>}
                </Td>
                <Td>
                  <RowActions label={r.label} actions={[
                    { id: 'restore', label: 'Restore', variant: 'secondary', srOnly: r.label, onClick: () => { void restore(r) } },
                    { id: 'history', label: 'History', srOnly: r.label, onClick: () => setHistory(r) },
                  ]} />
                </Td>
              </tr>
            ))}
          </Table>
        </section>
      )}

      <section aria-label="Recent changes" className="op-risk__section">
        <h3 className="op-risk__h">Recent changes</h3>
        {book.changes.length === 0 ? (
          <p className="op-risk__sub">No rule or band has been changed yet.</p>
        ) : (
          <ul className="op-risk__changes">
            {book.changes.map(c => (
              <li key={c.id}>{fmtDateTime(c.at)} · {changeLine(c, labelOf)}</li>
            ))}
          </ul>
        )}
      </section>

      <ConfirmDialog open={retiring !== null} onClose={() => setRetiring(null)}
        onConfirm={() => { if (retiring) void retire(retiring) }}
        title={`Retire ${retiring?.label ?? 'this rule'}?`}
        message={`${retiring?.label ?? 'The rule'} is switched off and no longer scores orders or accounts. Scores it already gave keep it as a reason, and you can restore it from Retired rules.`}
        confirmLabel="Retire rule" danger />

      {editing && (
        <RuleDrawer key={editing.rule?.id ?? 'new'} rule={editing.rule} signals={signals} rules={book.rules}
          onClose={() => setEditing(null)}
          onSaved={async text => { setEditing(null); onSaid({ ok: true, text }); await onChanged() }} />
      )}
      {history && <RuleHistoryDrawer rule={history} labelOf={labelOf} onClose={() => setHistory(null)} />}
    </>
  )
}

/** Add a custom rule, or edit one. The applies-to of a saved rule is fixed. */
function RuleDrawer({ rule, signals, rules, onClose, onSaved }: {
  rule: RuleRow | null; signals: RiskSignal[]; rules: RuleRow[]
  onClose: () => void; onSaved: (text: string) => Promise<void>
}) {
  const [form, setForm] = useState<RuleForm>(() => (rule ? {
    applies: rule.applies, label: rule.label, signal: rule.signal ?? '', comparator: rule.comparator ?? '',
    value: ruleValueText(rule.value), points: String(rule.points), per_each: rule.per_each === true,
    cap: rule.threshold === null ? '' : String(rule.threshold), enabled: rule.enabled,
  } : {
    applies: 'order', label: '', signal: '', comparator: '', value: '', points: '10', per_each: false, cap: '', enabled: true,
  }))
  const [tried, setTried] = useState(false)
  const [saving, setSaving] = useState(false)
  const [refusal, setRefusal] = useState<string | null>(null)

  const choices = signals.filter(s => s.applies === form.applies)
  const signal = choices.find(s => s.id === form.signal)
  const taken = rules.filter(r => !r.retired_at && r.applies === form.applies && r.id !== rule?.id).map(r => r.label)
  const read = readRuleForm(form, signals, taken, rule?.signal ?? null)
  const value = signal ? parseRuleValue(signal.type, form.comparator, form.value) : null
  const preview = rulePreview({
    points: form.points.trim() === '' ? null : Number(form.points),
    comparator: form.comparator,
    value: value?.ok ? value.value : undefined,
    per_each: form.per_each && signal?.counts === true,
    threshold: form.cap.trim() === '' ? null : Number(form.cap),
  }, signal)

  const set = (patch: Partial<RuleForm>) => { setRefusal(null); setForm(f => ({ ...f, ...patch })) }
  const pickSignal = (id: string) => {
    const s = signals.find(x => x.id === id)
    set({ signal: id, comparator: s ? COMPARATORS[s.type][0] : '', value: '', per_each: false, cap: '' })
  }

  const save = async () => {
    setTried(true)
    if (!read.ok) return
    setSaving(true)
    const res = await saveRiskRule(rule ? { ...read.draft, id: rule.id } : read.draft)
    setSaving(false)
    if (!res.ok) { setRefusal(res.error); return }
    await onSaved(rule ? `${read.draft.label} was saved.` : `${read.draft.label} was added.`)
  }

  return (
    <Drawer open onClose={onClose} title={rule ? `Edit ${rule.label}` : 'Add rule'}
      description="A rule adds its points when its signal meets the condition. Several rules that fire add up."
      footer={
        <>
          <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
          <Btn size="sm" loading={saving} onClick={() => { void save() }}>{rule ? 'Save rule' : 'Add rule'}</Btn>
        </>
      }>
      <FormField label="Applies to" required>
        <Select value={form.applies} disabled={rule !== null}
          onChange={e => set({ applies: e.target.value === 'account' ? 'account' : 'order', signal: '', comparator: '', value: '', per_each: false, cap: '' })}>
          <option value="order">Orders</option>
          <option value="account">Accounts</option>
        </Select>
      </FormField>
      <FormField label="Label" required hint="Shown as the reason on a score. Unique among the live rules.">
        <TextInput value={form.label} maxLength={80} onChange={e => set({ label: e.target.value })} />
      </FormField>
      <FormField label="Signal" required hint={signal?.meaning}>
        <Select value={form.signal} onChange={e => pickSignal(e.target.value)}>
          <option value="">Choose a signal</option>
          {choices.map(s => {
            /* Not recorded yet (channel): offered so the operator sees it is
               coming, but not choosable, unless the rule being edited has it. */
            const off = s.available === false && s.id !== rule?.signal
            return (
              <option key={s.id} value={s.id} disabled={off}>
                {capitalise(s.label)}{s.available === false ? ' (not recorded yet)' : ''}
              </option>
            )
          })}
        </Select>
      </FormField>
      {signal && (
        <>
          <FieldRow>
            <FormField label="Comparison" compact>
              <Select value={form.comparator} onChange={e => set({ comparator: e.target.value as Comparator })}>
                {COMPARATORS[signal.type].map(c => <option key={c} value={c}>{COMPARATOR_LABEL[c]}</option>)}
              </Select>
            </FormField>
            {signal.type !== 'boolean' && (
              <FormField label={signal.type === 'text' ? 'Values' : 'Value'} compact>
                <TextInput type={signal.type === 'number' ? 'number' : 'text'}
                  inputMode={signal.type === 'number' ? 'decimal' : undefined}
                  value={form.value} onChange={e => set({ value: e.target.value })} />
              </FormField>
            )}
          </FieldRow>
          {signal.type === 'text' && (
            <p className="c-field__hint">Separate several values with commas{signal.hint ? `, for example ${signal.hint}` : ''}.</p>
          )}
        </>
      )}
      <FormField label="Points" required hint="From −50 to 100. Negative points take off the score.">
        <TextInput type="number" inputMode="numeric" value={form.points} onChange={e => set({ points: e.target.value })} />
      </FormField>
      {signal?.counts && (
        <div className="op-risk__drawer-group">
          <Toggle label="Give the points for each one counted" checked={form.per_each}
            onChange={v => set({ per_each: v, cap: v ? form.cap : '' })} />
          {form.per_each && (
            <FormField label="Cap" hint={`Optional. A whole number from 1 to ${CAP_MAX}: the most points the rule adds or takes off, however many are counted.`}>
              <TextInput type="number" inputMode="numeric" step={1} min={1} max={CAP_MAX} value={form.cap}
                onChange={e => set({ cap: e.target.value })} />
            </FormField>
          )}
        </div>
      )}
      <div className="op-risk__drawer-group">
        <Toggle label="Switched on" checked={form.enabled} onChange={v => set({ enabled: v })} />
      </div>
      <div className="op-risk__preview">
        <div className="c-field__label">In plain words</div>
        <p aria-live="polite" className="op-risk__preview-text">{preview}</p>
      </div>
      {tried && !read.ok && (
        <div role="alert" className="op-risk__drawer-alert">
          <Callout tone="danger" title="This cannot be saved yet">{read.error}</Callout>
        </div>
      )}
      {refusal && (
        <div role="alert" className="op-risk__drawer-alert">
          <Callout tone="danger" title="The rule was not saved">{refusal}</Callout>
        </div>
      )}
    </Drawer>
  )
}

/** Every change to one rule, newest first. */
function RuleHistoryDrawer({ rule, labelOf, onClose }: {
  rule: RuleRow; labelOf: (id: string) => string; onClose: () => void
}) {
  const [rows, setRows] = useState<RuleChange[] | null>(null)
  const [error, setError] = useState<string | null>(null)
  useEffect(() => {
    let live = true
    void ruleHistory(rule.id).then(r => {
      if (!live) return
      if (r.ok) setRows(r.value)
      else setError(r.error)
    })
    return () => { live = false }
  }, [rule.id])

  return (
    <Drawer open onClose={onClose} title={`History of ${rule.label}`} description={rule.id}>
      {error && <p role="alert" className="op-risk__refused">{error}</p>}
      {!error && rows === null && <p role="status" className="op-risk__note">Loading the history…</p>}
      {rows && rows.length === 0 && <p className="op-risk__sub">This rule has not been changed yet.</p>}
      {rows && rows.length > 0 && (
        <ul className="op-risk__changes">
          {rows.map(c => <li key={c.id}>{fmtDateTime(c.at)} · {changeLine(c, labelOf)}</li>)}
        </ul>
      )}
    </Drawer>
  )
}

function RuleRowEditor({ rule, editor, signal, onSaid, onChanged, onEdit, onRetire, onHistory }: {
  rule: RuleRow; editor: boolean; signal: RiskSignal | undefined
  onSaid: (s: Said) => void; onChanged: () => Promise<void>
  onEdit: () => void; onRetire: () => void; onHistory: () => void
}) {
  const custom = rule.kind === 'custom'
  const [points, setPoints] = useState(String(rule.points))
  const [enabled, setEnabled] = useState(rule.enabled)
  const [threshold, setThreshold] = useState(rule.threshold === null ? '' : String(rule.threshold))
  const [busy, setBusy] = useState(false)
  const [switching, setSwitching] = useState(false)
  const [msg, setMsg] = useState<Said>(null)
  const needsThreshold = rule.threshold !== null
  /* A re-read (after a drawer save, say) brings the saved switch position. */
  useEffect(() => { setEnabled(rule.enabled) }, [rule.enabled])

  /* The switch saves at once, with the saved points and threshold (an unsaved
     edit in the row stays unsaved). On a refusal it goes back. */
  const flip = async (next: boolean) => {
    setMsg(null)
    onSaid(null)
    const was = enabled
    setEnabled(next)
    setSwitching(true)
    const res = await updateRiskRule(rule.id, { points: rule.points, enabled: next, threshold: rule.threshold })
    setSwitching(false)
    if (!res.ok) {
      setEnabled(was)
      setMsg({ ok: false, text: `${rule.label} was not switched ${next ? 'on' : 'off'}: ${res.error}` })
      return
    }
    setMsg({ ok: true, text: next ? 'Switched on.' : 'Switched off.' })
    await onChanged()
  }

  const save = async () => {
    setMsg(null)
    onSaid(null)
    const edit = {
      points: points.trim() === '' ? NaN : Number(points),
      threshold: needsThreshold ? (threshold.trim() === '' ? null : Number(threshold)) : null,
      needsThreshold,
    }
    const bad = ruleEditProblem(edit)
    if (bad) { setMsg({ ok: false, text: bad }); return }
    setBusy(true)
    const res = await updateRiskRule(rule.id, { points: edit.points, enabled, threshold: edit.threshold })
    setBusy(false)
    if (!res.ok) { setMsg({ ok: false, text: res.error }); return }
    setMsg({ ok: true, text: 'Saved.' })
    await onChanged()
  }

  return (
    <tr>
      <Td kind="text">
        <strong>{rule.label}</strong>
        {custom && <> <StatusBadge tone="info">Custom</StatusBadge></>}
        {custom && (
          <div className="c-sub">
            {rulePreview({
              points: rule.points, comparator: rule.comparator ?? null, value: rule.value,
              per_each: rule.per_each === true, threshold: rule.threshold,
            }, signal)}
          </div>
        )}
        <div className="c-sub">{rule.id}</div>
      </Td>
      <Td kind="num">
        {custom ? rule.points : (
          <TextInput type="number" inputMode="numeric" aria-label={`Points for ${rule.label}`} value={points}
            onChange={e => setPoints(e.target.value)} className="op-risk__num" />
        )}
      </Td>
      <Td kind="text" nowrap>
        <Toggle label={enabled ? 'On' : 'Off'} srOnly={`for ${rule.label}`} checked={enabled} disabled={switching}
          onChange={next => { void flip(next) }} />
      </Td>
      <Td kind="text" nowrap>
        {custom ? (
          rule.per_each && rule.threshold !== null
            ? <span className="c-sub">{rule.threshold} points at most</span>
            : <span className="c-sub">None</span>
        ) : needsThreshold ? (
          <span className="op-risk__thresh">
            <TextInput type="number" inputMode="decimal" aria-label={`Threshold for ${rule.label}`} value={threshold}
              onChange={e => setThreshold(e.target.value)} className="op-risk__num op-risk__num--wide" />
            {rule.unit && <span className="c-sub">{rule.unit}</span>}
          </span>
        ) : <span className="c-sub">None</span>}
      </Td>
      <Td>
        <RowActions label={rule.label} actions={custom ? [
          editor && { id: 'edit', label: 'Edit', variant: 'secondary', srOnly: rule.label, onClick: onEdit },
          editor && { id: 'retire', label: 'Retire', variant: 'danger', srOnly: rule.label, onClick: onRetire },
          editor && { id: 'history', label: 'History', srOnly: rule.label, onClick: onHistory },
        ] : [
          { id: 'save', label: busy ? 'Saving…' : 'Save', variant: 'secondary', srOnly: rule.label, disabled: busy, onClick: () => { void save() } },
          editor && { id: 'retire', label: 'Retire', variant: 'danger', srOnly: rule.label, onClick: onRetire },
          editor && { id: 'history', label: 'History', srOnly: rule.label, onClick: onHistory },
        ]} />
        {msg && <p role={msg.ok ? 'status' : 'alert'} className={msg.ok ? 'op-risk__sent' : 'op-risk__refused'}>{msg.text}</p>}
      </Td>
    </tr>
  )
}

function BandsForm({ kind, bands, onSaid, onChanged }: {
  kind: 'order' | 'account'; bands: Bands; onSaid: (s: Said) => void; onChanged: () => Promise<void>
}) {
  const [review, setReview] = useState(String(bands.review_at))
  const [hold, setHold] = useState(String(bands.hold_at))
  const [busy, setBusy] = useState(false)
  const [msg, setMsg] = useState<Said>(null)
  const upper = kind === 'order' ? 'Hold' : 'High'

  const save = async () => {
    setMsg(null)
    onSaid(null)
    const next = { review_at: review.trim() === '' ? NaN : Number(review), hold_at: hold.trim() === '' ? NaN : Number(hold) }
    const bad = bandsProblem(next)
    if (bad) { setMsg({ ok: false, text: bad }); return }
    setBusy(true)
    const res = await setRiskBands(kind, next)
    setBusy(false)
    if (!res.ok) { setMsg({ ok: false, text: res.error }); return }
    setMsg({ ok: true, text: 'Saved.' })
    await onChanged()
  }

  return (
    <form className="op-risk__bands" onSubmit={e => { e.preventDefault(); void save() }}
      aria-label={kind === 'order' ? 'Order bands' : 'Account bands'}>
      <FieldRow>
        <FormField compact label={`${kind === 'order' ? 'Order' : 'Account'} Review from`}>
          <TextInput type="number" inputMode="numeric" value={review} onChange={e => setReview(e.target.value)} className="op-risk__num op-risk__num--wide" />
        </FormField>
        <FormField compact label={`${kind === 'order' ? 'Order' : 'Account'} ${upper} from`}>
          <TextInput type="number" inputMode="numeric" value={hold} onChange={e => setHold(e.target.value)} className="op-risk__num op-risk__num--wide" />
        </FormField>
        <Btn type="submit" variant="secondary" disabled={busy}>
          {busy ? 'Saving…' : `Save ${kind} bands`}
        </Btn>
      </FieldRow>
      {msg && <p role={msg.ok ? 'status' : 'alert'} className={msg.ok ? 'op-risk__sent' : 'op-risk__refused'}>{msg.text}</p>}
    </form>
  )
}
