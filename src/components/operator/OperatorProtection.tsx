/* Operator › Buyer protection (spec 33): what is held under protection, the
 * disputes the marketplace decides, what was released, and the terms per
 * market. Before 20261221100000 it says so and shows nothing else. */
import { useCallback, useEffect, useMemo, useState } from 'react'
import { SectionCard, Table, Td, EmptyState, PageHeader, Select, TextInput, toast } from './shared'
import { Btn, StatusBadge, Tabs, Toggle } from '../ui'
import { KpiCard, KpiRow, groupsToKpi } from '../ui/KpiCard'
import { PageLoading } from '../ui/PageLoading'
import { Callout } from '../OnboardingJourney'
import { useMarket } from '../../lib/MarketContext'
import { byCurrency, money } from '../../lib/money'
import { buyerBadge, longDate, RELEASED_HOW, termsProblem } from '../../lib/protection'
import type { ProtectionTerms } from '../../lib/protection'
import { loadQueue, loadTerms, saveProtectionTerms } from '../../lib/protectionRepo'
import type { Got, QueueRow } from '../../lib/protectionRepo'
import { ProtectionDecision } from './ProtectionDecision'

type Tab = 'disputed' | 'protected' | 'released' | 'terms'
const todayIso = () => new Date().toISOString().slice(0, 10)

export function OperatorProtection({ today = todayIso() }: { today?: string } = {}) {
  const { fmtIn } = useMarket()
  const [queue, setQueue] = useState<Got<QueueRow[]> | null>(null)
  const [terms, setTerms] = useState<Got<ProtectionTerms[]> | null>(null)
  const [tab, setTab] = useState<Tab>('disputed')
  const [deciding, setDeciding] = useState<QueueRow | null>(null)
  const [market, setMarket] = useState('all')
  const [seller, setSeller] = useState('all')

  const reload = useCallback(async () => {
    const [q, t] = await Promise.all([loadQueue(today), loadTerms()])
    setQueue(q); setTerms(t)
  }, [today])
  useEffect(() => { void reload() }, [reload])

  const rows = useMemo(() => (queue?.ok ? queue.value : []), [queue])
  if (!queue || !terms) return <PageLoading label="Loading buyer protection…" />
  if (!queue.ok) {
    return queue.missing
      ? <Callout tone="info" title="Buyer protection is not set up yet">
          The migration that adds buyer protection (20261221100000) has not been applied, so nothing is held or disputed.
        </Callout>
      : <Callout tone="danger" title="Buyer protection did not load">{queue.error}</Callout>
  }

  const live = rows.filter(r => r.state === 'protected')
  const disputed = rows.filter(r => r.state === 'disputed')
    .sort((a, b) => (a.dispute_due ?? '9999').localeCompare(b.dispute_due ?? '9999'))
  const dueToday = disputed.filter(r => r.dispute_due && r.dispute_due <= today)
  const month = today.slice(0, 7)
  const released = rows.filter(r => r.state === 'released').sort((a, b) => (b.released_on ?? '').localeCompare(a.released_on ?? ''))
  const releasedThisMonth = released.filter(r => (r.released_on ?? '').startsWith(month))
  const held = groupsToKpi(byCurrency([...live, ...disputed].map(r => money(r.amount, r.currency))), fmtIn, '—')
  const shown = live.filter(r => (market === 'all' || r.market === market) && (seller === 'all' || r.partner_id === seller))
  const markets = [...new Set(live.map(r => r.market))].sort()
  const sellers = [...new Map(live.map(r => [r.partner_id, r.partner_name ?? r.partner_id])).entries()]

  return (
    <div className="c-stack">
      <PageHeader title="Buyer protection"
        description="The buyer's money is held until they confirm delivery or the window passes; a dispute freezes the seller's payout until the marketplace decides." />

      <KpiRow label="Buyer protection">
        <KpiCard variant="money" label="Under protection" value={held.value} unit={held.unit} breakdown={held.breakdown}
          context={`${live.length + disputed.length} deliveries held`} />
        <KpiCard variant="risk" label="Disputed" value={String(disputed.length)} context="The marketplace decides"
          tone={disputed.length ? 'warning' : undefined} />
        <KpiCard variant="risk" label="Due to decide today" value={String(dueToday.length)} context="Oldest due first"
          tone={dueToday.length ? 'danger' : undefined} />
        <KpiCard variant="ops" label="Released this month" value={String(releasedThisMonth.length)} context="Confirmed, window passed or decided"
          tone="success" />
      </KpiRow>

      <Tabs ariaLabel="Buyer protection views" panelIdPrefix="protection-panel-" value={tab}
        onChange={id => setTab(id as Tab)}
        tabs={[
          { id: 'disputed', label: `Disputed (${disputed.length})` },
          { id: 'protected', label: `Protected (${live.length})` },
          { id: 'released', label: 'Released' },
          { id: 'terms', label: 'Terms' },
        ]} />

      <div role="tabpanel" id={`protection-panel-${tab}`} aria-labelledby={`protection-panel-${tab}-tab`} className="c-stack">
        {tab === 'disputed' && (
          <SectionCard title="Disputed" subtitle="Oldest due first. The seller is not paid until you decide.">
            {disputed.length === 0 ? <EmptyState message="No dispute is waiting for a decision." /> : (
              <Table headers={['Order', 'Buyer', 'Seller', { label: 'Amount', align: 'right' }, 'Reason', 'Due', 'Actions']}>
                {disputed.map(r => (
                  <tr key={r.id}>
                    <Td kind="id"><span className="c-mono">{r.order_ref}</span><div className="c-sub">{r.dispute_id}</div></Td>
                    <Td kind="text">{r.buyer ?? '—'}</Td>
                    <Td kind="text">{r.partner_name ?? r.partner_id}</Td>
                    <Td kind="num">{fmtIn(r.amount, r.currency)}</Td>
                    <Td kind="text">{r.dispute_reason ?? '—'}{r.dispute_detail && <div className="c-sub">{r.dispute_detail}</div>}</Td>
                    <Td kind="date">{longDate(r.dispute_due)}</Td>
                    <Td><Btn size="sm" onClick={() => setDeciding(r)}>Decide</Btn></Td>
                  </tr>
                ))}
              </Table>
            )}
          </SectionCard>
        )}

        {tab === 'protected' && (
          <SectionCard title="Protected" subtitle="Every window still running, with the day it ends."
            action={
              <div className="c-cluster">
                <Select aria-label="Market" value={market} onChange={e => setMarket(e.target.value)}>
                  <option value="all">Every market</option>
                  {markets.map(m => <option key={m} value={m}>{m}</option>)}
                </Select>
                <Select aria-label="Seller" value={seller} onChange={e => setSeller(e.target.value)}>
                  <option value="all">Every seller</option>
                  {sellers.map(([id, name]) => <option key={id} value={id}>{name}</option>)}
                </Select>
              </div>
            }>
            {shown.length === 0 ? <EmptyState message="Nothing is under protection." /> : (
              <Table headers={['Order', 'Buyer', 'Seller', 'Market', { label: 'Amount', align: 'right' }, 'Delivered', 'Protected until']}>
                {shown.map(r => (
                  <tr key={r.id}>
                    <Td kind="id"><span className="c-mono">{r.order_ref}</span></Td>
                    <Td kind="text">{r.buyer ?? '—'}</Td>
                    <Td kind="text">{r.partner_name ?? r.partner_id}</Td>
                    <Td kind="text">{r.market}</Td>
                    <Td kind="num">{fmtIn(r.amount, r.currency)}</Td>
                    <Td kind="date">{longDate(r.fulfilled_on)}</Td>
                    <Td kind="status"><StatusBadge tone={buyerBadge(r).tone}>{longDate(r.protected_until)}</StatusBadge></Td>
                  </tr>
                ))}
              </Table>
            )}
          </SectionCard>
        )}

        {tab === 'released' && (
          <SectionCard title="Released" subtitle="The last 30 days, and how each was released.">
            {released.length === 0 ? <EmptyState message="Nothing was released in the last 30 days." /> : (
              <Table headers={['Order', 'Seller', { label: 'Amount', align: 'right' }, 'Released', 'How']}>
                {released.map(r => (
                  <tr key={r.id}>
                    <Td kind="id"><span className="c-mono">{r.order_ref}</span></Td>
                    <Td kind="text">{r.partner_name ?? r.partner_id}</Td>
                    <Td kind="num">{fmtIn(r.amount, r.currency)}</Td>
                    <Td kind="date">{longDate(r.released_on)}</Td>
                    <Td kind="text">{r.released_how ? RELEASED_HOW[r.released_how] : '—'}</Td>
                  </tr>
                ))}
              </Table>
            )}
          </SectionCard>
        )}

        {tab === 'terms' && (
          terms.ok
            ? <TermsTable terms={terms.value} onSaved={reload} />
            : <Callout tone="danger" title="The terms did not load">{terms.error}</Callout>
        )}
      </div>

      <ProtectionDecision protectionId={deciding?.id ?? null}
        title={deciding ? `${deciding.order_ref} · ${deciding.dispute_id ?? ''}` : ''}
        currency={deciding?.currency ?? ''}
        onClose={() => setDeciding(null)}
        onDecided={() => { toast('Decided. The buyer and the seller are told.', 'success'); setDeciding(null); void reload() }} />
    </div>
  )
}

function TermsTable({ terms, onSaved }: { terms: ProtectionTerms[]; onSaved: () => Promise<void> }) {
  const [edits, setEdits] = useState<Record<string, ProtectionTerms>>({})
  const [busy, setBusy] = useState<string | null>(null)
  const [errors, setErrors] = useState<Record<string, string>>({})

  const row = (t: ProtectionTerms) => edits[t.market] ?? t
  const set = (t: ProtectionTerms, patch: Partial<ProtectionTerms>) => {
    const next = { ...row(t), ...patch }
    /* Switching a market on from 0 days starts from the spec's defaults. */
    if (patch.enabled && next.shipped_days === 0 && next.activated_days === 0) {
      next.shipped_days = 7; next.activated_days = 2
    }
    setEdits(e => ({ ...e, [t.market]: next }))
  }

  async function save(t: ProtectionTerms) {
    const r = row(t)
    const problem = termsProblem(r)
    if (problem) { setErrors(e => ({ ...e, [t.market]: problem })); return }
    setBusy(t.market); setErrors(e => ({ ...e, [t.market]: '' }))
    const res = await saveProtectionTerms(r)
    setBusy(null)
    if (!res.ok) { setErrors(e => ({ ...e, [t.market]: res.error })); return }
    toast(res.value.switched_on
      ? `Buyer protection is on in ${t.market}; ${res.value.sellers_told} sellers were told.`
      : `Saved for ${t.market}.`, 'success')
    setEdits(e => { const n = { ...e }; delete n[t.market]; return n })
    await onSaved()
  }

  return (
    <SectionCard title="Terms" subtitle="Per market. A change applies to deliveries from then on; a window already running keeps its date.">
      <Table headers={['Market', 'Protection', 'Shipped (days)', 'Activated (days)', 'Decide in (days)', 'Last changed', 'Actions']}>
        {terms.map(t => {
          const r = row(t)
          return (
            <tr key={t.market}>
              <Td kind="id">{t.market}</Td>
              <Td><Toggle label="On" srOnly={` for ${t.market}`} checked={r.enabled} onChange={v => set(t, { enabled: v })} /></Td>
              <Td><TextInput type="number" min={0} max={30} aria-label={`Shipped days for ${t.market}`} value={r.shipped_days}
                onChange={e => set(t, { shipped_days: Number(e.target.value) })} /></Td>
              <Td><TextInput type="number" min={0} max={14} aria-label={`Activated days for ${t.market}`} value={r.activated_days}
                onChange={e => set(t, { activated_days: Number(e.target.value) })} /></Td>
              <Td><TextInput type="number" min={1} max={30} aria-label={`Decide days for ${t.market}`} value={r.decide_days}
                onChange={e => set(t, { decide_days: Number(e.target.value) })} /></Td>
              <Td kind="text">{t.updated_by ?? '—'}{errors[t.market] && <span role="alert" className="c-field__error">{errors[t.market]}</span>}</Td>
              <Td><Btn size="sm" variant="secondary" disabled={!edits[t.market]} loading={busy === t.market}
                onClick={() => void save(t)}>Save</Btn></Td>
            </tr>
          )
        })}
      </Table>
    </SectionCard>
  )
}
