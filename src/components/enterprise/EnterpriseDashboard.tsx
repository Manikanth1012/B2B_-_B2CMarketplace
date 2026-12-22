import { useState, useEffect } from 'react'
import type React from 'react'
import { SquareCheck as CheckSquare, Cpu, Shield, Monitor, Search } from 'lucide-react'
import { SectionCard, StatusPill, fmtInt, Btn, PageHeader } from '../operator/shared'
import { VERTICAL_NAMES } from './data'
import { supabase } from '../../lib/supabase'
import { loadAccount } from '../../lib/enterpriseRepo'
import type { AccountBook } from '../../lib/enterpriseRepo'
import { waiting, committed, budgetPosition, NEED_LABEL } from '../../lib/enterprise'
import { atRoot, unitBudget, unitById } from '../../lib/businessUnits'
import { useAccountMoney } from './money'
import type { EnterpriseView } from '../../types/view'
import { loadEnquiries } from '../../lib/enquiryRepo'
import { waitingOn } from '../../lib/enquiries'
import { dbToday } from '../../lib/dbDay'
import { byCurrency, money as asMoney, rankingIn, type Money } from '../../lib/money'
import { useMarket } from '../../lib/MarketContext'
import { KpiCard, KpiRow, groupsToKpi } from '../ui/KpiCard'
import { AttentionList, QuickLinks, type MaybeAttention } from '../ui/Attention'
import { BarChart, ColumnChart, categoryColour, compactNumber } from '../ui/charts'
import { Spinner } from '../ui/Spinner'
import { Callout } from '../OnboardingJourney'

const TODAY = new Date().toISOString().slice(0, 10)

const BUY_FROM: { v: string; to: EnterpriseView; icon: React.ReactNode }[] = [
  { v: 'iot', to: 'en-iot', icon: <Cpu size={20} aria-hidden="true" /> },
  { v: 'security', to: 'en-security', icon: <Shield size={20} aria-hidden="true" /> },
  { v: 'device', to: 'en-devices', icon: <Monitor size={20} aria-hidden="true" /> },
]

interface OrderRow { order_ref: string; seller: string; total: number; currency: string | null; placed_date: string; failed: boolean; stage: number; stages: string[] }

export function EnterpriseDashboard({ onNavigate }: { onNavigate: (v: EnterpriseView) => void }) {
  /* Budget, approvals and what the account holds all come from the account
     itself. They used to be constants, which meant this page and the Approvals
     and Billing screens quoted three different budgets. */
  const [book, setBook] = useState<AccountBook | null>(null)
  const [orders, setOrders] = useState<OrderRow[]>([])
  /* Set when the orders read failed: "nothing failed" would then be a guess. */
  const [ordersError, setOrdersError] = useState<string | null>(null)
  /* Null until read; a string when it could not be. */
  const [enquiries, setEnquiries] = useState<{ waiting: number } | string | null>(null)
  useEffect(() => {
    void loadEnquiries().then(b => {
      setEnquiries(b.loadError && !b.enquiries.length ? b.loadError
        : { waiting: b.enquiries.filter(e => waitingOn(e, dbToday()) === 'buyer').length })
    })
  }, [])
  useEffect(() => {
    void (async () => {
      setBook(await loadAccount())
      const { data, error } = await supabase.from('orders')
        .select('order_ref,seller,total,currency,placed_date,failed,stage,stages')
        .order('created_at', { ascending: false })
      if (error) setOrdersError(error.message)
      setOrders((data ?? []) as OrderRow[])
    })()
  }, [])

  const account = book?.account ?? null
  const { money, money0 } = useAccountMoney(account?.currency)
  const { fmtIn, book: moneyBook } = useMarket()

  if (!book) return <div className="dash__loading"><Spinner size={24} label="Loading your account" /></div>

  const home = account?.currency ?? 'USD'
  /* The account's own rates first (they are what its approvals are judged at), the market's otherwise. */
  const rank = rankingIn(home, book.rates.length ? book.rates : moneyBook.rates, TODAY)
  const groupsLine = (gs: readonly { currency: string; total: Money }[]) => gs.map(g => fmtIn(g.total.amount, g.currency)).join(' · ')
  const n = (count: number, one: string, many: string) => `${fmtInt(count)} ${count === 1 ? one : many}`
  /* Which parts of the account failed to read. `loadAccount` names each one
     in its loadError ("invoices: …"); with no account at all, everything did. */
  const failedOn = (what: string) => !!book.loadError && (!account || book.loadError.includes(`${what}:`))
  const reqFailed = failedOn('requisitions'), invFailed = failedOn('invoices'), subsFailed = failedOn('subscriptions')
  const NA = "Couldn't load"

  const queue = waiting(book.requisitions)
  const com = committed(book.subscriptions)
  const budget = account ? budgetPosition(book.invoices, account, TODAY) : null
  /* Spec 31: below the root, the unit's quarter (the caps of the cost
     centres in scope) rather than the whole company's year. */
  const units = book.units ?? null
  const homeUnit = units && book.me && !atRoot(book.me, units) ? unitById(units, book.me.unit_id) : null
  const unitQuarter = homeUnit && units ? unitBudget(book.centres, units, homeUnit.id) : null
  const suspended = book.subscriptions.filter(s => s.status === 'suspended')
  const activeSubs = book.subscriptions.filter(s => s.status === 'active')
  const ordersInFlight = orders.filter(o => !o.failed && o.stage < o.stages.length - 1)
  const failedOrders = orders.filter(o => o.failed)
  const enquiriesWaiting = enquiries && typeof enquiries !== 'string' ? enquiries.waiting : 0

  /* Requisitions and invoices can be in any currency the account's market
     takes: grouped, never added together (rule 9). */
  const approvals = groupsToKpi(byCurrency(queue.map(r => asMoney(Number(r.amount), r.currency ?? home))), fmtIn, '—', rank)
  const unpaid = book.invoices.filter(i => i.status === 'open' || i.status === 'overdue')
  const overdue = book.invoices.filter(i => i.status === 'overdue')
  const due = groupsToKpi(byCurrency(unpaid.map(i => asMoney(Number(i.total), i.currency ?? home))), fmtIn, '—', rank)
  const overdueGroups = byCurrency(overdue.map(i => asMoney(Number(i.total), i.currency ?? home)))
  const oneOff = byCurrency(orders.filter(o => !o.failed).map(o => asMoney(Number(o.total), o.currency ?? home)))

  const attention: MaybeAttention[] = [
    ...([
      reqFailed && { id: 'failed-req', what: 'requisitions waiting on an approver', to: 'en-approvals' as const, label: 'Open approvals' },
      invFailed && { id: 'failed-inv', what: 'invoices', to: 'en-billing' as const, label: 'Open Billing' },
      subsFailed && { id: 'failed-subs', what: 'subscriptions', to: 'en-subs' as const, label: 'Open Subscriptions' },
      ordersError && { id: 'failed-orders', what: 'orders', to: 'en-orders' as const, label: 'Open Orders' },
    ].filter(Boolean) as { id: string; what: string; to: EnterpriseView; label: string }[]).map(f => ({
      id: f.id, tone: 'warning' as const, title: `Couldn't check ${f.what}`,
      action: { label: f.label, onClick: () => onNavigate(f.to) },
    })),
    ...suspended.map(sub => ({
      id: `suspended-${sub.id}`, tone: 'danger' as const,
      title: `${sub.name} has been suspended by the marketplace`,
      detail: sub.why_suspended ?? undefined,
      action: { label: 'See the subscription', srOnly: sub.name, onClick: () => onNavigate('en-subs') },
    })),
    overdue.length > 0 && {
      id: 'overdue', tone: 'danger',
      title: `${n(overdue.length, 'invoice is', 'invoices are')} overdue`,
      detail: groupsLine(overdueGroups),
      action: { label: 'Open Billing', onClick: () => onNavigate('en-billing') },
    },
    failedOrders.length > 0 && {
      id: 'failed', tone: 'danger',
      title: `${n(failedOrders.length, 'order has', 'orders have')} failed`,
      detail: failedOrders.slice(0, 3).map(o => o.order_ref).join(', '),
      action: { label: 'Open Orders', onClick: () => onNavigate('en-orders') },
    },
    queue.length > 0 && {
      id: 'approvals', tone: 'warning',
      title: `${n(queue.length, 'request is', 'requests are')} waiting on an approver`,
      detail: groupsLine(byCurrency(queue.map(r => asMoney(Number(r.amount), r.currency ?? home)))),
      action: { label: 'Open approvals', onClick: () => onNavigate('en-approvals') },
    },
    enquiriesWaiting > 0 && {
      id: 'enquiries', tone: 'warning',
      title: `${n(enquiriesWaiting, 'enquiry is', 'enquiries are')} waiting on you`,
      detail: 'Quotes to decide or questions answered',
      action: { label: 'Open Enquiries', onClick: () => onNavigate('en-enquiries') },
    },
    budget?.ahead && {
      id: 'budget', tone: 'info',
      title: `Spend is ahead of the year: ${budget.pct}% of the budget used, ${budget.yearPct}% of the year gone`,
      action: { label: 'Open Billing', onClick: () => onNavigate('en-billing') },
    },
  ]

  /* Monthly commitment by marketplace: subscriptions are in the account's currency. */
  const spendBy = (v: string) => activeSubs.filter(s => s.vertical === v).reduce((a, s) => a + Number(s.monthly), 0)
  const verticals = [...new Set(activeSubs.map(s => s.vertical))]
  /* What was invoiced, by period, in the account's own currency. */
  const homeInvoices = book.invoices
    .filter(i => (i.currency ?? home) === home)
    .sort((a, b) => a.issued.localeCompare(b.issued))
    .slice(-12)
  const otherInvoices = book.invoices.filter(i => (i.currency ?? home) !== home).length

  return (
    <div className="dash">
      <PageHeader title="Procurement dashboard"
        description={account
          ? `${account.company} · ${account.id} · ${account.sites} sites, ${fmtInt(account.staff)} staff · ${account.terms}`
          : 'Your account did not load'}
        actions={
          <>
            <Btn variant="secondary" onClick={() => onNavigate('en-approvals')}><CheckSquare size={14} aria-hidden="true" /> Approvals ({queue.length})</Btn>
            <Btn variant="primary" onClick={() => onNavigate('en-browse')}><Search size={14} aria-hidden="true" /> Browse catalogue</Btn>
          </>
        } />

      {(book.loadError || ordersError) && (
        <Callout tone="warning" title="Some of your account did not load">
          {[book.loadError, ordersError && `Your orders did not load (${ordersError}).`].filter(Boolean).join(' ')}
        </Callout>
      )}

      <KpiRow label="Account summary">
        <KpiCard variant="money" label="Committed monthly" unit={subsFailed ? undefined : home} value={subsFailed ? NA : money(com.billed)}
          status={subsFailed ? 'Subscriptions could not be read' : com.suspended
            ? `${money(com.renewing)} renewing · ${money(com.suspended)} running to contract end`
            : `${n(activeSubs.length, 'active subscription', 'active subscriptions')}`}
          link={{ label: 'Subscriptions', onClick: () => onNavigate('en-subs') }} />
        {/* A percentage, so an ops card with "% of budget" as its unit; the
            money behind it is in the status line, in the budget's currency.
            Invoices in other currencies are not added to it (rule 9): they
            are named at the foot. */}
        {homeUnit && unitQuarter ? (
          <KpiCard variant="money" label={`Budget this quarter for ${homeUnit.name}`} unit={account?.currency}
            value={money(unitQuarter.spent)}
            status={`committed of ${money0(unitQuarter.cap)} · ${money0(Math.max(0, unitQuarter.cap - unitQuarter.spent))} left`}
            context={`${unitQuarter.count} cost centre${unitQuarter.count === 1 ? '' : 's'} in ${homeUnit.name} and below`} />
        ) : (
        <KpiCard variant="ops" label="Budget used" unit={budget && !invFailed ? '% of budget' : undefined}
          value={invFailed ? NA : budget ? `${budget.pct}%` : '—'}
          tone={!invFailed && budget?.ahead ? 'warning' : undefined}
          status={invFailed ? 'Invoices could not be read'
            : budget ? `${money0(budget.spent)} of ${money0(budget.budget)} · ${money0(budget.left)} left` : 'No budget set'}
          context={invFailed || !budget ? undefined
            : `${budget.yearPct}% of the year gone · ${budget.ahead ? 'ahead of the year' : 'not ahead of the year'}`
              + (budget.excluded.length ? ` · excludes ${budget.excluded.map(x => fmtIn(x.amount, x.currency)).join(', ')}` : '')} />
        )}
        <KpiCard variant="ops" label="Awaiting approval" unit={reqFailed ? undefined : approvals.unit}
          value={reqFailed ? NA : approvals.value} breakdown={reqFailed ? undefined : approvals.breakdown}
          tone={!reqFailed && queue.length > 0 ? 'warning' : undefined}
          status={reqFailed ? 'Requisitions could not be read' : queue.length === 0 ? 'Nothing waiting' : `${n(queue.length, 'request', 'requests')} waiting`}
          link={{ label: 'Approvals', srOnly: 'waiting', onClick: () => onNavigate('en-approvals') }} />
        <KpiCard variant={overdue.length > 0 ? 'risk' : 'money'} label="Invoices due" unit={invFailed ? undefined : due.unit}
          value={invFailed ? NA : due.value} breakdown={invFailed ? undefined : due.breakdown}
          status={invFailed ? 'Invoices could not be read'
            : unpaid.length === 0 ? 'Nothing unpaid' : `${n(unpaid.length, 'unpaid invoice', 'unpaid invoices')} · ${fmtInt(overdue.length)} overdue`}
          link={{ label: 'Billing', srOnly: 'for the invoices due', onClick: () => onNavigate('en-billing') }} />
      </KpiRow>

      <div className="dash__split">
        <SectionCard level={2} title="Needs attention" subtitle="What is waiting on you, most urgent first">
          <AttentionList items={attention} />
        </SectionCard>
        <SectionCard level={2} title="Quick actions" subtitle="The screens you use most">
          <QuickLinks links={[
            { id: 'orders', label: 'Orders', meta: ordersError ? NA : `${fmtInt(ordersInFlight.length)} in flight`, onClick: () => onNavigate('en-orders') },
            { id: 'enquiries', label: 'Enquiries',
              meta: enquiries === null ? '…' : typeof enquiries === 'string' ? 'Not available yet' : `${fmtInt(enquiries.waiting)} waiting on you`,
              onClick: () => onNavigate('en-enquiries') },
            { id: 'subs', label: 'Subscriptions', meta: `${fmtInt(activeSubs.length)} active`, onClick: () => onNavigate('en-subs') },
            { id: 'billing', label: 'Billing', onClick: () => onNavigate('en-billing') },
            { id: 'team', label: 'Team', onClick: () => onNavigate('en-team') },
          ]} />
        </SectionCard>
      </div>

      <SectionCard level={2} title="Buy from" subtitle="Your account can buy from the IoT, Security and Device marketplaces">
        <div className="dash__tiles">
          {BUY_FROM.map(t => (
            <button key={t.v} type="button" className="dash__tile" onClick={() => onNavigate(t.to)}
              style={{ ['--tile-colour' as string]: categoryColour(t.v) }}>
              <span className="dash__tile-name">{t.icon} {VERTICAL_NAMES[t.v]}</span>
              <span className="dash__tile-sub">{n(activeSubs.filter(s => s.vertical === t.v).length, 'active subscription', 'active subscriptions')}</span>
            </button>
          ))}
        </div>
      </SectionCard>

      <div className="dash__halves">
        <SectionCard level={2} title="Spend by marketplace" subtitle={`Monthly recurring, largest first · in ${home}`}>
          <div className="dash__body">
            {verticals.length > 0
              ? <BarChart label={`Monthly recurring spend by marketplace, in ${home}, ranked`} share format={money}
                  data={verticals.map(v => ({ label: VERTICAL_NAMES[v]?.replace(' Marketplace', '') ?? v, value: spendBy(v), key: v }))} />
              : <p className="c-sub">No active subscriptions.</p>}
            <p className="dash__note">
              One-off purchases are not in this split: it is monthly commitment only. One-off ordered to date: {oneOff.length ? groupsLine(oneOff) : money(0)}
            </p>
          </div>
        </SectionCard>

        <SectionCard level={2} title="Invoiced by period"
          subtitle={`Invoice totals, oldest first · in ${home}${otherInvoices ? `; ${n(otherInvoices, 'invoice', 'invoices')} in other currencies not drawn` : ''}`}>
          <div className="dash__body">
            {homeInvoices.length > 0
              ? <ColumnChart label={`Invoice totals by period, in ${home}`} yLabel={`Invoiced (${home})`} xLabel="Period"
                  format={money} tickFormat={compactNumber}
                  data={homeInvoices.map(i => ({
                    label: `${i.period}${homeInvoices.some(j => j !== i && j.period === i.period) ? ` (${i.kind === 'oneoff' ? 'one-off' : 'recurring'})` : ''}`,
                    value: Number(i.total), muted: i.status !== 'paid', note: `${i.kind === 'oneoff' ? 'one-off' : 'recurring'} · ${i.status}`,
                  }))} />
              : <p className="c-sub">No invoices yet.</p>}
            {budget && <p className="dash__note">Budget this year: {money0(budget.budget)} · {money0(budget.spent)} invoiced so far. Faded columns are not yet paid.</p>}
          </div>
        </SectionCard>
      </div>

      <div className="dash__halves">
        <SectionCard level={2} title="Waiting on an approver" subtitle={`${queue.length} pending`}>
          {queue.length > 0
            ? <ul className="dash__list">
                {queue.map(a => (
                  <li key={a.id} className="dash__list-item">
                    <div className="dash__list-text">
                      <div className="dash__list-title">{a.title}</div>
                      <div className="dash__list-sub">
                        {book.members.find(m => m.id === a.raised_by)?.name ?? a.raised_by} · {a.raised_at} · {NEED_LABEL[a.need]}
                      </div>
                    </div>
                    <div className="dash__list-value">{fmtIn(Number(a.amount), a.currency ?? home)}</div>
                  </li>
                ))}
              </ul>
            : <p className="c-sub dash__body">Nothing is waiting on an approver.</p>}
          <div className="dash__foot">
            <Btn variant="secondary" size="sm" onClick={() => onNavigate('en-approvals')}>Open approvals</Btn>
          </div>
        </SectionCard>

        <SectionCard level={2} title="Provisioning and delivery"
          subtitle={`Recent orders · ${fmtInt(ordersInFlight.length)} in flight${failedOrders.length ? ` · ${fmtInt(failedOrders.length)} failed` : ''}`}>
          <ul className="dash__list">
            {orders.slice(0, 4).map(o => (
              <li key={o.order_ref} className="dash__list-item">
                <div className="dash__list-text">
                  <div className="dash__list-title">{o.stages[o.stage] ?? '—'}</div>
                  <div className="dash__list-sub">{o.order_ref} · {o.seller} · {o.placed_date}</div>
                </div>
                {o.failed ? <StatusPill status="rejected" /> : o.stage < o.stages.length - 1 ? <StatusPill status="open" /> : <StatusPill status="resolved" />}
              </li>
            ))}
          </ul>
          <div className="dash__foot">
            <Btn variant="secondary" size="sm" onClick={() => onNavigate('en-orders')}>All orders</Btn>
          </div>
        </SectionCard>
      </div>
    </div>
  )
}
