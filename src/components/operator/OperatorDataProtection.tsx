import { useCallback, useEffect, useMemo, useState } from 'react'
import { ShieldCheck } from 'lucide-react'
import { BentoCard } from '../ui/BentoCard'
import { StatusBadge } from '../ui/StatusBadge'
import { KpiCard, KpiRow } from '../ui/KpiCard'
import { Tabs } from '../ui/Tabs'
import { Drawer } from '../ui/Drawer'
import {
  Btn, DateRangeFilter, EmptyState, FieldRow, FilterBar, FormField, Modal, PageHeader, RowActions, Select, Table, Td,
  TextArea, TextInput, fmtDateTime,
} from './shared'
import { Callout } from '../OnboardingJourney'
import {
  CLASS_LABEL, KIND_LABEL, MINUTES_LABEL, PII_CLASSES, PII_KINDS, PII_RULES, RULE_LABEL, SAMPLE, VISIBILITIES,
  VISIBILITY_LABEL, defaultVisibility, grantState, maskValue, roleVisibility,
} from '../../lib/pii'
import type { PiiClass, PiiKind, PiiRule, Visibility } from '../../lib/pii'
import {
  approveUnmask, loadDataProtection, openGrant, refuseUnmask, revokeUnmask, setVisibility, tagColumn, untagColumn,
} from '../../lib/piiRepo'
import type { DataProtectionSnapshot, PiiColumnRow, UnmaskGrant } from '../../lib/piiRepo'
import { RequestsTab, RetentionTab } from './OperatorDataRights'

/* Governance › Data protection (spec 25). Which columns hold personal data and
   how each is masked; who sees PI and PII; every request to see a masked
   value, the approvals waiting, and the reads logged under them. Before the
   migration the screen says masking is not switched on and shows nothing else.
   Spec 38 part 8 adds Requests (the shoppers' data requests, and Erase on an
   approved erasure) and Retention (the policies and last night's counts). */

type Tab = 'columns' | 'access' | 'requests' | 'retention'
type Said = { ok: boolean; text: string } | null

const TAB_LABEL: Record<Tab, string> = { columns: 'Columns', access: 'Access', requests: 'Requests', retention: 'Retention' }

const classTone = (c: PiiClass) => (c === 'pii' ? 'danger' : 'info') as 'danger' | 'info'

export function OperatorDataProtection() {
  const [snap, setSnap] = useState<DataProtectionSnapshot | null>(null)
  const [tab, setTab] = useState<Tab>('columns')
  const [said, setSaid] = useState<Said>(null)

  const reload = useCallback(async () => {
    setSnap(await loadDataProtection())
  }, [])
  useEffect(() => { void reload() }, [reload])

  const pending = snap?.grants.filter(g => g.status === 'pending') ?? []
  const active = snap?.grants.filter(g => grantState(g) === 'active') ?? []

  return (
    <div className="op-dp">
      <PageHeader title="Data protection"
        description="Personal data is tagged PI or PII and masked in the database for any role that may not see it. A masked value can be shown for a reason, for a while; PII needs a second operator's approval." />

      {!snap && <p role="status" className="op-dp__note">Loading data protection…</p>}

      {snap && !snap.available && (
        <Callout tone="info" title="Masking is not switched on yet">
          This database does not tag or mask personal data yet (migration 20261215100000 is not applied), so every
          screen shows personal data as it always has.
        </Callout>
      )}

      {snap?.available && (
        <>
          {snap.loadError && <div role="alert" className="op-dp__error">{snap.loadError}</div>}
          <KpiRow>
            <KpiCard label="Tagged columns" value={String(snap.columns.length)}
              context={`${new Set(snap.columns.map(c => c.table_name)).size} tables`} />
            <KpiCard label="PII columns" value={String(snap.columns.filter(c => c.class === 'pii').length)} />
            <KpiCard label="Waiting for approval" value={String(pending.length)} tone={pending.length ? 'warning' : undefined} />
            <KpiCard label="Active grants" value={String(active.length)} />
          </KpiRow>

          <BentoCard as="article" headingLevel={2} title="Who sees personal data">
            <p className="op-dp__note">
              Set on Roles &amp; Users: “See personal information” unmasks PI, “See sensitive personal data” unmasks PII.
            </p>
            <Table headers={['Role', 'PI', 'PII', { label: 'Fields in full', align: 'right' }, { label: 'Masked', align: 'right' }, { label: 'Hidden', align: 'right' }]}>
              {snap.roles.map(r => {
                const n = { full: 0, masked: 0, hidden: 0 }
                for (const c of snap.columns) n[roleVisibility(c.visibility, r.id, c.class, r).value]++
                return (
                  <tr key={r.id}>
                    <Td kind="text">{r.name}</Td>
                    <Td kind="status"><StatusBadge tone={r.pi ? 'success' : 'neutral'}>{r.pi ? 'Sees' : 'Masked'}</StatusBadge></Td>
                    <Td kind="status"><StatusBadge tone={r.pii ? 'success' : 'neutral'}>{r.pii ? 'Sees' : 'Masked'}</StatusBadge></Td>
                    <Td kind="num">{n.full}</Td>
                    <Td kind="num">{n.masked}</Td>
                    <Td kind="num">{n.hidden}</Td>
                  </tr>
                )
              })}
            </Table>
          </BentoCard>

          <BentoCard as="article" headingLevel={2} title={TAB_LABEL[tab]}>
            <Tabs ariaLabel="Data protection" panelIdPrefix="op-dp-panel-" value={tab}
              onChange={id => { setTab(id as Tab); setSaid(null) }}
              tabs={[
                { id: 'columns', label: 'Columns', count: snap.columns.length },
                { id: 'access', label: 'Access', count: pending.length || undefined },
                { id: 'requests', label: 'Requests' },
                { id: 'retention', label: 'Retention' },
              ]} />
            <div id={`op-dp-panel-${tab}`} role="tabpanel" aria-labelledby={`op-dp-panel-${tab}-tab`}>
              {said && <p role={said.ok ? 'status' : 'alert'} className={said.ok ? 'op-dp__said' : 'op-dp__refused'}>{said.text}</p>}
              {tab === 'columns' && <ColumnsTab snap={snap} onSaid={setSaid} onChanged={reload} />}
              {tab === 'access' && <AccessTab snap={snap} onSaid={setSaid} onChanged={reload} />}
              {tab === 'requests' && <RequestsTab onSaid={setSaid} />}
              {tab === 'retention' && <RetentionTab onSaid={setSaid} />}
            </div>
          </BentoCard>
        </>
      )}
    </div>
  )
}

/* --------------------------------------------------------------- columns -- */

interface TagForm {
  table: string; column: string; cls: PiiClass; kind: PiiKind; rule: PiiRule; note: string; editing: boolean
  /** The field's visibility grid as stored, and whether it was changed here. */
  grid: Record<string, string>; gridDirty: boolean
}

const AUDIENCES: { key: string; label: string }[] = [
  { key: 'seller_counterparty', label: 'A seller serving the buyer' },
  { key: 'business_colleague', label: 'A colleague in the same business account' },
]

function ColumnsTab({ snap, onSaid, onChanged }: {
  snap: DataProtectionSnapshot; onSaid: (s: Said) => void; onChanged: () => Promise<void>
}) {
  const [form, setForm] = useState<TagForm | null>(null)
  const [untag, setUntag] = useState<PiiColumnRow | null>(null)
  const [why, setWhy] = useState('')
  const [problem, setProblem] = useState<string | null>(null)
  const [busy, setBusy] = useState(false)

  const areas = useMemo(() => {
    const byArea = new Map<string, PiiColumnRow[]>()
    for (const t of snap.tables) {
      const cols = snap.columns.filter(c => c.table_name === t.table_name)
      if (cols.length) byArea.set(t.area, [...(byArea.get(t.area) ?? []), ...cols])
    }
    return [...byArea.entries()]
  }, [snap])
  const labelOf = (table: string) => snap.tables.find(t => t.table_name === table)?.label ?? table
  /* Tagging, untagging and the grid need pii.view_pii; the database refuses
     anybody else, so the screen does not offer it. */
  const canEdit = snap.me?.canPii !== false

  const save = async () => {
    if (!form) return
    if (!form.table || !form.column.trim()) { setProblem('Choose a table and name the column.'); return }
    setBusy(true); setProblem(null)
    const res = await tagColumn({ table: form.table, column: form.column.trim(), cls: form.cls, kind: form.kind, rule: form.rule, note: form.note })
    if (!res.ok) { setBusy(false); setProblem(res.reason); return }
    if (form.gridDirty) {
      const vis = await setVisibility(form.table, form.column.trim(), form.grid)
      if (!vis.ok) { setBusy(false); setProblem(vis.reason); return }
    }
    setBusy(false)
    onSaid({ ok: true, text: `${form.table}.${form.column.trim()} is tagged ${CLASS_LABEL[form.cls]}, masked as ${RULE_LABEL[form.rule].toLowerCase()}.` })
    setForm(null)
    void onChanged()
  }

  const doUntag = async () => {
    if (!untag) return
    if (why.trim().length < 10) { setProblem('Say why this is no longer personal data (at least 10 characters).'); return }
    setBusy(true); setProblem(null)
    const res = await untagColumn(untag.table_name, untag.column_name, why)
    setBusy(false)
    if (!res.ok) { setProblem(res.reason); return }
    onSaid({ ok: true, text: `${untag.table_name}.${untag.column_name} is no longer masked.` })
    setUntag(null); setWhy('')
    void onChanged()
  }

  return (
    <>
      <FilterBar actions={canEdit &&
        <Btn size="sm" onClick={() => {
          setProblem(null)
          setForm({ table: snap.tables[0]?.table_name ?? '', column: '', cls: 'pi', kind: 'name', rule: 'redact', note: '', editing: false, grid: {}, gridDirty: false })
        }}>Tag a column</Btn>
      } />
      {areas.length === 0 && <EmptyState icon={<ShieldCheck size={28} />} message="No column is tagged as personal data." />}
      {areas.map(([area, cols]) => (
        <section key={area} aria-label={area} className="op-dp__area">
          <h3 className="op-dp__h">{area}</h3>
          <Table headers={['Table', 'Column', 'Class', 'Kind', 'Rule', 'Masked example', 'Actions']}>
            {cols.map(c => (
              <tr key={`${c.table_name}.${c.column_name}`}>
                <Td kind="text">{labelOf(c.table_name)}</Td>
                <Td kind="id"><span className="c-mono" title={c.note ?? undefined}>{c.column_name}</span></Td>
                <Td kind="status"><StatusBadge tone={classTone(c.class)}>{CLASS_LABEL[c.class]}</StatusBadge></Td>
                <Td kind="text">{KIND_LABEL[c.kind] ?? c.kind}</Td>
                <Td kind="text">{RULE_LABEL[c.rule] ?? c.rule}</Td>
                <Td kind="text"><span className="c-mono">{maskValue(c.rule, SAMPLE[c.kind] ?? 'Value')}</span></Td>
                <Td>
                  <RowActions label={`${c.table_name}.${c.column_name}`} actions={[
                    canEdit && { id: 'edit', label: 'Edit', srOnly: `${c.table_name}.${c.column_name}`, onClick: () => {
                      setProblem(null)
                      setForm({ table: c.table_name, column: c.column_name, cls: c.class, kind: c.kind, rule: c.rule, note: c.note ?? '', editing: true, grid: { ...(c.visibility ?? {}) }, gridDirty: false })
                    } },
                    canEdit && { id: 'untag', label: 'Untag', variant: 'danger', srOnly: `${c.table_name}.${c.column_name}`, onClick: () => { setProblem(null); setWhy(''); setUntag(c) } },
                  ]} />
                </Td>
              </tr>
            ))}
          </Table>
        </section>
      ))}

      <Drawer open={form !== null} onClose={() => setForm(null)}
        title={form?.editing ? `Edit ${form.table}.${form.column}` : 'Tag a column'}
        description="New tags are for text and address columns; anything else is tagged in a migration."
        footer={
          <>
            <Btn variant="secondary" size="sm" onClick={() => setForm(null)}>Cancel</Btn>
            <Btn size="sm" disabled={busy} onClick={() => { void save() }}>{busy ? 'Saving…' : 'Save'}</Btn>
          </>
        }>
        {form && (
          <>
            <FieldRow className="c-field-row--form">
              <FormField label="Table" required>
                <Select aria-label="Table" value={form.table} disabled={form.editing}
                  onChange={e => setForm({ ...form, table: e.target.value })}>
                  {snap.tables.map(t => <option key={t.table_name} value={t.table_name}>{t.label} ({t.table_name})</option>)}
                </Select>
              </FormField>
              <FormField label="Column" required>
                <TextInput aria-label="Column" value={form.column} disabled={form.editing}
                  onChange={e => setForm({ ...form, column: e.target.value })} />
              </FormField>
            </FieldRow>
            <FieldRow className="c-field-row--form">
              <FormField label="Class">
                <Select aria-label="Class" value={form.cls} onChange={e => setForm({ ...form, cls: e.target.value as PiiClass })}>
                  {PII_CLASSES.map(c => <option key={c} value={c}>{CLASS_LABEL[c]}</option>)}
                </Select>
              </FormField>
              <FormField label="Kind">
                <Select aria-label="Kind" value={form.kind} onChange={e => setForm({ ...form, kind: e.target.value as PiiKind })}>
                  {PII_KINDS.map(k => <option key={k} value={k}>{KIND_LABEL[k]}</option>)}
                </Select>
              </FormField>
              <FormField label="Rule">
                <Select aria-label="Rule" value={form.rule} onChange={e => setForm({ ...form, rule: e.target.value as PiiRule })}>
                  {PII_RULES.map(r => <option key={r} value={r}>{RULE_LABEL[r]}</option>)}
                </Select>
              </FormField>
            </FieldRow>
            <p className="op-dp__note">Masked: <span className="c-mono">{maskValue(form.rule, SAMPLE[form.kind])}</span></p>
            <FormField label="Note">
              <TextInput aria-label="Note" value={form.note} onChange={e => setForm({ ...form, note: e.target.value })} />
            </FormField>
            <h3 className="op-dp__h">Who sees it</h3>
            <p className="op-dp__note">
              A role left as it is follows its capability on Roles &amp; Users. Takes effect on the next read.
            </p>
            <Table headers={['Audience', 'Sees']}>
              <tr>
                <Td kind="text">The person or account it is about</Td>
                <Td kind="text">
                  <StatusBadge tone="success">Full</StatusBadge>{' '}
                  <span className="op-dp__note">Always: everybody may see their own data.</span>
                </Td>
              </tr>
              {[...AUDIENCES, ...snap.roles.map(r => ({ key: `role:${r.id}`, label: r.name }))].map(a => {
                const role = snap.roles.find(r => `role:${r.id}` === a.key)
                const current = (form.grid[a.key] as Visibility | undefined)
                  ?? (role ? roleVisibility(form.grid, role.id, form.cls, role).value : defaultVisibility(a.key, form.cls, form.kind))
                return (
                  <tr key={a.key}>
                    <Td kind="text">{a.label}</Td>
                    <Td>
                      <Select aria-label={`${a.label} sees`} value={current}
                        onChange={e => setForm({ ...form, grid: { ...form.grid, [a.key]: e.target.value }, gridDirty: true })}>
                        {VISIBILITIES.map(v => <option key={v} value={v}>{VISIBILITY_LABEL[v]}</option>)}
                      </Select>
                    </Td>
                  </tr>
                )
              })}
            </Table>
            {problem && <p role="alert" className="op-dp__refused">{problem}</p>}
          </>
        )}
      </Drawer>

      <Modal open={untag !== null} onClose={() => setUntag(null)}
        title={`Untag ${untag?.table_name ?? ''}.${untag?.column_name ?? ''}`}
        footer={
          <>
            <Btn variant="secondary" size="sm" onClick={() => setUntag(null)}>Keep it masked</Btn>
            <Btn variant="danger" size="sm" disabled={busy} onClick={() => { void doUntag() }}>{busy ? 'Working…' : 'Untag'}</Btn>
          </>
        }>
        <p className="op-dp__note">Every role will see this column in full. The reason is kept in the audit trail.</p>
        <FormField label="Why" required>
          <TextArea aria-label="Why" rows={3} value={why} onChange={e => setWhy(e.target.value)} />
        </FormField>
        {problem && <p role="alert" className="op-dp__refused">{problem}</p>}
      </Modal>
    </>
  )
}

/* ---------------------------------------------------------------- access -- */

const STATE_TONE = {
  pending: 'warning', active: 'success', expired: 'neutral', refused: 'danger', revoked: 'neutral',
} as const
const STATE_LABEL = {
  pending: 'Waiting for approval', active: 'Active', expired: 'Expired', refused: 'Refused', revoked: 'Revoked',
} as const

const whatOf = (g: UnmaskGrant) => (g.scope === 'record' ? 'Whole record' : `${g.table_name}.${g.column_name}`)

function AccessTab({ snap, onSaid, onChanged }: {
  snap: DataProtectionSnapshot; onSaid: (s: Said) => void; onChanged: () => Promise<void>
}) {
  const [deciding, setDeciding] = useState<{ grant: UnmaskGrant; decision: 'approve' | 'refuse' } | null>(null)
  const [note, setNote] = useState('')
  const [busy, setBusy] = useState(false)
  const [problem, setProblem] = useState<string | null>(null)
  const [range, setRange] = useState({ from: '', to: '' })
  const [viewer, setViewer] = useState('all')
  const [subject, setSubject] = useState('')

  const pending = snap.grants.filter(g => g.status === 'pending')
  const decided = snap.grants.filter(g => g.status !== 'pending')
  const viewers = [...new Set(snap.log.map(l => l.viewer_name))].sort()
  const needle = subject.trim().toLowerCase()
  const log = snap.log.filter(l =>
    (!range.from || l.read_at.slice(0, 10) >= range.from) &&
    (!range.to || l.read_at.slice(0, 10) <= range.to) &&
    (viewer === 'all' || l.viewer_name === viewer) &&
    (!needle || `${l.subject_kind} ${l.subject_id}`.toLowerCase().includes(needle)))

  const decide = async () => {
    if (!deciding) return
    setBusy(true); setProblem(null)
    const res = deciding.decision === 'approve'
      ? await approveUnmask(deciding.grant.id, note)
      : await refuseUnmask(deciding.grant.id, note)
    setBusy(false)
    if (!res.ok) { setProblem(res.reason); return }
    onSaid({ ok: true, text: deciding.decision === 'approve'
      ? `${deciding.grant.requested_by_name} can see it for ${MINUTES_LABEL[deciding.grant.minutes]}.`
      : `${deciding.grant.requested_by_name}'s request was refused.` })
    setDeciding(null); setNote('')
    void onChanged()
  }

  /* Approve and Refuse are a second operator's, and need pii.view_pii; Open
     is the requester's own, once a pii grant is approved (it logs the reads,
     after which the masked screens show the values). */
  const mine = (g: UnmaskGrant) => !!snap.me?.id && g.requested_by === snap.me.id
  /* Only once the signed-in operator is known: unknown is not allowed. */
  const canDecide = (g: UnmaskGrant) => !!snap.me?.id && snap.me.canPii && !mine(g)
  const open = async (g: UnmaskGrant) => {
    const res = await openGrant(g.id)
    onSaid(res.ok
      ? { ok: true, text: `Opened: ${g.subject_kind} ${g.subject_id} shows unmasked until ${fmtDateTime(g.expires_at)}.` }
      : { ok: false, text: res.reason })
  }

  const revoke = async (g: UnmaskGrant) => {
    const res = await revokeUnmask(g.id)
    onSaid(res.ok ? { ok: true, text: 'The grant was revoked.' } : { ok: false, text: res.reason })
    if (res.ok) void onChanged()
  }

  return (
    <>
      <section aria-label="Waiting for approval" className="op-dp__area">
        <h3 className="op-dp__h">Waiting for approval</h3>
        {pending.length === 0
          ? <p className="op-dp__note">No request is waiting.</p>
          : (
            <Table headers={['Asked', 'By', 'Whose', 'What', 'For', 'Reason', 'Actions']}>
              {pending.map(g => (
                <tr key={g.id}>
                  <Td kind="date">{fmtDateTime(g.requested_at)}</Td>
                  <Td kind="text">{g.requested_by_name}</Td>
                  <Td kind="id"><span className="c-mono">{g.subject_kind} {g.subject_id}</span></Td>
                  <Td kind="text">{whatOf(g)}</Td>
                  <Td kind="text">{MINUTES_LABEL[g.minutes]}</Td>
                  <Td kind="text" clamp={2} title={g.reason}>{g.reason}</Td>
                  <Td>
                    <RowActions label={g.requested_by_name} actions={[
                      canDecide(g) && { id: 'approve', label: 'Approve', variant: 'primary', srOnly: `${g.requested_by_name}'s request`,
                        onClick: () => { setProblem(null); setNote(''); setDeciding({ grant: g, decision: 'approve' }) } },
                      canDecide(g) && { id: 'refuse', label: 'Refuse', variant: 'danger', srOnly: `${g.requested_by_name}'s request`,
                        onClick: () => { setProblem(null); setNote(''); setDeciding({ grant: g, decision: 'refuse' }) } },
                    ]} />
                  </Td>
                </tr>
              ))}
            </Table>
          )}
      </section>

      <section aria-label="Grants" className="op-dp__area">
        <h3 className="op-dp__h">Grants</h3>
        {decided.length === 0
          ? <p className="op-dp__note">Nobody has asked to see a masked value yet.</p>
          : (
            <Table headers={['Asked', 'By', 'Whose', 'What', 'State', 'Until', 'Decided by', 'Actions']}>
              {decided.map(g => {
                const state = grantState(g)
                return (
                  <tr key={g.id}>
                    <Td kind="date">{fmtDateTime(g.requested_at)}</Td>
                    <Td kind="text">{g.requested_by_name}</Td>
                    <Td kind="id"><span className="c-mono">{g.subject_kind} {g.subject_id}</span></Td>
                    <Td kind="text" title={g.reason}>{whatOf(g)}</Td>
                    <Td kind="status"><StatusBadge tone={STATE_TONE[state]}>{STATE_LABEL[state]}</StatusBadge></Td>
                    <Td kind="date">{fmtDateTime(g.expires_at)}</Td>
                    <Td kind="text">{g.decided_by_name ?? (g.class === 'pi' ? 'Not needed' : '—')}</Td>
                    <Td>
                      <RowActions label={`${g.requested_by_name}'s grant`} actions={[
                        state === 'active' && g.class === 'pii' && mine(g) && { id: 'open', label: 'Open', variant: 'primary',
                          srOnly: `your grant for ${g.subject_kind} ${g.subject_id}`, onClick: () => { void open(g) } },
                        state === 'active' && { id: 'revoke', label: 'Revoke', variant: 'danger', srOnly: `${g.requested_by_name}'s grant`, onClick: () => { void revoke(g) } },
                      ]} />
                    </Td>
                  </tr>
                )
              })}
            </Table>
          )}
      </section>

      <section aria-label="Access log" className="op-dp__area">
        <h3 className="op-dp__h">Access log</h3>
        <FilterBar ariaLabel="Access log filters"
          search={{ value: subject, onChange: setSubject, placeholder: 'Subject', ariaLabel: 'Subject' }}
          summary={`${log.length} of ${snap.log.length} reads`}>
          <DateRangeFilter from={range.from} to={range.to} onChange={setRange} label="Read between" />
          <Select aria-label="Operator" value={viewer} onChange={e => setViewer(e.target.value)}>
            <option value="all">Every operator</option>
            {viewers.map(v => <option key={v} value={v}>{v}</option>)}
          </Select>
        </FilterBar>
        {log.length === 0
          ? <p className="op-dp__note">No sensitive value has been read under a grant{snap.log.length ? ' that matches' : ''}.</p>
          : (
            <Table headers={['Read', 'Operator', 'Whose', 'Column']}>
              {log.map(l => (
                <tr key={l.id}>
                  <Td kind="date">{fmtDateTime(l.read_at)}</Td>
                  <Td kind="text">{l.viewer_name}</Td>
                  <Td kind="id"><span className="c-mono">{l.subject_kind} {l.subject_id}</span></Td>
                  <Td kind="id"><span className="c-mono">{l.table_name}.{l.column_name}</span></Td>
                </tr>
              ))}
            </Table>
          )}
      </section>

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
            {deciding.grant.requested_by_name} asked to see {whatOf(deciding.grant).toLowerCase()} of {deciding.grant.subject_kind}{' '}
            {deciding.grant.subject_id} for {MINUTES_LABEL[deciding.grant.minutes]}: “{deciding.grant.reason}”
          </p>
        )}
        <FormField label="Note">
          <TextInput aria-label="Note" value={note} onChange={e => setNote(e.target.value)} />
        </FormField>
        {problem && <p role="alert" className="op-dp__refused">{problem}</p>}
      </Modal>
    </>
  )
}
