/**
 * Operator › Finance › Financing (spec 36).
 *
 * The financier is the lender: it decides credit, owns the loan and collects
 * it. This screen integrates and watches: the connections (live only after a
 * passing test), the rate card and its APR check, applications (a referral
 * waits on the financier; a sandbox one can be decided here), plans in
 * arrears (for information), integration health, and reconciliation of
 * payouts. Shared components only; before the migration it says so.
 */
import { useEffect, useState } from 'react'
import {
  SectionCard, EmptyState, Btn, Table, Td, TableRow, PageHeader, FilterBar, Select, Modal, FormField, TextInput,
  fmtDate, fmtDateTime, toast,
} from './shared'
import { StatusBadge } from '../ui/StatusBadge'
import { KpiCard, KpiRow } from '../ui/KpiCard'
import { Tabs } from '../ui/Tabs'
import { Drawer } from '../ui/Drawer'
import { Callout } from '../OnboardingJourney'
import { useCan } from './CapabilityContext'
import { PageLoading } from '../ui/PageLoading'
import { aprConsistent, applicationStatus, planStatus, canSimulate, canGoLive, fundedByLine } from '../../lib/financing'
import {
  loadFinancingBook, saveConnection, testConnection, simulateDecision, retryEvent, retryCall, acceptDifference, recordPayout,
} from '../../lib/financingRepo'
import type { FinancingBook, Connection } from '../../lib/financingRepo'

const CONN_TONE: Record<string, 'success' | 'warning' | 'danger' | 'info' | 'neutral'> = {
  connected: 'success', test_passed: 'info', untested: 'neutral', not_configured: 'neutral',
  test_failed: 'danger', failing: 'danger', paused: 'warning',
}
const CONN_TEXT: Record<string, string> = {
  connected: 'Connected', test_passed: 'Test passed', untested: 'Not tested', not_configured: 'Not configured',
  test_failed: 'Test failed', failing: 'Failing', paused: 'Paused',
}
const MATCH_TONE: Record<string, 'success' | 'warning' | 'danger' | 'info' | 'neutral'> = {
  matched: 'success', accepted: 'info', short: 'warning', over: 'warning', unmatched: 'danger',
}
const money = (n: number | null | undefined, cur: string) =>
  n == null ? '—' : `${cur} ${Number(n).toLocaleString(undefined, { minimumFractionDigits: 2, maximumFractionDigits: 2 })}`
const waited = (iso: string) => {
  const h = Math.max(0, (Date.now() - new Date(iso).getTime()) / 3_600_000)
  return h < 1 ? `${Math.round(h * 60)} min` : h < 48 ? `${Math.round(h)} h` : `${Math.round(h / 24)} days`
}

type Ask = { title: string; label: string; run: (reason: string) => Promise<{ ok: true } | { ok: false; reason: string }> }

const NEEDS_INTEGRATIONS = 'This needs Integrations in full.'

export function OperatorFinancing({ load = loadFinancingBook }: { load?: () => Promise<FinancingBook> }) {
  /* Spec 38 part 5: financing_is_operator() is integrations in full. */
  const mayIntegrate = useCan('integrations')
  const [book, setBook] = useState<FinancingBook | null>(null)
  const [tab, setTab] = useState('connections')
  const [state, setState] = useState('all')
  const [open, setOpen] = useState<string | null>(null)
  const [ask, setAsk] = useState<Ask | null>(null)
  const [reason, setReason] = useState('')
  const [busy, setBusy] = useState<string | null>(null)
  /* Record payout (spec 36, decision 11): a financier that pays by statement. */
  type Line = { application_ref: string; kind: 'funding' | 'clawback' | 'discount_back' | 'fee'; amount: string; discount: string }
  const blankLine = (): Line => ({ application_ref: '', kind: 'funding', amount: '', discount: '0' })
  const [payout, setPayout] = useState<null | { connection: string; paid_on: string; bank_ref: string; memo: string; lines: Line[] }>(null)

  const refresh = () => load().then(b => { setBook(b); if (b.error) toast(b.error, 'error') })
  useEffect(() => { void refresh() }, []) // eslint-disable-line react-hooks/exhaustive-deps

  if (!book) return <PageLoading label="Loading financing…" />

  if (!book.available) {
    return (
      <div className="c-stack">
        <PageHeader title="Financing" description="Device plans through third-party financiers." />
        <SectionCard title="Not set up yet">
          <EmptyState message="The device financing migration has not been applied to this database, so there are no financiers to connect yet. Checkout offers its other ways to pay." />
        </SectionCard>
      </div>
    )
  }

  const run = async (key: string, f: () => Promise<{ ok: true } | { ok: false; reason: string }>, done: string) => {
    setBusy(key)
    const r = await f()
    setBusy(null)
    if (!r.ok) { toast(r.reason, 'error'); return }
    toast(done)
    await refresh()
  }
  const provName = (id: string) => book.providers.find(p => p.id === id)?.name ?? id
  const webhookUrl = (c: Connection) => `${import.meta.env.VITE_SUPABASE_URL ?? '<project>'}/functions/v1/financing-webhook/${c.provider_id}/${c.market}`

  const arrears = book.plans.filter(p => p.state === 'in_arrears' || p.state === 'defaulted')
  const badEvents = book.events.filter(e => e.state === 'failed' || e.state === 'unmapped')
  const badCalls = book.outbox.filter(o => o.state === 'failed')
  const apps = book.applications.filter(a => state === 'all' || a.state === state)
  const app = book.applications.find(a => a.id === open) ?? null

  /* Reconciliation KPIs, per currency. */
  const month = new Date().toISOString().slice(0, 7)
  const currencies = [...new Set(book.plans.map(p => p.currency).concat(book.payouts.map(p => p.currency)))]
  const owed = (cur: string) => book.plans.filter(p => p.currency === cur && p.activated_on && p.funding_state !== 'funded')
    .reduce((t, p) => t + p.principal - p.refunded_total, 0)
  const received = (cur: string) => book.payouts.filter(p => p.currency === cur && p.paid_on.startsWith(month)).reduce((t, p) => t + p.net, 0)
  const discount = (cur: string) => book.payouts.filter(p => p.currency === cur && p.paid_on.startsWith(month)).reduce((t, p) => t + p.discount, 0)
  const mismatched = book.lines.filter(l => ['short', 'over', 'unmatched'].includes(l.match_state)).length
  const late = book.plans.filter(p => p.funding_state === 'late_funding').length

  return (
    <div className="c-stack">
      <PageHeader title="Financing"
        description="Device plans through third-party financiers. The financier decides credit, owns the loan and collects it; the marketplace integrates and pre-screens for eligibility only." />

      <Tabs ariaLabel="Financing" value={tab} onChange={setTab} tabs={[
        { id: 'connections', label: 'Connections', count: book.connections.length },
        { id: 'rates', label: 'Rate card', count: book.products.length },
        { id: 'applications', label: 'Applications', count: book.applications.length },
        { id: 'arrears', label: 'Plans in arrears', count: arrears.length },
        { id: 'health', label: 'Integration health', count: badEvents.length + badCalls.length },
        { id: 'recon', label: 'Reconciliation', count: mismatched },
      ]} />

      {tab === 'connections' && (
        <SectionCard title="Connections" subtitle="One per financier and market. A connection goes live only after a passing test of what is saved.">
          <Table headers={['Financier', 'Market', 'Mode', 'Status', 'Secrets', 'Webhook URL', 'Last test', 'Last error', '']}>
            {book.connections.map(c => {
              const sandboxProv = book.providers.find(p => p.id === c.provider_id)?.kind === 'sandbox'
              return (
                <tr key={c.id}>
                  <Td kind="text">{provName(c.provider_id)}{sandboxProv && <div><StatusBadge tone="warning">Sandbox: simulated financier</StatusBadge></div>}</Td>
                  <Td kind="id">{c.market}</Td>
                  <Td kind="text">{c.mode}</Td>
                  <Td kind="status"><StatusBadge tone={CONN_TONE[c.status] ?? 'neutral'}>{CONN_TEXT[c.status] ?? c.status}</StatusBadge></Td>
                  <Td kind="text">{c.secret_hint ?? 'none'} · {c.webhook_secret_hint ?? 'none'}</Td>
                  <Td kind="text" clamp>{sandboxProv ? 'In the database' : webhookUrl(c)}</Td>
                  <Td kind="date">{c.last_test_at ? fmtDateTime(c.last_test_at) : 'Never'}</Td>
                  <Td kind="text" clamp>{c.last_error ?? '—'}</Td>
                  <Td kind="text" nowrap>
                    <div className="c-flex c-gap-2">
                      <Btn size="sm" variant="secondary" loading={busy === `t-${c.id}`} disabled={!mayIntegrate} title={mayIntegrate ? undefined : NEEDS_INTEGRATIONS}
                        onClick={() => void run(`t-${c.id}`, () => testConnection(c.id), 'Test sent')}>Test</Btn>
                      {/* The sandbox runs in the database and never goes live. */}
                      {!sandboxProv && (
                        <Btn size="sm" disabled={!mayIntegrate || !canGoLive(c, false)} title={!mayIntegrate ? NEEDS_INTEGRATIONS : canGoLive(c, false) ? undefined : 'Run a passing test before going live.'}
                          onClick={() => void run(`l-${c.id}`, () => saveConnection({ id: c.id, mode: 'live' }), 'Live: test it again in live mode before it is offered')}>Go live</Btn>
                      )}
                      {c.paused_at
                        ? <Btn size="sm" variant="secondary" disabled={!mayIntegrate} title={mayIntegrate ? undefined : NEEDS_INTEGRATIONS} onClick={() => void run(`p-${c.id}`, () => saveConnection({ id: c.id, paused: false }), 'Resumed')}>Resume</Btn>
                        : <Btn size="sm" variant="secondary" disabled={!mayIntegrate} title={mayIntegrate ? undefined : NEEDS_INTEGRATIONS} onClick={() => { setReason(''); setAsk({ title: `Pause ${provName(c.provider_id)} in ${c.market}`, label: 'Why it is paused', run: r => saveConnection({ id: c.id, paused: true, pause_reason: r }) }) }}>Pause</Btn>}
                    </div>
                  </Td>
                </tr>
              )
            })}
          </Table>
        </SectionCard>
      )}

      {tab === 'rates' && (
        <SectionCard title="Rate card" subtitle="What each financier offers. A row whose stated APR disagrees with its own figures is not offered at checkout.">
          {book.products.length === 0 ? <EmptyState message="No rate card yet." /> : (
            <Table headers={['Financier', 'Market', 'Term', { label: 'Rate', align: 'right' }, { label: 'APR (nominal)', align: 'right' }, 'Fees', 'Paid for by', { label: 'Discount', align: 'right' }, 'Range', 'APR check']}>
              {book.products.map(p => {
                const ok = aprConsistent(p)
                return (
                  <tr key={p.id}>
                    <Td kind="text">{provName(p.provider_id)}</Td>
                    <Td kind="id">{p.market}</Td>
                    <Td kind="text">{p.term_months} months</Td>
                    <Td kind="num">{p.interest_rate_pct.toFixed(2)}%</Td>
                    <Td kind="num">{p.apr_pct.toFixed(1)}%</Td>
                    <Td kind="text">{p.upfront_fee > 0 ? money(p.upfront_fee, p.currency) : 'None'}</Td>
                    <Td kind="text">{fundedByLine(p)}</Td>
                    <Td kind="num">{p.merchant_discount_pct}%</Td>
                    <Td kind="text">{money(p.min_amount, p.currency)} to {money(p.max_amount, p.currency)}</Td>
                    <Td kind="status"><StatusBadge tone={ok ? 'success' : 'danger'}>{ok ? 'Matches its figures' : 'Does not match: not offered'}</StatusBadge></Td>
                  </tr>
                )
              })}
            </Table>
          )}
        </SectionCard>
      )}

      {tab === 'applications' && (
        <SectionCard title="Applications" subtitle="A referred application is waiting on the financier and is not ours to decide.">
          <FilterBar ariaLabel="Application filters">
            <Select aria-label="State" value={state} onChange={e => setState(e.target.value)}>
              <option value="all">All states</option>
              {['submitted', 'pending', 'referred', 'approved', 'accepted', 'declined', 'cancelled', 'expired', 'error'].map(s =>
                <option key={s} value={s}>{applicationStatus(s).label}</option>)}
            </Select>
          </FilterBar>
          {apps.length === 0 ? <EmptyState message="No applications in this state." /> : (
            <Table headers={['Application', 'Financier', { label: 'Amount', align: 'right' }, 'Term', 'State', 'Waited', '']}>
              {apps.map(a => {
                const s = applicationStatus(a.state)
                return (
                  <TableRow key={a.id} onClick={() => setOpen(a.id)}>
                    <Td kind="id">{a.id}</Td>
                    <Td kind="text">{provName(a.provider_id)}{a.sandbox ? ' (sandbox)' : ''}</Td>
                    <Td kind="num">{money(a.amount, a.currency)}</Td>
                    <Td kind="text">{a.term_months} months</Td>
                    <Td kind="status"><StatusBadge tone={s.tone}>{a.state === 'referred' ? `Waiting on ${provName(a.provider_id)}` : s.label}</StatusBadge></Td>
                    <Td kind="text">{waited(a.created_at)}</Td>
                    <Td kind="text" nowrap>
                      {canSimulate(a) && (
                        <div className="c-flex c-gap-2" onClick={e => e.stopPropagation()}>
                          <Btn size="sm" variant="secondary" onClick={() => void run(`a-${a.id}`, () => simulateDecision(a.id, 'approve'), 'Simulated: approved')}>Simulate approve</Btn>
                          <Btn size="sm" variant="secondary" onClick={() => void run(`d-${a.id}`, () => simulateDecision(a.id, 'decline'), 'Simulated: declined')}>Simulate decline</Btn>
                        </div>
                      )}
                    </Td>
                  </TableRow>
                )
              })}
            </Table>
          )}
        </SectionCard>
      )}

      {tab === 'arrears' && (
        <SectionCard title="Plans in arrears" subtitle="As the financier reports them, for information. Collections are the financier's.">
          {arrears.length === 0 ? <EmptyState message="No plan is in arrears." /> : (
            <Table headers={['Plan', 'Financier', { label: 'Overdue', align: 'right' }, 'Due', 'Days', 'State']}>
              {arrears.map(p => (
                <tr key={p.id}>
                  <Td kind="id">{p.id}</Td>
                  <Td kind="text">{provName(p.provider_id)}</Td>
                  <Td kind="num">{money(p.arrears_amount, p.currency)}</Td>
                  <Td kind="date">{fmtDate(p.arrears_due_on)}</Td>
                  <Td kind="num">{p.arrears_due_on ? Math.max(0, Math.round((Date.now() - new Date(p.arrears_due_on).getTime()) / 86_400_000)) : '—'}</Td>
                  <Td kind="status"><StatusBadge tone={planStatus(p.state).tone}>{planStatus(p.state).label}</StatusBadge></Td>
                </tr>
              ))}
            </Table>
          )}
        </SectionCard>
      )}

      {tab === 'health' && (
        <>
          <SectionCard title="Webhooks that did not apply" subtitle="Failed or with a status word the map does not know. Retry re-applies the stored event.">
            {badEvents.length === 0 ? <EmptyState message="Every event applied." /> : (
              <Table headers={['Received', 'Financier', 'Event', 'Type', 'State', 'Why', '']}>
                {badEvents.map(e => (
                  <tr key={e.id}>
                    <Td kind="date">{fmtDateTime(e.received_at)}</Td>
                    <Td kind="text">{provName(e.provider_id)} · {e.market}</Td>
                    <Td kind="id">{e.event_id}</Td>
                    <Td kind="text">{e.type}</Td>
                    <Td kind="status"><StatusBadge tone={e.state === 'failed' ? 'danger' : 'warning'}>{e.state}</StatusBadge></Td>
                    <Td kind="text" clamp>{e.error ?? 'Status not in the map'}</Td>
                    <Td kind="text" nowrap>
                      <div className="c-flex c-gap-2">
                        <Btn size="sm" variant="secondary" onClick={() => void run(`e-${e.id}`, () => retryEvent(e.id, 'retry'), 'Retried')}>Retry</Btn>
                        <Btn size="sm" variant="secondary" onClick={() => { setReason(''); setAsk({ title: `Ignore ${e.event_id}`, label: 'Why it is ignored', run: r => retryEvent(e.id, 'ignore', r) }) }}>Mark ignored</Btn>
                      </div>
                    </Td>
                  </tr>
                ))}
              </Table>
            )}
          </SectionCard>
          <SectionCard title="Calls that failed" subtitle="Retried at 1, 5, 30, 120 and 720 minutes, then failed.">
            {badCalls.length === 0 ? <EmptyState message="No call has failed." /> : (
              <Table headers={['Queued', 'Kind', 'Application', 'Attempts', 'Last error', '']}>
                {badCalls.map(o => (
                  <tr key={o.id}>
                    <Td kind="date">{fmtDateTime(o.created_at)}</Td>
                    <Td kind="text">{o.kind}</Td>
                    <Td kind="id">{o.application_id ?? '—'}</Td>
                    <Td kind="num">{o.attempts}</Td>
                    <Td kind="text" clamp>{o.last_error ?? '—'}</Td>
                    <Td kind="text" nowrap>
                      <div className="c-flex c-gap-2">
                        <Btn size="sm" variant="secondary" onClick={() => void run(`o-${o.id}`, () => retryCall(o.id, 'retry'), 'Queued again')}>Retry</Btn>
                        <Btn size="sm" variant="secondary" onClick={() => { setReason(''); setAsk({ title: `Drop the ${o.kind} call`, label: 'Why it is dropped', run: r => retryCall(o.id, 'drop', r) }) }}>Drop</Btn>
                      </div>
                    </Td>
                  </tr>
                ))}
              </Table>
            )}
          </SectionCard>
        </>
      )}

      {tab === 'recon' && (
        <>
          {currencies.length === 0 ? null : (
            <KpiRow>
              {currencies.map(cur => (
                <KpiCard key={cur} label={`Owed by financiers`} unit={cur} value={money(owed(cur), cur)}
                  breakdown={[
                    { label: 'Received this month', value: money(received(cur), cur) },
                    { label: 'Discount this month', value: money(discount(cur), cur) },
                  ]} />
              ))}
              <KpiCard label="Mismatched lines" value={String(mismatched)} status={late ? `${late} plans late for funding` : 'None late for funding'} />
            </KpiRow>
          )}
          <SectionCard title="Payouts" subtitle="A negative net is a debit: the financier took back more than it paid."
            action={book.connections.length > 0 ? (
              <Btn size="sm" disabled={!mayIntegrate} title={mayIntegrate ? undefined : NEEDS_INTEGRATIONS} onClick={() => setPayout({ connection: book.connections[0].id, paid_on: new Date().toISOString().slice(0, 10), bank_ref: '', memo: '', lines: [blankLine()] })}>Record payout</Btn>
            ) : undefined}>
            {book.payouts.length === 0 ? <EmptyState message="No payouts yet." /> : (
              <Table headers={['Bank reference', 'Financier', 'Paid on', 'Source', { label: 'Net', align: 'right' }]}>
                {book.payouts.map(p => (
                  <tr key={p.id}>
                    <Td kind="id">{p.bank_ref}</Td>
                    <Td kind="text">{provName(p.provider_id)} · {p.market}</Td>
                    <Td kind="date">{fmtDate(p.paid_on)}</Td>
                    <Td kind="text">{p.source}</Td>
                    <Td kind="num">{p.net < 0 ? `Debit ${money(-p.net, p.currency)}` : money(p.net, p.currency)}</Td>
                  </tr>
                ))}
              </Table>
            )}
          </SectionCard>
          <SectionCard title="Payout lines" subtitle="A line posts only once it matches, or finance accepts its difference with a reason. A line before activation waits, matched, and posts when the plan starts.">
            {book.lines.length === 0 ? <EmptyState message="No payouts yet." /> : (
              <Table headers={['Payout', 'Paid on', 'Application', 'Kind', { label: 'Amount', align: 'right' }, { label: 'Expected', align: 'right' }, 'Match', '']}>
                {book.lines.map(l => {
                  const po = book.payouts.find(p => p.id === l.payout_id)
                  const cur = po?.currency ?? ''
                  return (
                    <tr key={l.id}>
                      <Td kind="id">{po?.bank_ref ?? l.payout_id}</Td>
                      <Td kind="date">{fmtDate(po?.paid_on ?? null)}</Td>
                      <Td kind="id">{l.application_id ?? l.provider_application_ref ?? '—'}</Td>
                      <Td kind="text">{l.kind}</Td>
                      <Td kind="num">{money(l.amount, cur)}</Td>
                      <Td kind="num">{money(l.expected, cur)}</Td>
                      <Td kind="status"><StatusBadge tone={MATCH_TONE[l.match_state] ?? 'neutral'}>{l.match_state}</StatusBadge></Td>
                      <Td kind="text" nowrap>
                        {(l.match_state === 'short' || l.match_state === 'over') && l.application_id && (
                          <Btn size="sm" variant="secondary" onClick={() => { setReason(''); setAsk({ title: `Accept the difference on ${l.id}`, label: 'Why the difference is accepted', run: r => acceptDifference(l.id, r) }) }}>Accept difference</Btn>
                        )}
                      </Td>
                    </tr>
                  )
                })}
              </Table>
            )}
          </SectionCard>
        </>
      )}

      <Drawer open={!!app} onClose={() => setOpen(null)} title={app ? `Application ${app.id}` : ''}
        description={app ? `${provName(app.provider_id)} · ${money(app.amount, app.currency)} over ${app.term_months} months` : undefined}>
        {app && (
          <div className="c-stack">
            {app.sandbox && <StatusBadge tone="warning">Sandbox: simulated financier</StatusBadge>}
            {app.state === 'referred' && <Callout tone="info" title={`Waiting on ${provName(app.provider_id)}`}>The financier decides a referral; the order is held until {fmtDateTime(app.hold_until)}.</Callout>}
            {app.decision_reason && <Callout tone="warning" title="The financier's reason">{app.decision_reason}</Callout>}
            <SectionCard title="Events">
              {book.events.filter(e => e.application_ref === app.id || e.application_ref === app.provider_ref).length === 0
                ? <EmptyState message="No events yet." />
                : (
                  <Table headers={['Received', 'Type', 'State']}>
                    {book.events.filter(e => e.application_ref === app.id || e.application_ref === app.provider_ref).map(e => (
                      <tr key={e.id}><Td kind="date">{fmtDateTime(e.received_at)}</Td><Td kind="text">{e.type}</Td><Td kind="status">{e.state}{e.duplicates ? ` (+${e.duplicates} repeats)` : ''}</Td></tr>
                    ))}
                  </Table>
                )}
            </SectionCard>
            <SectionCard title="Calls to the financier">
              {book.outbox.filter(o => o.application_id === app.id).length === 0
                ? <EmptyState message="No calls." />
                : (
                  <Table headers={['Queued', 'Kind', 'State', 'Attempts']}>
                    {book.outbox.filter(o => o.application_id === app.id).map(o => (
                      <tr key={o.id}><Td kind="date">{fmtDateTime(o.created_at)}</Td><Td kind="text">{o.kind}</Td><Td kind="status">{o.state}</Td><Td kind="num">{o.attempts}</Td></tr>
                    ))}
                  </Table>
                )}
            </SectionCard>
          </div>
        )}
      </Drawer>

      <Modal open={!!payout} onClose={() => setPayout(null)} title="Record payout"
        footer={<Btn loading={busy === 'payout'}
          disabled={!payout || payout.bank_ref.trim().length < 3 || payout.memo.trim().length < 5
            || payout.lines.some(l => !l.application_ref.trim() || !(Number(l.amount) >= 0) || l.amount === '')}
          onClick={() => {
            if (!payout) return
            const c = book.connections.find(x => x.id === payout.connection)
            if (!c) return
            void run('payout', () => recordPayout({
              provider_id: c.provider_id, market: c.market, paid_on: payout.paid_on,
              bank_ref: payout.bank_ref.trim(), memo: payout.memo.trim(),
              lines: payout.lines.map(l => ({ application_ref: l.application_ref.trim(), kind: l.kind, amount: Number(l.amount), discount: Number(l.discount || 0) })),
            }), 'Payout recorded').then(() => setPayout(null))
          }}>Record</Btn>}>
        {payout && (
          <div className="c-stack">
            <FormField label="Financier and market" required>
              <Select value={payout.connection} onChange={e => setPayout({ ...payout, connection: e.target.value })}>
                {book.connections.map(c => <option key={c.id} value={c.id}>{provName(c.provider_id)} · {c.market}</option>)}
              </Select>
            </FormField>
            <FormField label="Paid on" required>
              <TextInput type="date" value={payout.paid_on} onChange={e => setPayout({ ...payout, paid_on: e.target.value })} />
            </FormField>
            <FormField label="Bank reference" required hint="As it appears on the bank statement.">
              <TextInput value={payout.bank_ref} onChange={e => setPayout({ ...payout, bank_ref: e.target.value })} />
            </FormField>
            <FormField label="Memo" required hint="Where the payout came from, for example the statement it was on.">
              <TextInput value={payout.memo} onChange={e => setPayout({ ...payout, memo: e.target.value })} />
            </FormField>
            {payout.lines.map((l, i) => {
              const set = (patch: Partial<Line>) => setPayout({ ...payout, lines: payout.lines.map((x, j) => (j === i ? { ...x, ...patch } : x)) })
              return (
                <div key={i} className="c-flex c-gap-2">
                  <FormField label={`Line ${i + 1}: application`} required compact>
                    <TextInput value={l.application_ref} onChange={e => set({ application_ref: e.target.value })} />
                  </FormField>
                  <FormField label="Kind" compact>
                    <Select value={l.kind} onChange={e => set({ kind: e.target.value as Line['kind'] })}>
                      <option value="funding">Funding</option>
                      <option value="clawback">Clawback</option>
                      <option value="discount_back">Discount back</option>
                      <option value="fee">Fee</option>
                    </Select>
                  </FormField>
                  <FormField label="Amount" required compact>
                    <TextInput inputMode="decimal" value={l.amount} onChange={e => set({ amount: e.target.value })} />
                  </FormField>
                  <FormField label="Discount" compact>
                    <TextInput inputMode="decimal" value={l.discount} onChange={e => set({ discount: e.target.value })} />
                  </FormField>
                </div>
              )
            })}
            <div><Btn size="sm" variant="secondary" onClick={() => setPayout({ ...payout, lines: [...payout.lines, blankLine()] })}>Add a line</Btn></div>
          </div>
        )}
      </Modal>

      <Modal open={!!ask} onClose={() => setAsk(null)} title={ask?.title ?? ''}
        footer={<Btn disabled={reason.trim().length < 5} loading={busy === 'ask'}
          onClick={() => { if (!ask) return; const a = ask; void run('ask', () => a.run(reason.trim()), 'Done').then(() => setAsk(null)) }}>Confirm</Btn>}>
        <FormField label={ask?.label ?? 'Reason'} required hint="At least five characters; kept in the audit log.">
          <TextInput value={reason} onChange={e => setReason(e.target.value)} />
        </FormField>
      </Modal>
    </div>
  )
}
