import { useState, useEffect, useCallback } from 'react'
import { Plus, Check, X, Ban, RefreshCw, PauseCircle, PlayCircle, ChevronDown, ChevronRight, KeyRound, Radio, Send } from 'lucide-react'
import { Pager, usePaging } from '../Pager'
import { supabase } from '../../lib/supabase'
import type { OperatorApi } from '../../types'
import {
  SectionCard, Table, Td, StatusPill, EmptyState, fmtInt, fmtDate, Btn,
  Modal, FormField, TextInput, Select, TextArea, toast, Id, PageHeader, RowActions,
} from './shared'
import { Tabs } from '../ui/Tabs'
import { KpiCard, KpiRow } from '../ui/KpiCard'
import { Callout } from '../OnboardingJourney'
import { ComTab } from './OperatorComTab'
import { OperatorTmfTab } from './OperatorTmfTab'
import {
  LIFECYCLE_LABEL, KEY_STATE_LABEL, keyNote, maskedSecret, usable, sunsetWarning,
  usageOf, statusBreakdown, productionQueue, publishable, deprecatable, LIMITS, daysUntil, specSize,
  topicHealth, coverageGaps, DELIVERY_TONE,
  standardProblem, namedStandards, byDomain, standardLabel,
} from '../../lib/devPortal'
import type {
  Version, Credential, Application, Subscription, Environment, TmfStandard,
} from '../../lib/devPortal'
import {
  loadPortalAdmin, loadInbound, decideProductionAccess, publishVersion, addEndpoint,
  setLifecycle, setApplicationStatus, revokeCredential, rotateCredential,
  issueCredential, publishEvent, loadTmfStandards,
} from '../../lib/devPortalRepo'
import type { PortalAdmin, InboundView } from '../../lib/devPortalRepo'
import { safeAppPath } from '../../lib/url'

/* The marketplace's half of the developer portal.
 *
 * What was here published an API by asking for a name, a TM Forum number, a
 * version string and a one-line reason, and then offered a red Delete beside
 * every row. Both are wrong in the same direction: publishing produced
 * something no developer could call, and deleting took it away from whoever
 * was still calling it — with no notice, no sunset date, and no record it had
 * ever existed.
 *
 * So publishing now demands a version with a base path and at least one
 * endpoint, because a version with none is a name rather than an API. And
 * Delete is replaced by deprecation: a date at least a release cycle out and a
 * note saying what to do instead, which is what a caller needs in order to
 * move. Retiring a version is still possible — it is just something that
 * happens after the sunset date the callers were told about.
 *
 * The queue is the other half. Sellers can now ask for production, so somebody
 * has to answer, and a refusal has to carry a reason the seller can act on.
 */
type Tab = 'apis' | 'queue' | 'applications' | 'inbound' | 'com' | 'traffic' | 'tmf'

export function OperatorDeveloper() {
  const [admin, setAdmin] = useState<PortalAdmin | null>(null)
  const [apis, setApis] = useState<OperatorApi[]>([])
  const [tab, setTab] = useState<Tab>('apis')
  const [publishing, setPublishing] = useState<OperatorApi | null>(null)
  const [addingApi, setAddingApi] = useState(false)
  const [editApi, setEditApi] = useState<OperatorApi | null>(null)
  const [deprecating, setDeprecating] = useState<Version | null>(null)
  const [deciding, setDeciding] = useState<Subscription | null>(null)
  const [minted, setMinted] = useState<{ client_id?: string; client_secret?: string; note: string } | null>(null)
  const [suspending, setSuspending] = useState<Application | null>(null)
  const [issuing, setIssuing] = useState<Application | null>(null)
  const [inbound, setInbound] = useState<InboundView | null>(null)
  /* Just the count, for the tab badge. The tab loads the rest itself — pulling
     the whole fulfilment queue into this component to render a number would
     make every other tab wait for it. */
  const [comStuck, setComStuck] = useState(0)

  const reload = useCallback(async () => {
    const [a, list, inb, stuckCount] = await Promise.all([
      loadPortalAdmin(),
      supabase.from('operator_apis').select('*').order('sort_order'),
      loadInbound(),
      supabase.from('com_order').select('id', { count: 'exact', head: true })
        .in('state', ['rejected', 'failed']),
    ])
    setAdmin(a); setInbound(inb); setComStuck(stuckCount.count ?? 0)
    if (list.data) setApis(list.data as OperatorApi[])
  }, [])

  useEffect(() => { void reload() }, [reload])

  if (!admin) return <div style={{ textAlign: 'center', padding: '40px' }}><div className="spinner" style={{ margin: '0 auto' }} /></div>

  const { versions, subscriptions, applications, credentials, usage } = admin
  const queue = productionQueue(subscriptions)
  const liveSubs = subscriptions.filter(s => s.state === 'active')
  const undocumented = versions.filter(v => v.endpoints.length === 0)
  /* Required topics with nobody listening. Not a percentage — an order that
     reaches no seller. */
  const health = inbound ? topicHealth(inbound.topics, inbound.subscribers, inbound.deliveries) : []
  const silentRequired = health.filter(h => h.silent && h.topic.required).length
  const sandboxUse = usageOf(usage.filter(r => r.environment === 'sandbox'), LIMITS.sandbox.quota)
  const liveUse = usageOf(usage.filter(r => r.environment === 'production'), LIMITS.production.quota)

  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: '20px' }}>
      <PageHeader title="Developer Portal"
        description={`${apis.length} APIs · ${versions.length} versions · ${liveSubs.length} live subscriptions · ${applications.length} applications · ${credentials.filter(usable).length} keys authenticating`}
        actions={<Btn onClick={() => setAddingApi(true)}><Plus size={14} /> Publish an API</Btn>} />

      {admin.loadError && <Callout tone="danger" title="Some of this did not load">{admin.loadError}</Callout>}

      {queue.length > 0 && (
        <Callout tone={queue[0].waitingDays > 5 ? 'warning' : 'info'}
                 title={`${queue.length} production request${queue.length === 1 ? '' : 's'} waiting`}>
          {queue[0].sub.consumer_name} has been waiting {queue[0].waitingDays} day
          {queue[0].waitingDays === 1 ? '' : 's'} on {queue[0].sub.api_name} {queue[0].sub.version}.{' '}
          <button onClick={() => setTab('queue')} style={linkStyle}>Decide it</button>
        </Callout>
      )}

      {versions.some(v => v.spec && !v.spec.is_tmf_standard) && (
        <Callout tone="warning" title="Two published APIs carry a file that is not the standard they name">
          {versions.filter(v => v.spec && !v.spec.is_tmf_standard)
                   .map(v => `${v.api_name} (${v.spec!.tmf} — ${v.spec!.title} ${v.spec!.declared_version})`)
                   .join(', ')}. A developer looking up the standard will find a different document from
          the one published here. Replace the file, or change what the API claims to implement.
        </Callout>
      )}

      {undocumented.length > 0 && (
        <Callout tone="warning" title={`${undocumented.length} published version${undocumented.length === 1 ? ' has' : 's have'} no endpoints`}>
          {undocumented.map(v => `${v.api_name} ${v.version}`).join(', ')} — a developer opening the reference
          finds nothing to call. Add endpoints or move it back to draft.
        </Callout>
      )}

      <KpiRow label="Developer portal summary">
        <KpiCard variant="ops" label="Production requests waiting" value={String(queue.length)}
          tone={queue.length ? 'warning' : 'success'}
          status={queue.length ? `Oldest ${queue[0].waitingDays} days` : 'Queue is clear'} />
        <KpiCard variant="ops" label="Keys authenticating" value={String(credentials.filter(usable).length)}
          status={`${credentials.filter(c => c.state === 'revoked').length} revoked · ${credentials.filter(c => c.state === 'retiring').length} rotating`} />
        <KpiCard variant="ops" label="Sandbox traffic" value={fmtInt(sandboxUse.calls)}
          status={sandboxUse.successRate === null ? 'No calls recorded' : `${sandboxUse.successRate}% succeeded`} />
        <KpiCard variant="ops" label="Production traffic" value={fmtInt(liveUse.calls)}
          tone={liveUse.successRate !== null && liveUse.successRate < 95 ? 'danger' : undefined}
          status={liveUse.successRate === null ? 'No calls recorded' : `${liveUse.successRate}% succeeded${liveUse.successRate < 95 ? ' · below 95%' : ''}`} />
      </KpiRow>

      {/* The one interface the marketplace consumes rather than publishes
          ("Order management") sits here because it is an API surface an
          operator maintains, and it is labelled differently because nobody
          subscribes to it. */}
      <Tabs ariaLabel="Developer portal views" panelIdPrefix="dev-panel-" value={tab} onChange={id => setTab(id as Tab)}
        tabs={[
          { id: 'apis', label: 'APIs and versions' },
          { id: 'queue', label: 'Production queue', count: queue.length || undefined },
          { id: 'applications', label: 'Applications and keys' },
          { id: 'inbound', label: 'Inbound & events', count: silentRequired || undefined },
          { id: 'com', label: 'Order management', count: comStuck || undefined },
          { id: 'traffic', label: 'Traffic' },
          { id: 'tmf', label: 'TM Forum' },
        ]} />

      <div role="tabpanel" id={`dev-panel-${tab}`} aria-labelledby={`dev-panel-${tab}-tab`}
        style={{ display: 'flex', flexDirection: 'column', gap: '20px' }}>
      {tab === 'apis' && (
        <ApisTab apis={apis} versions={versions} subscriptions={subscriptions}
                 onEdit={setEditApi} onPublishVersion={setPublishing}
                 onDeprecate={setDeprecating} onChanged={() => void reload()} />
      )}

      {tab === 'queue' && (
        <QueueTab subscriptions={subscriptions} applications={applications} onDecide={setDeciding} />
      )}

      {tab === 'inbound' && inbound && (
        <InboundTab inbound={inbound} health={health} onChanged={() => void reload()} />
      )}

      {tab === 'applications' && (
        <ApplicationsTab admin={admin} onSuspend={setSuspending} onIssue={setIssuing}
                         onChanged={() => void reload()} onMinted={setMinted} />
      )}

      {tab === 'com' && <ComTab />}

      {tab === 'traffic' && <TrafficTab admin={admin} />}

      {tab === 'tmf' && <OperatorTmfTab appNames={new Map(applications.map(a => [a.id, a.name]))} />}
      </div>

      {(addingApi || editApi) && (
        <ApiModal api={editApi}
                  onClose={() => { setAddingApi(false); setEditApi(null) }}
                  onSaved={async () => { setAddingApi(false); setEditApi(null); await reload() }} />
      )}

      {publishing && (
        <PublishVersionModal api={publishing} onClose={() => setPublishing(null)}
                             onDone={async () => { setPublishing(null); await reload() }} />
      )}

      {deprecating && (
        <DeprecateModal version={deprecating} subscriptions={subscriptions}
                        onClose={() => setDeprecating(null)}
                        onDone={async () => { setDeprecating(null); await reload() }} />
      )}

      {deciding && (
        <DecideModal sub={deciding} applications={applications}
                     onClose={() => setDeciding(null)}
                     onDone={async (r) => { setDeciding(null); if (r) setMinted(r); await reload() }} />
      )}

      {minted && <MintedModal minted={minted} onClose={() => setMinted(null)} />}

      {suspending && (
        <SuspendModal app={suspending} onClose={() => setSuspending(null)}
                      onDone={async () => { setSuspending(null); await reload() }} />
      )}

      {issuing && (
        <IssueKeyModal app={issuing} subscriptions={subscriptions}
                       onClose={() => setIssuing(null)}
                       onDone={async (m) => { setIssuing(null); setMinted(m); await reload() }} />
      )}
    </div>
  )
}

/* ---- APIs and their versions ---------------------------------------------- */

function ApisTab({ apis, versions, subscriptions, onEdit, onPublishVersion, onDeprecate, onChanged }: {
  apis: OperatorApi[]; versions: Version[]; subscriptions: Subscription[]
  onEdit: (a: OperatorApi) => void; onPublishVersion: (a: OperatorApi) => void
  onDeprecate: (v: Version) => void; onChanged: () => void
}) {
  const page = usePaging(apis)
  const [open, setOpen] = useState<string | null>(null)
  /* Named, not numbered. "TMF685" reads as correct to anybody who does not
     know the register by heart, and "TMF685 Resource Pool Management" over a
     stock API does not — which is the whole reason the register is a table. */
  const [register, setRegister] = useState<TmfStandard[]>([])
  useEffect(() => { void loadTmfStandards().then(setRegister) }, [])

  const retire = async (v: Version) => {
    const left = daysUntil(v.sunset_on)
    if (left !== null && left > 0) {
      toast(`Callers were told this runs until ${v.sunset_on}. Retiring it now breaks that promise.`, 'error')
      return
    }
    const r = await setLifecycle(v.id, 'retired')
    toast(r.ok ? 'Retired. It no longer accepts calls, and its record stays.' : r.reason, r.ok ? 'success' : 'error')
    onChanged()
  }

  const makeCurrent = async (v: Version) => {
    const r = await setLifecycle(v.id, 'current')
    toast(r.ok ? `${v.api_name} ${v.version} is current.` : r.reason, r.ok ? 'success' : 'error')
    onChanged()
  }

  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: '12px' }}>
      <Callout tone="info" title="Deprecation, not deletion">
        A published API is something other people's code depends on. Deleting one takes it away with no
        notice and no record it existed — so a version is deprecated with a sunset date and a migration
        note, and only retired once that date has passed.
      </Callout>

      {apis.length === 0 ? <EmptyState message="No APIs published" /> : (
        <>
          {page.rows.map(a => {
            const vs = versions.filter(v => v.api_id === a.id)
            const isOpen = open === a.id
            const subs = subscriptions.filter(s => s.api_id === a.id && s.state === 'active')
            return (
              <SectionCard key={a.id} title={a.name}
                subtitle={`${standardLabel(a.standard, register)} · ${a.audience} · ${vs.length} version${vs.length === 1 ? '' : 's'} · ${subs.length} live subscription${subs.length === 1 ? '' : 's'} · ${a.why}`}
                action={
                  <div style={{ display: 'flex', gap: '6px' }}>
                    <Btn variant="secondary" size="sm" onClick={() => onEdit(a)}>Edit</Btn>
                    <Btn size="sm" onClick={() => onPublishVersion(a)}><Plus size={12} /> Version</Btn>
                    <Btn variant="secondary" size="sm" onClick={() => setOpen(isOpen ? null : a.id)}>
                      {isOpen ? <ChevronDown size={13} /> : <ChevronRight size={13} />} Versions
                    </Btn>
                  </div>
                }>
                {isOpen && (
                  <div style={{ padding: '8px 0' }}>
                    {vs.length === 0 ? (
                      <EmptyState message="No versions. Nobody can call this API until one is published with endpoints." />
                    ) : (
                      <Table headers={['Version', 'Lifecycle', 'Base path', 'Specification', 'Live here', 'Callers', 'Sunset', 'Actions']}>
                        {vs.map(v => {
                          const callers = subscriptions.filter(s => s.version_id === v.id && s.state === 'active')
                          const warn = sunsetWarning(v)
                          return (
                            <tr key={v.id}>
                              <Td kind="id"><strong>{v.version}</strong></Td>
                              {/* The lifecycle word itself. Mapping it onto
                                  another status made the pill say "pending"
                                  under a version that was deprecated. */}
                              <Td kind="status"><StatusPill status={v.lifecycle} /></Td>
                              <Td kind="id" style={{ fontFamily: 'var(--font-mono)' }}>{v.base_path}</Td>
                              {/* The published document, which is the thing a
                                  developer asks for and the operator had no
                                  way of seeing was missing. */}
                              <Td kind="text" nowrap>
                                {v.spec && safeAppPath(v.spec.file_path, '/specs/') ? (
                                  <a href={safeAppPath(v.spec.file_path, '/specs/') ?? undefined} download
                                     style={{ color: 'var(--info)', textDecoration: 'none' }}>
                                    {v.spec.tmf} {v.spec.declared_version}
                                    <span style={{ color: 'var(--text-tertiary)' }}>
                                      {' · '}{v.spec.operation_count} ops · {specSize(v.spec.file_bytes)}
                                    </span>
                                    {!v.spec.is_tmf_standard && (
                                      <span style={{ color: 'var(--warning)' }}> · not the standard</span>
                                    )}
                                  </a>
                                ) : <span style={{ color: 'var(--danger)', fontWeight: 600 }}>none published</span>}
                              </Td>
                              <Td kind="num">
                                {v.endpoints.length === 0
                                  ? <span style={{ color: 'var(--danger)', fontWeight: 600 }}>none</span>
                                  : v.endpoints.length}
                              </Td>
                              <Td kind="num">{callers.length}</Td>
                              <Td kind="text" style={{ maxWidth: '30ch' }}>
                                {v.sunset_on
                                  ? <span style={{ color: warn?.tone === 'danger' ? 'var(--danger)' : 'var(--warning)' }}>
                                      {v.sunset_on}{callers.length ? ` · ${callers.length} still calling` : ''}
                                    </span>
                                  : <span style={{ color: 'var(--text-tertiary)' }}>—</span>}
                              </Td>
                              <Td>
                                {/* Offering a button that always refuses is
                                    worse than not offering it, so Retire is
                                    disabled until the date the callers were
                                    given, and says why. */}
                                <RowActions label={`${v.api_name} ${v.version}`} actions={[
                                  v.lifecycle === 'draft' && { id: 'current', label: 'Make current', variant: 'primary', srOnly: `${v.api_name} ${v.version}`, onClick: () => void makeCurrent(v) },
                                  (v.lifecycle === 'current' || v.lifecycle === 'draft') && { id: 'deprecate', label: 'Deprecate', variant: 'secondary', srOnly: `${v.api_name} ${v.version}`, onClick: () => onDeprecate(v) },
                                  v.lifecycle === 'deprecated' && (() => {
                                    const left = daysUntil(v.sunset_on)
                                    const early = left !== null && left > 0
                                    return {
                                      id: 'retire', label: 'Retire', variant: 'danger' as const, disabled: early, srOnly: `${v.api_name} ${v.version}`,
                                      title: early
                                        ? `Callers were told this runs until ${v.sunset_on} — ${left} days away.`
                                        : 'The sunset date has passed.',
                                      onClick: () => void retire(v),
                                    }
                                  })(),
                                ]} />
                              </Td>
                            </tr>
                          )
                        })}
                      </Table>
                    )}
                  </div>
                )}
              </SectionCard>
            )
          })}
          <div style={{ padding: '0 4px' }}><Pager page={page} noun="APIs" /></div>
        </>
      )}
    </div>
  )
}

/* ---- The queue ------------------------------------------------------------ */

function QueueTab({ subscriptions, applications, onDecide }: {
  subscriptions: Subscription[]; applications: Application[]; onDecide: (s: Subscription) => void
}) {
  const queue = productionQueue(subscriptions)
  const decided = subscriptions
    .filter(s => s.environment === 'production' && s.state !== 'pending' && s.decided_at)
    .sort((a, b) => (b.decided_at ?? '').localeCompare(a.decided_at ?? ''))

  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: '16px' }}>
      <SectionCard title="Waiting on a decision"
                   subtitle={queue.length ? `${queue.length} request${queue.length === 1 ? '' : 's'}, oldest first` : 'Nothing outstanding'}>
        {queue.length === 0 ? (
          <div style={{ padding: '20px' }}><EmptyState message="No production requests waiting. Sellers keep their sandbox access either way." /></div>
        ) : (
          <div>
            {queue.map(({ sub, waitingDays }) => (
              <div key={sub.id} style={{ padding: '16px 20px', borderBottom: '1px solid var(--border)' }}>
                <div style={{ display: 'flex', gap: '10px', alignItems: 'center', flexWrap: 'wrap', marginBottom: '8px' }}>
                  <strong style={{ fontSize: 'var(--text-base)' }}>{sub.consumer_name}</strong>
                  <span style={{ fontSize: 'var(--text-sm)', color: 'var(--text-secondary)' }}>
                    {sub.api_name} {sub.version}
                  </span>
                  {sub.scopes.map(s => <Id key={s}>{s}</Id>)}
                  <span style={{
                    fontSize: 'var(--text-xs)', fontWeight: 700,
                    color: waitingDays > 5 ? 'var(--danger)' : 'var(--text-tertiary)',
                  }}>
                    waiting {waitingDays} day{waitingDays === 1 ? '' : 's'}
                  </span>
                </div>
                <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', marginBottom: '8px' }}>
                  Application: {applications.find(a => a.id === sub.application_id)?.name ?? sub.application_id}
                  {' · '}asked {fmtDate(sub.requested_at)}
                </div>
                {sub.use_case && (
                  <p style={{
                    fontSize: 'var(--text-sm)', color: 'var(--text-secondary)', lineHeight: 1.7,
                    maxWidth: '84ch', padding: '10px 14px', borderRadius: 'var(--radius)',
                    background: 'var(--info-bg)', marginBottom: '10px',
                  }}>
                    {sub.use_case}
                  </p>
                )}
                <Btn size="sm" onClick={() => onDecide(sub)}>Decide it</Btn>
              </div>
            ))}
          </div>
        )}
      </SectionCard>

      {decided.length > 0 && (
        <SectionCard title="Already decided" subtitle="Every refusal carries the reason the seller was given">
          <Table headers={['Seller', 'API', 'Scopes', 'Decision', 'By', 'When', 'Reason']}>
            {decided.map(s => (
              <tr key={s.id}>
                <Td kind="text">{s.consumer_name}</Td>
                <Td kind="text" nowrap>{s.api_name} {s.version}</Td>
                <Td kind="text" style={{ fontFamily: 'var(--font-mono)', maxWidth: '30ch' }}>{s.scopes.join(', ')}</Td>
                <Td kind="status"><StatusPill status={s.state} /></Td>
                <Td kind="text" nowrap>{s.decided_by}</Td>
                <Td kind="date">{fmtDate(s.decided_at)}</Td>
                <Td kind="text" clamp={2} style={{ maxWidth: '40ch' }} title={s.decision_note ?? undefined}>
                  {s.decision_note}
                </Td>
              </tr>
            ))}
          </Table>
        </SectionCard>
      )}
    </div>
  )
}

/* ---- Applications and their keys ------------------------------------------ */

function ApplicationsTab({ admin, onSuspend, onIssue, onChanged, onMinted }: {
  admin: PortalAdmin; onSuspend: (a: Application) => void; onIssue: (a: Application) => void
  onChanged: () => void
  onMinted: (m: { client_id?: string; client_secret?: string; note: string }) => void
}) {
  const { applications, credentials, subscriptions, usage, partners } = admin
  const page = usePaging(applications, { initialSize: 10 })

  const lift = async (a: Application) => {
    const r = await setApplicationStatus(a.id, 'active', '')
    toast(r.ok ? 'Suspension lifted. Its keys authenticate again.' : r.reason, r.ok ? 'success' : 'error')
    onChanged()
  }

  const kill = async (c: Credential) => {
    const why = window.prompt('Why is this key being revoked? The seller sees this.')
    if (!why?.trim()) return
    const r = await revokeCredential(c.id, why)
    toast(r.ok ? r.data.note : r.reason, r.ok ? 'success' : 'error')
    onChanged()
  }

  const roll = async (c: Credential) => {
    const r = await rotateCredential(c.id, 7)
    if (!r.ok) { toast(r.reason, 'error'); return }
    onMinted({ client_id: r.data.client_id, client_secret: r.data.client_secret, note: r.data.note })
    onChanged()
  }

  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: '14px' }}>
      {applications.length === 0 ? <EmptyState message="No applications registered" /> : (
        <>
          {page.rows.map(app => {
            const keys = credentials.filter(c => c.application_id === app.id)
            const subs = subscriptions.filter(s => s.application_id === app.id)
            const use = usageOf(usage.filter(r => r.application_id === app.id), LIMITS.production.quota)
            const seller = partners.find(p => p.id === app.partner_id)

            return (
              <SectionCard key={app.id} title={`${seller?.name ?? app.partner_id} — ${app.name}`}
                subtitle={`${app.description} · ${app.contact_name}, ${app.contact_email} · registered ${fmtDate(app.created_at)}`}
                action={
                  <div style={{ display: 'flex', gap: '6px' }}>
                    {/* The desk issuing a key directly. Every other route to a
                        credential runs through the seller or the queue, which
                        left an operator-onboarded partner with no way to get
                        one at all. */}
                    {app.status === 'active' && (
                      <Btn size="sm" onClick={() => onIssue(app)}><KeyRound size={13} /> Issue a key</Btn>
                    )}
                    {app.status === 'suspended'
                      ? <Btn variant="secondary" size="sm" onClick={() => void lift(app)}><PlayCircle size={13} /> Lift suspension</Btn>
                      : <Btn variant="danger" size="sm" onClick={() => onSuspend(app)}><PauseCircle size={13} /> Suspend</Btn>}
                  </div>
                }>
                <div style={{ padding: '14px 20px', display: 'flex', flexDirection: 'column', gap: '14px' }}>
                  {app.status === 'suspended' && (
                    <Callout tone="danger" title="Suspended">{app.suspended_why}</Callout>
                  )}

                  <Table headers={['Environment', 'Client ID', 'Secret', 'State', 'Last used', 'Actions']}>
                    {keys.map(c => (
                      <tr key={c.id}>
                        <Td kind="status"><StatusPill status={c.environment} /></Td>
                        <Td kind="id" style={{ fontFamily: 'var(--font-mono)' }}>{c.client_id}</Td>
                        <Td kind="id" style={{ fontFamily: 'var(--font-mono)' }}>
                          <span className="c-sub">{maskedSecret(c)}</span>
                        </Td>
                        <Td kind="text" style={{ maxWidth: '32ch' }}>
                          <div style={{ fontWeight: 600 }}>{KEY_STATE_LABEL[c.state]}</div>
                          <div className="c-sub">{keyNote(c)}</div>
                        </Td>
                        <Td kind="date">{c.last_used_at ? fmtDate(c.last_used_at) : 'never'}</Td>
                        <Td>
                          <RowActions label={c.client_id} actions={[
                            usable(c) && { id: 'rotate', label: 'Rotate', variant: 'secondary', icon: <RefreshCw size={12} />, srOnly: c.client_id, onClick: () => void roll(c) },
                            usable(c) && { id: 'revoke', label: 'Revoke', variant: 'danger', icon: <Ban size={12} />, srOnly: c.client_id, onClick: () => void kill(c) },
                          ]} />
                        </Td>
                      </tr>
                    ))}
                  </Table>

                  <div style={{ display: 'flex', gap: '24px', flexWrap: 'wrap', fontSize: 'var(--text-sm)' }}>
                    <Figure label="Subscriptions" value={`${subs.filter(s => s.state === 'active').length} live`} />
                    <Figure label="Calls recorded" value={fmtInt(use.calls)} />
                    <Figure label="Succeeded" value={use.successRate === null ? '—' : `${use.successRate}%`}
                            tone={use.successRate !== null && use.successRate < 90 ? 'bad' : undefined} />
                    <Figure label="Busiest day" value={use.peakDayOn ? `${fmtInt(use.peakDay)} on ${use.peakDayOn}` : '—'} />
                  </div>
                </div>
              </SectionCard>
            )
          })}
          <div style={{ padding: '0 4px' }}><Pager page={page} noun="applications" /></div>
        </>
      )}
    </div>
  )
}

/* ---- Traffic -------------------------------------------------------------- */

function TrafficTab({ admin }: { admin: PortalAdmin }) {
  const { usage, calls, applications, partners } = admin
  /* `calls` is the most recent page of individual records — enough to list, not
     enough to count from. Every figure below comes from `usage`, which is
     aggregated in the database and therefore sees every call. */
  const failures = calls.filter(c => c.status_code >= 400)
  const page = usePaging(failures, { initialSize: 15 })
  const codes = statusBreakdown(usage)
  const total = codes.reduce((a, c) => a + c.calls, 0)

  const nameOf = (appId: string | null) => {
    const app = applications.find(a => a.id === appId)
    if (!app) return appId ?? '—'
    return `${partners.find(p => p.id === app.partner_id)?.name ?? app.partner_id} — ${app.name}`
  }

  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: '16px' }}>
      <SectionCard title="What the gateway answered" subtitle={`Every one of ${fmtInt(total)} recorded calls`}>
        <Table headers={['Status', 'Calls', 'Share', 'What it means']}>
          {codes.map(({ code, calls: n, share }) => (
            <tr key={code}>
              <Td kind="id"><strong style={{
                color: code < 400 ? 'var(--success)' : code < 500 ? 'var(--warning)' : 'var(--danger)',
              }}>{code}</strong></Td>
              <Td kind="num">{fmtInt(n)}</Td>
              <Td kind="num">{share < 0.005 && n > 0 ? '<1%' : `${Math.round(share * 100)}%`}</Td>
              <Td kind="text">{CODE_MEANING[code] ?? ''}</Td>
            </tr>
          ))}
        </Table>
      </SectionCard>

      <SectionCard title="Recent failures"
                   subtitle={`The ${fmtInt(failures.length)} in the last ${fmtInt(calls.length)} calls — a 401 or 403 here is somebody's integration not working right now`}>
        {failures.length === 0 ? <EmptyState message="Nothing has failed." /> : (
          <>
            <Table headers={['When', 'Caller', 'Call', 'Status']}>
              {page.rows.map(c => (
                <tr key={c.id}>
                  <Td kind="date">{fmtDate(c.called_at)}</Td>
                  <Td kind="text">{nameOf(c.application_id)}</Td>
                  <Td kind="id" style={{ fontFamily: 'var(--font-mono)' }}>{c.method} {c.path}</Td>
                  <Td kind="num"><strong style={{ color: c.status_code < 500 ? 'var(--warning)' : 'var(--danger)' }}>{c.status_code}</strong></Td>
                </tr>
              ))}
            </Table>
            <div style={{ padding: '0 18px 12px' }}><Pager page={page} noun="failures" /></div>
          </>
        )}
      </SectionCard>
    </div>
  )
}

const CODE_MEANING: Record<number, string> = {
  200: 'Read succeeded.',
  201: 'Something was created.',
  401: 'The key was missing, expired or revoked. Somebody\'s integration is down.',
  403: 'The key was valid but did not carry the scope. Usually a subscription that needs widening.',
  404: 'No such endpoint on that version — often a caller still on a retired path.',
  429: 'Over the rate limit. If it is persistent the limit is wrong, not the caller.',
  500: 'Ours.',
}

/* ---- Modals --------------------------------------------------------------- */

function ApiModal({ api, onClose, onSaved }: {
  api: OperatorApi | null; onClose: () => void; onSaved: () => void
}) {
  /* No default standard. It used to open on TMF620 — Product Catalog
     Management — so a shipping API, a payment API, anything at all, was born
     claiming to be the product catalogue unless somebody noticed a field that
     already looked answered. An unanswered question has to look unanswered. */
  const [form, setForm] = useState<OperatorApi>(api ?? {
    id: '', name: '', standard: '', audience: 'Sellers', description: '', why: '',
    scopes: [], methods: ['GET'], environments: ['sandbox'], lifecycle: 'current',
    version: '1.0', subscriber_count: 0, sort_order: 0,
  })
  const [scopeText, setScopeText] = useState((api?.scopes ?? []).join(', '))

  /* The register, read rather than remembered. `own` is the escape hatch for
     the two APIs here that are 6D's own implementations — a marketplace does
     not only publish TM Forum standards, and forcing those into a number
     would be the TMF685 mistake with more ceremony. */
  const [register, setRegister] = useState<TmfStandard[]>([])
  const [own, setOwn] = useState(Boolean(api && namedStandards(api.standard).length === 0))
  useEffect(() => { void loadTmfStandards().then(setRegister) }, [])

  const save = async () => {
    if (!form.name.trim()) { toast('Name is required', 'error'); return }
    /* The database checks the same thing in `check_named_standard`. This is so
       the form can say what is wrong rather than relaying a trigger. */
    const claim = standardProblem(form.standard, register)
    if (claim) { toast(claim, 'error'); return }
    if (!form.why.trim()) { toast('Say in one line why this API exists.', 'error'); return }
    const scopes = scopeText.split(',').map(s => s.trim()).filter(Boolean)
    if (scopes.length === 0) {
      toast('An API with no scopes issues tokens that can do nothing.', 'error'); return
    }
    if (api) {
      const { error } = await supabase.from('operator_apis').update({ ...form, scopes }).eq('id', api.id)
      if (error) { toast(error.message, 'error'); return }
      toast('Updated.')
    } else {
      const id = `AP-${Math.random().toString(36).slice(2, 6).toUpperCase()}`
      const { error } = await supabase.from('operator_apis').insert({
        ...form, id, scopes, lifecycle: 'current', subscriber_count: 0, sort_order: 99,
      })
      if (error) { toast(error.message, 'error'); return }
      toast('Published. Add a version with endpoints — until then nobody can call it.')
    }
    onSaved()
  }

  return (
    <Modal open onClose={onClose} title={api ? `Edit ${api.name}` : 'Publish an API'}
      footer={<><Btn variant="secondary" onClick={onClose}>Cancel</Btn><Btn onClick={() => void save()}>Save</Btn></>}>
      <div style={{ display: 'flex', flexDirection: 'column', gap: '14px' }}>
        {!api && (
          <Callout tone="info">
            This creates the API. It becomes callable when you publish a version with at least one
            endpoint — a version with none is a name in a list.
          </Callout>
        )}
        <FormField label="Name" required>
          <TextInput value={form.name} onChange={e => setForm({ ...form, name: e.target.value })} />
        </FormField>
        <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: '12px' }}>
          <FormField label="TM Forum standard" required
                     hint={own
                       ? 'Name what it is. It will not be published against a standard.'
                       : 'Picked from the register, so a number that does not exist cannot be typed in.'}>
            {own ? (
              <TextInput value={form.standard} placeholder="6D internal, AsyncAPI, …"
                         onChange={e => setForm({ ...form, standard: e.target.value })} />
            ) : (
              <Select value={form.standard} onChange={e => setForm({ ...form, standard: e.target.value })}>
                <option value="">Which standard does this implement?</option>
                {byDomain(register).map(g => (
                  <optgroup key={g.domain} label={g.domain}>
                    {g.standards.map(s => (
                      <option key={s.code} value={s.code}>{s.code} {s.name}</option>
                    ))}
                  </optgroup>
                ))}
              </Select>
            )}
            <label style={{
              display: 'flex', gap: '6px', alignItems: 'center', marginTop: '6px',
              fontSize: 'var(--text-xs)', color: 'var(--text-secondary)', cursor: 'pointer',
            }}>
              <input type="checkbox" checked={own}
                     onChange={e => { setOwn(e.target.checked); setForm({ ...form, standard: '' }) }} />
              This is not a TM Forum API
            </label>
            {/* The register carries the reason a number is the wrong one where
                somebody has already got it wrong. TMF685 looks like a stock
                API and is not. */}
            {register.find(s => s.code === form.standard)?.note && (
              <p style={{ fontSize: 'var(--text-xs)', color: 'var(--warning)', margin: '6px 0 0', lineHeight: 1.5 }}>
                {register.find(s => s.code === form.standard)!.note}
              </p>
            )}
          </FormField>
          <FormField label="Audience">
            <TextInput value={form.audience} onChange={e => setForm({ ...form, audience: e.target.value })}
                       placeholder="Sellers, Buyers, Sellers + Buyers" />
          </FormField>
        </div>
        <FormField label="Description">
          <TextArea rows={3} value={form.description} onChange={e => setForm({ ...form, description: e.target.value })} />
        </FormField>
        <FormField label="Scopes" required
                   hint="Comma separated. A subscription can only ask for scopes listed here.">
          <TextInput value={scopeText} onChange={e => setScopeText(e.target.value)}
                     placeholder="catalogue:read, catalogue:write" />
        </FormField>
        <FormField label="Why does this API exist? (one line)" required
                   hint="If it cannot answer this, it probably should not be published.">
          <TextInput value={form.why} onChange={e => setForm({ ...form, why: e.target.value })} />
        </FormField>
      </div>
    </Modal>
  )
}

/* Publishing a version means publishing what it can do. The old flow let a
   version string be typed into a box and called it published. */
function PublishVersionModal({ api, onClose, onDone }: {
  api: OperatorApi; onClose: () => void; onDone: () => void
}) {
  const [v, setV] = useState({
    version: '', base_path: `/tmf-api/${api.name.toLowerCase().replace(/\s+/g, '')}/v1`,
    released_on: new Date().toISOString().slice(0, 10), notes: '',
  })
  const [eps, setEps] = useState<{
    method: string; path: string; summary: string; description: string
    scope: string; request_example: string; response_example: string
  }[]>([])
  const [busy, setBusy] = useState(false)

  const addBlank = () => setEps([...eps, {
    method: 'GET', path: '', summary: '', description: '',
    scope: api.scopes[0] ?? '', request_example: '', response_example: '{}',
  }])

  const submit = async () => {
    const check = publishable({ ...v, endpoints: eps })
    if (!check.ok) { toast(check.reason, 'error'); return }
    for (const e of eps) {
      if (!e.path.startsWith('/')) { toast(`"${e.path || '(blank)'}" is not a path — it starts with a slash.`, 'error'); return }
      if (!e.summary.trim()) { toast(`${e.method} ${e.path} needs a summary. A reference row with no sentence is a row nobody can use.`, 'error'); return }
      try { JSON.parse(e.response_example) } catch { toast(`The response example for ${e.method} ${e.path} is not valid JSON.`, 'error'); return }
      if (e.request_example.trim()) {
        try { JSON.parse(e.request_example) } catch { toast(`The request example for ${e.method} ${e.path} is not valid JSON.`, 'error'); return }
      }
    }

    setBusy(true)
    const created = await publishVersion({ api_id: api.id, ...v })
    if (!created.ok) { setBusy(false); toast(created.reason, 'error'); return }
    for (const e of eps) {
      const r = await addEndpoint({
        version_id: created.data, method: e.method, path: e.path, summary: e.summary,
        description: e.description, scope: e.scope,
        request_example: e.request_example.trim() ? JSON.parse(e.request_example) : null,
        response_example: JSON.parse(e.response_example),
      })
      if (!r.ok) { setBusy(false); toast(r.reason, 'error'); return }
    }
    setBusy(false)
    toast(`${api.name} ${v.version} published as a draft with ${eps.length} endpoint${eps.length === 1 ? '' : 's'}. Make it current when you are ready.`)
    onDone()
  }

  return (
    <Modal open onClose={onClose} title={`Publish a version of ${api.name}`}
      footer={<><Btn variant="secondary" onClick={onClose}>Cancel</Btn>
               <Btn disabled={busy} onClick={() => void submit()}>{busy ? 'Publishing…' : 'Publish as draft'}</Btn></>}>
      <div style={{ display: 'flex', flexDirection: 'column', gap: '14px' }}>
        <Callout tone="info" title="A version needs endpoints">
          The reference page, the sandbox console and the downloadable OpenAPI document are all generated
          from the endpoints you add here. Publish with none and a developer opens the reference to
          nothing.
        </Callout>

        <div style={{ display: 'grid', gridTemplateColumns: '1fr 2fr 1fr', gap: '12px' }}>
          <FormField label="Version" required hint="1.0, 2.1 — callers pin to it.">
            <TextInput value={v.version} onChange={e => setV({ ...v, version: e.target.value })} placeholder="1.0" />
          </FormField>
          <FormField label="Base path" required>
            <TextInput value={v.base_path} onChange={e => setV({ ...v, base_path: e.target.value })} />
          </FormField>
          <FormField label="Released on">
            <TextInput type="date" value={v.released_on} onChange={e => setV({ ...v, released_on: e.target.value })} />
          </FormField>
        </div>

        <FormField label="Release notes">
          <TextArea rows={2} value={v.notes} onChange={e => setV({ ...v, notes: e.target.value })} />
        </FormField>

        <div>
          <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center', marginBottom: '8px' }}>
            <strong style={{ fontSize: 'var(--text-sm)' }}>
              Endpoints ({eps.length}){eps.length === 0 ? ' — at least one is required' : ''}
            </strong>
            <Btn variant="secondary" size="sm" onClick={addBlank}><Plus size={12} /> Add an endpoint</Btn>
          </div>

          {eps.map((e, i) => (
            <div key={i} style={{
              border: '1px solid var(--border)', borderRadius: 'var(--radius-md)',
              padding: '12px', marginBottom: '10px', display: 'flex', flexDirection: 'column', gap: '10px',
            }}>
              <div style={{ display: 'grid', gridTemplateColumns: '110px 1fr 1fr auto', gap: '10px', alignItems: 'end' }}>
                <FormField label="Method">
                  <Select value={e.method} onChange={ev => patch(i, { method: ev.target.value })}>
                    {['GET', 'POST', 'PATCH', 'PUT', 'DELETE'].map(m => <option key={m}>{m}</option>)}
                  </Select>
                </FormField>
                <FormField label="Path">
                  <TextInput value={e.path} onChange={ev => patch(i, { path: ev.target.value })} placeholder="/productOffering" />
                </FormField>
                <FormField label="Scope">
                  <Select value={e.scope} onChange={ev => patch(i, { scope: ev.target.value })}>
                    {api.scopes.map(s => <option key={s}>{s}</option>)}
                  </Select>
                </FormField>
                <Btn variant="secondary" size="sm" onClick={() => setEps(eps.filter((_, j) => j !== i))}>
                  <X size={12} />
                </Btn>
              </div>
              <FormField label="Summary" hint="One line, shown in the reference list.">
                <TextInput value={e.summary} onChange={ev => patch(i, { summary: ev.target.value })} />
              </FormField>
              <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: '10px' }}>
                <FormField label="Request example" hint="JSON, or blank for a read.">
                  <TextArea rows={3} value={e.request_example} onChange={ev => patch(i, { request_example: ev.target.value })}
                            style={{ fontFamily: 'monospace', fontSize: 'var(--text-xs)' }} />
                </FormField>
                <FormField label="Response example" hint="JSON. Shown in the reference and returned by the sandbox.">
                  <TextArea rows={3} value={e.response_example} onChange={ev => patch(i, { response_example: ev.target.value })}
                            style={{ fontFamily: 'monospace', fontSize: 'var(--text-xs)' }} />
                </FormField>
              </div>
            </div>
          ))}
        </div>
      </div>
    </Modal>
  )

  function patch(i: number, over: Partial<(typeof eps)[number]>) {
    setEps(eps.map((e, j) => j === i ? { ...e, ...over } : e))
  }
}

/* What replaced the red Delete. */
function DeprecateModal({ version, subscriptions, onClose, onDone }: {
  version: Version; subscriptions: Subscription[]; onClose: () => void; onDone: () => void
}) {
  const [sunset, setSunset] = useState('')
  const [note, setNote] = useState('')
  const [busy, setBusy] = useState(false)
  const callers = subscriptions.filter(s => s.version_id === version.id && s.state === 'active')

  const submit = async () => {
    const check = deprecatable(version, sunset, note)
    if (!check.ok) { toast(check.reason, 'error'); return }
    setBusy(true)
    const r = await setLifecycle(version.id, 'deprecated', sunset, note)
    setBusy(false)
    if (!r.ok) { toast(r.reason, 'error'); return }
    toast(`${version.api_name} ${version.version} is deprecated. ${callers.length} caller${callers.length === 1 ? '' : 's'} will see the sunset date and your note.`)
    onDone()
  }

  return (
    <Modal open onClose={onClose} title={`Deprecate ${version.api_name} ${version.version}`}
      footer={<><Btn variant="secondary" onClick={onClose}>Cancel</Btn>
               <Btn disabled={busy} onClick={() => void submit()}>{busy ? 'Saving…' : 'Deprecate it'}</Btn></>}>
      <div style={{ display: 'flex', flexDirection: 'column', gap: '14px' }}>
        {callers.length > 0 ? (
          <Callout tone="warning" title={`${callers.length} seller${callers.length === 1 ? ' is' : 's are'} calling this version`}>
            {callers.map(c => c.consumer_name).join(', ')}. They will see the sunset date and your note on
            their own screens from the moment you save this.
          </Callout>
        ) : (
          <Callout tone="info">Nobody is calling this version. Deprecating it is free.</Callout>
        )}

        <FormField label="Sunset date" required
                   hint="When it stops answering. At least 30 days out — callers need a release cycle to move in.">
          <TextInput type="date" value={sunset} onChange={e => setSunset(e.target.value)} />
        </FormField>

        <FormField label="What should callers do instead?" required
                   hint="Name what changed and what to move to. This is the whole value of a deprecation.">
          <TextArea rows={4} value={note} onChange={e => setNote(e.target.value)}
                    placeholder="v2.1 replaces the single price field with prices[], one entry per market and currency. A v2.0 caller reading price gets the home-market price and will misquote every other market." />
        </FormField>
      </div>
    </Modal>
  )
}

function DecideModal({ sub, applications, onClose, onDone }: {
  sub: Subscription; applications: Application[]
  onClose: () => void
  onDone: (minted: { client_id?: string; client_secret?: string; note: string } | null) => void
}) {
  const [note, setNote] = useState('')
  const [busy, setBusy] = useState(false)
  const app = applications.find(a => a.id === sub.application_id)

  const decide = async (approve: boolean) => {
    setBusy(true)
    const r = await decideProductionAccess(sub.id, approve, note)
    setBusy(false)
    if (!r.ok) { toast(r.reason, 'error'); return }
    toast(r.data.note)
    onDone(r.data.client_secret
      ? { client_id: r.data.client_id, client_secret: r.data.client_secret, note: r.data.note }
      : null)
  }

  return (
    <Modal open onClose={onClose} title={`${sub.consumer_name} — production access`}
      footer={
        <div style={{ display: 'flex', gap: '8px', justifyContent: 'space-between', width: '100%' }}>
          <Btn variant="secondary" onClick={onClose}>Cancel</Btn>
          <div style={{ display: 'flex', gap: '8px' }}>
            <Btn variant="danger" disabled={busy} onClick={() => void decide(false)}><X size={13} /> Refuse</Btn>
            <Btn disabled={busy} onClick={() => void decide(true)}><Check size={13} /> Approve and issue a live key</Btn>
          </div>
        </div>
      }>
      <div style={{ display: 'flex', flexDirection: 'column', gap: '14px' }}>
        <div style={{ fontSize: 'var(--text-sm)', color: 'var(--text-secondary)', lineHeight: 1.7 }}>
          <strong>{app?.name ?? sub.application_id}</strong> is asking for {sub.api_name} {sub.version} on
          production, carrying <code>{sub.scopes.join(', ')}</code>. Contact: {app?.contact_name} ({app?.contact_email}).
        </div>

        {sub.use_case && (
          <div style={{
            padding: '12px 14px', borderRadius: 'var(--radius)', background: 'var(--info-bg)',
            fontSize: 'var(--text-sm)', lineHeight: 1.7, maxWidth: '80ch',
          }}>
            {sub.use_case}
          </div>
        )}

        <Callout tone="warning" title="Approving mints a live key">
          It is shown once. Refusing writes your reason to the seller's screen — and a refusal with no
          reason is one they cannot act on, so it is required.
        </Callout>

        <FormField label="Your note" hint="Required to refuse. Optional to approve, but it is the record of why.">
          <TextArea rows={4} value={note} onChange={e => setNote(e.target.value)} />
        </FormField>
      </div>
    </Modal>
  )
}

function MintedModal({ minted, onClose }: {
  minted: { client_id?: string; client_secret?: string; note: string }; onClose: () => void
}) {
  return (
    <Modal open onClose={onClose} title="A live key has been issued"
           footer={<Btn onClick={onClose}>Done</Btn>}>
      <div style={{ display: 'flex', flexDirection: 'column', gap: '14px' }}>
        <Callout tone="warning" title="Shown once">{minted.note}</Callout>
        {minted.client_id && (
          <div>
            <div style={headingStyle}>Client ID</div>
            <pre style={codeStyle}>{minted.client_id}</pre>
          </div>
        )}
        {minted.client_secret && (
          <div>
            <div style={headingStyle}>Client secret</div>
            <pre style={codeStyle}>{minted.client_secret}</pre>
          </div>
        )}
        {/* Named rather than hidden: in a real portal the developer would get a
            one-time link and the marketplace would never see this value. It is
            here so the demo can show the exchange happening. */}
        <p style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', lineHeight: 1.6 }}>
          In a live deployment this secret would go straight to the seller's technical contact by one-time
          link and never appear on this screen. It is shown here so the exchange is visible end to end.
        </p>
      </div>
    </Modal>
  )
}

function SuspendModal({ app, onClose, onDone }: {
  app: Application; onClose: () => void; onDone: () => void
}) {
  const [why, setWhy] = useState('')
  const [busy, setBusy] = useState(false)

  const submit = async () => {
    if (!why.trim()) { toast('Say why. The seller sees this, and a suspension they cannot explain is one they cannot fix.', 'error'); return }
    setBusy(true)
    const r = await setApplicationStatus(app.id, 'suspended', why)
    setBusy(false)
    if (!r.ok) { toast(r.reason, 'error'); return }
    toast('Suspended. Its keys stop authenticating and the seller is told why.')
    onDone()
  }

  return (
    <Modal open onClose={onClose} title={`Suspend ${app.name}`}
      footer={<><Btn variant="secondary" onClick={onClose}>Cancel</Btn>
               <Btn variant="danger" disabled={busy} onClick={() => void submit()}>{busy ? 'Saving…' : 'Suspend it'}</Btn></>}>
      <div style={{ display: 'flex', flexDirection: 'column', gap: '14px' }}>
        <Callout tone="danger" title="Every key on this application stops working">
          Their other applications are unaffected — which is the reason applications exist as a separate
          thing from the seller.
        </Callout>
        <FormField label="Why?" required>
          <TextArea rows={3} value={why} onChange={e => setWhy(e.target.value)}
                    placeholder="Sustained 429s from a retry loop with no backoff, reported by the gateway team." />
        </FormField>
      </div>
    </Modal>
  )
}

/* ---- Inbound: what partners registered, and what reached them ------------- */

/* The marketplace calls fifteen partner endpoints and the operator could not
   see one of them. This is the other half of an integration — the half the
   marketplace depends on rather than the half it offers. */
function InboundTab({ inbound, health, onChanged }: {
  inbound: InboundView
  health: ReturnType<typeof topicHealth>
  onChanged: () => void
}) {
  const [open, setOpen] = useState<string | null>(null)
  const [busy, setBusy] = useState<string | null>(null)
  const gaps = coverageGaps(inbound.topics, inbound.subscribers)
  const recent = inbound.deliveries.slice(0, 60)
  const page = usePaging(recent, { initialSize: 12 })

  const fire = async (topicName: string) => {
    setBusy(topicName)
    const r = await publishEvent(topicName, `EVT-${Date.now().toString(36).toUpperCase()}`)
    setBusy(null)
    toast(r.ok ? r.data.note : r.reason, r.ok && r.data.delivered > 0 ? 'success' : 'error')
    onChanged()
  }

  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: '16px' }}>
      <Callout tone="info" title="Publish and subscribe, as TMF688 describes it">
        Every topic below is something the marketplace publishes. A seller subscribes by registering an
        endpoint against it — that registration is the hub. Delivery is recorded per subscriber, so
        "we sent it" is countable. <strong>Publish</strong> fans a topic out to everyone listening now
        and writes what happened to each.
      </Callout>

      {gaps.length > 0 && (
        <Callout tone="danger" title={`${gaps.length} seller${gaps.length === 1 ? ' is' : 's are'} not listening for something required`}>
          {gaps.map(g => `${g.partner_name} (${g.missing.join(', ')})`).join('; ')}. A required event with
          nothing listening is not queued and not retried — the order simply does not reach them.
        </Callout>
      )}

      <SectionCard title="Topics" subtitle={`${inbound.topics.length} published · a seller subscribes by registering an endpoint`}>
        <div style={{ padding: '6px 0' }}>
          {health.map(h => {
            const isOpen = open === h.topic.id
            return (
              <div key={h.topic.id} style={{ borderBottom: '1px solid var(--border)', padding: '12px 20px' }}>
                <div style={{ display: 'flex', gap: '12px', alignItems: 'center', flexWrap: 'wrap' }}>
                  <Radio size={14} style={{ color: h.silent ? 'var(--danger)' : 'var(--success)' }} />
                  <span style={{ fontFamily: 'monospace', fontSize: 'var(--text-sm)', fontWeight: 700, minWidth: '24ch' }}>
                    {h.topic.name}
                  </span>
                  <Id>{h.topic.domain}</Id>
                  {h.topic.required && <StatusPill status="required" />}
                  <span style={{ fontSize: 'var(--text-sm)', color: 'var(--text-tertiary)', flex: 1 }}>
                    {h.topic.title}
                  </span>
                  <span style={{ fontSize: 'var(--text-xs)', color: h.silent ? 'var(--danger)' : 'var(--text-tertiary)' }}>
                    {h.listeners.length} listener{h.listeners.length === 1 ? '' : 's'}
                    {h.successRate !== null ? ` · ${h.successRate}% delivered` : ''}
                  </span>
                  <Btn variant="secondary" size="sm" disabled={busy === h.topic.name}
                       onClick={() => void fire(h.topic.name)}>
                    <Send size={12} /> {busy === h.topic.name ? 'Publishing…' : 'Publish'}
                  </Btn>
                  <Btn variant="secondary" size="sm" onClick={() => setOpen(isOpen ? null : h.topic.id)}>
                    {isOpen ? <ChevronDown size={12} /> : <ChevronRight size={12} />}
                  </Btn>
                </div>

                {h.warning && (
                  <div style={{
                    marginTop: '8px', fontSize: 'var(--text-xs)',
                    color: h.topic.required && h.silent ? 'var(--danger)' : 'var(--warning)',
                  }}>{h.warning}</div>
                )}

                {isOpen && (
                  <div style={{ marginTop: '12px', display: 'flex', flexDirection: 'column', gap: '12px' }}>
                    <p style={{ fontSize: 'var(--text-sm)', color: 'var(--text-secondary)', lineHeight: 1.6, maxWidth: '84ch' }}>
                      {h.topic.description}
                    </p>
                    <div>
                      <div style={headingStyle}>Payload</div>
                      <pre style={codeStyle}>{JSON.stringify(h.topic.payload, null, 2)}</pre>
                    </div>
                    <div>
                      <div style={headingStyle}>Listening</div>
                      {h.listeners.length === 0
                        ? <EmptyState message="Nobody. This topic is published and dropped." />
                        : (
                          <Table headers={['Seller', 'Endpoint', 'URL', 'Environment', 'Auth']}>
                            {h.listeners.map(l => (
                              <tr key={l.endpoint_id}>
                                <Td kind="text">{l.partner_name}</Td>
                                <Td kind="text">{l.endpoint_name}</Td>
                                <Td kind="id" style={{ fontFamily: 'var(--font-mono)' }}>
                                  {(l.url ?? '').replace('https://', '')}
                                </Td>
                                <Td kind="text" nowrap>{l.env}</Td>
                                <Td kind="id"><Id>{l.auth ?? ''}</Id></Td>
                              </tr>
                            ))}
                          </Table>
                        )}
                    </div>
                  </div>
                )}
              </div>
            )
          })}
        </div>
      </SectionCard>

      <SectionCard title="Registered endpoints"
                   subtitle={`${inbound.endpoints.length} across the marketplace · ${inbound.endpoints.filter(e => !e.enabled).length} disabled`}>
        <Table headers={['Seller', 'Endpoint', 'URL', 'Env', 'Auth', 'Subscribed to', 'Retry', 'State']}>
          {inbound.endpoints.map(e => (
            <tr key={e.id}>
              <Td kind="text">
                {inbound.subscribers.find(s => s.endpoint_id === e.id)?.partner_name ?? e.partner_id}
              </Td>
              <Td kind="text">{e.name}</Td>
              <Td kind="id" style={{ fontFamily: 'var(--font-mono)' }}>{e.url.replace('https://', '')}</Td>
              <Td kind="text" nowrap>{e.env}</Td>
              <Td kind="id"><Id>{e.auth}</Id></Td>
              <Td kind="text" style={{ fontFamily: 'var(--font-mono)', maxWidth: '34ch' }}>
                {e.events.join(', ')}
              </Td>
              <Td kind="text" nowrap>{e.retry} · {e.timeout_ms}ms</Td>
              <Td kind="status"><StatusPill status={e.enabled ? 'active' : 'paused'} /></Td>
            </tr>
          ))}
        </Table>
      </SectionCard>

      <SectionCard title="Recent deliveries" subtitle={`The last ${recent.length} of ${inbound.deliveries.length} recorded`}>
        <Table headers={['When', 'Topic', 'Seller', 'Reference', 'Attempts', 'Outcome', 'Detail']}>
          {page.rows.map(d => {
            const tone = DELIVERY_TONE[d.status]
            return (
              <tr key={d.id}>
                <Td kind="date">{fmtDate(d.delivered_at)}</Td>
                <Td kind="id" style={{ fontFamily: 'var(--font-mono)' }}>
                  {inbound.topics.find(t => t.id === d.topic_id)?.name ?? d.topic_id}
                </Td>
                <Td kind="text">
                  {inbound.subscribers.find(s => s.partner_id === d.partner_id)?.partner_name ?? '—'}
                </Td>
                <Td kind="id" style={{ fontFamily: 'var(--font-mono)' }}>{d.reference ?? '—'}</Td>
                <Td kind="num">{d.attempts}</Td>
                <Td kind="status">
                  <strong style={{
                    color: tone === 'ok' ? 'var(--success)' : tone === 'bad' ? 'var(--danger)' : 'var(--text-tertiary)',
                  }}>
                    {d.status}{d.http_status ? ` · ${d.http_status}` : ''}{d.ms ? ` · ${d.ms}ms` : ''}
                  </strong>
                </Td>
                <Td kind="text" clamp={2} style={{ maxWidth: '40ch' }} title={d.detail ?? undefined}>
                  {d.detail}
                </Td>
              </tr>
            )
          })}
        </Table>
        <div style={{ padding: '0 18px 12px' }}><Pager page={page} noun="deliveries" /></div>
      </SectionCard>
    </div>
  )
}

/* The desk minting a credential. Every other route runs through the seller or
   the production queue, which left a hand-onboarded partner with none. */
function IssueKeyModal({ app, subscriptions, onClose, onDone }: {
  app: Application; subscriptions: Subscription[]
  onClose: () => void
  onDone: (m: { client_id?: string; client_secret?: string; note: string }) => void
}) {
  const [env, setEnv] = useState<Environment>('sandbox')
  const [why, setWhy] = useState('')
  const [busy, setBusy] = useState(false)

  const liveOk = subscriptions.some(s =>
    s.application_id === app.id && s.environment === 'production' && s.state === 'active')

  const submit = async () => {
    setBusy(true)
    const r = await issueCredential(app.id, env, why)
    setBusy(false)
    if (!r.ok) { toast(r.reason, 'error'); return }
    onDone({ client_id: r.data.client_id, client_secret: r.data.client_secret, note: r.data.note })
  }

  return (
    <Modal open onClose={onClose} title={`Issue a key to ${app.name}`}
      footer={<><Btn variant="secondary" onClick={onClose}>Cancel</Btn>
               <Btn disabled={busy} onClick={() => void submit()}>{busy ? 'Issuing…' : 'Issue it'}</Btn></>}>
      <div style={{ display: 'flex', flexDirection: 'column', gap: '14px' }}>
        <Callout tone="info">
          For a partner the desk onboarded rather than one who registered themselves. The secret is shown
          once and goes to {app.contact_name} at {app.contact_email}.
        </Callout>

        <FormField label="Environment">
          <Select value={env} onChange={e => setEnv(e.target.value as Environment)}>
            <option value="sandbox">Sandbox</option>
            <option value="production">Production</option>
          </Select>
        </FormField>

        {env === 'production' && !liveOk && (
          <Callout tone="danger" title="This application holds no approved production subscription">
            Issuing a live key here would be granting production access around the queue. Decide their
            request first — the database will refuse this.
          </Callout>
        )}

        <FormField label="Why is this being issued?" required
                   hint="Goes on the record against the key. A credential the desk minted for no stated reason is one nobody can account for later.">
          <TextArea rows={3} value={why} onChange={e => setWhy(e.target.value)}
                    placeholder="Onboarded at the technical gate; their team cannot reach the portal until SSO is cut over." />
        </FormField>
      </div>
    </Modal>
  )
}

/* ---- Small pieces --------------------------------------------------------- */

const linkStyle: React.CSSProperties = {
  background: 'none', border: 'none', padding: 0, font: 'inherit',
  textDecoration: 'underline', cursor: 'pointer', color: 'inherit',
}

const headingStyle: React.CSSProperties = {
  fontSize: 'var(--text-xs)', fontWeight: 700, color: 'var(--text-tertiary)',
  textTransform: 'uppercase', letterSpacing: '0.04em', marginBottom: '6px',
}

const codeStyle: React.CSSProperties = {
  margin: 0, padding: '12px 14px', borderRadius: 'var(--radius)',
  background: 'var(--brand-navy)', color: 'var(--slate-100)',
  fontSize: 'var(--text-xs)', overflowX: 'auto', fontFamily: 'monospace',
}

function Figure({ label, value, tone }: { label: string; value: string; tone?: 'bad' }) {
  return (
    <div>
      <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>{label}</div>
      <div style={{ fontWeight: 700, color: tone === 'bad' ? 'var(--danger)' : 'var(--text)' }}>{value}</div>
    </div>
  )
}
