import { useEffect, useState } from 'react'
import { SectionCard, EmptyState, Btn, FormField, TextInput, Select, toast, PageHeader, FieldRow, fmtDateTime, Table, Td } from './shared'
import { StatusBadge } from '../ui/StatusBadge'
import { loadConnection, saveConnection, testConnection, loadMatrix } from '../../lib/ticketSlaRepo'
import type { ConnectionForm } from '../../lib/ticketSlaRepo'
import { CONNECTION_STATUS_TEXT, connectionTone, canGoLive, syncFailing } from '../../lib/ticketSla'
import type { TicketingConnection, AuthMethod, EscalationStep } from '../../lib/ticketSla'

/**
 * The escalation ladder, read-only: priority by level, the share of the
 * resolution target after which each level fires and who it goes to. Pulled
 * from the central system, or the local default until it sends one; edits
 * happen there, never here.
 */
function MatrixCard({ matrix, system }: { matrix: readonly EscalationStep[]; system: string | null }) {
  const central = matrix.some(m => m.source === 'central')
  const priorities = [...new Set(matrix.map(m => m.priority))].sort()
  const cell = (p: string, level: number) => {
    const m = matrix.find(x => x.priority === p && x.level === level)
    return m ? <>{m.share_pct}%<div className="c-sub">{m.escalate_to}</div></> : '—'
  }
  return (
    <SectionCard title="Escalation matrix"
      subtitle={central ? `Edited in ${system || 'the central system'}; shown here read-only.` : 'The local default, until the central system sends its own.'}
      action={<StatusBadge tone={central ? 'info' : 'neutral'}>{central ? `From ${system || 'the central system'}` : 'Local default'}</StatusBadge>}>
      {matrix.length === 0 ? <EmptyState message="No escalation matrix has loaded." /> : (
        <Table headers={['Priority', 'Level 1', 'Level 2', 'Level 3']}>
          {priorities.map(p => (
            <tr key={p}>
              <Td kind="status"><strong>{p}</strong></Td>
              <Td kind="text">{cell(p, 1)}</Td>
              <Td kind="text">{cell(p, 2)}</Td>
              <Td kind="text">{cell(p, 3)}</Td>
            </tr>
          ))}
        </Table>
      )}
    </SectionCard>
  )
}

const AUTH: { id: AuthMethod; label: string }[] = [
  { id: 'api_key', label: 'API key' },
  { id: 'basic', label: 'Basic (user and password)' },
  { id: 'oauth2', label: 'OAuth 2.0 client credentials' },
  { id: 'none', label: 'None' },
]

const formOf = (c: TicketingConnection | null): ConnectionForm => ({
  system_name: c?.system_name ?? '', base_url: c?.base_url ?? '', auth_method: c?.auth_method ?? 'api_key',
})

/**
 * Operator › Platform › Ticketing connection (spec 24).
 *
 * The central ticketing system is the source of truth for SLAs and escalation.
 * Modelled on the channel check: "Test connection" sits beside the mode, and a
 * connection only goes live after a passing test of exactly what is saved.
 * The credential is reduced to a hint and never stored by the marketplace.
 */
export function OperatorTicketing() {
  const [loading, setLoading] = useState(true)
  const [available, setAvailable] = useState(true)
  const [conn, setConn] = useState<TicketingConnection | null>(null)
  const [form, setForm] = useState<ConnectionForm>(formOf(null))
  const [secret, setSecret] = useState('')
  const [busy, setBusy] = useState<null | 'save' | 'test' | 'mode'>(null)
  const [checks, setChecks] = useState<string[]>([])
  const [matrix, setMatrix] = useState<EscalationStep[]>([])

  useEffect(() => {
    void loadMatrix().then(setMatrix).catch(() => setMatrix([]))
    void loadConnection().then(r => {
      setAvailable(r.available)
      setConn(r.connection)
      setForm(formOf(r.connection))
      if (r.error) toast(r.error, 'error')
      setLoading(false)
    })
  }, [])

  if (loading) return <div style={{ textAlign: 'center', padding: '40px' }}><div className="spinner" style={{ margin: '0 auto' }} /></div>

  if (!available) {
    return (
      <div style={{ display: 'flex', flexDirection: 'column', gap: '20px' }}>
        <PageHeader title="Ticketing connection" description="Pull SLAs and escalations from the central ticketing system." />
        <SectionCard title="Not set up yet">
          <EmptyState message="The ticket SLA migration has not been applied to this database, so there is nothing to connect yet. Tickets keep their local SLA clock." />
        </SectionCard>
      </div>
    )
  }

  const saved = formOf(conn)
  const dirty = form.system_name !== saved.system_name || form.base_url !== saved.base_url
    || form.auth_method !== saved.auth_method || secret.trim() !== ''
  const live = conn?.mode === 'live'

  const save = async (mode: 'sandbox' | 'live') => {
    setBusy(mode === 'live' || (live && mode === 'sandbox' && !dirty) ? 'mode' : 'save')
    const r = await saveConnection(form, secret, mode)
    setBusy(null)
    if (!r.ok) { toast(r.reason, 'error'); return }
    setConn(r.connection); setForm(formOf(r.connection)); setSecret('')
    toast(mode === 'live' ? 'Live: SLAs and escalations now come from the central system' : 'Saved')
  }

  const runTest = async () => {
    setBusy('test')
    const r = await testConnection()
    const fresh = await loadConnection()
    setBusy(null)
    setChecks(r.checks)
    if (fresh.connection) { setConn(fresh.connection); setForm(formOf(fresh.connection)) }
    toast(r.ok ? 'Test passed' : r.detail || 'Test failed', r.ok ? 'success' : 'error')
  }

  const status = conn?.status ?? 'not_configured'
  const goLive = canGoLive(conn, dirty)

  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: '20px' }}>
      <PageHeader title="Ticketing connection"
        description="The central ticketing system is the source of truth for SLAs and escalation. The marketplace pulls what it says and publishes it." />

      <SectionCard title="Connection" subtitle="A connection only goes live after a passing test.">
        <div className="c-section-pad">
          <FieldRow className="c-field-row--form">
            <FormField label="System" required hint="ServiceNow, Jira Service Management, Zendesk, Freshservice or an in-house desk">
              <TextInput value={form.system_name} onChange={e => setForm({ ...form, system_name: e.target.value })} placeholder="e.g. ServiceNow" />
            </FormField>
            <FormField label="Base URL" required>
              <TextInput value={form.base_url} onChange={e => setForm({ ...form, base_url: e.target.value })} placeholder="https://example.service-now.com" />
            </FormField>
          </FieldRow>
          <FieldRow className="c-field-row--form">
            <FormField label="Auth method">
              <Select aria-label="Auth method" value={form.auth_method} onChange={e => setForm({ ...form, auth_method: e.target.value as AuthMethod })}>
                {AUTH.map(a => <option key={a.id} value={a.id}>{a.label}</option>)}
              </Select>
            </FormField>
            <FormField label="Credential"
              hint={conn?.secret_hint
                ? `One is loaded, ending ${conn.secret_hint}. Only the hint is kept here; typing replaces it.`
                : 'Only the last four characters are kept here, as a hint. The credential itself lives with the integration.'}>
              <TextInput type="password" aria-label="Credential" value={secret} onChange={e => setSecret(e.target.value)}
                placeholder={conn?.secret_hint ? 'Leave blank to keep the current one' : 'At least eight characters'} />
            </FormField>
          </FieldRow>

          <div className="c-action-bar">
            <Btn onClick={() => void save('sandbox')} loading={busy === 'save'} disabled={!dirty}>Save</Btn>
            <StatusBadge tone={live ? 'success' : 'neutral'}>{live ? 'Live' : 'Sandbox'}</StatusBadge>
            <Btn variant="secondary" onClick={() => void runTest()} loading={busy === 'test'} disabled={dirty || !conn?.base_url}>Test connection</Btn>
            {live
              ? <Btn variant="secondary" onClick={() => void save('sandbox')} loading={busy === 'mode'}>Back to sandbox</Btn>
              : <Btn onClick={() => void save('live')} loading={busy === 'mode'} disabled={!goLive}>Go live</Btn>}
          </div>
          {dirty && <p className="c-sub">Save the changes, then test them. A change puts the connection back to untested.</p>}
          {!dirty && !live && !goLive && conn?.base_url && <p className="c-sub">Run a passing test before going live.</p>}
        </div>
      </SectionCard>

      <MatrixCard matrix={matrix} system={conn?.system_name ?? null} />

      <SectionCard title="Status">
        <div className="c-section-pad" style={{ display: 'flex', flexDirection: 'column', gap: '8px' }}>
          <div><StatusBadge tone={connectionTone(status)}>{CONNECTION_STATUS_TEXT[status]}</StatusBadge></div>
          <div className="c-sub">
            Last test: {conn?.last_test_at ? `${fmtDateTime(conn.last_test_at)} · ${conn.last_test_ok ? 'passed' : 'failed'}` : 'never'}
            {conn?.last_test_note ? ` — ${conn.last_test_note}` : ''}
          </div>
          {checks.length > 0 && (
            <ul className="c-sub" aria-label="What failed">
              {checks.map(c => <li key={c}>{c}</li>)}
            </ul>
          )}
          <div className="c-sub">Last successful sync: {conn?.last_sync_at ? fmtDateTime(conn.last_sync_at) : 'never'}</div>
          {conn?.last_error && (
            <div className="c-sub" style={{ color: syncFailing(conn) ? 'var(--danger)' : undefined }}>
              Last error{conn.last_error_at ? ` at ${fmtDateTime(conn.last_error_at)}` : ''}: {conn.last_error}
            </div>
          )}
          <p className="c-sub">
            Figures arrive through <code className="c-mono">ingest_ticket_sla</code>, pushed by the central system or pulled by a poll.
            Until it is live, the queue shows the local estimate, labelled as such.
          </p>
        </div>
      </SectionCard>
    </div>
  )
}
