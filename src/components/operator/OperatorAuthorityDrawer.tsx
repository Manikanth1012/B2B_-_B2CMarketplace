import { useState } from 'react'
import { useCan } from './CapabilityContext'
import { Drawer } from '../ui/Drawer'
import { Tabs } from '../ui/Tabs'
import { Toggle } from '../ui/Toggle'
import { StatusBadge } from '../ui/StatusBadge'
import {
  Btn, FormField, TextInput, TextArea, Select, FieldRow, Table, Td, EmptyState, ConfirmDialog, toast, fmtDateTime, StatusPill,
} from './shared'
import {
  saveRegime, saveConnection, testConnection, pauseAuthority, resumeAuthority, discardScheduledChange,
} from '../../lib/taxAuthorityRepo'
import type { RegimeForm, ConnectionForm } from '../../lib/taxAuthorityRepo'
import {
  CONNECTION_STATUS_TEXT, connectionTone, canGoLive, effectiveDateError, rulesChanged, latestClearances,
  clearanceReference, heldByPause,
} from '../../lib/taxAuthority'
import type { AuthorityConnection, AuthMethod, RegimeRevision } from '../../lib/taxAuthority'
import { STATUS_LABEL, STATUS_TONE } from '../../lib/einvoice'
import type { Regime, ClearanceRecord, Clearance } from '../../lib/einvoice'

const AUTH: { id: AuthMethod; label: string }[] = [
  { id: 'api_key', label: 'API key' },
  { id: 'basic', label: 'Basic (user and password)' },
  { id: 'oauth2', label: 'OAuth 2.0 client credentials' },
  { id: 'certificate', label: 'Client certificate' },
  { id: 'none', label: 'None' },
]

const TIMING: { id: Clearance; label: string }[] = [
  { id: 'before-issue', label: 'Before the document is issued' },
  { id: 'at-issue', label: 'As it is issued' },
  { id: 'after-issue', label: 'After it is issued' },
  { id: 'none', label: 'Not cleared' },
]

const today = () => new Date().toISOString().slice(0, 10)

const formOfRegime = (r: Regime): RegimeForm => ({
  market: r.market, authority: r.authority, scheme: r.scheme, clearance: r.clearance,
  covers_b2b: r.covers_b2b, covers_b2c: r.covers_b2c, returns_irn: r.returns_irn, returns_qr: r.returns_qr,
  returns_control_unit: r.returns_control_unit, cancel_hours: r.cancel_hours, note: r.note ?? '',
})

const formOfConn = (c: AuthorityConnection | null): ConnectionForm => ({
  endpoint: c?.endpoint ?? '', auth_method: c?.auth_method ?? 'api_key',
})

const RULE_LABEL: Record<string, string> = {
  clearance: 'when clearance happens', covers_b2b: 'covers business invoices', covers_b2c: 'covers consumer bills',
  returns_irn: 'returns an IRN', returns_qr: 'returns a QR code', returns_control_unit: 'returns a control unit number',
  cancel_hours: 'cancellation window (hours)',
}

/* Every rule a scheduled change alters, and what it becomes. */
function describeRules(rules: Partial<Regime>): string {
  const parts = Object.entries(rules).map(([k, v]) =>
    `${RULE_LABEL[k] ?? k} ${typeof v === 'boolean' ? (v ? 'on' : 'off') : `becomes ${String(v)}`}`)
  return parts.length > 0 ? parts.join('; ') : 'no rule changes'
}

/* The rules, with the date they take effect from. */
function RulesTab({ regime, pending, onChanged }: { regime: Regime; pending: RegimeRevision | null; onChanged: () => Promise<void> }) {
  const [form, setForm] = useState<RegimeForm>(formOfRegime(regime))
  const [eff, setEff] = useState(today())
  const [busy, setBusy] = useState(false)
  /* Spec 38 part 5: tax_authority_writer() is tax in full. */
  const mayTax = useCan('tax')
  const changed = rulesChanged(regime, form)
  const dateError = changed ? effectiveDateError(eff, today()) : null
  const set = <K extends keyof RegimeForm>(k: K, v: RegimeForm[K]) => setForm(f => ({ ...f, [k]: v }))
  const described = form.authority !== regime.authority || form.scheme !== regime.scheme || form.note !== (regime.note ?? '')

  const save = async () => {
    setBusy(true)
    const r = await saveRegime({ ...form, ...(changed ? { effective_from: eff } : {}) })
    setBusy(false)
    if (!r.ok) { toast(r.reason, 'error'); return }
    toast(r.scheduled_for ? `Saved. The new rules apply from ${r.scheduled_for}.` : 'Saved')
    await onChanged()
  }

  const discard = async () => {
    setBusy(true)
    const r = await discardScheduledChange(regime.market)
    setBusy(false)
    if (!r.ok) { toast(r.reason, 'error'); return }
    toast('The scheduled change is discarded.')
    await onChanged()
  }

  return (
    <div>
      {pending && (
        <p className="c-sub">
          A change is scheduled from {pending.effective_from}: {describeRules(pending.rules)}.{' '}
          <Btn size="sm" variant="tertiary" onClick={() => void discard()}>Discard scheduled change</Btn>
        </p>
      )}
      <FieldRow className="c-field-row--form">
        <FormField label="Authority" required><TextInput value={form.authority} onChange={e => set('authority', e.target.value)} /></FormField>
        <FormField label="Scheme" required><TextInput value={form.scheme} onChange={e => set('scheme', e.target.value)} /></FormField>
      </FieldRow>
      <FieldRow className="c-field-row--form">
        <FormField label="When clearance happens">
          <Select aria-label="When clearance happens" value={form.clearance} onChange={e => set('clearance', e.target.value)}>
            {TIMING.map(t => <option key={t.id} value={t.id}>{t.label}</option>)}
          </Select>
        </FormField>
        <FormField label="Cancellation window (hours)" hint="Zero means no cancellation: a mistake is corrected with a credit note.">
          <TextInput type="number" min={0} aria-label="Cancellation window (hours)" value={form.cancel_hours}
            onChange={e => set('cancel_hours', Math.max(0, Number(e.target.value) || 0))} />
        </FormField>
      </FieldRow>
      <FieldRow className="c-field-row--form">
        <Toggle label="Covers business invoices" checked={form.covers_b2b} onChange={v => set('covers_b2b', v)} />
        <Toggle label="Covers consumer bills" checked={form.covers_b2c} onChange={v => set('covers_b2c', v)} />
      </FieldRow>
      <FieldRow className="c-field-row--form">
        <Toggle label="Returns an IRN" checked={form.returns_irn} onChange={v => set('returns_irn', v)} />
        <Toggle label="Returns a QR code" checked={form.returns_qr} onChange={v => set('returns_qr', v)} />
        <Toggle label="Returns a control unit number" checked={form.returns_control_unit} onChange={v => set('returns_control_unit', v)} />
      </FieldRow>
      <FormField label="Note"><TextArea value={form.note} onChange={e => set('note', e.target.value)} /></FormField>
      {changed && (
        <FormField label="Effective from" required
          hint={dateError ?? 'The new rules apply to documents issued from this date. Documents already issued keep the rules they were cleared under.'}>
          <TextInput type="date" aria-label="Effective from" min={today()} value={eff} onChange={e => setEff(e.target.value)} />
        </FormField>
      )}
      <div className="c-action-bar">
        <Btn onClick={() => void save()} loading={busy} disabled={!mayTax || (!changed && !described) || !!dateError}
             title={mayTax ? undefined : 'Changing tax rules needs Tax in full.'}>Save rules</Btn>
      </div>
    </div>
  )
}

/* The connection: endpoint, auth, credential hint, test, go live and pause. */
function ConnectionTab({ regime, conn, onChanged }: { regime: Regime; conn: AuthorityConnection | null; onChanged: () => Promise<void> }) {
  const [form, setForm] = useState<ConnectionForm>(formOfConn(conn))
  const [secret, setSecret] = useState('')
  const [busy, setBusy] = useState<null | 'save' | 'test' | 'mode' | 'pause'>(null)
  const mayTax = useCan('tax')
  const [checks, setChecks] = useState<string[]>([])
  const [pausing, setPausing] = useState(false)
  const [confirmPause, setConfirmPause] = useState(false)
  const [reason, setReason] = useState('')

  const saved = formOfConn(conn)
  const dirty = form.endpoint !== saved.endpoint || form.auth_method !== saved.auth_method || secret.trim() !== ''
  const live = conn?.mode === 'live'
  const paused = conn?.status === 'paused'
  const status = conn?.status ?? 'not_configured'
  const goLive = canGoLive(conn, dirty)

  const save = async (mode: 'sandbox' | 'live') => {
    setBusy(mode === 'live' || (live && !dirty) ? 'mode' : 'save')
    const r = await saveConnection(regime.market, form, secret, mode)
    setBusy(null)
    if (!r.ok) { toast(r.reason, 'error'); return }
    setSecret('')
    toast(mode === 'live' ? `Live: documents now go to ${regime.authority}` : 'Saved')
    await onChanged()
  }
  const runTest = async () => {
    setBusy('test')
    const r = await testConnection(regime.market)
    setBusy(null)
    setChecks(r.checks)
    toast(r.ok ? 'Test passed' : r.detail || 'Test failed', r.ok ? 'success' : 'error')
    await onChanged()
  }
  const pause = async () => {
    setBusy('pause')
    const r = await pauseAuthority(regime.market, reason)
    setBusy(null)
    if (!r.ok) { toast(r.reason, 'error'); return }
    setReason(''); setPausing(false)
    toast('Paused. New documents queue until it is resumed.')
    await onChanged()
  }
  const resume = async () => {
    setBusy('pause')
    const r = await resumeAuthority(regime.market)
    setBusy(null)
    if (!r.ok) { toast(r.reason, 'error'); return }
    const held = r.held > 0 ? ` ${r.held} still held.` : ''
    toast(r.sent > 0 ? `Resumed. ${r.sent} queued document${r.sent === 1 ? ' was' : 's were'} settled.${held}` : `Resumed.${held}`)
    await onChanged()
  }

  return (
    <div>
      <FieldRow className="c-field-row--form">
        <FormField label="Endpoint" required>
          <TextInput aria-label="Endpoint" value={form.endpoint} placeholder="https://api.authority.example"
            onChange={e => setForm({ ...form, endpoint: e.target.value })} />
        </FormField>
        <FormField label="Auth method">
          <Select aria-label="Auth method" value={form.auth_method} onChange={e => setForm({ ...form, auth_method: e.target.value as AuthMethod })}>
            {AUTH.map(a => <option key={a.id} value={a.id}>{a.label}</option>)}
          </Select>
        </FormField>
      </FieldRow>
      <FormField label="Credential"
        hint={conn?.secret_hint
          ? `One is loaded, ending ${conn.secret_hint}. Only the hint is kept here; typing replaces it.`
          : 'Only the last four characters are kept here, as a hint. The credential itself lives with the integration.'}>
        <TextInput type="password" aria-label="Credential" value={secret} onChange={e => setSecret(e.target.value)}
          placeholder={conn?.secret_hint ? 'Leave blank to keep the current one' : 'At least eight characters'} />
      </FormField>

      <div className="c-action-bar">
        <Btn onClick={() => void save('sandbox')} loading={busy === 'save'} disabled={!mayTax || !dirty}
             title={mayTax ? undefined : 'Changing the connection needs Tax in full.'}>Save</Btn>
        <StatusBadge tone={live ? 'success' : 'neutral'}>{live ? 'Live' : 'Sandbox'}</StatusBadge>
        <Btn variant="secondary" onClick={() => void runTest()} loading={busy === 'test'} disabled={dirty || !conn?.endpoint}>Test connection</Btn>
        {live
          ? <Btn variant="secondary" onClick={() => void save('sandbox')} loading={busy === 'mode'}>Back to sandbox</Btn>
          : <Btn onClick={() => void save('live')} loading={busy === 'mode'} disabled={!goLive}>Go live</Btn>}
        {paused
          ? <Btn variant="secondary" onClick={() => void resume()} loading={busy === 'pause'}>Resume</Btn>
          : <Btn variant="danger" onClick={() => setPausing(true)}>Pause</Btn>}
      </div>
      {dirty && <p className="c-sub">Save the changes, then test them. A change puts the connection back to untested.</p>}
      {!dirty && !live && !goLive && conn?.endpoint && !paused && <p className="c-sub">Run a passing test before going live.</p>}
      {regime.gated_on_connection && !live && (
        <p className="c-sub">Until this connection is live, its documents are recorded as not required and nothing is sent.</p>
      )}

      <div className="c-section-pad">
        <StatusBadge tone={connectionTone(status)}>{CONNECTION_STATUS_TEXT[status]}</StatusBadge>
        {paused && <p className="c-sub">Paused{conn?.paused_at ? ` ${fmtDateTime(conn.paused_at)}` : ''}: {conn?.pause_reason}</p>}
        <p className="c-sub">
          Last test: {conn?.last_test_at ? `${fmtDateTime(conn.last_test_at)} · ${conn.last_test_ok ? 'passed' : 'failed'}` : 'never'}
          {conn?.last_test_note ? ` — ${conn.last_test_note}` : ''}
        </p>
        {checks.length > 0 && <ul className="c-sub" aria-label="What failed">{checks.map(c => <li key={c}>{c}</li>)}</ul>}
        <p className="c-sub">Last successful call: {conn?.last_call_at ? fmtDateTime(conn.last_call_at) : 'never'}</p>
        {conn?.last_error && (
          <p className="c-sub">Last error{conn.last_error_at ? ` at ${fmtDateTime(conn.last_error_at)}` : ''}: {conn.last_error}</p>
        )}
      </div>

      {pausing && !paused && (
        <div className="c-section-pad">
          <FormField label="Why is it paused?" required>
            <TextInput aria-label="Reason for the pause" value={reason} onChange={e => setReason(e.target.value)} />
          </FormField>
          <div className="c-action-bar">
            <Btn variant="danger" disabled={reason.trim().length < 4} onClick={() => setConfirmPause(true)}>Pause submissions</Btn>
            <Btn variant="tertiary" onClick={() => setPausing(false)}>Cancel</Btn>
          </div>
        </div>
      )}
      <ConfirmDialog open={confirmPause} onClose={() => setConfirmPause(false)} title={`Pause ${regime.authority}`}
        message="New documents will queue as pending and nothing is sent until you resume. Documents already cleared are not touched."
        confirmLabel="Pause" danger onConfirm={() => void pause()} />
    </div>
  )
}

/* The last 20, with their status and IRN or control unit number. The operator
   console has no view of a single consumer bill or enterprise invoice to link
   to, so a document id is plain text until one exists: pass `onOpen` then. */
function RecentTab({ records, onOpen }: { records: ClearanceRecord[]; onOpen?: (r: ClearanceRecord) => void }) {
  if (records.length === 0) return <EmptyState message="Nothing has gone to this authority yet." />
  return (
    <Table headers={['Document', 'State', 'Reference']}>
      {records.map(r => (
        <tr key={r.id}>
          <Td kind="id">
            {onOpen
              ? <Btn size="sm" variant="tertiary" onClick={() => onOpen(r)}>{r.doc_id}</Btn>
              : <strong className="c-mono">{r.doc_id}</strong>}
          </Td>
          <Td kind="status">
            <StatusPill status={STATUS_TONE[r.status]} label={heldByPause(r) ? 'Held by a pause' : STATUS_LABEL[r.status]} />
          </Td>
          <Td kind="id"><span className="c-mono">{clearanceReference(r) ?? '—'}</span></Td>
        </tr>
      ))}
    </Table>
  )
}

export function AuthorityDrawer({ regime, conn, pending, records, onClose, onChanged, onOpenDocument }: {
  regime: Regime
  conn: AuthorityConnection | null
  pending: RegimeRevision | null
  records: readonly ClearanceRecord[]
  onClose: () => void
  onChanged: () => Promise<void>
  onOpenDocument?: (r: ClearanceRecord) => void
}) {
  const [tab, setTab] = useState('rules')
  return (
    <Drawer open onClose={onClose} title={regime.authority} description={regime.scheme} width="min(640px, 100vw)">
      <Tabs ariaLabel="Authority views" panelIdPrefix="authority-panel-" value={tab} onChange={setTab}
        tabs={[{ id: 'rules', label: 'Rules' }, { id: 'connection', label: 'Connection' }, { id: 'recent', label: 'Recent clearances' }]} />
      <div role="tabpanel" id={`authority-panel-${tab}`} aria-labelledby={`authority-panel-${tab}-tab`}>
        {tab === 'rules' && (
          <RulesTab key={`${JSON.stringify(regime)}|${pending?.id ?? ''}|${pending?.effective_from ?? ''}`}
            regime={regime} pending={pending} onChanged={onChanged} />
        )}
        {tab === 'connection' && <ConnectionTab regime={regime} conn={conn} onChanged={onChanged} />}
        {tab === 'recent' && <RecentTab records={latestClearances(records as ClearanceRecord[], regime.market)} onOpen={onOpenDocument} />}
      </div>
    </Drawer>
  )
}

/* "Add an authority": only the markets that have none. */
export function AddAuthorityDrawer({ markets, onClose, onChanged }: {
  markets: { code: string; name: string }[]
  onClose: () => void
  onChanged: () => Promise<void>
}) {
  const [form, setForm] = useState<RegimeForm>({
    market: markets[0]?.code ?? '', authority: '', scheme: '', clearance: 'at-issue', covers_b2b: true, covers_b2c: false,
    returns_irn: false, returns_qr: false, returns_control_unit: false, cancel_hours: 0, note: '',
  })
  const [eff, setEff] = useState(today())
  const [busy, setBusy] = useState(false)
  const dateError = effectiveDateError(eff, today())
  const ready = !!form.market && form.authority.trim().length >= 2 && form.scheme.trim().length >= 2 && !dateError

  const add = async () => {
    setBusy(true)
    const r = await saveRegime({ ...form, effective_from: eff })
    setBusy(false)
    if (!r.ok) { toast(r.reason, 'error'); return }
    toast('Added. It starts in sandbox; documents are not required until it is live.')
    await onChanged()
    onClose()
  }

  return (
    <Drawer open onClose={onClose} title="Add an authority" description="For a market that has none yet."
      footer={<><Btn variant="secondary" onClick={onClose}>Cancel</Btn><Btn onClick={() => void add()} loading={busy} disabled={!ready}>Add authority</Btn></>}>
      {markets.length === 0
        ? <EmptyState message="Every market already has an authority." />
        : (
          <div>
            <FormField label="Market" required>
              <Select aria-label="Market" value={form.market} onChange={e => setForm({ ...form, market: e.target.value })}>
                {markets.map(m => <option key={m.code} value={m.code}>{m.name} ({m.code})</option>)}
              </Select>
            </FormField>
            <FieldRow className="c-field-row--form">
              <FormField label="Authority" required><TextInput aria-label="Authority" value={form.authority} onChange={e => setForm({ ...form, authority: e.target.value })} /></FormField>
              <FormField label="Scheme" required><TextInput aria-label="Scheme" value={form.scheme} onChange={e => setForm({ ...form, scheme: e.target.value })} /></FormField>
            </FieldRow>
            <FormField label="When clearance happens">
              <Select aria-label="When clearance happens" value={form.clearance} onChange={e => setForm({ ...form, clearance: e.target.value })}>
                {TIMING.map(t => <option key={t.id} value={t.id}>{t.label}</option>)}
              </Select>
            </FormField>
            <FormField label="Effective from" required hint={dateError ?? 'Documents are cleared as not required until the connection is live.'}>
              <TextInput type="date" aria-label="Effective from" min={today()} value={eff} onChange={e => setEff(e.target.value)} />
            </FormField>
          </div>
        )}
    </Drawer>
  )
}
