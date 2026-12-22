import { useState, useEffect } from 'react'
import { payableOf } from '../../lib/settlementCycle'
import { SectionCard, Table, Td, fmtMoney, fmtInt, Btn, PageHeader } from '../operator/shared'
import { loadSellerRecord } from '../../lib/partnerRepo'
import type { SellerRecord } from '../../lib/partnerRepo'
import { loadSellerOrders, type OrderBook } from '../../lib/fulfilmentRepo'
import { nextStep, ownSales, placedAt, toFulfil, type SellerOrder } from '../../lib/fulfilment'
import { sellerTierVolume } from '../../lib/sellerVolume'
import { moneySplit } from '../../lib/partnerCommerce'
import { stateOf } from '../../lib/listingLifecycle'
import { byCurrency, money, rankingIn } from '../../lib/money'
import { useMarket } from '../../lib/MarketContext'
import { KpiCard, KpiRow, groupsToKpi } from '../ui/KpiCard'
import { AttentionList, QuickLinks, type MaybeAttention } from '../ui/Attention'
import { BarChart, ColumnChart, compactNumber } from '../ui/charts'
import { Spinner } from '../ui/Spinner'
import { Callout } from '../OnboardingJourney'
import type { PartnerView } from '../../types/view'

/* How far back the sales figures look. Orders carry the day they were placed,
   so the period is real; payouts, listings and fulfilment are states, not
   flows, and do not change with it. */
type Period = 'all' | '90' | '30'
const PERIODS: { id: Period; label: string }[] = [
  { id: '30', label: '30 days' },
  { id: '90', label: '90 days' },
  { id: 'all', label: 'All time' },
]

const DAY = 86_400_000

const QUICK: { to: PartnerView; label: string }[] = [
  { to: 'pt-listings', label: 'My listings' },
  { to: 'pt-newlisting', label: 'New listing' },
  { to: 'pt-orders', label: 'Orders' },
  { to: 'pt-settlement', label: 'Settlement statements' },
  { to: 'pt-plan', label: 'Settlement plan' },
  { to: 'pt-support', label: 'Support' },
]

export function PartnerDashboard({ partnerId, onNavigate }: {
  partnerId?: string
  /* The console owns navigation. Without this the dashboard can show that six
     orders need action and offer no way to reach any of them. */
  onNavigate?: (view: PartnerView) => void
}) {
  /* The seller's own record and orders, under their own RLS: the same reads
     My Listings, Settlement and Orders make. The dashboard used to draw its
     figures from constants in data.ts; a seller's home page cannot quote
     orders that are not theirs. */
  const [rec, setRec] = useState<SellerRecord | null>(null)
  const [book, setBook] = useState<OrderBook | null>(null)
  const [period, setPeriod] = useState<Period>('all')
  const { fmtIn, book: moneyBook } = useMarket()
  useEffect(() => {
    if (!partnerId) return
    let live = true
    /* A read that throws becomes a load error, so the spinner stops and the page says why. */
    const why = (e: unknown, what: string) => `${what} did not load (${e instanceof Error ? e.message : 'unknown error'}).`
    loadSellerRecord(partnerId)
      .then(r => { if (live) setRec(r) })
      .catch(e => {
        if (live) setRec({
          partner: null, plan: null, approvals: [], listings: [], evidence: [], rules: [], statements: [],
          categories: [], documents: [], matrix: [], loadError: why(e, 'Your record'),
        })
      })
    loadSellerOrders(partnerId)
      .then(b => { if (live) setBook(b) })
      .catch(e => { if (live) setBook({ orders: [], lines: [], mine: new Set(), parts: [], loadError: why(e, 'Your orders') }) })
    return () => { live = false }
  }, [partnerId])

  const go = (v: PartnerView) => onNavigate?.(v)

  if (!rec || !book) return <div className="dash__loading"><Spinner size={24} label="Loading your dashboard" /></div>

  const now = Date.now()
  const today = new Date(now).toISOString().slice(0, 10)
  const home = moneyBook.currencies.find(c => c.is_reporting)?.code ?? 'USD'
  const rank = rankingIn(home, moneyBook.rates, today)

  /* A shared order carries other sellers' lines; this seller's sales are their
     own lines only, in the order's currency. A failed order sold nothing. */
  /* Only paid orders are sales: not one awaiting payment, held, cancelled or
     failed (the database's own rule, `isSale`). */
  const sold = ownSales(book)
  const ownLines = (orderId: string) => book.lines.filter(l => l.order_id === orderId && book.mine.has(l.product_id))
  const valueOf = (orderId: string) => ownLines(orderId).reduce((a, l) => a + l.price * l.quantity, 0)
  const days = period === 'all' ? null : Number(period)
  const inWindow = (o: SellerOrder, from: number, to: number) => {
    const t = placedAt(o)
    return Number.isFinite(t) && t > from && t <= to
  }
  const salesIn = (from: number, to: number) => sold.filter(x => days === null || inWindow(x.order, from, to))
  const asMoney = (xs: typeof sold) => xs.map(x => money(x.line.price * x.line.quantity, x.order.currency))
  const periodSales = salesIn(days === null ? -Infinity : now - days * DAY, Infinity)
  const current = byCurrency(asMoney(periodSales))
  const sales = groupsToKpi(current, fmtIn, '—', rank)
  const ordersInPeriod = new Set(periodSales.map(x => x.order.id)).size

  /* A delta only where there is a real previous period to compare with: the
     same number of days before this one, in the headline currency. */
  let delta: { text: string; direction: 'up' | 'down' | 'flat' } | undefined
  if (days !== null && sales.unit) {
    const prev = byCurrency(asMoney(salesIn(now - 2 * days * DAY, now - days * DAY))).find(g => g.currency === sales.unit)
    const cur = current.find(g => g.currency === sales.unit)
    if (prev && prev.total.amount > 0 && cur) {
      const r = Math.round(((cur.total.amount - prev.total.amount) / prev.total.amount) * 100)
      delta = { text: `${r > 0 ? '+' : ''}${r}% vs the previous ${days} days, in ${sales.unit}`, direction: r > 0 ? 'up' : r < 0 ? 'down' : 'flat' }
    }
  }

  /* Payouts: statements not yet paid, each in its own money. */
  const unpaid = rec.statements.filter(s => s.status !== 'paid')
  const payouts = groupsToKpi(byCurrency(unpaid.map(s => money(payableOf(s), s.currency))), fmtIn, '—', rank)
  const disputed = rec.statements.filter(s => s.disputed)

  const open = book.orders.filter(toFulfil)
  const failed = book.orders.filter(o => o.failed)

  const listings = rec.listings
  const byState = (s: string) => listings.filter(l => stateOf(l) === s)
  const live = byState('live'), inReview = byState('pending'), rejected = byState('rejected')
  const suspended = byState('suspended'), drafts = byState('draft')
  const needAction = rejected.length + suspended.length + drafts.length
  const applying = rec.approvals.filter(a => !a.approved_at)
  const catName = (id: string) => rec.categories.find(c => c.id === id)?.name ?? id

  const n = (count: number, one: string, many: string) => `${fmtInt(count)} ${count === 1 ? one : many}`
  /* A read that failed is said, not shown as zero. The order book's error
     covers the orders or their lines; the record names each part it missed. */
  const NA = "Couldn't load"
  const ordersFailed = !!book.loadError && book.orders.length === 0
  const salesFailed = !!book.loadError
  const payoutsFailed = !!rec.loadError && /statements:/.test(rec.loadError)

  const attention: MaybeAttention[] = [
    failed.length > 0 && {
      id: 'failed', tone: 'danger', title: `${n(failed.length, 'order has', 'orders have')} failed and need resolving`,
      detail: failed.slice(0, 3).map(o => o.order_ref).join(', '),
      action: { label: 'Resolve in Orders', onClick: () => go('pt-orders') },
    },
    suspended.length > 0 && {
      id: 'suspended', tone: 'danger', title: `${n(suspended.length, 'listing was', 'listings were')} taken down by the marketplace`,
      detail: 'Only the marketplace can put them back; the reason is on the listing',
      action: { label: 'Open My listings', onClick: () => go('pt-listings') },
    },
    rejected.length > 0 && {
      id: 'rejected', tone: 'warning', title: `${n(rejected.length, 'listing was', 'listings were')} not approved`,
      detail: 'Fix what the catalogue desk asked for and submit again',
      action: { label: 'Open My listings', onClick: () => go('pt-listings') },
    },
    open.length > 0 && {
      id: 'fulfil', tone: 'warning', title: `${n(open.length, 'order is', 'orders are')} waiting for you to fulfil`,
      action: { label: 'Open Orders', onClick: () => go('pt-orders') },
    },
    disputed.length > 0 && {
      id: 'disputed', tone: 'warning', title: `${n(disputed.length, 'statement is', 'statements are')} under dispute`,
      action: { label: 'Open Settlement', onClick: () => go('pt-settlement') },
    },
    drafts.length > 0 && {
      id: 'drafts', tone: 'info', title: `${n(drafts.length, 'draft listing is', 'draft listings are')} not submitted yet`,
      action: { label: 'Open My listings', onClick: () => go('pt-listings') },
    },
    inReview.length > 0 && {
      id: 'review', tone: 'info', title: `${n(inReview.length, 'listing is', 'listings are')} with the catalogue desk`,
      detail: 'Not visible to buyers until approved',
      action: { label: 'Open My listings', onClick: () => go('pt-listings') },
    },
    applying.length > 0 && {
      id: 'applying', tone: 'info', title: `${n(applying.length, 'marketplace application is', 'marketplace applications are')} awaiting a decision`,
      detail: applying.map(a => catName(a.category_id)).join(', '),
      action: { label: 'Open Onboarding', onClick: () => go('pt-onboarding') },
    },
  ]

  /* Each chart is one currency: the headline currency of its card. */
  const chartCurrency = sales.unit ?? home
  /* Keyed by product id: two listings can share a name. */
  const listingSales = new Map<string, { label: string; value: number }>()
  for (const { line, order } of periodSales) {
    if (order.currency !== chartCurrency) continue
    const had = listingSales.get(line.product_id)
    listingSales.set(line.product_id, { label: line.product_name, value: (had?.value ?? 0) + line.price * line.quantity })
  }
  /* The currency with the most statements, so the series has the most periods to show. */
  const payoutCurrency = byCurrency(rec.statements.map(s => money(Number(s.net), s.currency)))
    .sort((a, b) => b.count - a.count)[0]?.currency
  const payoutSeries = rec.statements
    .filter(s => s.currency === payoutCurrency)
    .map((s, i) => ({ s, i, t: Date.parse(`1 ${s.period}`) }))
    /* Oldest first. The read is newest first; periods that do not parse keep that order, reversed. */
    .sort((a, b) => (Number.isFinite(a.t) && Number.isFinite(b.t) ? a.t - b.t : b.i - a.i))
    .slice(-6)
  const somePending = payoutSeries.some(p => p.s.status !== 'paid')

  /* The plan split, illustrated on a $1,000 sale. The tier is read against the
     seller's real trailing twelve-month gross (`sellerTierVolume`), the same
     figure the Settlement plan screen uses, so the two agree. With no plan on
     file there is nothing to illustrate: no demo plan stands in for it. */
  const plan = rec.plan
  /* With the orders or their lines unread the volume is unknown, not zero:
     no tier is read from it. */
  const volume = book.loadError ? null : sellerTierVolume(book, moneyBook, now)
  const split = plan && volume ? moneySplit(plan, 1000, volume.amount) : null
  const usd = (x: number) => `$${fmtMoney(x)}`

  const partner = rec.partner
  const selling = rec.approvals.filter(a => a.approved_at).map(a => catName(a.category_id).replace(' Marketplace', ''))
  const needing = failed.concat(open).slice(0, 6)
  const periodWords = period === 'all' ? 'all time' : `last ${days} days`

  return (
    <div className="dash">
      <PageHeader title="Seller dashboard"
        description={partner
          ? `${partner.name} · ${partner.id} · ${partner.tier} partner since ${partner.joined}${selling.length ? ` · selling in ${selling.join(' and ')}` : ''}`
          : 'Your seller record'}
        actions={
          <div className="dash__period" role="group" aria-label="Sales period">
            {PERIODS.map(p => (
              <button key={p.id} type="button" className="c-chip" aria-pressed={period === p.id} onClick={() => setPeriod(p.id)}>
                {p.label}
              </button>
            ))}
          </div>
        } />

      {(rec.loadError || book.loadError) && (
        <Callout tone="warning" title="Some of your record did not load">{[rec.loadError, book.loadError].filter(Boolean).join(' ')}</Callout>
      )}

      <KpiRow label="Seller summary">
        <KpiCard variant="money" label="Sales" unit={salesFailed ? undefined : sales.unit} value={salesFailed ? NA : sales.value}
          breakdown={salesFailed ? undefined : sales.breakdown} delta={salesFailed ? undefined : delta}
          status={salesFailed ? 'Your orders could not be read in full' : `${n(ordersInPeriod, 'order', 'orders')} · ${periodWords}`}
          context="Your own lines, before commission" />
        <KpiCard variant="money" label="Payouts due" unit={payoutsFailed ? undefined : payouts.unit}
          value={payoutsFailed ? NA : payouts.value} breakdown={payoutsFailed ? undefined : payouts.breakdown}
          status={payoutsFailed ? 'Your statements could not be read' : unpaid.length === 0 ? 'Every statement is paid' : `${n(unpaid.length, 'statement', 'statements')} not yet paid`}
          link={{ label: 'Settlement statements', onClick: () => go('pt-settlement') }} />
        <KpiCard variant="ops" label="Orders to fulfil" value={ordersFailed ? NA : fmtInt(open.length)}
          tone={!ordersFailed && open.length > 0 ? 'warning' : undefined}
          status={ordersFailed ? 'Your orders could not be read' : failed.length ? `${n(failed.length, 'failed order needs', 'failed orders need')} action` : 'Nothing failed'}
          link={{ label: 'Orders', srOnly: 'to fulfil', onClick: () => go('pt-orders') }} />
        <KpiCard variant={suspended.length + rejected.length > 0 ? 'risk' : 'ops'} label="Listings needing action" value={fmtInt(needAction)}
          status={`${fmtInt(live.length)} of ${fmtInt(listings.length)} live · ${fmtInt(inReview.length)} in review`}
          link={{ label: 'My listings', onClick: () => go('pt-listings') }} />
      </KpiRow>

      <div className="dash__split">
        <SectionCard level={2} title="Needs attention" subtitle="What is waiting on you, most urgent first">
          <AttentionList items={attention} />
        </SectionCard>
        <SectionCard level={2} title="Quick actions" subtitle="The screens you use most">
          <QuickLinks links={QUICK.map(q => ({
            id: q.to, label: q.label, onClick: () => go(q.to),
            meta: q.to === 'pt-orders' && open.length ? `${fmtInt(open.length)} to fulfil`
              : q.to === 'pt-listings' ? `${fmtInt(live.length)} live` : undefined,
          }))} />
        </SectionCard>
      </div>

      <div className="dash__halves">
        <SectionCard level={2} title="Sales by listing"
          subtitle={`Your lines, ${periodWords}, largest first · in ${chartCurrency}${current.length > 1 ? '; other currencies are in the Sales card' : ''}`}>
          <div className="dash__body">
            {listingSales.size > 0
              ? <BarChart label={`Sales by listing, in ${chartCurrency}, ranked`} share max={8}
                  format={x => fmtIn(x, chartCurrency)}
                  data={[...listingSales.values()]} />
              : <p className="c-sub">No sales in this period.</p>}
          </div>
        </SectionCard>

        <SectionCard level={2} title="Net payouts by period"
          subtitle={payoutCurrency ? `What each statement pays, oldest first, last ${payoutSeries.length} · in ${payoutCurrency}${new Set(rec.statements.map(st => st.currency)).size > 1 ? '; statements in other currencies are not drawn' : ''}` : 'No statements yet'}>
          <div className="dash__body">
            {payoutCurrency && payoutSeries.length > 0
              ? <ColumnChart label={`Payout by statement period, in ${payoutCurrency}`} yLabel={`Payout (${payoutCurrency})`} xLabel="Period"
                  format={x => fmtIn(x, payoutCurrency)} tickFormat={compactNumber}
                  data={payoutSeries.map(({ s }) => ({ label: s.period, value: payableOf(s), muted: s.status !== 'paid', note: s.status === 'paid' ? 'paid' : 'not yet paid' }))} />
              : <p className="c-sub">Statements appear here after your first settlement run.</p>}
            {somePending && <p className="dash__note">Faded columns are not yet paid.</p>}
          </div>
        </SectionCard>
      </div>

      <div className="dash__halves">
        <SectionCard level={2} title="Orders needing you"
          subtitle={`${fmtInt(open.length + failed.length)} require action`}
          action={<Btn size="sm" variant="secondary" onClick={() => go('pt-orders')}>Manage all</Btn>}>
          {/* Each row says what the next step actually is, and goes to it. */}
          {needing.length > 0
            ? <Table headers={['Order', 'Buyer', 'Value', 'Next step', 'Actions']}>
                {needing.map(o => {
                  const first = ownLines(o.id)[0]
                  return (
                    <tr key={o.id}>
                      <Td>
                        <div className="c-mono">{o.order_ref}</div>
                        {first && <div className="c-sub">{first.product_name}</div>}
                      </Td>
                      <Td clamp>{o.buyer_name}</Td>
                      <Td kind="num">{fmtIn(valueOf(o.id), o.currency)}</Td>
                      <Td>{o.failed ? <span className="dash__danger-text">{nextStep(o)}</span> : nextStep(o) ?? '—'}</Td>
                      <Td>
                        <div className="c-row-actions">
                          <Btn size="sm" variant={o.failed ? 'primary' : 'secondary'} onClick={() => go('pt-orders')}>
                            {o.failed ? 'Resolve' : 'Open'}<span className="sr-only"> {o.order_ref}</span>
                          </Btn>
                        </div>
                      </Td>
                    </tr>
                  )
                })}
              </Table>
            : <p className="c-sub dash__body">Nothing waiting on you.</p>}
        </SectionCard>

        <SectionCard level={2} title="Where your money goes"
          subtitle={plan ? `Illustrated on a $1,000 sale · Plan: ${plan.name}` : 'No commission plan on file'}>
          <div className="dash__body">
            {plan && !split ? (
              <>
                <p className="dash__danger-text">Couldn't work out your trailing volume, so the commission tier is not shown.</p>
                <dl className="dash__rows dash__note">
                  <Row label="Your plan" value={plan.name} />
                  <Row label="Payment fees" value={plan.fees} />
                  <Row label="Payout cycle" value={plan.cycle} />
                  <Row label="Holdback" value={plan.hold} />
                </dl>
              </>
            ) : plan && split && volume ? (
              <>
                <BarChart label="A $1,000 sale, split between you, commission and payment fees" share sort={false}
                  format={usd}
                  data={[
                    { label: 'You keep', value: split.keep, colour: 'var(--chart-1)' },
                    { label: 'Commission', value: split.commission, colour: 'var(--chart-3)' },
                    { label: 'Payment fees', value: split.fees, colour: 'var(--chart-6)' },
                  ]} />
                <dl className="dash__rows dash__note">
                  <Row label="Your plan" value={plan.name} />
                  <Row label="Commission" value={`${split.commissionRate}% — ${usd(split.commission)}`} />
                  <Row label="Payment fees" value={`${usd(split.fees)} — ${plan.fees}`} />
                  <Row label="Payout cycle" value={plan.cycle} />
                  <Row label="Holdback" value={plan.hold} />
                </dl>
                <p className="dash__note">
                  The rate is read against your trailing twelve-month gross on paid orders: {fmtIn(volume.amount, volume.currency)}
                  {volume.missing.length > 0 && ` (excludes sales in ${volume.missing.join(', ')}, which have no rate loaded)`}.
                </p>
              </>
            ) : (
              <p className="c-sub">
                No commission plan on file. A plan is counter-signed at the agreements gate, and nothing settles without one.
              </p>
            )}
            <div className="dash__note">
              <Btn variant="secondary" size="sm" onClick={() => go('pt-plan')}>Full settlement plan</Btn>
            </div>
          </div>
        </SectionCard>
      </div>

      {partner && (
        <SectionCard level={2} title="Seller rating" subtitle="Your rating as buyers see it">
          <div className="dash__body dash__rating">
            <span className="dash__rating-value">{Number(partner.rating).toFixed(1)}</span>
            <span className="c-sub">out of 5</span>
            <Btn variant="secondary" size="sm" onClick={() => go('pt-reviews')}>Read your reviews</Btn>
          </div>
        </SectionCard>
      )}
    </div>
  )
}

function Row({ label, value }: { label: string; value: string }) {
  return (
    <div className="dash__row">
      <dt>{label}</dt>
      <dd>{value}</dd>
    </div>
  )
}
