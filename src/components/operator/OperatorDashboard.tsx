import { useState, useEffect } from 'react'
import { payableOf } from '../../lib/settlementCycle'
import { supabase } from '../../lib/supabase'
import { piiSource } from '../../lib/piiRepo'
import type { OperatorProfile, OperatorTicket, SettlementStatement, Category, OperatorListing } from '../../types'
import { SectionCard, Table, Td, StatusPill, PriorityPill, fmtInt, Btn, PageHeader, RowActions, toast } from './shared'
import { Callout } from '../OnboardingJourney'
import { useMarket } from '../../lib/MarketContext'
import { ColumnChart, BarChart, compactNumber } from '../ui/charts'
import { KpiCard, KpiRow, groupsToKpi } from '../ui/KpiCard'
import { AttentionList, QuickLinks, type MaybeAttention } from '../ui/Attention'
import { Spinner } from '../ui/Spinner'
import { monthlyStats, inversionInsight, type MonthRow, type VerticalRow } from '../../lib/operatorStats'
import { byCurrency, money, rankingIn, type Money } from '../../lib/money'
import { loadRefundsDue, type RefundDue } from '../../lib/refundDueRepo'
import type { OperatorView } from '../../types/view'

type Go = (v: OperatorView, opts?: { focus?: string }) => void

/* Views that exist today, and nothing else: a shortcut to a screen that is not
   there would be the dashboard promising something the console cannot do. */
const QUICK_ACTIONS: { to: OperatorView; label: string }[] = [
  { to: 'op-catalogue', label: 'Catalogue Review' },
  { to: 'op-settlement', label: 'Settlement Runs' },
  { to: 'op-tickets', label: 'Tickets & SLA' },
  { to: 'op-onboarding', label: 'Onboarding' },
  { to: 'op-enquiries', label: 'Enquiries' },
  { to: 'op-partners', label: 'Partners' },
]

/* The reads that feed the figures, what each is called when it fails, and
   where to go to see it for yourself. */
type Source = 'profile' | 'tickets' | 'statements' | 'charts' | 'listings' | 'applications' | 'held' | 'refunds'
const SOURCE_LABEL: Record<Source, string> = {
  profile: 'the marketplace rollup',
  tickets: 'the open tickets',
  statements: 'settlement statements awaiting approval',
  charts: 'the marketplace and monthly figures',
  listings: 'listings waiting for review',
  applications: 'partner applications',
  held: 'orders held for a fraud review',
  refunds: 'payments to refund at the provider',
}
const SOURCE_GO: Partial<Record<Source, { to: OperatorView; label: string }>> = {
  tickets: { to: 'op-tickets', label: 'Tickets & SLA' },
  statements: { to: 'op-settlement', label: 'Settlement Runs' },
  listings: { to: 'op-catalogue', label: 'Catalogue Review' },
  applications: { to: 'op-onboarding', label: 'Onboarding' },
  held: { to: 'op-risk', label: 'Risk' },
  refunds: { to: 'op-orders', label: 'Orders' },
}

interface HeldOrder { id: string; order_ref: string; total: number; currency: string }

/* A dashboard lists work. Every figure and every row here goes to the place
   the decision is made, carrying which record it was about.

   Spec 18: the four figures that matter most, then what is waiting on the
   operator in the order it should be done, then the charts, then the two
   working lists. Shortcuts sit beside the waiting work as secondary links. */
export function OperatorDashboard(
  { onNavigate }: { onNavigate?: Go } = {},
) {
  const [profile, setProfile] = useState<OperatorProfile | null>(null)
  const [tickets, setTickets] = useState<OperatorTicket[]>([])
  const [statements, setStatements] = useState<SettlementStatement[]>([])
  const [months, setMonths] = useState<MonthRow[]>([])
  const [verticals, setVerticals] = useState<VerticalRow[]>([])
  const [categories, setCategories] = useState<Category[]>([])
  const [queue, setQueue] = useState<OperatorListing[]>([])
  const [applications, setApplications] = useState(0)
  /* Null when the read failed: the card then says it does not know, not "0". */
  const [held, setHeld] = useState<HeldOrder[] | null>([])
  const [refundsDue, setRefundsDue] = useState<RefundDue[]>([])
  /* What could not be read, by source. A failed read must not show as a
     reassuring zero ("Nothing waiting"), so each card and list says so. */
  const [failed, setFailed] = useState<Partial<Record<Source, string>>>({})
  const [loading, setLoading] = useState(true)
  const { book: moneyBook, fmtIn } = useMarket()

  useEffect(() => {
    let live = true
    Promise.all([
      supabase.from('operator_profile').select('*').maybeSingle(),
      piiSource('support_tickets').then(src => supabase.from(src).select('*').order('sort_order')),
      supabase.from('settlement_statements').select('*').eq('status', 'pending').order('sort_order'),
      supabase.from('operator_monthly').select('*').order('sort_order'),
      supabase.from('operator_vertical_stats').select('*').order('sort_order'),
      supabase.from('categories').select('*').order('sort_order'),
      supabase.from('operator_listings').select('*').eq('status', 'pending'),
      supabase.from('partners').select('id, status').in('status', ['onboarding', 'review']),
      /* The Risk screen's own read of held orders, narrowed to what a count and a total need. */
      supabase.from('orders').select('id, order_ref, total, currency').eq('status', 'held'),
    ]).then(([p, t, s, m, v, c, l, a, h]) => {
      if (!live) return
      const errs: Partial<Record<Source, string>> = {}
      const note = (k: Source, e: { message: string } | null) => { if (e) errs[k] = e.message }
      note('profile', p.error); note('tickets', t.error); note('statements', s.error)
      note('charts', m.error ?? v.error ?? c.error); note('listings', l.error); note('applications', a.error)
      note('held', h.error)
      setFailed(f => ({ ...f, ...errs }))
      if (p.data) setProfile(p.data as OperatorProfile)
      if (t.data) setTickets(t.data as OperatorTicket[])
      if (s.data) setStatements(s.data as SettlementStatement[])
      if (m.data) setMonths(m.data as MonthRow[])
      if (v.data) setVerticals(v.data as VerticalRow[])
      if (c.data) setCategories(c.data as Category[])
      if (l.data) setQueue(l.data as OperatorListing[])
      setApplications((a.data ?? []).length)
      setHeld(h.error ? null : ((h.data ?? []) as Record<string, unknown>[]).map(o => ({
        id: String(o.id), order_ref: String(o.order_ref), total: Number(o.total ?? 0), currency: String(o.currency ?? ''),
      })))
      setLoading(false)
    })
    /* Never throws; none when the column is not there yet, an error when the read failed. */
    void loadRefundsDue().then(r => {
      if (!live) return
      setRefundsDue(r.rows)
      if (r.error) setFailed(f => ({ ...f, refunds: r.error! }))
    })
    return () => { live = false }
  }, [])

  if (loading) return <div className="dash__loading"><Spinner size={24} label="Loading the dashboard" /></div>
  if (!profile) {
    return failed.profile
      ? <Callout tone="danger" title="The dashboard did not load">{failed.profile}</Callout>
      : null
  }

  /* The profile, monthly and marketplace tables hold one currency, the
     reporting one, and the aggregate over three markets is already converted
     into it — so those figures are labelled, not grouped. Settlements, held
     orders and refunds are each in their own money and are grouped (rule 9):
     never added together across currencies. */
  const reportingCurrency = profile.currency ?? moneyBook.currencies.find(c => c.is_reporting)?.code ?? 'USD'
  const report = (n: number, currency?: string) => fmtIn(Number(n), currency ?? reportingCurrency)
  const today = new Date().toISOString().slice(0, 10)
  const rank = rankingIn(reportingCurrency, moneyBook.rates, today)
  const go: Go = (v, opts) => onNavigate?.(v, opts)

  const openTickets = tickets.filter(t => t.status === 'open')
  const breachedTickets = tickets.filter(t => t.breached)
  const stats = monthlyStats(months)
  const insight = inversionInsight(verticals, categories)
  const gmvTrendNum = profile.gmv ? (profile.forecast_gmv - profile.gmv) / profile.gmv * 100 : 0

  const dueGroups = byCurrency(statements.map(st => money(payableOf(st), st.currency ?? reportingCurrency)))
  const due = groupsToKpi(dueGroups, fmtIn, '—', rank)
  const heldGroups = byCurrency((held ?? []).map(o => money(o.total, o.currency)))
  const refundGroups = byCurrency(refundsDue.map(r => money(r.amount, r.currency)))
  const groupsLine = (gs: readonly { currency: string; total: Money }[]) =>
    gs.map(g => fmtIn(g.total.amount, g.currency)).join(' · ')

  /* The marketplaces in their own order, each keyed by its id so it keeps its
     colour on every chart in the app. */
  const markets = [...categories].sort((a, b) => a.sort_order - b.sort_order)
    .map(c => ({ c, v: verticals.find(x => x.category_id === c.id) }))
    .filter((x): x is { c: Category; v: VerticalRow } => !!x.v)
  const marketCurrency = verticals.find(v => v.currency)?.currency ?? reportingCurrency
  const short = (c: Category) => c.name.split(' ')[0]

  /* The row leaves the list only once the database has taken the approval. */
  const handleApproveSettlement = async (st: SettlementStatement) => {
    const { error } = await supabase.from('settlement_statements').update({
      status: 'approved', approved_by: 'Finance Team', approved_at: new Date().toISOString(),
    }).eq('id', st.id)
    if (error) { toast(`${st.partner_name} was not approved: ${error.message}`, 'error'); return }
    setStatements(prev => prev.filter(x => x.id !== st.id))
  }
  const couldNot = (Object.keys(failed) as Source[]).map(k => SOURCE_LABEL[k])

  /* Exceptions, most urgent first: what is already wrong or owed to somebody,
     then decisions waiting, then things to keep an eye on. Only what is
     non-zero is listed. */
  const n = (count: number, one: string, many: string) => `${fmtInt(count)} ${count === 1 ? one : many}`
  const attention: MaybeAttention[] = [
    ...(Object.keys(failed) as Source[]).filter(k => SOURCE_GO[k]).map(k => ({
      id: `failed-${k}`, tone: 'warning' as const,
      title: `Couldn't check ${SOURCE_LABEL[k]}`,
      detail: failed[k],
      action: { label: `Open ${SOURCE_GO[k]!.label}`, onClick: () => go(SOURCE_GO[k]!.to) },
    })),
    profile.sla_breaches > 0 && {
      id: 'sla', tone: 'danger',
      title: `${n(profile.sla_breaches, 'ticket is', 'tickets are')} past the SLA`,
      detail: `${fmtInt(profile.open_tickets)} tickets open in all`,
      action: { label: 'Open Tickets & SLA', onClick: () => go('op-tickets') },
    },
    held && held.length > 0 && {
      id: 'held', tone: 'danger',
      title: `${n(held.length, 'order is', 'orders are')} held for a fraud review`,
      detail: `${groupsLine(heldGroups)} · release or cancel on the Risk screen`,
      action: { label: 'Open Risk', onClick: () => go('op-risk') },
    },
    refundsDue.length > 0 && {
      id: 'refund-due', tone: 'danger',
      title: `${n(refundsDue.length, 'payment is', 'payments are')} to be refunded at the provider`,
      detail: `${groupsLine(refundGroups)} · taken, then refused because the orders did not match`,
      action: { label: 'Open Orders', onClick: () => go('op-orders') },
    },
    profile.dunning_cases > 0 && {
      id: 'dunning', tone: 'warning',
      title: `${n(profile.dunning_cases, 'account is', 'accounts are')} in collections for overdue payments`,
      detail: 'Active dunning cases',
      action: { label: 'Open Dunning', onClick: () => go('op-dunning') },
    },
    statements.length > 0 && {
      id: 'settlements', tone: 'warning',
      title: `${n(statements.length, 'settlement statement is', 'settlement statements are')} awaiting approval`,
      detail: `${groupsLine(dueGroups)} net to partners`,
      action: { label: 'Open Settlement Runs', onClick: () => go('op-settlement') },
    },
    queue.length > 0 && {
      id: 'listings', tone: 'warning',
      title: `${n(queue.length, 'listing is', 'listings are')} waiting for catalogue review`,
      action: { label: 'Review the first listing', onClick: () => go('op-catalogue', { focus: queue[0].product_id }) },
    },
    applications > 0 && {
      id: 'applications', tone: 'warning',
      title: `${n(applications, 'partner application is', 'partner applications are')} in onboarding or review`,
      action: { label: 'Open partner onboarding', onClick: () => go('op-onboarding') },
    },
    profile.refund_requests > 0 && {
      id: 'refunds', tone: 'info',
      title: `${n(profile.refund_requests, 'refund request is', 'refund requests are')} pending a decision`,
      action: { label: 'Open Refunds', onClick: () => go('op-refunds') },
    },
    profile.churn_risk > 0 && {
      id: 'churn', tone: 'info',
      title: `${n(profile.churn_risk, 'account is', 'accounts are')} flagged as a churn risk`,
      action: { label: 'Open Dunning', onClick: () => go('op-dunning') },
    },
  ]

  return (
    <div className="dash">
      <PageHeader title="Operator dashboard"
        description={`${profile.operator_name} · marketplace overview · figures in ${reportingCurrency} unless marked`} />

      {couldNot.length > 0 && (
        <Callout tone="warning" title="Some of the dashboard did not load">
          Couldn't check {couldNot.join(', ')}. Figures that depend on them say so rather than showing zero.
        </Callout>
      )}

      <KpiRow label="Marketplace summary">
        {/* A rollup over orders placed in several currencies, already converted:
            a reporting figure, labelled as one, not cash in the bank. */}
        <KpiCard variant="money" label="Gross value (GMV)" unit={reportingCurrency} value={report(profile.gmv)}
          series={months.length > 1 ? months.map(m => Number(m.gross)) : undefined}
          status={`${fmtInt(profile.total_orders)} orders · ${report(profile.avg_order_value)} average`}
          context={`Commission ${report(profile.commission)} · ${profile.commission_rate}% blended take`} />
        {/* Statements are in the partner's own money: the largest leads, the rest are listed. */}
        <KpiCard variant="money" label="Settlements awaiting approval"
          unit={failed.statements ? undefined : due.unit} value={failed.statements ? "Couldn't load" : due.value}
          breakdown={failed.statements ? undefined : due.breakdown}
          tone={!failed.statements && statements.length > 0 ? 'warning' : undefined}
          status={failed.statements ? 'The statements could not be read'
            : statements.length === 0 ? 'Nothing waiting' : `${n(statements.length, 'statement', 'statements')}, net to partners`}
          link={{ label: 'Settlement Runs', srOnly: 'for the statements awaiting approval', onClick: () => go('op-settlement') }} />
        <KpiCard variant="ops" label="Open tickets" value={fmtInt(profile.open_tickets)}
          tone={profile.sla_breaches > 0 ? 'danger' : undefined}
          status={profile.sla_breaches === 0 ? 'No SLA breaches' : n(profile.sla_breaches, 'SLA breach', 'SLA breaches')}
          link={{ label: 'Tickets & SLA', srOnly: 'for the open tickets', onClick: () => go('op-tickets') }} />
        <KpiCard variant="risk" label="Held for fraud review" value={held === null ? "Couldn't load" : fmtInt(held.length)}
          status={held === null ? 'Held orders could not be read' : held.length === 0 ? 'Nothing held' : groupsLine(heldGroups)}
          context="Released or cancelled on the Risk screen"
          link={{ label: 'Risk', srOnly: 'for the held orders', onClick: () => go('op-risk') }} />
      </KpiRow>

      <div className="dash__split">
        <SectionCard level={2} title="Needs attention" subtitle="What is waiting on you, most urgent first">
          <AttentionList items={attention} />
        </SectionCard>
        <SectionCard level={2} title="Quick actions" subtitle="The screens you use most">
          <QuickLinks links={QUICK_ACTIONS.map(q => ({
            id: q.to, label: q.label, onClick: () => go(q.to),
            meta: q.to === 'op-partners' ? `${fmtInt(profile.active_partners)} active · ${fmtInt(profile.pending_applications)} pending` : undefined,
          }))} />
        </SectionCard>
      </div>

      {markets.length > 0 && (
        <div className="dash__split">
          <SectionCard level={2} title="Orders and gross value by marketplace"
            subtitle={`Two measures, two charts: never one axis carrying both. Gross value in ${marketCurrency}.`}>
            <div className="dash__pair">
              <ColumnChart caption="Orders" label="Orders by marketplace" yLabel="Orders" xLabel="Marketplace"
                format={fmtInt} tickFormat={compactNumber}
                data={markets.map(({ c, v }) => ({ label: short(c), value: v.orders, key: c.id }))} />
              <ColumnChart caption="Gross value" label={`Gross value by marketplace, in ${marketCurrency}`}
                yLabel={`Gross value (${marketCurrency})`} xLabel="Marketplace"
                format={x => report(x, marketCurrency)} tickFormat={compactNumber}
                data={markets.map(({ c, v }) => ({ label: short(c), value: Number(v.gross), key: c.id }))} />
            </div>
            {insight && <p className="dash__note dash__note--flush">{insight}</p>}
          </SectionCard>
          <SectionCard level={2} title="Commission mix"
            subtitle={`Commission by marketplace, largest first · ${report(profile.commission)} in all`}>
            <div className="dash__body">
              <BarChart label={`Commission by marketplace, in ${marketCurrency}, ranked`} share
                format={x => report(x, marketCurrency)}
                data={markets.map(({ c, v }) => ({ label: short(c), value: Number(v.commission), key: c.id }))} />
            </div>
          </SectionCard>
        </div>
      )}

      {months.length > 0 && (
        <SectionCard level={2} title="Gross value by month"
          subtitle={`Monthly gross value in ${reportingCurrency}; faded months are carried-forward aggregates`}>
          <div className="dash__body">
            <ColumnChart label={`Gross merchandise value by month, in ${reportingCurrency}`} yLabel={`Gross value (${reportingCurrency})`}
              format={x => report(x)} tickFormat={compactNumber}
              data={months.map(m => ({ label: m.month.split(' ')[0], value: Number(m.gross), muted: m.aggregated, note: `${fmtInt(m.orders)} orders` }))} />
            <dl className="dash__figures">
              <Figure label="Average month" value={report(stats.average)} />
              <Figure label="Best month" value={report(stats.best?.gross ?? 0)} sub={stats.best?.month} />
              <Figure label="Orders" value={fmtInt(stats.orders)} />
            </dl>
            {/* A chart that mixes carried-forward aggregates with line-level months
                without saying so is claiming a precision it does not have. */}
            <p className="dash__note">
              Where the numbers come from: {stats.aggregated} months are monthly aggregates, shown faded; the most
              recent {stats.lineLevel} are computed from orders held at line level.
            </p>
          </div>
        </SectionCard>
      )}

      <SectionCard level={2} title="Revenue forecast" subtitle={`Linear trend × seasonal index · Backtest error: ${profile.forecast_accuracy}%`}>
        <div className="dash__body">
          <dl className="dash__figures dash__figures--flush">
            <Figure label="Projected GMV" value={report(profile.forecast_gmv)}
              sub={`${gmvTrendNum > 0 ? '+' : ''}${gmvTrendNum.toFixed(1)}% on current GMV`} />
            <Figure label="Projected commission" value={report(profile.forecast_commission)} />
          </dl>
          <p className="dash__note">
            Method: linear trend over trailing 6 months adjusted by seasonal index. Planning input, not a board-pack figure. Assumptions: partner mix unchanged, no category launch or withdrawal, no pricing change.
          </p>
        </div>
      </SectionCard>

      <div className="dash__halves">
        <SectionCard level={2} title="Pending settlements"
          subtitle={`${statements.length} awaiting approval · a row opens the statement`}
          action={statements.length > 0
            ? <div className="c-row-actions">
                <Btn variant="secondary" size="sm" onClick={() => go('op-settlement')}>See all</Btn>
                <Btn variant="success" size="sm" onClick={() => statements.forEach(st => { void handleApproveSettlement(st) })}>Approve all</Btn>
              </div>
            : undefined}
        >
          <Table headers={['Partner', 'Period', 'Gross', 'Net', 'Actions']}>
            {statements.slice(0, 5).map(st => (
              <tr key={st.id} onClick={() => go('op-settlement', { focus: st.id })}
                  className={onNavigate ? 'dash__row-link' : undefined}
                  title={onNavigate ? `Open ${st.partner_name} in Settlement Runs` : undefined}>
                <Td clamp>{st.partner_name}</Td>
                <Td kind="date">{st.period}</Td>
                <Td kind="num">{fmtIn(Number(st.gross), st.currency ?? reportingCurrency)}</Td>
                <Td kind="num">{fmtIn(Number(st.net), st.currency ?? reportingCurrency)}</Td>
                {/* Approving and opening are different intentions: the buttons
                    stop the row's own click from firing behind them. Open is
                    the keyboard's way to what a click on the row does. */}
                <Td>
                  <RowActions label={st.partner_name} actions={[
                    { id: 'approve', label: 'Approve', variant: 'success', srOnly: st.partner_name, onClick: () => { void handleApproveSettlement(st) } },
                    !!onNavigate && { id: 'open', label: 'Open', srOnly: `${st.partner_name} in Settlement Runs`, onClick: () => go('op-settlement', { focus: st.id }) },
                  ]} />
                </Td>
              </tr>
            ))}
          </Table>
        </SectionCard>

        <SectionCard level={2} title="Open tickets"
          subtitle={`${openTickets.length} open · ${breachedTickets.length} breached · a row opens the ticket`}
          action={<Btn variant="secondary" size="sm" onClick={() => go('op-tickets')}>See all</Btn>}>
          <Table headers={['Subject', 'Priority', 'Status', 'Owner', 'Actions']}>
            {openTickets.slice(0, 5).map(t => (
              <tr key={t.id} onClick={() => go('op-tickets', { focus: t.id })}
                  className={onNavigate ? 'dash__row-link' : undefined}
                  title={onNavigate ? 'Open this ticket' : undefined}>
                <Td clamp>{t.subject}</Td>
                <Td kind="status"><PriorityPill priority={t.priority} /></Td>
                <Td kind="status"><StatusPill status={t.status} /></Td>
                <Td clamp>{t.owner || 'Unassigned'}</Td>
                <Td>
                  <RowActions label={t.subject} actions={[
                    !!onNavigate && { id: 'open', label: 'Open', srOnly: `ticket: ${t.subject}`, onClick: () => go('op-tickets', { focus: t.id }) },
                  ]} />
                </Td>
              </tr>
            ))}
          </Table>
        </SectionCard>
      </div>
    </div>
  )
}

function Figure({ label, value, sub }: { label: string; value: string; sub?: string }) {
  return (
    <div className="dash__figure">
      <dt>{label}</dt>
      <dd>{value}{sub && <span className="dash__figure-sub"> · {sub}</span>}</dd>
    </div>
  )
}
