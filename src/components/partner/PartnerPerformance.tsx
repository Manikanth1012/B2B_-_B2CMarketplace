import { useEffect, useState } from 'react'
import { Pager, usePaging } from '../Pager'
import { SectionCard, Table, Td, fmtInt, PageHeader, StatusPill } from '../operator/shared'
import { KpiCard, KpiRow, groupsToKpi } from '../ui/KpiCard'
import { BarChart } from '../ui/charts'
import { Spinner } from '../ui/Spinner'
import { Callout } from '../OnboardingJourney'
import { loadSellerRecord, type SellerRecord } from '../../lib/partnerRepo'
import { loadSellerOrders, type OrderBook } from '../../lib/fulfilmentRepo'
import { ownSales } from '../../lib/fulfilment'
import { stateOf } from '../../lib/listingLifecycle'
import { byCurrency, money, rankingIn } from '../../lib/money'
import { useMarket } from '../../lib/MarketContext'
import { VERTICAL_NAMES } from './data'

/* The seller's own performance, from the same reads the dashboard makes: their
   listings and their own lines on paid orders, under their own RLS. It used to
   draw one seller's figures from data.ts and showed them to every seller. */
export function PartnerPerformance({ partnerId }: { partnerId: string }) {
  const [rec, setRec] = useState<SellerRecord | null>(null)
  const [book, setBook] = useState<OrderBook | null>(null)
  const { fmtIn, book: moneyBook } = useMarket()

  useEffect(() => {
    let live = true
    const why = (e: unknown, what: string) => `${what} did not load (${e instanceof Error ? e.message : 'unknown error'}).`
    loadSellerRecord(partnerId)
      .then(r => { if (live) setRec(r) })
      .catch(e => {
        if (live) setRec({
          partner: null, plan: null, approvals: [], listings: [], evidence: [], rules: [], statements: [],
          categories: [], documents: [], matrix: [], loadError: why(e, 'Your listings'),
        })
      })
    loadSellerOrders(partnerId)
      .then(b => { if (live) setBook(b) })
      .catch(e => { if (live) setBook({ orders: [], lines: [], mine: new Set(), parts: [], loadError: why(e, 'Your orders') }) })
    return () => { live = false }
  }, [partnerId])

  /* Above the loading guard: a hook after an early return runs on some renders only. */
  const listings = rec?.listings ?? []
  const page = usePaging(listings)

  if (!rec || !book) return <div className="dash__loading"><Spinner size={24} label="Loading your performance" /></div>

  const today = new Date().toISOString().slice(0, 10)
  const home = moneyBook.currencies.find(c => c.is_reporting)?.code ?? 'USD'
  const rank = rankingIn(home, moneyBook.rates, today)

  const sold = ownSales(book)
  const orders = new Set(sold.map(x => x.order.id))
  const sales = groupsToKpi(byCurrency(sold.map(x => money(x.line.price * x.line.quantity, x.order.currency))), fmtIn, '—', rank)
  const live = listings.filter(l => stateOf(l) === 'live')
  const catName = (id: string) => rec.categories.find(c => c.id === id)?.name ?? VERTICAL_NAMES[id] ?? id
  const partner = rec.partner
  const errors = [rec.loadError, book.loadError].filter(Boolean)

  const header = (
    <PageHeader title="Performance"
      description={`How ${partner ? `${partner.name}'s` : 'your'} listings sell, from your own paid orders. Your data only — no other seller is visible to you.`} />
  )
  const problems = errors.length > 0 && (
    <Callout tone="warning" title="Some of your record did not load">{errors.join(' ')}</Callout>
  )

  if (listings.length === 0 && sold.length === 0) {
    return (
      <div className="dash">
        {header}
        {problems}
        <SectionCard level={2} title="Nothing to show yet">
          <p className="c-sub dash__body">
            You have no listings and no paid orders yet. Performance fills in from your own sales once your first listing is live and sells.
          </p>
        </SectionCard>
      </div>
    )
  }

  /* One chart, one currency: the headline currency of the Sales card. */
  const chartCurrency = sales.unit ?? home
  const byListing = new Map<string, { label: string; value: number }>()
  for (const { line, order } of sold) {
    if (order.currency !== chartCurrency) continue
    const had = byListing.get(line.product_id)
    byListing.set(line.product_id, { label: line.product_name, value: (had?.value ?? 0) + line.price * line.quantity })
  }
  const byMarket = new Map<string, number>()
  for (const o of book.orders) {
    if (orders.has(o.id)) byMarket.set(o.vertical, (byMarket.get(o.vertical) ?? 0) + 1)
  }

  const salesOf = (productId: string) => {
    const mine = sold.filter(x => x.line.product_id === productId)
    const groups = byCurrency(mine.map(x => money(x.line.price * x.line.quantity, x.order.currency)))
    return {
      orders: new Set(mine.map(x => x.order.id)).size,
      value: groups.length ? groups.map(g => fmtIn(g.total.amount, g.currency)).join(' · ') : '—',
    }
  }

  return (
    <div className="dash">
      {header}
      {problems}

      <KpiRow label="Performance summary">
        <KpiCard variant="ops" label="Live listings" value={fmtInt(live.length)} status={`${fmtInt(listings.length)} listings in all`} />
        <KpiCard variant="ops" label="Paid orders" value={fmtInt(orders.size)} status="Orders with at least one of your lines" />
        <KpiCard variant="money" label="Sales" unit={sales.unit} value={sales.value} breakdown={sales.breakdown}
          context="Your own lines, before commission" />
        <KpiCard variant="ops" label="Seller rating" value={partner ? Number(partner.rating).toFixed(1) : '—'} status="Out of 5, as buyers see it" />
      </KpiRow>

      <div className="dash__halves">
        <SectionCard level={2} title="Sales by listing" subtitle={`Your lines on paid orders, largest first · in ${chartCurrency}`}>
          <div className="dash__body">
            {byListing.size > 0
              ? <BarChart label={`Sales by listing, in ${chartCurrency}, ranked`} share max={8}
                  format={x => fmtIn(x, chartCurrency)} data={[...byListing.values()]} />
              : <p className="c-sub">No sales yet.</p>}
          </div>
        </SectionCard>

        <SectionCard level={2} title="Orders by marketplace" subtitle={`${fmtInt(orders.size)} paid orders`}>
          <div className="dash__body">
            {byMarket.size > 0
              ? <BarChart label="Paid orders by marketplace" format={x => fmtInt(x)}
                  data={[...byMarket.entries()].map(([v, n]) => ({ label: catName(v), value: n }))} />
              : <p className="c-sub">No paid orders yet.</p>}
          </div>
        </SectionCard>
      </div>

      <SectionCard level={2} title="Listing detail" subtitle="Orders and sales per listing">
        <>
          <Table headers={['Listing', 'State', 'Orders', 'Sales']}>
            {page.rows.map(l => {
              const s = salesOf(l.id)
              return (
                <tr key={l.id}>
                  <Td>
                    <strong>{l.name}</strong>
                    <div className="c-sub">{catName(l.category_id)}</div>
                  </Td>
                  <Td kind="status"><StatusPill status={stateOf(l)} /></Td>
                  <Td kind="num">{fmtInt(s.orders)}</Td>
                  <Td kind="num">{s.value}</Td>
                </tr>
              )
            })}
          </Table>
          <div className="dash__foot"><Pager page={page} noun="listings" /></div>
        </>
      </SectionCard>
    </div>
  )
}
