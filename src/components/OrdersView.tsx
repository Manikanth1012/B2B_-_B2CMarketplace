import { useState, useEffect, useCallback } from 'react'
import { Package, Clock, Check, Truck, X, MapPin, CircleAlert as AlertCircle, LifeBuoy } from 'lucide-react'
import { supabase } from '../lib/supabase'
import { piiSource } from '../lib/piiRepo'
import { Dialog, StatusBadge } from './ui'
import { Spinner } from './ui/Spinner'
import { AccountPage } from './account/AccountPage'
import { statusTone } from '../lib/consoleTone'
import type { Order, OrderItem } from '../types'
import { canRaiseTicket } from '../lib/orderTickets'
import { RaiseTicketModal } from './RaiseTicketModal'
import { Pager, usePaging } from './Pager'
import { useMarket } from '../lib/MarketContext'
import { OrderParts } from './OrderParts'
import { partsOf, summaryOf } from '../lib/orderParts'
import type { Part } from '../lib/orderParts'
import { paymentLabel } from '../lib/payments'
import { loadPaymentCatalogue } from '../lib/gatewayRepo'
import { planLine } from '../lib/gateway'
import type { PaymentMethod, PaymentAttempt } from '../lib/gateway'
import { loadPushesFor } from '../lib/comRepo'
import { STATE_LABEL, STATE_MEANING } from '../lib/com'
import type { Push } from '../lib/com'
import { groupBySelection } from '../lib/bundles'
import { useBundleNames } from './bundles/useBundleNames'
import { loadProductShelves } from '../lib/storefrontRepo'
import { categoryIcon } from './ui'
import { orderLineImage } from '../lib/orderLineImage'
import { ProtectionPanel } from './ProtectionPanel'
import { byOrder, loadProtections } from '../lib/protectionRepo'
import type { Protection } from '../lib/protection'

/* An order is read in the money it was placed in, not in whatever market the
   shopper has the storefront set to now. Switching to Kenya does not restate
   what somebody paid in rupees last March, so `order.currency` is the argument
   here and the market context supplies only the formatter. */

const STAGE_ICONS = [Clock, Clock, Truck, Truck, Check]

export function OrdersView() {
  const { fmtIn } = useMarket()
  const [orders, setOrders] = useState<Order[]>([])
  const [orderItems, setOrderItems] = useState<Record<string, OrderItem[]>>({})
  /* What each order is actually doing, part by part. The single `stages` rail
     the card used to draw was one of the two journeys a mixed basket is on. */
  const [parts, setParts] = useState<Part[]>([])
  /* Buyer protection per order (spec 33); empty before its migration. */
  const [protections, setProtections] = useState<Record<string, Protection[]>>({})
  const [loading, setLoading] = useState(true)
  const [detailOrder, setDetailOrder] = useState<Order | null>(null)
  const [ticketOrder, setTicketOrder] = useState<Order | null>(null)
  const [raised, setRaised] = useState<string | null>(null)
  /* The words for "how it was paid". The order stores a gateway id and this
     table holds what to call it — the card printed the id for want of the
     join. */
  const [methods, setMethods] = useState<PaymentMethod[]>([])
  /* The payments behind these orders, keyed by the reference the order carries.
     Only financing needs them — "paid by EMI" without the tenure is a line
     nobody can check against their bank statement, which is why the plan is
     required on the payment in the first place. */
  const [plans, setPlans] = useState<Record<string, PaymentAttempt>>({})
  /* Configured bundles show as one group; an order with none reads as before. */
  const bundleName = useBundleNames(Object.values(orderItems).flat())
  /* Which shelf each bought product is on, for the picture beside its line. */
  const [shelves, setShelves] = useState<Record<string, string>>({})
  useEffect(() => {
    const ids = Object.values(orderItems).flat().map(i => i.product_id).filter(Boolean)
    if (ids.length === 0) return
    let live = true
    loadProductShelves(ids).then(m => { if (live) setShelves(m) })
    return () => { live = false }
  }, [orderItems])
  /* Order cards are tall. Five of them is a screenful; twenty is a scroll with
     no sense of how far down it goes. */
  const ordersPage = usePaging(orders, { initialSize: 5 })

  const loadOrders = useCallback(async () => {
    void loadPaymentCatalogue().then(c => setMethods(c.methods))
    const { data } = await supabase.from(await piiSource('orders')).select('*').order('created_at', { ascending: false })
    if (data) {
      const ords = data as Order[]
      setOrders(ords)

      /* RLS scopes this to the shopper's own payments, so the filter is for
         size rather than for safety — the same arrangement everywhere else
         here. Keyed by reference because that is what the order carries. */
      const refs = ords.map(o => o.payment_ref).filter((r): r is string => !!r)
      if (refs.length > 0) {
        const { data: paid } = await supabase.from('payment_attempts')
          .select('*').in('reference', refs).eq('state', 'succeeded')
        setPlans(Object.fromEntries(
          ((paid ?? []) as PaymentAttempt[]).map(a => [a.reference, a])))
      }

      const itemsMap: Record<string, OrderItem[]> = {}
      await Promise.all(ords.map(async (order) => {
        const { data: items } = await supabase.from('order_items').select('*').eq('order_id', order.id)
        if (items) itemsMap[order.id] = items as OrderItem[]
      }))
      setOrderItems(itemsMap)

      /* One read for every order rather than one per order: parts are small and
         RLS already narrows them to this buyer's own. */
      const { data: pt } = await supabase.from('order_part')
        .select('*').in('order_id', ords.map(o => o.id)).order('sort_order')
      setParts(((pt ?? []) as Record<string, unknown>[]).map(r => ({
        ...r, order_id: String(r.order_id), sort_order: Number(r.sort_order ?? 0),
      })) as unknown as Part[])

      const prot = await loadProtections(ords.map(o => o.id))
      setProtections(prot.ok ? byOrder(prot.value) : {})
    }
    setLoading(false)
  }, [])

  useEffect(() => { loadOrders() }, [loadOrders])

  if (loading) {
    return (
      <AccountPage title="My Orders">
        <div className="av-loading-block"><Spinner size={24} /></div>
      </AccountPage>
    )
  }

  if (orders.length === 0) {
    return (
      <AccountPage title="My Orders">
        <div className="acct-empty">
          <Package size={48} aria-hidden="true" className="acct-empty__icon" />
          <h2 className="acct-empty__title">No orders yet</h2>
          <p className="acct-empty__text">When you place an order, it will appear here.</p>
        </div>
      </AccountPage>
    )
  }

  const failedOrders = orders.filter((o) => o.failed)

  return (
    <AccountPage
      title="My Orders"
      subtitle={`${orders.length} orders · track delivery, activation and provisioning in one place`}
    >
      {failedOrders.length > 0 && (
        <div className="acct-notice acct-notice--warning">
          <AlertCircle size={20} aria-hidden="true" className="acct-notice__icon" />
          <div>
            <strong>One order needs your attention.</strong> A delivery attempt failed and the parcel is waiting at the depot.
          </div>
        </div>
      )}

      <div className="ord-list">
        {ordersPage.rows.map((order) => {
          const items = orderItems[order.id] || []
          const ownParts = partsOf(parts, order.id)
          const stages = order.stages || ['Ordered', 'Confirmed', 'Dispatched', 'In transit', 'Delivered']
          const currentStage = order.stage || 0
          const isDigital = order.carrier === 'Digital'
          return (
            <article key={order.id} className="ord-card">
              <div className="ord-card__head">
                <div className="ord-card__id">
                  <h2 className="ord-card__ref">{order.order_ref}</h2>
                  <div className="ord-card__meta">
                    {order.placed_date || new Date(order.created_at).toLocaleDateString('en-US', { day: 'numeric', month: 'short', year: 'numeric' })}
                    {order.seller ? ` · ${order.seller}` : ''}
                    {order.vertical && <span className="ord-card__vertical"> · {order.vertical}</span>}
                  </div>
                </div>
                <OrderStatus order={order} />
                <div className="ord-card__money">
                  {/* At the order's own date. An order placed a year ago
                      converted at today's rate shows a price nobody paid. */}
                  <div className="ord-card__total">
                    {fmtIn(order.total, order.currency, { asOf: order.created_at?.slice(0, 10) })}
                  </div>
                  <div className="ord-card__meta">{paymentLabel(order.payment_method, methods)}</div>
                  {/* The plan, where there is one. An order financed over a
                      year that reads only "paid by EMI" is a total the
                      customer cannot match to anything on their statement. */}
                  {order.payment_ref && plans[order.payment_ref] && (() => {
                    const line = planLine(plans[order.payment_ref],
                      n => fmtIn(n, order.currency, { asOf: order.created_at?.slice(0, 10) }))
                    return line ? <div className="ord-card__plan">{line}</div> : null
                  })()}
                </div>
              </div>

              {/* Items. The order item rows carry no image, so the thumbnail is
                  a neutral tile rather than a picture invented for it. */}
              <ul className="ord-items">
                {groupBySelection(items).flatMap((g) => [
                  ...(g.selectionId ? [
                    <li key={`b-${g.selectionId}`} className="ord-item ord-item--bundle-head">
                      <span className="ord-item__thumb" aria-hidden="true"><Package size={18} /></span>
                      <span className="ord-item__name">Bundle: {bundleName(g.selectionId)}</span>
                      <span className="ord-item__price">
                        {fmtIn(g.lines.reduce((n, l) => n + l.price * l.quantity, 0), order.currency)}
                      </span>
                    </li>,
                  ] : []),
                  ...g.lines.map((item) => (
                  <li key={item.id} className={`ord-item${g.selectionId ? ' ord-item--in-bundle' : ''}`}>
                    <LineThumb productId={item.product_id} shelf={shelves[item.product_id]} />
                    <span className="ord-item__name">{item.product_name} × {item.quantity}</span>
                    <span className="ord-item__price">{fmtIn(item.price * item.quantity, order.currency)}</span>
                  </li>
                  )),
                ])}
              </ul>

              {/* One rail per part, not one for the order.
                  `orders.stages` held a single journey, so a basket of a
                  handset and an eSIM drew whichever of the two it happened to
                  carry over both halves — the eSIM appeared to be waiting for
                  a van. A single-part order still draws exactly one rail. */}
              <div className="ord-rail">
                {ownParts.length > 0 ? (
                  <>
                    {ownParts.length > 1 && (
                      <div className="ord-rail__summary">{summaryOf(ownParts)}</div>
                    )}
                    <OrderParts parts={ownParts} />
                  </>
                ) : (
                  /* No parts on file is a record older than this change, not
                     an order with nothing happening — so it keeps the rail it
                     was drawn with rather than rendering as empty. */
                  <div className="ord-stages">
                    {stages.map((stage, i) => {
                      const Icon = isDigital && i <= 1 ? (i === 0 ? Clock : Check) : (STAGE_ICONS[i] || Check)
                      const done = i <= currentStage
                      const isLast = i === stages.length - 1
                      return (
                        <div key={stage} className={`ord-stage${isLast ? ' ord-stage--last' : ''}`}>
                          <div className="ord-stage__node">
                            <div className={`ord-stage__dot${done ? ' ord-stage__dot--done' : ''}`}>
                              <Icon size={14} aria-hidden="true" />
                            </div>
                            <span className={`ord-stage__label${done ? ' ord-stage__label--done' : ''}`}>
                              {stage}
                            </span>
                          </div>
                          {!isLast && <div className={`ord-stage__bar${i < currentStage ? ' ord-stage__bar--done' : ''}`} />}
                        </div>
                      )
                    })}
                  </div>
                )}
              </div>

              <ProtectionPanel protections={protections[order.id] ?? []} onChanged={() => void loadOrders()} />

              {/* Footer */}
              <div className="ord-card__foot">
                <div className="ord-card__carriage">
                  {/* Carriage is on the part that ships and is printed
                      there. Repeating it under the whole order was the
                      header claiming one parcel for a basket that might have
                      two, or none. */}
                  {ownParts.length > 0 ? (
                    <>
                      <Clock size={14} aria-hidden="true" /> {summaryOf(ownParts)}
                    </>
                  ) : order.tracking_ref ? (
                    <>
                      <Truck size={14} aria-hidden="true" /> {order.carrier} · {order.tracking_ref}
                    </>
                  ) : isDigital ? (
                    <>
                      <Clock size={14} aria-hidden="true" /> Instant delivery
                    </>
                  ) : (
                    <>
                      <Clock size={14} aria-hidden="true" /> {order.status === 'held' ? 'Being checked' : order.status}
                    </>
                  )}
                </div>
                <div className="ord-card__actions">
                  {/* Only while there is still something to chase. A refunded order
                      is concluded, and a refund dispute is its own flow. */}
                  {canRaiseTicket(order) && (
                    <button type="button" className="acct-btn" onClick={() => setTicketOrder(order)}>
                      <LifeBuoy size={16} aria-hidden="true" /> Get help
                    </button>
                  )}
                  <button type="button" className="acct-btn acct-btn--primary"
                    aria-label={`View details for order ${order.order_ref}`}
                    onClick={() => setDetailOrder(order)}>
                    View details
                  </button>
                </div>
              </div>
            </article>
          )
        })}
      </div>
      <Pager page={ordersPage} noun="orders" />

      {ticketOrder && (
        <RaiseTicketModal
          order={ticketOrder}
          raisedBy={ticketOrder.buyer_name || 'You'}
          onClose={() => setTicketOrder(null)}
          onRaised={(id) => { setTicketOrder(null); setRaised(id) }}
        />
      )}

      {/* Confirmed in place rather than by silently closing — a support request that
          leaves no trace is indistinguishable from one that failed. */}
      {raised && (
        <div role="status" className="ord-toast">
          Ticket {raised} raised — we will be in touch.
          <button onClick={() => setRaised(null)} aria-label="Dismiss" className="acct-icon-btn">
            <X size={16} aria-hidden="true" />
          </button>
        </div>
      )}

      {/* Detail modal */}
      {detailOrder && (
        <OrderDetailModal
          bundleName={bundleName}
          order={detailOrder}
          items={orderItems[detailOrder.id] || []}
          methods={methods}
          onClose={() => setDetailOrder(null)}
        />
      )}
    </AccountPage>
  )
}

/* The order's status as a badge. A failed order reads as failed whatever its
   status word says. `statusTone` now maps 'refunded' to success (the money came
   back, which suits a refund screen), but an order that ended in a refund did
   not go as planned, so it stays amber here, as it was before. */
function OrderStatus({ order }: { order: Order }) {
  const tone = order.failed ? 'danger' : order.status === 'refunded' ? 'warning' : statusTone(order.status)
  return <StatusBadge tone={tone}>{order.status === 'held' ? 'Being checked' : order.status}</StatusBadge>
}

/* What the network has actually been asked, and what it said back.
 *
 * The rail above says where the marketplace thinks the order is. This says
 * where it really is, and the two can disagree in exactly one direction: the
 * marketplace cannot show the last rung until the order manager has finished,
 * but it can and does sit at "Confirmed" for an order that was refused hours
 * ago. Somebody chasing a SIM that has not arrived is owed the reason rather
 * than a progress bar that has stopped. */
function NetworkFulfilment({ orderRef }: { orderRef: string }) {
  const [pushes, setPushes] = useState<Push[]>([])
  useEffect(() => {
    let live = true
    void loadPushesFor(orderRef).then(r => { if (live) setPushes(r) })
    return () => { live = false }
  }, [orderRef])

  if (pushes.length === 0) return null
  return (
    <div className="ord-pushes">
      {pushes.map(p => {
        const bad = p.state === 'rejected' || p.state === 'failed'
        return (
          <div key={p.id} className={`ord-push${bad ? ' ord-push--bad' : ''}`}>
            <strong>{p.product_name ?? p.product_id} — {STATE_LABEL[p.state].toLowerCase()}.</strong>{' '}
            {bad
              ? 'Nothing has been provisioned. Support has been given the reason and can move it on.'
              : STATE_MEANING[p.state]}
          </div>
        )
      })}
    </div>
  )
}

function OrderDetailModal({ order, items, methods, onClose, bundleName }: {
  order: Order; items: OrderItem[]; methods: readonly PaymentMethod[]; onClose: () => void
  bundleName: (selectionId: string) => string
}) {
  const { fmtIn } = useMarket()
  const mny = (n: number) => fmtIn(n, order.currency, { asOf: order.created_at?.slice(0, 10) })
  const stages = order.stages || ['Ordered', 'Confirmed', 'Dispatched', 'In transit', 'Delivered']
  const currentStage = order.stage || 0
  const addr = order.shipping_address || {}
  const hasAddress = order.carrier !== 'Digital' && !!addr.line1

  return (
    <Dialog open onClose={onClose} wide title={`Order ${order.order_ref}`}>
      {/* Status + meta */}
      <div className="ord-detail__status">
        <OrderStatus order={order} />
        <span className="ord-card__meta">
          Placed {order.placed_date || new Date(order.created_at).toLocaleDateString()}
        </span>
      </div>

      <div className="ord-detail">
        <div className="ord-detail__main">
          {/* Pipeline */}
          <section className="ord-detail__section">
            <h3 className="ord-detail__h">Tracking</h3>
            {stages.map((stage, i) => {
              const done = i <= currentStage
              return (
                <div key={stage} className="ord-track">
                  <div className={`ord-stage__dot ord-stage__dot--sm${done ? ' ord-stage__dot--done' : ''}`}>
                    {done ? <Check size={12} aria-hidden="true" /> : <Clock size={12} aria-hidden="true" />}
                  </div>
                  <span className={`ord-track__label${done ? ' ord-stage__label--done' : ''}`}>
                    {stage}
                  </span>
                </div>
              )
            })}
            {order.tracking_ref && (
              <div className="ord-card__meta ord-track__meta">
                Carrier: {order.carrier} · Tracking: {order.tracking_ref}
              </div>
            )}
            <NetworkFulfilment orderRef={order.order_ref} />
          </section>

          {/* Items */}
          <section className="ord-detail__section">
            <h3 className="ord-detail__h">Items</h3>
            {groupBySelection(items).flatMap((g) => [
              ...(g.selectionId ? [
                <div key={`b-${g.selectionId}`} className="ord-detail__line ord-detail__line--bundle">
                  <div>
                    <div className="ord-strong">Bundle: {bundleName(g.selectionId)}</div>
                    <div className="ord-card__meta">Bought as one, at the bundle price; each part is sent and settled by its seller</div>
                  </div>
                  <div className="ord-strong">{mny(g.lines.reduce((n, l) => n + l.price * l.quantity, 0))}</div>
                </div>,
              ] : []),
              ...g.lines.map((item) => (
              <div key={item.id} className={`ord-detail__line${g.selectionId ? ' ord-detail__line--in-bundle' : ''}`}>
                <div>
                  <div className="ord-medium">{item.product_name}</div>
                  <div className="ord-card__meta">Qty {item.quantity} · {mny(item.price)} each</div>
                </div>
                <div className="ord-strong">{mny(item.price * item.quantity)}</div>
              </div>
              )),
            ])}
          </section>
        </div>

        <div className="ord-detail__side">
          {/* Shipping */}
          {hasAddress && (
            <section className="ord-detail__section">
              <h3 className="ord-detail__h">Delivery address</h3>
              <div className="ord-address">
                <MapPin size={16} aria-hidden="true" className="ord-address__icon" />
                <div>
                  <div>{addr.line1}</div>
                  <div>{addr.city} {addr.pin}</div>
                </div>
              </div>
            </section>
          )}

          {/* Totals */}
          <section className="ord-detail__section">
            <h3 className="ord-detail__h">Payment</h3>
            <div className="ord-detail__row"><span>Before tax</span><span>{mny(order.subtotal)}</span></div>
            <div className="ord-detail__row"><span>Tax at {order.tax_rate}%</span><span>{mny(order.tax)}</span></div>
            <div className="ord-detail__row ord-detail__row--total"><span>Total</span><span>{mny(order.total)}</span></div>
            <div className="ord-card__meta ord-detail__paid">
              Paid by {paymentLabel(order.payment_method, methods)}
            </div>
          </section>
        </div>
      </div>
    </Dialog>
  )
}

/* The picture beside an order line: the product's own, else its shelf's artwork,
   else the plain icon. Decorative, since the name sits right next to it. */
function LineThumb({ productId, shelf }: { productId: string; shelf?: string }) {
  const img = orderLineImage(productId, shelf)
  if (img.kind === 'shelf') {
    const Icon = categoryIcon(img.categoryId)
    return <span className="ord-item__thumb" aria-hidden="true"><Icon size={18} /></span>
  }
  if (img.kind === 'none') {
    return <span className="ord-item__thumb" aria-hidden="true"><Package size={18} /></span>
  }
  const src = img.kind === 'product' ? img.src : img.visual.src
  const position = img.kind === 'category' ? img.visual.position : undefined
  return (
    <span className="ord-item__thumb" aria-hidden="true" style={{ overflow: 'hidden' }}>
      <img src={src} alt="" loading="lazy" style={{ width: '100%', height: '100%', objectFit: 'cover', objectPosition: position }} />
    </span>
  )
}
