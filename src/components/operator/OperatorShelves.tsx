import { useState, useEffect, useCallback, useMemo } from 'react'
import { ShieldCheck, TriangleAlert, Lock, Unlock, Layers } from 'lucide-react'
import { SectionCard, EmptyState, Btn, StatusPill, Table, Td, toast, FormField, TextInput, TextArea, Select, Modal, PageHeader, RowActions } from './shared'
import { Tabs } from '../ui/Tabs'
import { Callout } from '../OnboardingJourney'
import { loadShelfBook, savePolicy, setLevel, setOpen, createRule, updateRule, setRuleStatus, retireRule, deleteRule } from '../../lib/shelfPolicyRepo'
import type { ShelfBook } from '../../lib/shelfPolicyRepo'
import {
  occupancy, barImpact, capImpact, barLine, reviewLine, returnsLine, capLine,
  shelfWarnings, levelOf, reachOf, ruleLine, matrixProblems, ruleCoverage, levelImpact,
  LEVEL_LABEL, nextRuleId, ruleFormProblem, ruleActions, RULE_BASES,
} from '../../lib/shelfPolicy'
import type { RuleLevel, RuleForm } from '../../lib/shelfPolicy'
import type { CategoryPolicy, PolicyRuleRow } from '../../lib/catalogue'

/* What may go on each shelf, from whom, and how much.
 *
 * The model behind this was already in the database and only half connected —
 * the rules, the matrix and the per-category policy all existed, and the caps
 * and rating bars were read by nothing and editable by nobody. A governance
 * model that can only be changed by migration is not a governance model.
 *
 * The screen is built around one idea: a policy change is an act with victims.
 * Raising a bar to 4.0 is the same thing as removing three suppliers and their
 * listings, and the only difference between a considered decision and an
 * accident is whether the screen said so before the click.
 */

const ACTOR = 'Anika Sharma'
const LEVELS: RuleLevel[] = ['off', 'warn', 'enforce']

export function OperatorShelves() {
  const [book, setBook] = useState<ShelfBook | null>(null)
  const [tab, setTab] = useState<'shelves' | 'rules' | 'matrix'>('shelves')
  const [editing, setEditing] = useState<string | null>(null)

  const reload = useCallback(async () => setBook(await loadShelfBook()), [])
  useEffect(() => { void reload() }, [reload])

  if (!book) {
    return <div className="gov-loading"><div className="spinner" /></div>
  }
  if (book.loadError) {
    return <Callout tone="danger" title="The shelf policy did not load">{book.loadError}</Callout>
  }

  const problems = matrixProblems(book.rules, book.matrix, book.categories)
  const closed = book.categories.filter(c => !c.open_to_buyers)

  return (
    <div className="gov-page">
      <PageHeader title="Shelves and rules"
        description="What may go on each shelf, from whom, and how much of it. Every change here takes effect on the next listing written from anywhere — the rules are enforced in the database, not by this screen." />

      {closed.length > 0 && (
        <Callout tone="warning" title={`${closed.length} shelf${closed.length === 1 ? '' : 'ves'} closed to buyers`}>
          {closed.map(c => {
            const p = book.policies.find(x => x.category_id === c.id)
            return `${c.name}${p?.closed_reason ? ` — ${p.closed_reason}` : ' (no reason recorded)'}`
          }).join('; ')}
        </Callout>
      )}

      {problems.length > 0 && (
        <Callout tone="danger" title={`${problems.length} contradiction${problems.length === 1 ? '' : 's'} in the rule book`}>
          <ul className="gov-list">
            {problems.map(p => <li key={p}>{p}</li>)}
          </ul>
        </Callout>
      )}

      <Tabs ariaLabel="Shelves and rules" panelIdPrefix="shelves-panel-" value={tab}
        onChange={id => setTab(id as typeof tab)}
        tabs={[
          { id: 'shelves', label: 'Shelves', count: book.categories.length },
          { id: 'rules', label: 'Rule book', count: book.rules.length },
          { id: 'matrix', label: 'Which rule, which shelf' },
        ]} />

      <div role="tabpanel" id={`shelves-panel-${tab}`} aria-labelledby={`shelves-panel-${tab}-tab`}>
        {tab === 'shelves' && (
          <Shelves book={book} editing={editing} setEditing={setEditing} onChanged={reload} />
        )}
        {tab === 'rules' && <RuleBook book={book} onChanged={reload} />}
        {tab === 'matrix' && <Matrix book={book} onChanged={reload} />}
      </div>
    </div>
  )
}

/* ----------------------------------------------------------------- shelves -- */

function Shelves({ book, editing, setEditing, onChanged }: {
  book: ShelfBook
  editing: string | null
  setEditing: (v: string | null) => void
  onChanged: () => Promise<void>
}) {
  return (
    <div className="gov-shelves">
      {book.categories.map(c => {
        const policy = book.policies.find(p => p.category_id === c.id)
        if (!policy) {
          return (
            <Callout key={c.id} tone="danger" title={`${c.name} has no policy`}>
              Nobody has decided anything about this shelf, which is different from deciding to govern
              it loosely. Every listing on it is accepted on whatever the catalogue desk happens to think.
            </Callout>
          )
        }
        const held = occupancy(book.listings, book.sellers, c.id, policy)
        const cover = ruleCoverage(book.rules, book.matrix, c.id)
        const warnings = shelfWarnings(policy, c, book.listings, book.sellers)
        const isEditing = editing === c.id

        return (
          <SectionCard key={c.id} title={c.name}
            subtitle={`${held.reduce((n, h) => n + h.held, 0)} listings from ${held.length} supplier${held.length === 1 ? '' : 's'} · ${c.audience ?? ''}`}
            action={
              <div className="gov-inline">
                <StatusPill status={c.open_to_buyers ? 'healthy' : 'degraded'}
                            label={c.open_to_buyers ? 'Open' : 'Closed'} />
                <Btn variant="secondary" size="sm" onClick={() => setEditing(isEditing ? null : c.id)}>
                  {isEditing ? 'Close' : 'Change'}
                </Btn>
              </div>
            }>
            <div className="gov-shelf">
              <div className="gov-facts">
                <Fact icon={<ShieldCheck size={13} />} text={reviewLine(policy)} />
                <Fact icon={<Layers size={13} />} text={capLine(policy)} />
                <Fact icon={<ShieldCheck size={13} />} text={barLine(policy)} />
                <Fact icon={<ShieldCheck size={13} />} text={returnsLine(policy)} />
              </div>

              {policy.note && (
                <p className="gov-shelf__note">
                  {policy.note}
                </p>
              )}

              <div className="gov-shelf__cover">
                <strong>{cover.enforced}</strong> of {cover.applicable} published rules block a listing here
                {cover.warned > 0 && <>, <strong>{cover.warned}</strong> only flag it</>}
                {cover.off > 0 && <>, <strong>{cover.off}</strong> are not applied</>}.
              </div>

              {warnings.map(w => (
                <div key={w} className="gov-warning">
                  <TriangleAlert size={13} className="gov-warning__icon" />
                  <span>{w}</span>
                </div>
              ))}

              {held.length > 0 && (
                <Table headers={['Supplier', 'Holds', 'Of cap', 'Fill']}>
                  {held.map(h => (
                    <tr key={h.seller_id ?? 'first-party'}>
                      <Td kind="text" clamp={2} title={h.seller}>{h.seller}</Td>
                      <Td kind="num">{h.held}</Td>
                      <Td kind="num">{h.cap === null ? 'uncapped' : `${h.held} / ${h.cap}`}</Td>
                      <Td kind="text">
                        {h.pct !== null && (
                          <div className="gov-fill">
                            <div className="gov-fill__track">
                              <div className={`gov-fill__bar gov-fill__bar--${h.state === 'over' || h.state === 'full' ? 'danger' : h.state === 'nearly' ? 'warning' : 'success'}`}
                                   style={{ width: `${Math.min(100, h.pct)}%` }} />
                            </div>
                            <span className="c-sub gov-fill__label">
                              {h.state === 'over' ? 'over the cap'
                                : h.state === 'full' ? 'at the cap'
                                : h.state === 'nearly' ? 'near the cap' : `${h.pct}%`}
                            </span>
                          </div>
                        )}
                      </Td>
                    </tr>
                  ))}
                </Table>
              )}

              {isEditing && (
                <PolicyEditor book={book} policy={policy} categoryName={c.name}
                              onDone={async () => { setEditing(null); await onChanged() }} />
              )}
            </div>
          </SectionCard>
        )
      })}
    </div>
  )
}

function Fact({ icon, text }: { icon: React.ReactNode; text: string }) {
  return (
    <div className="gov-fact">
      <span className="gov-fact__icon">{icon}</span>
      <span>{text}</span>
    </div>
  )
}

/* The editor. Every field that can remove a supplier says so while it is being
   changed, not after it has been saved. */
function PolicyEditor({ book, policy, categoryName, onDone }: {
  book: ShelfBook; policy: CategoryPolicy; categoryName: string; onDone: () => Promise<void>
}) {
  const [form, setForm] = useState({
    min_rating: policy.min_rating === null ? '' : String(policy.min_rating),
    allow_unrated: policy.allow_unrated,
    max_listings_per_seller: policy.max_listings_per_seller === null ? '' : String(policy.max_listings_per_seller),
    price_floor: policy.price_floor,
    sla_hours: String(policy.sla_hours),
    auto_publish: policy.auto_publish,
    open_to_buyers: policy.open_to_buyers,
    closed_reason: policy.closed_reason ?? '',
    note: policy.note ?? '',
  })
  const [busy, setBusy] = useState(false)
  const set = <K extends keyof typeof form>(k: K, v: (typeof form)[K]) => setForm(f => ({ ...f, [k]: v }))

  const bar = form.min_rating.trim() === '' ? null : Number(form.min_rating)
  const cap = form.max_listings_per_seller.trim() === '' ? null : Number(form.max_listings_per_seller)

  const impact = useMemo(
    () => barImpact(book.sellers, book.listings, policy.category_id, bar, form.allow_unrated),
    [book.sellers, book.listings, policy.category_id, bar, form.allow_unrated],
  )
  const capOver = useMemo(
    () => cap === null ? [] : capImpact(book.listings, book.sellers, policy.category_id, cap),
    [book.listings, book.sellers, policy.category_id, cap],
  )

  const save = async () => {
    setBusy(true)
    const res = form.open_to_buyers === policy.open_to_buyers
      ? await savePolicy(policy.category_id, {
          min_rating: bar, allow_unrated: form.allow_unrated,
          max_listings_per_seller: cap, price_floor: form.price_floor,
          sla_hours: Number(form.sla_hours), auto_publish: form.auto_publish,
          note: form.note.trim() || null,
        }, ACTOR)
      : await setOpen(policy.category_id, form.open_to_buyers, form.closed_reason.trim() || null, ACTOR)
    setBusy(false)
    if (!res.ok) { toast(res.why ?? 'That did not save', 'error'); return }
    toast(`${categoryName} updated.`)
    await onDone()
  }

  return (
    <div className="gov-editor">
      <div className="gov-editor__grid">
        <FormField label="Rating bar" hint="Blank means no bar. A seller below it may not list here.">
          <TextInput value={form.min_rating} onChange={e => set('min_rating', e.target.value)}
                     placeholder="none" inputMode="decimal" />
        </FormField>
        <FormField label="A seller nobody has rated"
                   hint="The question the bar cannot answer. Refusing them closes the shelf to new supply.">
          <Select value={form.allow_unrated ? 'admit' : 'refuse'}
                  onChange={e => set('allow_unrated', e.target.value === 'admit')}>
            <option value="admit">May list</option>
            <option value="refuse">Is refused</option>
          </Select>
        </FormField>
        <FormField label="Listings per supplier" hint="Blank means uncapped.">
          <TextInput value={form.max_listings_per_seller}
                     onChange={e => set('max_listings_per_seller', e.target.value)}
                     placeholder="uncapped" inputMode="numeric" />
        </FormField>
        <FormField label="Review window (hours)">
          <TextInput value={form.sla_hours} onChange={e => set('sla_hours', e.target.value)} inputMode="numeric" />
        </FormField>
        <FormField label="Price below cost">
          <Select value={form.price_floor ? 'refuse' : 'allow'}
                  onChange={e => set('price_floor', e.target.value === 'refuse')}>
            <option value="refuse">Refused</option>
            <option value="allow">Allowed</option>
          </Select>
        </FormField>
        <FormField label="A passing listing">
          <Select value={form.auto_publish ? 'auto' : 'wait'}
                  onChange={e => set('auto_publish', e.target.value === 'auto')}>
            <option value="wait">Waits for a person</option>
            <option value="auto">Goes live on its own</option>
          </Select>
        </FormField>
        <FormField label="Open to buyers">
          <Select value={form.open_to_buyers ? 'open' : 'closed'}
                  onChange={e => set('open_to_buyers', e.target.value === 'open')}>
            <option value="open">Open</option>
            <option value="closed">Closed</option>
          </Select>
        </FormField>
      </div>

      {!form.open_to_buyers && (
        <FormField label="Why it is closing" required
                   hint="Somebody will reopen it and needs to know what they are undoing.">
          <TextInput value={form.closed_reason} onChange={e => set('closed_reason', e.target.value)} />
        </FormField>
      )}

      <FormField label="Why this shelf is governed this way">
        <TextArea rows={2} value={form.note} onChange={e => set('note', e.target.value)} />
      </FormField>

      {/* The whole point of the screen. */}
      {(impact.excluded.length > 0 || impact.unratedAffected.length > 0) && (
        <Callout tone="danger" title={`This removes ${impact.excluded.length + impact.unratedAffected.length} supplier${impact.excluded.length + impact.unratedAffected.length === 1 ? '' : 's'} from ${categoryName}`}>
          {impact.excluded.map(s => `${s.name} (rated ${s.rating})`).join(', ')}
          {impact.excluded.length > 0 && impact.unratedAffected.length > 0 && ', and '}
          {impact.unratedAffected.map(s => `${s.name} (unrated)`).join(', ')}
          {' '}— {impact.listings} listing{impact.listings === 1 ? '' : 's'} would stop being eligible.
          Nothing already live is withdrawn by this, but none of it can be relisted or changed.
        </Callout>
      )}

      {capOver.length > 0 && (
        <Callout tone="warning" title="That cap is below where the shelf already is">
          {capOver.map(o => `${o.seller} holds ${o.held}, which is ${o.over} over`).join('; ')}.
          The cap refuses the next listing and does nothing about the ones already there.
        </Callout>
      )}

      <div className="gov-editor__foot">
        <Btn variant="secondary" size="sm" onClick={() => void onDone()}>Cancel</Btn>
        <Btn size="sm" disabled={busy} onClick={() => void save()}>
          {busy ? 'Saving…' : 'Save'}
        </Btn>
      </div>
    </div>
  )
}

/* --------------------------------------------------------------- rule book -- */

type RuleDialog =
  | { kind: 'form'; rule: PolicyRuleRow | null }
  | { kind: 'retire' | 'delete'; rule: PolicyRuleRow }

const CHECK_LABEL: Record<PolicyRuleRow['check_by'], string> = {
  auto: 'The platform, itself', doc: 'Against a document', extern: 'An external service', manual: 'A person',
}

const formOf = (r: PolicyRuleRow | null): RuleForm => ({
  name: r?.name ?? '', descr: r?.descr ?? '', check_by: r?.check_by ?? 'manual', basis: r?.basis ?? 'Regulatory',
  owner: r?.owner ?? '', evidence: r?.evidence ?? '', blocks: r?.blocks ?? true,
  appeal: (r as (PolicyRuleRow & { appeal?: boolean }) | null)?.appeal ?? true,
})

function RuleBook({ book, onChanged }: { book: ShelfBook; onChanged: () => Promise<void> }) {
  const [dialog, setDialog] = useState<RuleDialog | null>(null)
  const [busy, setBusy] = useState<string | null>(null)
  const nameOf = (id: string) => book.categories.find(c => c.id === id)?.name ?? id

  const act = async (key: string, run: () => Promise<{ ok: boolean; why?: string }>, said: string) => {
    setBusy(key)
    const res = await run()
    setBusy(null)
    if (!res.ok) { toast(res.why ?? 'That did not save', 'error'); return }
    toast(said)
    setDialog(null)
    await onChanged()
  }

  return (
    <SectionCard title="The rule book"
                 subtitle="What every listing is checked against, who owns each rule, and what proves it. A new rule starts as a draft: put it on a shelf under Which rule, which shelf, then activate it."
                 action={<Btn size="sm" onClick={() => setDialog({ kind: 'form', rule: null })}>Add a rule</Btn>}>
      <Table headers={['Rule', 'How it is checked', 'Rests on', 'Owner', 'Evidence', 'Reaches', 'State', 'Actions']}>
        {book.rules.map(r => {
          const reach = reachOf(book.matrix, r.id)
          const applied = reach.enforced.length + reach.warned.length
          const can = ruleActions(r, applied)
          return (
            <tr key={r.id}>
              <Td kind="text" style={{ maxWidth: '30ch' }}>
                <strong>{r.name}</strong>
                <div className="c-sub">{r.descr}</div>
              </Td>
              <Td kind="text">{CHECK_LABEL[r.check_by]}</Td>
              <Td kind="text" nowrap>{r.basis}</Td>
              <Td kind="text" clamp={2} title={r.owner}>{r.owner}</Td>
              <Td kind="text" clamp={2} style={{ maxWidth: '24ch' }} title={r.evidence ?? undefined}>{r.evidence ?? '—'}</Td>
              <Td kind="text" style={{ maxWidth: '26ch' }}>
                {applied === 0
                  ? <span className="c-sub">Nowhere</span>
                  : (
                    <>
                      {reach.enforced.length > 0 && <div>Blocks on {reach.enforced.map(nameOf).join(', ')}</div>}
                      {reach.warned.length > 0 && (
                        <div className="c-sub">Flags on {reach.warned.map(nameOf).join(', ')}</div>
                      )}
                    </>
                  )}
              </Td>
              <Td kind="status">
                <StatusPill status={r.status === 'active' ? 'healthy' : 'draft'} label={r.status} />
                {!r.blocks && <div className="c-sub">advisory</div>}
                {r.locked && <div className="c-sub" title={r.locked}>locked</div>}
              </Td>
              <Td>
                <RowActions label={r.name} actions={[
                  { id: 'edit', label: 'Edit', variant: 'secondary', srOnly: r.name, onClick: () => setDialog({ kind: 'form', rule: r }) },
                  can.activate && { id: 'activate', label: 'Activate', variant: 'secondary', srOnly: r.name, disabled: busy === r.id,
                    onClick: () => void act(r.id, () => setRuleStatus(r.id, 'active'), `${r.name} is active.`) },
                  can.reinstate && { id: 'reinstate', label: 'Reinstate', variant: 'secondary', srOnly: r.name, disabled: busy === r.id,
                    onClick: () => void act(r.id, () => setRuleStatus(r.id, 'draft'), `${r.name} is back as a draft. Put it on a shelf, then activate it.`) },
                  can.retire && { id: 'retire', label: 'Retire', variant: 'secondary', srOnly: r.name,
                    onClick: () => setDialog({ kind: 'retire', rule: r }) },
                  can.remove && { id: 'delete', label: 'Delete', variant: 'danger', srOnly: r.name,
                    onClick: () => setDialog({ kind: 'delete', rule: r }) },
                ]} />
              </Td>
            </tr>
          )
        })}
      </Table>

      {dialog?.kind === 'form' && (
        <RuleFormDialog rule={dialog.rule} book={book} busy={busy === 'form'}
          onClose={() => setDialog(null)}
          onSave={(form) => {
            const isNew = dialog.rule === null
            const problem = ruleFormProblem(form, isNew)
            if (problem) { toast(problem, 'error'); return }
            if (isNew) {
              const id = nextRuleId(book.rules)
              const sort = book.rules.reduce((n, r) => Math.max(n, r.sort_order), 0) + 1
              void act('form', () => createRule(id, form, sort), `${form.name.trim()} added as a draft (${id}).`)
            } else {
              const editing = dialog.rule as PolicyRuleRow
              void act('form', () => updateRule(editing.id, form), `${form.name.trim()} saved.`)
            }
          }} />
      )}

      {dialog?.kind === 'retire' && (
        <RetireDialog rule={dialog.rule} shelves={[...reachOf(book.matrix, dialog.rule.id).enforced, ...reachOf(book.matrix, dialog.rule.id).warned].map(nameOf)}
          busy={busy === 'retire'} onClose={() => setDialog(null)}
          onRetire={() => { const r = dialog.rule; void act('retire', () => retireRule(r.id), `${r.name} retired.`) }} />
      )}

      {dialog?.kind === 'delete' && (
        <Modal open onClose={() => setDialog(null)} title={`Delete ${dialog.rule.name}?`}
          footer={<>
            <Btn variant="secondary" onClick={() => setDialog(null)}>Cancel</Btn>
            <Btn variant="danger" disabled={busy === 'delete'}
                 onClick={() => { const r = dialog.rule; void act('delete', () => deleteRule(r.id), `${r.name} deleted.`) }}>
              {busy === 'delete' ? 'Deleting…' : 'Delete for good'}
            </Btn>
          </>}>
          <p className="gov-dialog-text">
            This removes {dialog.rule.id} from the rule book permanently. No shelf applies it. If a seller&rsquo;s
            evidence still names it, the database will refuse, and you can retire it instead.
          </p>
        </Modal>
      )}
    </SectionCard>
  )
}

function RetireDialog({ rule, shelves, busy, onClose, onRetire }: {
  rule: PolicyRuleRow
  shelves: string[]
  busy: boolean
  onClose: () => void
  onRetire: () => void
}) {
  return (
    <Modal open onClose={onClose} title={`Retire ${rule.name}?`}
      footer={<>
        <Btn variant="secondary" onClick={onClose}>Cancel</Btn>
        <Btn variant="danger" disabled={busy} onClick={onRetire}>{busy ? 'Retiring…' : 'Retire the rule'}</Btn>
      </>}>
      <p className="gov-dialog-text">
        {shelves.length > 0
          ? <>It comes off {shelves.join(', ')}, and new listings there stop being checked against it. </>
          : <>No shelf applies it now. </>}
        The rule stays in the book, marked retired, because past review decisions refer to it. You can reinstate it later.
      </p>
    </Modal>
  )
}

function RuleFormDialog({ rule, book, busy, onClose, onSave }: {
  rule: PolicyRuleRow | null
  book: ShelfBook
  busy: boolean
  onClose: () => void
  onSave: (form: RuleForm) => void
}) {
  const [form, setForm] = useState<RuleForm>(() => formOf(rule))
  const set = <K extends keyof RuleForm>(k: K, v: RuleForm[K]) => setForm(f => ({ ...f, [k]: v }))
  /* The platform checks only what code was written for; such a rule keeps its method. */
  const fixedMethod = rule !== null && rule.check_by === 'auto'
  const title = rule === null ? `Add a rule (${nextRuleId(book.rules)})` : `Edit ${rule.name}`
  return (
    <Modal open onClose={onClose} title={title}
      footer={<>
        <Btn variant="secondary" onClick={onClose}>Cancel</Btn>
        <Btn disabled={busy} onClick={() => onSave(form)}>{busy ? 'Saving…' : rule === null ? 'Add as a draft' : 'Save'}</Btn>
      </>}>
      <FormField label="Name" required>
        <TextInput id="rule-name" value={form.name} onChange={e => set('name', e.target.value)} maxLength={80} />
      </FormField>
      <FormField label="What it requires" required hint="One sentence a seller can act on.">
        <TextArea id="rule-descr" value={form.descr} onChange={e => set('descr', e.target.value)} rows={3} />
      </FormField>
      <div className="gov-form-grid">
        <FormField label="How it is checked" hint={fixedMethod ? 'Checked by code; the method cannot change.' : undefined}>
          <Select id="rule-check" value={form.check_by} disabled={fixedMethod}
                  onChange={e => set('check_by', e.target.value as RuleForm['check_by'])}>
            {fixedMethod && <option value="auto">{CHECK_LABEL.auto}</option>}
            <option value="manual">{CHECK_LABEL.manual}</option>
            <option value="doc">{CHECK_LABEL.doc}</option>
            <option value="extern">{CHECK_LABEL.extern}</option>
          </Select>
        </FormField>
        <FormField label="Rests on">
          <Select id="rule-basis" value={form.basis} onChange={e => set('basis', e.target.value)}>
            {RULE_BASES.map(b => <option key={b} value={b}>{b}</option>)}
          </Select>
        </FormField>
        <FormField label="Owner" required hint="The team a seller can appeal to.">
          <TextInput id="rule-owner" value={form.owner} onChange={e => set('owner', e.target.value)} />
        </FormField>
      </div>
      <FormField label="Evidence" hint={form.check_by === 'doc' ? 'Required: the document that satisfies it.' : 'What satisfies it, if anything.'}>
        <TextInput id="rule-evidence" value={form.evidence} onChange={e => set('evidence', e.target.value)} />
      </FormField>
      <div className="gov-checks">
        <label className="gov-check gov-check--md gov-check--tall">
          <input type="checkbox" checked={form.blocks} onChange={e => set('blocks', e.target.checked)} />
          Blocks a listing that fails it (otherwise advisory)
        </label>
        <label className="gov-check gov-check--md gov-check--tall">
          <input type="checkbox" checked={form.appeal} onChange={e => set('appeal', e.target.checked)} />
          A seller may appeal it
        </label>
      </div>
      {rule?.locked && (
        <p className="c-sub gov-locked">Locked: {rule.locked}</p>
      )}
    </Modal>
  )
}

/* ------------------------------------------------------------------ matrix -- */

function Matrix({ book, onChanged }: { book: ShelfBook; onChanged: () => Promise<void> }) {
  const [busy, setBusy] = useState<string | null>(null)

  const change = async (categoryId: string, ruleId: string, level: RuleLevel) => {
    const key = `${categoryId}:${ruleId}`
    setBusy(key)
    const res = await setLevel(categoryId, ruleId, level)
    setBusy(null)
    if (!res.ok) { toast(res.why ?? 'That did not save', 'error'); return }
    toast(`${book.rules.find(r => r.id === ruleId)?.name} — ${LEVEL_LABEL[level].toLowerCase()} on ${book.categories.find(c => c.id === categoryId)?.name}.`)
    await onChanged()
  }

  return (
    <SectionCard title="Which rule bites on which shelf"
                 subtitle="Off, flagged for the reviewer, or blocking. A rule set to block refuses the listing at the database, not on this screen.">
      {book.rules.length > 0 && (
        <Table headers={['Rule', ...book.categories.map(c => c.open_to_buyers ? c.name : `${c.name} (closed)`)]}>
          {book.rules.map(r => (
            <tr key={r.id}>
              <Td kind="text" style={{ maxWidth: '32ch' }}>
                <strong>{r.name}</strong>
                <div className="c-sub">{ruleLine(r)}</div>
              </Td>
              {book.categories.map(c => {
                const level = levelOf(book.matrix, c.id, r.id)
                const policy = book.policies.find(p => p.category_id === c.id) ?? null
                const impact = levelImpact(r, policy, book.listings, c.id)
                const key = `${c.id}:${r.id}`
                return (
                  <Td key={c.id} kind="text" nowrap>
                    <select value={level} disabled={busy === key}
                            aria-label={`${r.name} on ${c.name}`}
                            onChange={e => void change(c.id, r.id, e.target.value as RuleLevel)}
                            title={impact.known
                              ? `${impact.failing} listing${impact.failing === 1 ? '' : 's'} here would fail this today.`
                              : impact.why}
                            className={`gov-level-select gov-level-select--${level}`}>
                      {LEVELS.map(l => <option key={l} value={l}>{l}</option>)}
                    </select>
                    {impact.known && impact.failing > 0 && level !== 'enforce' && (
                      <div className="gov-bad">{impact.failing} would fail</div>
                    )}
                  </Td>
                )
              })}
            </tr>
          ))}
        </Table>
      )}
      {book.rules.length === 0 && <EmptyState message="No rules are published." />}
    </SectionCard>
  )
}
