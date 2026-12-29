/* Partner › Trade › Reseller programme (spec 35). Not enrolled: a card to
   join. Applied: the steps and their documents. Enrolled: Overview,
   Customers, Sales, Links and Disputes. A shopper is a code, never a name.
   Before the migration (or on any read error) the screen says it couldn't
   load, never demo figures. */
import { useCallback, useEffect, useState } from 'react'
import {
  PageHeader, SectionCard, Table, Td, EmptyState, RowActions, Btn, FormField, TextInput, TextArea, Select,
  fmtUsd, fmtDate, toast,
} from '../operator/shared'
import { Tabs } from '../ui/Tabs'
import { PageLoading } from '../ui/PageLoading'
import { KpiCard, KpiRow } from '../ui/KpiCard'
import { StatusBadge } from '../ui/StatusBadge'
import { Drawer } from '../ui/Drawer'
import { ConfirmDialog } from '../ui/ConfirmDialog'
import { Callout } from '../OnboardingJourney'
import { SALE_STATE_LABEL, nextStep } from '../../lib/resellerCommission'
import {
  applyToResell, createLink, fileRoleDocument, loadLinkStats, loadMyCustomers, loadMyDisputes, loadMyLinks,
  loadMySales, loadResellerMe, raiseDispute, retireLink,
} from '../../lib/resellerRepo'
import type {
  LinkStats, ResellerCustomer, ResellerDispute, ResellerLink, ResellerMe, ResellerSale,
} from '../../lib/resellerRepo'

type Tab = 'overview' | 'customers' | 'sales' | 'links' | 'disputes'

const STATE_TONE: Record<string, 'success' | 'warning' | 'danger' | 'info' | 'neutral'> = {
  active: 'success', applied: 'info', suspended: 'warning', ended: 'neutral',
  assigned: 'success', conflict: 'warning', open: 'info', expired: 'neutral', lapsed: 'neutral', converted: 'success',
  upheld: 'success', rejected: 'danger', not_yet_payable: 'info', on_statement: 'warning', paid: 'success',
  pending: 'neutral', submitted: 'info', cleared: 'success', waived: 'success',
}

export function PartnerReseller({ partnerId, onOpenWholesale }: { partnerId: string; onOpenWholesale?: () => void }) {
  const [me, setMe] = useState<ResellerMe | null | undefined>(undefined)
  const [tab, setTab] = useState<Tab>('overview')
  const [customers, setCustomers] = useState<ResellerCustomer[] | null>(null)
  const [sales, setSales] = useState<ResellerSale[] | null>(null)
  const [links, setLinks] = useState<ResellerLink[] | null>(null)
  const [stats, setStats] = useState<LinkStats[]>([])
  const [disputes, setDisputes] = useState<ResellerDispute[] | null>(null)
  const [busy, setBusy] = useState(false)
  const [disputeFor, setDisputeFor] = useState<ResellerCustomer | null>(null)
  const [retiring, setRetiring] = useState<ResellerLink | null>(null)
  const [newLink, setNewLink] = useState(false)

  const reload = useCallback(async () => {
    const m = await loadResellerMe()
    setMe(m)
    if (m?.enrolled && m.role?.state !== 'applied') {
      const [c, s, l, st, d] = await Promise.all([loadMyCustomers(), loadMySales(), loadMyLinks(), loadLinkStats(), loadMyDisputes()])
      setCustomers(c); setSales(s); setLinks(l); setStats(st ?? []); setDisputes(d)
    }
  }, [])
  useEffect(() => { void reload() }, [reload])

  if (me === undefined) return <PageLoading />

  const header = <PageHeader title="Reseller programme" description="Bring customers to the marketplace and earn a commission on what they buy. Their price never changes." />

  if (me === null) {
    return (
      <div className="c-stack">
        {header}
        <Callout tone="warning" title="Couldn't load the reseller programme">
          The programme is not available on this database yet, or the request was refused. Try again later.
        </Callout>
      </div>
    )
  }

  if (!me.enrolled) {
    return (
      <div className="c-stack">
        {header}
        <SectionCard title="Join the reseller programme" subtitle="Your seller account stays as it is. You add a reseller role on top.">
          <div className="c-stack">
            <p>You file a signed reseller agreement and a customer data undertaking, accept a reseller plan, and the marketplace reviews how you will promote it. Then you make referral links and earn on attributed sales.</p>
            {me.eligible ? (
              <div>
                <Btn variant="primary" disabled={busy} onClick={async () => {
                  setBusy(true)
                  const r = await applyToResell()
                  setBusy(false)
                  if (r.ok) { toast('Application started'); await reload() } else toast(r.reason, 'error')
                }}>Apply to resell</Btn>
              </div>
            ) : (
              <Callout tone="info" title="Live sellers only">You can apply once your seller account is live.</Callout>
            )}
          </div>
        </SectionCard>
      </div>
    )
  }

  const role = me.role!
  if (role.state === 'applied') {
    return (
      <div className="c-stack">
        {header}
        <Callout tone="info" title="Your application is with the marketplace">
          File the documents below. The marketplace clears each step, proposes your plan and activates the role.
        </Callout>
        <SectionCard title="Application steps">
          <Table headers={['Step', 'Who acts', 'Documents', 'State']}>
            {(me.steps ?? []).map(s => (
              <tr key={s.step_key}>
                <Td kind="text">{s.name}{s.note && <div className="c-sub">{s.note}</div>}</Td>
                <Td kind="text">{s.owner === 'applicant' ? 'You' : 'The marketplace'}</Td>
                <Td kind="text">
                  {s.documents.length === 0 ? '—' : s.documents.map(d => (
                    <div key={d.doc_key}>
                      <FormField label={d.label} compact hint={d.file_name ? `Filed: ${d.file_name}` : (d.required ? 'Required' : 'Optional')}>
                        <input type="file" aria-label={d.label} accept=".pdf" disabled={s.status === 'cleared' || s.status === 'waived'}
                          onChange={async e => {
                            const f = e.target.files?.[0]
                            if (!f) return
                            const r = await fileRoleDocument(partnerId, role.id, d.doc_key, f)
                            if (r.ok) { toast('Filed'); await reload() } else toast(r.reason, 'error')
                          }} />
                      </FormField>
                    </div>
                  ))}
                </Td>
                <Td kind="status"><StatusBadge tone={STATE_TONE[s.status] ?? 'neutral'}>{s.status}</StatusBadge></Td>
              </tr>
            ))}
          </Table>
        </SectionCard>
      </div>
    )
  }

  const next = nextStep(me.tiers ?? [], me.value_12m ?? 0)
  const statsFor = (id: string) => stats.find(s => s.link_id === id)

  return (
    <div className="c-stack">
      {header}
      {role.state !== 'active' && (
        <Callout tone="warning" title={role.state === 'suspended' ? 'Your reseller role is suspended' : 'Your reseller role has ended'}>
          {role.suspended_reason ?? role.end_reason ?? ''} No new customers are attributed to you. What you already earned stays payable.
        </Callout>
      )}
      <Tabs ariaLabel="Reseller programme" value={tab} onChange={v => setTab(v as Tab)} tabs={[
        { id: 'overview', label: 'Overview' },
        { id: 'customers', label: 'Customers', count: customers?.length },
        { id: 'sales', label: 'Sales', count: sales?.length },
        { id: 'links', label: 'Links', count: links?.length },
        { id: 'disputes', label: 'Disputes', count: disputes?.length },
      ]} />

      {tab === 'overview' && (
        <>
          <KpiRow label="Channel commission">
            <KpiCard label="Earned this period" unit="USD" value={fmtUsd(me.earned_open ?? 0)} variant="money" />
            <KpiCard label="Payable on the next statement" unit="USD" value={fmtUsd(me.payable_next ?? 0)} variant="money" />
            <KpiCard label="Clawed back" unit="12 months" value={fmtUsd(me.clawed_12m ?? 0)} variant="money" />
            <KpiCard label="Attributed sale value" unit="12 months" value={fmtUsd(me.value_12m ?? 0)} variant="money" />
          </KpiRow>
          <SectionCard title="Your plan" subtitle={me.plan_name ? `${me.plan_name} · ${me.plan_id}` : 'No plan is agreed yet'}>
            {me.plan_id ? (
              <div className="c-stack">
                <p>Your rate today is <strong>{me.rate ?? 0}%</strong> of the sale value without tax.</p>
                {next
                  ? <p>The next step is <strong>{next.rate}%</strong> from {fmtUsd(next.from)} of attributed sales: {fmtUsd(next.toGo)} to go.</p>
                  : <p>You are on the top step of the ladder.</p>}
              </div>
            ) : <EmptyState message="The marketplace proposes your plan." />}
          </SectionCard>
          <SectionCard title="Wholesale this period" subtitle="What you buy to resell under your own brand, from your wholesale charges">
            <div className="c-stack">
              <p>{fmtUsd(me.wholesale_period ?? 0)} in wholesale charges this month.</p>
              {onOpenWholesale && <div><Btn variant="secondary" size="sm" onClick={onOpenWholesale}>Open Wholesale</Btn></div>}
            </div>
          </SectionCard>
        </>
      )}

      {tab === 'customers' && (
        <SectionCard title="Customers" subtitle="Who is yours, since when and until when. A conflict is another reseller's customer who used your code.">
          {customers === null ? <Callout tone="warning" title="Couldn't load your customers">Try again later.</Callout>
            : customers.length === 0 ? <EmptyState message="No customers yet. Share a link to start." /> : (
              <Table headers={['Customer', 'Basis', 'Since', 'Ends on', 'State', 'Actions']}>
                {customers.map(c => (
                  <tr key={`${c.customer_key}-${c.state}-${c.since}`}>
                    <Td kind="text">{c.label}{c.holder && <div className="c-sub">Held by {c.holder.toLowerCase()}</div>}</Td>
                    <Td kind="text">{c.basis === 'operator' ? 'Assigned by the marketplace' : 'Referral link'}</Td>
                    <Td kind="date">{fmtDate(c.since)}</Td>
                    <Td kind="date">{fmtDate(c.ends_on)}</Td>
                    <Td kind="status"><StatusBadge tone={STATE_TONE[c.state] ?? 'neutral'}>{c.state}</StatusBadge></Td>
                    <Td>{c.state === 'conflict'
                      ? <RowActions label={c.label} actions={[{ id: 'dispute', label: 'Raise dispute', variant: 'secondary', onClick: () => setDisputeFor(c) }]} />
                      : null}</Td>
                  </tr>
                ))}
              </Table>
            )}
        </SectionCard>
      )}

      {tab === 'sales' && (
        <SectionCard title="Attributed sales" subtitle="Commission on the sale value without tax, at your rate when the line was written">
          {sales === null ? <Callout tone="warning" title="Couldn't load your sales">Try again later.</Callout>
            : sales.length === 0 ? <EmptyState message="No attributed sales yet" /> : (
              <Table headers={['Order', 'Date', 'Customer', 'Product', 'Category', { label: 'Sale value', align: 'right' },
                { label: 'Rate', align: 'right' }, { label: 'Commission', align: 'right' }, { label: 'Clawed back', align: 'right' }, 'State']}>
                {sales.map(s => (
                  <tr key={`${s.order_ref}-${s.product}-${s.sale_on}-${s.month_no ?? 0}`}>
                    <Td kind="id">{s.order_ref}</Td>
                    <Td kind="date">{fmtDate(s.sale_on)}</Td>
                    <Td kind="text">{s.customer}</Td>
                    <Td kind="text">{s.product}{s.month_no ? <div className="c-sub">Month {s.month_no}</div> : null}</Td>
                    <Td kind="text">{s.category_id ?? '—'}</Td>
                    <Td kind="num">{fmtUsd(s.sale_value)}</Td>
                    <Td kind="num">{s.rate}%</Td>
                    <Td kind="num">{fmtUsd(s.commission)}{s.capped && <div className="c-sub">Capped</div>}</Td>
                    <Td kind="num">{fmtUsd(s.clawed_back)}</Td>
                    <Td kind="status"><StatusBadge tone={STATE_TONE[s.state] ?? 'neutral'}>{SALE_STATE_LABEL[s.state] ?? s.state}</StatusBadge></Td>
                  </tr>
                ))}
              </Table>
            )}
        </SectionCard>
      )}

      {tab === 'links' && (
        <SectionCard title="Referral links" subtitle="Share /?ref=CODE. A visitor who signs in within 30 days is referred to you."
          action={role.state === 'active' ? <Btn variant="primary" size="sm" onClick={() => setNewLink(true)}>Create link</Btn> : undefined}>
          {links === null ? <Callout tone="warning" title="Couldn't load your links">Try again later.</Callout>
            : links.length === 0 ? <EmptyState message="No links yet" /> : (
              <Table headers={['Code', 'Label', 'Opens', { label: 'Referrals', align: 'right' }, { label: 'Conversions', align: 'right' }, 'State', 'Actions']}>
                {links.map(l => (
                  <tr key={l.id}>
                    <Td kind="id">{l.code}</Td>
                    <Td kind="text">{l.label || '—'}</Td>
                    <Td kind="text">{l.target === 'home' ? 'The storefront' : `${l.target} ${l.target_id ?? ''}`}</Td>
                    <Td kind="num">{statsFor(l.id)?.referrals ?? 0}</Td>
                    <Td kind="num">{statsFor(l.id)?.conversions ?? 0}</Td>
                    <Td kind="status"><StatusBadge tone={l.retired_at ? 'neutral' : 'success'}>{l.retired_at ? 'Retired' : 'Live'}</StatusBadge></Td>
                    <Td><RowActions label={l.code} actions={[
                      { id: 'copy', label: 'Copy link', variant: 'secondary', onClick: () => {
                        const url = `${window.location.origin}/?ref=${l.code}`
                        try { void navigator.clipboard?.writeText(url) } catch { /* nothing to copy into */ }
                        toast('Link copied')
                      } },
                      ...(l.retired_at ? [] : [{ id: 'retire', label: 'Retire', variant: 'secondary' as const, onClick: () => setRetiring(l) }]),
                    ]} /></Td>
                  </tr>
                ))}
              </Table>
            )}
        </SectionCard>
      )}

      {tab === 'disputes' && (
        <SectionCard title="Disputes" subtitle="Who a customer belongs to, decided by the marketplace">
          {disputes === null ? <Callout tone="warning" title="Couldn't load your disputes">Try again later.</Callout>
            : disputes.length === 0 ? <EmptyState message="No disputes" /> : (
              <Table headers={['Customer', 'Orders', 'Reason', 'Raised', 'State', 'Decision']}>
                {disputes.map(d => (
                  <tr key={d.id}>
                    <Td kind="text">{d.customer}<div className="c-sub">{d.as_claimant ? 'You raised it' : 'Raised against you'}</div></Td>
                    <Td kind="text">{d.order_refs.join(', ') || '—'}</Td>
                    <Td kind="text">{d.reason}</Td>
                    <Td kind="date">{fmtDate(d.raised_at)}</Td>
                    <Td kind="status"><StatusBadge tone={STATE_TONE[d.state] ?? 'neutral'}>{d.state}</StatusBadge></Td>
                    <Td kind="text">{d.decision_note ?? '—'}</Td>
                  </tr>
                ))}
              </Table>
            )}
        </SectionCard>
      )}

      {newLink && <NewLinkDrawer onClose={() => setNewLink(false)} onSaved={async () => { setNewLink(false); await reload() }} />}
      {disputeFor && <DisputeDrawer customer={disputeFor} onClose={() => setDisputeFor(null)}
        onSaved={async () => { setDisputeFor(null); await reload() }} />}
      <ConfirmDialog open={retiring !== null} onClose={() => setRetiring(null)} danger
        title="Retire this link?" confirmLabel="Retire link"
        message={`${retiring?.code ?? ''} stops recording new referrals. Customers it already brought stay yours.`}
        onConfirm={async () => {
          if (!retiring) return
          const r = await retireLink(retiring.id)
          if (r.ok) { toast('Link retired'); await reload() } else toast(r.reason, 'error')
        }} />
    </div>
  )
}

function NewLinkDrawer({ onClose, onSaved }: { onClose: () => void; onSaved: () => void }) {
  const [label, setLabel] = useState('')
  const [target, setTarget] = useState<'home' | 'category' | 'product'>('home')
  const [targetId, setTargetId] = useState('')
  const [err, setErr] = useState<string | null>(null)
  const ready = target === 'home' || targetId.trim() !== ''
  return (
    <Drawer open onClose={onClose} title="Create a referral link" description="The code is made for you."
      footer={<Btn variant="primary" disabled={!ready} onClick={async () => {
        const r = await createLink(label.trim(), target, target === 'home' ? null : targetId.trim())
        if (r.ok) { toast('Link created'); onSaved() } else setErr(r.reason)
      }}>Create link</Btn>}>
      <div className="c-stack">
        {err && <Callout tone="danger" title="Not created">{err}</Callout>}
        <FormField label="Label"><TextInput aria-label="Label" value={label} onChange={e => setLabel(e.target.value)} /></FormField>
        <FormField label="Opens">
          <Select aria-label="Opens" value={target} onChange={e => setTarget(e.target.value as typeof target)}>
            <option value="home">The storefront</option>
            <option value="category">A category</option>
            <option value="product">A product</option>
          </Select>
        </FormField>
        {target !== 'home' && (
          <FormField label={target === 'category' ? 'Category id' : 'Product id'} required>
            <TextInput aria-label="Target id" value={targetId} onChange={e => setTargetId(e.target.value)} />
          </FormField>
        )}
      </div>
    </Drawer>
  )
}

function DisputeDrawer({ customer, onClose, onSaved }: { customer: ResellerCustomer; onClose: () => void; onSaved: () => void }) {
  const [reason, setReason] = useState('')
  const [orders, setOrders] = useState('')
  const [evidence, setEvidence] = useState('')
  const [err, setErr] = useState<string | null>(null)
  return (
    <Drawer open onClose={onClose} title={`Raise a dispute about ${customer.label}`}
      description="Within 60 days of the conflict or of the orders you name. The marketplace decides."
      footer={<Btn variant="primary" disabled={reason.trim() === ''} onClick={async () => {
        const refs = orders.split(/[\s,]+/).map(s => s.trim()).filter(Boolean)
        const r = await raiseDispute(customer.customer_key, refs, reason.trim(), evidence.trim())
        if (r.ok) { toast('Dispute raised'); onSaved() } else setErr(r.reason)
      }}>Raise dispute</Btn>}>
      <div className="c-stack">
        {err && <Callout tone="danger" title="Not raised">{err}</Callout>}
        <FormField label="Why the customer is yours" required>
          <TextArea aria-label="Why the customer is yours" value={reason} onChange={e => setReason(e.target.value)} />
        </FormField>
        <FormField label="Orders (optional)" hint="Order references, separated by commas">
          <TextInput aria-label="Orders" value={orders} onChange={e => setOrders(e.target.value)} />
        </FormField>
        <FormField label="Evidence (optional)">
          <TextArea aria-label="Evidence" value={evidence} onChange={e => setEvidence(e.target.value)} />
        </FormField>
      </div>
    </Drawer>
  )
}
