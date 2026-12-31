import { useState, useEffect, useId } from 'react'
import {
  Check, CreditCard, Wallet, Building2, Smartphone, MapPin, Landmark, Receipt,
  CalendarClock,
} from 'lucide-react'
import { nextRenewalFrom } from '../lib/subscriptions'
import { supabase } from '../lib/supabase'
import { piiSource } from '../lib/piiRepo'
import type { CartItem } from '../types'
import { orderedAddresses, defaultAddress, formatAddress, type Address } from '../lib/addresses'
import { basketMoney, bySeller } from '../lib/basket'
import { useMarket } from '../lib/MarketContext'
import {
  offersIn, canHandOff, describe as describeAttempt,
  financingProblem, longestTenure, instalmentOf, isFinanced,
} from '../lib/gateway'
import type { PaymentMethod, PaymentAttempt, MethodKind } from '../lib/gateway'
import { loadPaymentCatalogue, startPayment, newReference } from '../lib/gatewayRepo'
import type { PaymentCatalogue } from '../lib/gatewayRepo'
import { PaymentGateway } from './PaymentGateway'
import { groupBySelection } from '../lib/bundles'
import {
  basketBundleBlocks, bundleColumns, bundleSubscriptionColumns, bundleRenewalNote, BUNDLE_FALLBACK_NAME,
  type BundleBlock,
} from '../lib/bundleLines'
import { removeCartBundle } from '../lib/bundleBasketRepo'
import { BundleGroup } from './bundles/BundleGroup'
import { basketSink } from './bundles/sinks'
import { bundlesChanged } from './bundles/events'
import { StockFlag } from './StockFlag'
import { heldRefs } from '../lib/riskRepo'
import { HELD_FOR_BUYER } from '../lib/risk'
import { lineFlag, blockedSentence, stockBlock } from '../lib/baskets'
import { devicePlanProblem as devicePlanFor, termsFor } from '../lib/financing'
import type { RateCardRow, Prescreen } from '../lib/financing'
import { loadRateCard, prescreen as runPrescreen } from '../lib/financingRepo'
import { DevicePlanChoice } from './consumer/DevicePlanChoice'
import { FinancingGateway } from './consumer/FinancingGateway'
import { discardUnpaidSubscriptions } from '../lib/ownFieldsRepo'

/* One icon per rail, so the list reads at a glance rather than as six identical
   rows of text. */
function MethodIcon({ kind }: { kind: MethodKind }) {
  const Icon = kind === 'card' ? CreditCard
    : kind === 'netbanking' ? Landmark
    : kind === 'upi' ? Smartphone
    : kind === 'mobile_money' ? Smartphone
    : kind === 'mobile_wallet' ? Wallet
    : kind === 'carrier_billing' ? Receipt
    /* Financing gets its own mark. On a row that reads "from ₹2,708/mo", a
       credit-card icon says the money leaves today, which is the one thing
       these two do not do. */
    : kind === 'emi' || kind === 'bnpl' || kind === 'financing' ? CalendarClock
    : Building2
  return <Icon size={20} />
}

/** `guard_shoppable()` and the RLS policies refuse in their own words on
    purpose. This strips the Postgres wrapper so the shopper reads a sentence. */
function friendly(message: string | undefined): string | null {
  if (!message) return null
  const m = message.replace(/^.*?\bERROR:\s*/i, '').trim()
  if (/row-level security/i.test(m)) return 'Something in your basket cannot be ordered from this account. Nothing has been charged.'
  return `${m} Nothing has been charged.`
}

interface CheckoutProps {
  cartItems: CartItem[]
  onClearCart: () => void
  onComplete: () => void
  /* A line the stock flag caught: accept the cut quantity, or take it out. */
  onAcceptFlag?: (itemId: string) => Promise<{ ok: true } | { ok: false; reason: string }>
  onRemove?: (itemId: string) => void | Promise<void>
}

export function Checkout({ cartItems, onClearCart, onComplete, onAcceptFlag, onRemove }: CheckoutProps) {
  const [accepting, setAccepting] = useState<string | null>(null)
  const [flagProblem, setFlagProblem] = useState<{ id: string; text: string } | null>(null)
  const acceptFlag = async (id: string) => {
    if (!onAcceptFlag) return
    setAccepting(id)
    setFlagProblem(null)
    const r = await onAcceptFlag(id)
    setAccepting(null)
    if (!r.ok) setFlagProblem({ id, text: r.reason })
  }
  const fieldId = useId()
  const [step, setStep] = useState<'details' | 'payment' | 'confirm'>('details')
  // step can be 'confirm' after order placement
  const [name, setName] = useState('')
  const [email, setEmail] = useState('')
  const [address, setAddress] = useState('')
  const [city, setCity] = useState('')
  const [country, setCountry] = useState('India')
  /* Which rail the shopper picked. Null until they pick one — the old screen
     defaulted to 'card' and so recorded a choice nobody had made. */
  const [paymentMethod, setPaymentMethod] = useState<string | null>(null)
  const [catalogue, setCatalogue] = useState<PaymentCatalogue | null>(null)
  /* The trip to the provider, and what they said when it came back. */
  const [away, setAway] = useState<{ attempt: PaymentAttempt; method: PaymentMethod } | null>(null)
  const [outcome, setOutcome] = useState<PaymentAttempt | null>(null)
  const [processing, setProcessing] = useState(false)
  const [orderRef, setOrderRef] = useState('')
  /* Why the order did not go through. Every write below used to be
     fire-and-forget, so a refusal reached the customer as a confirmation. */
  const [failure, setFailure] = useState<string | null>(null)
  /* The address book. Typing the same address on every order was the whole problem —
     the saved ones are offered first and free text stays as the fallback. */
  const [addresses, setAddresses] = useState<Address[]>([])
  const [chosen, setChosen] = useState<string | null>(null)

  useEffect(() => { void loadPaymentCatalogue().then(setCatalogue) }, [])

  /* Device plans (spec 36): the rate card for this market, the pre-screen
     for this shopper and basket, and the term chosen. Before the migration
     the rate card does not answer and no device plan is offered. */
  const [rateCard, setRateCard] = useState<RateCardRow[] | null>(null)
  const [screened, setScreened] = useState<Prescreen | null>(null)
  const [planTerm, setPlanTerm] = useState<string | null>(null)

  useEffect(() => {
    void piiSource('consumer_addresses').then(src => supabase.from(src).select('*')).then(({ data }) => {
      const rows = (data ?? []) as Address[]
      setAddresses(rows)
      const preferred = defaultAddress(rows)
      if (preferred) {
        setChosen(preferred.id)
        setAddress(preferred.line1)
        setCity(preferred.city)
      }
    })
  }, [])

  const pick = (a: Address) => {
    setChosen(a.id)
    setAddress(a.line1)
    setCity(a.city)
  }

  /* The shopper's own money and the rate where they are.
   *
   * This used to add eighteen percent — India's GST — on top of a price that
   * already includes it, and write the result into `orders` in whatever currency
   * the base product row happened to carry. So a basket showing ₹549 produced an
   * order for $7.66: the wrong number, in the wrong currency, and recorded that
   * way. Both halves come from the market now, and the split is worked back out
   * of the total rather than added to it. */
  const { book, market, currency, fmt } = useMarket()
  const shopCurrency = currency?.code ?? market?.currency ?? 'USD'
  const taxRate = Number(market?.tax_rate ?? 0)
  const taxLabel = market?.tax_label ?? 'Tax'
  const { net: subtotal, tax, total, inclusive } = basketMoney(cartItems, taxRate)

  /* Who each order is against.
   *
   * `orders.seller` holds one name and settlement is per seller, so a basket
   * spanning two of them becomes two orders rather than one order with two
   * sellers written into a single column. This used to say "every basket here
   * is single-seller in practice" and join the names with a comma; the
   * catalogue-integrity suite caught the result the first time anybody actually
   * filled a mixed basket — "Aventa Telecom, ClearVault Cloud" is not a seller.
   */
  const groups = bySeller(cartItems)

  /* A configured bundle is bought at its selection's prices, inside its seven
     days, with every part still on sale. One that is not stops the order here,
     named, before anything is written. Ordinary baskets have none. */
  const bundleBlocks = basketBundleBlocks(cartItems, shopCurrency, new Date().toISOString())
  const blockOf = (id: string): BundleBlock => {
    /* A part the stock flag caught blocks its bundle whole. */
    const mine = cartItems.filter(l => l.bundle_selection_id === id)
    const flaggedPart = stockBlock(mine.map(l => ({ name: l.product?.name ?? l.product_id, stock_note: l.stock_note })),
      mine[0]?.bundle?.name ?? BUNDLE_FALLBACK_NAME)
    return flaggedPart ?? bundleBlocks.find(b => b.selectionId === id)?.block ?? { kind: 'ok' }
  }
  /* Any flagged line stops the order until it is accepted or removed; the
     database refuses it too (guard_flagged_cart_order_line). */
  const flagged = blockedSentence(cartItems, 'order')
  /* The price an order line is written at: a bundle part's is the selection's. */
  const unitPrice = (item: CartItem) => item.bundle_selection_id ? (item.bundle_unit_price ?? 0) : (item.product?.price || 0)

  /* What this shopper, in this market, may pay with — from the marketplace's
     own catalogue rather than four options typed into this file. The old list
     offered "PayTM, Airtel Money, M-Pesa" on one line to everybody, which is
     three countries' rails shown to a shopper standing in one of them. */
  const marketCode = market?.code ?? null
  const offers = catalogue && marketCode ? offersIn(marketCode, catalogue.methods, catalogue.links) : []
  const method = offers.find(o => o.method.id === paymentMethod)?.method ?? null
  const provider = offers.find(o => o.method.id === paymentMethod)?.provider ?? null
  /* Whether anything in the basket recurs. Financing refuses it: the second
     instalment on a twelve-month plan arrives with the second month's
     subscription charge, and the customer is now paying two of everything. */
  const recurring = cartItems.some(i => (i.product?.model ?? 'oneoff') !== 'oneoff')
  const financingOffered = offers.some(o => o.method.kind === 'financing')
  useEffect(() => {
    if (!marketCode || !financingOffered) return
    let live = true
    void loadRateCard(marketCode).then(r => { if (live) setRateCard(r.rows) })
    void supabase.auth.getUser().then(({ data }) => runPrescreen(data.user?.id ?? null, total, marketCode))
      .then(p => { if (live) setScreened(p) })
    return () => { live = false }
  }, [marketCode, financingOffered, total])
  const deviceTerms = termsFor(total, rateCard ?? [])
  /* Why a device plan cannot be chosen for this basket, or null. */
  const planLines = cartItems.map(i => ({ category_id: i.product?.category_id, model: i.product?.model }))
  const devicePlanProblem = (): string | null =>
    devicePlanFor({ lines: planLines, rateCard, amount: total, screened })
  const chosenTerm = deviceTerms.find(t => t.id === planTerm) ?? null
  const baseHandoff = canHandOff({ amount: total, method, offers, recurring, fmt })
  const handoff = method?.kind === 'financing'
    ? (devicePlanProblem() ? { ok: false as const, reason: devicePlanProblem()! }
      : !chosenTerm ? { ok: false as const, reason: 'Choose a term for the device plan.' }
      : baseHandoff.ok ? { ok: true as const, note: `You will be asked to consent to what is sent to ${chosenTerm.provider}, who decides your application.` } : baseHandoff)
    : baseHandoff

  /* Everything or nothing. A basket that produced one order and then failed on
     the second would leave the shopper charged for half a purchase with no way
     to tell which half. Held outside `handleSubmit` because the provider's
     answer arrives later, and a refusal has to be able to take them back. */
  /* True when an order just placed is being checked before it goes on. */
  const [heldOrder, setHeldOrder] = useState(false)
  const [placed, setPlaced] = useState<{ id: string; ref: string }[]>([])

  /* The orders go, and the monthly subscriptions written with them: they were
     never charged, and one left behind would renew a purchase that did not
     happen and refuse the retry as a duplicate. Since spec 38 part 4 a
     shopper cannot delete a subscription directly: discard_unpaid_subscriptions
     removes only their own, never one charged or on an order that was placed.
     When the database refused the payment itself (a bundle not bought whole)
     it has removed both already, and this finds nothing left to delete. */
  const undo = async (rows: { id: string; ref: string }[]) => {
    const refs = rows.map(o => o.ref)
    /* If the discard fails, deleting the orders still removes their pending
       subscriptions (subscriptions_follow_their_order, fix round 1). */
    if (refs.length) {
      const gone = await discardUnpaidSubscriptions(refs)
      if (!gone.ok) console.warn('Checkout: pending subscriptions left to go with their orders:', gone.reason)
    }
    for (const o of rows) await supabase.from('orders').delete().eq('id', o.id)
  }

  /**
   * Take the basket as far as the provider's door.
   *
   * The orders are written first, in `awaiting_payment`, because an order that
   * does not exist until the money arrives cannot be reconciled against a
   * payment that arrived without one. They carry the payment's reference.
   *
   * Spec 38: the database prices them (each line from the catalogue, each
   * order's figures from its lines, by the same rule as `basketMoney`), and
   * then `start_payment` starts the payment at the orders' own total. The
   * total shown here goes with it: if the server's differs, nothing is
   * charged and the shopper is told the price changed. The provider's answer,
   * not this page, is what moves the orders to `placed`.
   */
  const handleSubmit = async () => {
    if (!method || !provider || !marketCode) return
    if (bundleBlocks.length) { setFailure(`${bundleBlocks[0].block.says} Nothing has been charged.`); return }
    if (flagged) { setFailure(`${flagged} Nothing has been charged.`); return }
    setProcessing(true)
    setFailure(null)

    const stamp = Date.now().toString().slice(-8)
    const reference = newReference()

    const made: { id: string; ref: string }[] = []
    /* The day the purchase is made, from which a bundle part's 12 months run. */
    const today = new Date().toISOString().slice(0, 10)
    const undoAll = async () => { await undo(made) }

    for (const [n, group] of groups.entries()) {
      const ref = groups.length === 1 ? `ORD-${stamp}` : `ORD-${stamp}-${n + 1}`
      const { net, tax: groupTax, total: groupTotal } = basketMoney(group.lines, taxRate)

      const { data: order, error: orderErr } = await supabase.from('orders').insert({
        order_ref: ref,
        seller: group.seller || null,
        /* Not an order yet — a basket waiting on a provider. It becomes
           `placed` when the provider's answer settles it, and nowhere else.
           The figures below are what the basket showed; the database writes
           its own from the lines (20261229200000). */
        status: 'awaiting_payment',
        payment_ref: reference,
        total: groupTotal,
        subtotal: net,
        tax: groupTax,
        discount: 0,
        /* Frozen with the order. A reprice tomorrow must not change what somebody
           paid today, and `guard_order_currency` refuses a currency the customer
           is not billed in. */
        currency: shopCurrency,
        market: market?.code ?? null,
        tax_rate: taxRate,
        payment_method: method.id,
        buyer_name: name,
        buyer_email: email,
        shipping_address: { address, city, country },
        /* The id only: the buyer's name, email and address are not readable
           back from the base table (spec 25). */
      }).select('id').single()

      if (orderErr || !order) {
        await undoAll()
        setProcessing(false)
        setFailure(friendly(orderErr?.message) ?? 'The order could not be placed. Nothing has been charged.')
        return
      }
      made.push({ id: order.id, ref })

      const orderItems = group.lines.map((item) => ({
        order_id: order.id,
        product_id: item.product_id,
        product_name: item.product?.name || '',
        price: unitPrice(item),
        quantity: item.quantity,
        fulfil: item.product?.fulfil || 'instant',
        status: 'placed',
        /* Only on a bundle part, so an ordinary line writes what it always has.
           Each seller's order carries that seller's parts; the cart is kept
           until every order is written, which the database checks against. */
        ...bundleColumns(item),
      }))
      const { error: itemsErr } = await supabase.from('order_items').insert(orderItems)

      /* A refused line — a shelf this shopper cannot buy from, say — used to be
         swallowed, and the customer was shown a confirmation for an order with
         nothing in it. The orders go back rather than standing empty. */
      if (itemsErr) {
        await undoAll()
        setProcessing(false)
        setFailure(friendly(itemsErr.message) ?? 'Something in your basket could not be ordered. Nothing has been charged.')
        return
      }

      /* Subscriptions for monthly products. Since spec 38 part 4 the database
         prices each one from its order line (checkout_subscription_terms):
         the price, currency, seller, dates and status sent here are replaced,
         and a subscription with no order of this shopper's is refused. */
      const subs = group.lines
        .filter((item) => item.product?.model === 'monthly')
        .map((item) => ({
          ref,
          product_id: item.product_id,
          product_name: item.product?.name || '',
          seller: item.product?.seller ?? null,
          status: 'active',
          auto_renew: true,
          /* A month from today, not thirty days. Thirty days is a month in four
             of them and walks the billing day backwards in the other eight —
             `ORD-14800252-2` started on the 7th and was already renewing on the
             6th before it had billed once. */
          next_renewal: nextRenewalFrom(today),
          price: unitPrice(item),
          /* NOT NULL since subscriptions got a currency, and guarded against the
             customer's bills — so this insert was failing outright, not merely
             recording the wrong mark. */
          currency: shopCurrency,
          /* A bundle part renews at the bundle price for 12 months, then at the
             published price (renew_subscriptions). Only on a bundle part, so an
             ordinary subscription writes what it always has. */
          ...bundleSubscriptionColumns(item, today),
        }))
      if (subs.length > 0) {
        const { error: subsErr } = await supabase.from('subscriptions').insert(subs)
        /* An ordinary subscription that did not write has always been let go
           (the order stands). A bundle part's cannot be: its price after the
           first 12 months lives on it, so the order goes back instead. */
        if (subsErr && group.lines.some(l => l.bundle_selection_id && l.product?.model === 'monthly')) {
          await undoAll()
          setProcessing(false)
          setFailure(friendly(subsErr.message) ?? 'The bundle could not be set up to renew. Nothing has been charged.')
          return
        }
      }
    }

    /* The orders are written and priced: now the payment, at their total. */
    const started = await startPayment({ reference, amount: total, method })
    if (!started.ok) {
      await undoAll()
      setProcessing(false)
      setFailure(`${started.reason} Nothing has been charged.`)
      return
    }

    setPlaced(made)
    setProcessing(false)
    setAway({ attempt: started.attempt, method })
  }

  /* What the provider said, applied to the screen. The orders were moved to
     `placed` inside the database function or they were not moved at all — this
     only decides what the shopper is shown, and takes the basket back when the
     payment did not happen. */
  const settled = async (a: PaymentAttempt) => {
    setAway(null)
    if (a.state === 'succeeded') {
      await onClearCart()
      const refs = placed.map(o => o.ref)
      setOrderRef(refs.join(' · '))
      setHeldOrder((await heldRefs(refs)).length > 0)
      setPlaced([])
      setStep('confirm')
      return
    }
    await undo(placed)
    setPlaced([])
    setOutcome(a)
    setFailure(null)
  }

  /* Away at the provider. Rendered before the guards below because the basket
     is still full at this point and the shopper is mid-payment — dropping them
     back onto the empty-basket screen would be the worst possible moment. */
  if (away && away.method.kind === 'financing' && chosenTerm) {
    return (
      <FinancingGateway attempt={away.attempt} term={chosenTerm} money={fmt} onSettled={settled} />
    )
  }

  if (away) {
    return (
      <PaymentGateway
        attempt={away.attempt}
        method={away.method}
        savedLabel={null}
        merchant="Aventa Telecom"
        money={fmt}
        onSettled={settled}
      />
    )
  }

  if (cartItems.length === 0 && step !== 'confirm') {
    return (
      <section className="co-empty">
        <div className="container co-narrow" >
          <h2 className="c-mb-3">Your cart is empty</h2>
          <p className="c-text-subtle c-mb-6">
            Add some products before checking out.
          </p>
          <button onClick={onComplete} className="btn btn-primary">Browse Marketplace</button>
        </div>
      </section>
    )
  }

  if (step === 'confirm') {
    return <OrderPlaced orderRef={orderRef} email={email} held={heldOrder} onComplete={onComplete} />
  }

  return (
    <section className="co-page">
      <div className="container">
        <h1 className="c-text-3xl c-w-700 c-mb-6">Checkout</h1>

        <div className="co">
          {/* Form */}
          <div>
            <div className={`co__step${step === 'details' ? '' : ' co__step--idle'}`}>
              <div className="co__step-head">
                <span className="co__step-num" aria-hidden="true">1</span>
                <h2>Delivery details</h2>
              </div>
            {step === 'details' && (
              <div className="fade-in">
                {addresses.length > 0 && (
                  <div className="c-vstack--tight c-mb-5">
                    {orderedAddresses(addresses).map(a => (
                      <button
                        key={a.id}
                        onClick={() => pick(a)}
                        aria-pressed={chosen === a.id}
                        className="co-address" style={{ border: `1px solid ${chosen === a.id ? 'var(--brand-accent-dark)' : 'var(--border)'}`, boxShadow: chosen === a.id ? 'inset 0 0 0 1px var(--brand-accent-dark)' : 'none', outline: chosen === a.id ? '2px solid transparent' : undefined, background: chosen === a.id ? 'var(--bg-alt)' : 'var(--surface)' }}
                      >
                        <MapPin size={15} style={{ marginTop: '2px', color: chosen === a.id ? 'var(--brand-accent-dark)' : 'var(--text-tertiary)', flexShrink: 0 }} />
                        <span className="c-min-0">
                          <span className="c-text-sm c-w-700 c-block">
                            {a.label}{a.is_default && <span className="c-text-muted c-w-500"> · default</span>}
                          </span>
                          <span className="c-text-xs c-text-subtle c-block">
                            {formatAddress(a)}
                          </span>
                          {a.notes && (
                            <span className="co-note">
                              {a.notes}
                            </span>
                          )}
                        </span>
                      </button>
                    ))}
                    <p className="co-hint">
                      Or type a different address below. Manage saved addresses in My details.
                    </p>
                  </div>
                )}
                <div className="co-grid2">
                  <Input label="Full name" value={name} onChange={setName} required />
                  <Input label="Email" value={email} onChange={setEmail} type="email" required />
                  <Input label="Address" value={address} onChange={(v) => { setAddress(v); setChosen(null) }} full />
                  <Input label="City" value={city} onChange={(v) => { setCity(v); setChosen(null) }} />
                  <div>
                    <label className="co__field-label" htmlFor={`${fieldId}-country`}>Country</label>
                    <select
                      id={`${fieldId}-country`}
                      value={country}
                      onChange={(e) => setCountry(e.target.value)}
                    >
                      {/* The markets the marketplace actually trades in, from
                          `markets` — not a hard-coded six. Singapore, Germany
                          and the UK were on this list and are not markets: an
                          order addressed to any of them had a delivery country
                          nothing ships to, no tax rate, and no entity to bill
                          from. */}
                      {/* Until the book loads there is nothing to offer; keep
                          the current value as the only option so the field is
                          never momentarily blank with a value set. */}
                      {book.markets.length === 0
                        ? <option>{country}</option>
                        : book.markets.map(m => <option key={m.code}>{m.name}</option>)}
                    </select>
                  </div>
                </div>
                <button
                  onClick={() => setStep('payment')}
                  disabled={!name || !email}
                  className="btn btn-primary btn-lg c-mt-6"
                  
                >
                  Continue to Payment
                </button>
              </div>
            )}
            </div>

            <div className={`co__step${step === 'payment' ? '' : ' co__step--idle'}`}>
              <div className="co__step-head">
                <span className="co__step-num" aria-hidden="true">2</span>
                <h2>Payment method</h2>
              </div>

            {step === 'payment' && (
              <div className="fade-in">
                {!catalogue ? (
                  <div className="c-spinner-block--sm"><div className="spinner c-auto-x"  /></div>
                ) : offers.length === 0 ? (
                  <div className="co-warn">
                    No way to pay is set up for {market?.name ?? 'this market'} yet. Support can take the order
                    over the phone in the meantime.
                  </div>
                ) : (
                  <div className="c-col c-gap-3">
                    {offers.map(({ method: m, provider: who, min_amount, max_amount }) => {
                      const on = paymentMethod === m.id
                      /* A rail the basket is too big for is shown and disabled
                         rather than hidden. A shopper who used carrier billing
                         last week needs to know why it is not there today.

                         The limits come from the market row, so a ₹30,000
                         carrier-billing cap is not also read as AED 30,000. */
                      const credit = financingProblem(m, total, { min: min_amount, max: max_amount }, { recurring }, fmt)
                        ?? (m.kind === 'financing' ? devicePlanProblem() : null)
                      const tooBig = max_amount != null && total > max_amount
                      const off = credit != null || tooBig
                      /* A device plan's monthly figure is its rate card's, shown per term below. */
                      const months = m.kind === 'financing' ? null : longestTenure(m)
                      const each = months ? instalmentOf(total, months) : null
                      return (
                        <button
                          key={m.id}
                          onClick={() => !off && setPaymentMethod(m.id)}
                          disabled={off}
                          className="co-option" style={{ border: on ? '2px solid var(--brand-accent)' : '1px solid var(--border)', background: on ? 'var(--bg-alt)' : 'var(--surface)', opacity: off ? 0.55 : 1, cursor: off ? 'not-allowed' : 'pointer' }}
                        >
                          <div style={{ color: on ? 'var(--brand-accent-dark)' : 'var(--text-tertiary)', marginTop: '1px' }}>
                            <MethodIcon kind={m.kind} />
                          </div>
                          <div className="c-grow">
                            <div className="c-cluster c-items-baseline">
                              <span className="c-text-sm c-w-600">{m.label}</span>
                              <span className="c-text-xs c-text-muted">
                                via {who} · {m.typical}
                              </span>
                              {/* The reason to choose it, on the row. A shopper
                                  who has to open the option to find out what it
                                  would cost a month does not open it. */}
                              {!off && each != null && months != null && (
                                <span className="c-text-xs c-text-accent c-w-700">
                                  from {fmt(each)}/mo over {months} months
                                </span>
                              )}
                            </div>
                            <div className="cmp-note">
                              {credit
                                ? credit
                                : tooBig
                                  ? `Takes up to ${fmt(max_amount!)} at a time — this basket is more than that.`
                                  : m.blurb}
                            </div>
                            {/* Whose money it is, before they pick it rather
                                than after they are on somebody else's page. */}
                            {!off && isFinanced(m) && m.kind !== 'financing' && (
                              <div className="co-indicative">
                                Indicative — {who} sets the plan and states any interest before you confirm. You repay them, not Aventa.
                              </div>
                            )}
                          </div>
                          <div className="co-radio" style={{ border: on ? '6px solid var(--brand-accent)' : '2px solid var(--gray-300)' }} />
                        </button>
                      )
                    })}
                  </div>
                )}

                {/* The device plan's terms, with every figure up front (spec 36).
                    Outside the option row, which is a button. */}
                {method?.kind === 'financing' && (
                  <DevicePlanChoice lines={planLines} rateCard={rateCard} amount={total} screened={screened}
                    fmt={fmt} chosen={planTerm} onChoose={setPlanTerm} />
                )}

                {/* What is about to happen, before it happens. A shopper thrown
                    at an unfamiliar provider's page with no warning is a
                    shopper who abandons the basket. */}
                {method && handoff.ok && (
                  <div className="co-info">
                    <strong className="co-next">Next: {provider}</strong><br />
                    {handoff.note}
                  </div>
                )}

                {/* A payment that was refused or abandoned. The orders went back
                    with it, so this says so rather than leaving the shopper to
                    wonder whether they have bought something. */}
                {outcome && (() => {
                  const d = describeAttempt(outcome, fmt)
                  return (
                    <div role="alert" className="co-error">
                      <strong className="co-block">{d.headline}</strong>
                      <span className="c-w-400">{d.detail} Your basket is untouched — try another way to pay.</span>
                    </div>
                  )
                })()}

                {failure && (
                  <div role="alert" className="co-error--strong">
                    {failure}
                  </div>
                )}
                <div className="c-flex c-gap-3 c-mt-6">
                  <button onClick={() => setStep('details')} className="btn btn-secondary btn-lg">
                    Back
                  </button>
                </div>
              </div>
            )}
            </div>
          </div>

          {/* Order summary */}
          <div className="co__summary">
            <h3>Order Summary</h3>
            <div className="c-vstack--tight c-mb-4">
              {groupBySelection(cartItems).map((g) => g.selectionId ? (() => {
                const info = g.lines[0].bundle ?? null
                return (
                  <BundleGroup
                    key={g.selectionId}
                    compact
                    name={info?.name ?? BUNDLE_FALLBACK_NAME}
                    parts={g.lines.map(l => ({
                      key: l.id, name: l.product?.name ?? l.product_id, quantity: l.quantity, lineTotal: unitPrice(l) * l.quantity,
                      note: bundleRenewalNote(l.product?.model, info?.lines.find(x => x.product_id === l.product_id)?.list_unit_price, fmt),
                    }))}
                    total={g.lines.reduce((n, l) => n + unitPrice(l) * l.quantity, 0)}
                    partsTotal={info?.selection.parts_total ?? null}
                    fmt={fmt}
                    block={blockOf(g.selectionId)}
                    editable={info ? {
                      selectionId: info.selection.id, templateId: info.selection.template_id,
                      choices: info.selection.choices, quantity: info.selection.quantity, currency: info.selection.currency,
                    } : null}
                    sink={basketSink}
                    onRemove={async () => {
                      const r = await removeCartBundle(g.selectionId!)
                      if (!r.ok) setFailure(r.error)
                      bundlesChanged()
                    }}
                  />
                )
              })() : g.lines.map((item) => {
                const f = lineFlag(item)
                return (
                <div key={item.id}>
                <div className="c-spread c-text-sm c-gap-3">
                  <span className="c-ellipsis c-text-subtle c-min-0">
                    {item.product?.name} × {item.quantity}
                  </span>
                  <span className="c-w-500">{fmt((item.product?.price || 0) * item.quantity)}</span>
                </div>
                {f && (
                  <StockFlag note={f.note} name={item.product?.name ?? item.product_id} from="your basket"
                    style={{ marginTop: '6px' }}
                    canAccept={f.actions.includes('accept') && !!onAcceptFlag} busy={accepting === item.id || processing}
                    problem={flagProblem?.id === item.id ? flagProblem.text : null}
                    onAccept={() => { void acceptFlag(item.id) }}
                    onRemove={() => { void onRemove?.(item.id) }} />
                )}
                </div>
                )
              }))}
            </div>
            {/* Worded the same way as the cart drawer, and for the same reason:
                a subtotal above a tax line above a larger total reads as tax
                being added, whatever the arithmetic did. */}
            <div className="co-totals">
              {inclusive ? (
                <>
                  <div className="c-spread">
                    <span className="c-w-700">Total</span>
                    <span className="c-text-lg c-w-800">{fmt(total)}</span>
                  </div>
                  <div className="c-spread c-text-xs c-text-muted">
                    <span>Includes {taxLabel} ({taxRate}%) — the prices you were shown are the prices you pay</span>
                    <span>{fmt(tax)}</span>
                  </div>
                </>
              ) : (
                <>
                  <div className="c-spread c-text-sm">
                    <span className="c-text-subtle">Before {taxLabel.toLowerCase()}</span>
                    <span>{fmt(subtotal)}</span>
                  </div>
                  <div className="c-spread c-text-sm">
                    <span className="c-text-subtle">{taxLabel} ({taxRate}%)</span>
                    <span>{fmt(tax)}</span>
                  </div>
                  <div className="co-total-row">
                    <span className="c-w-700">Total</span>
                    <span className="c-text-lg c-w-800">{fmt(total)}</span>
                  </div>
                </>
              )}
            </div>
            {/* The place-order button sits with the total it commits to. It only
                appears once a payment method is being chosen. */}
            {step === 'payment' && (
              <button
                onClick={handleSubmit}
                disabled={processing || !handoff.ok || bundleBlocks.length > 0 || !!flagged}
                className="btn btn-cyan btn-lg c-w-full c-mt-4"
                
              >
                {processing ? 'Taking you to the provider…' : `Pay ${fmt(total)}`}
              </button>
            )}
            {flagged ? (
              <p className="bundle-checkout-block" role="status">{flagged}</p>
            ) : bundleBlocks.length > 0 && (
              <p className="bundle-checkout-block" role="status">{bundleBlocks[0].block.says}</p>
            )}
          </div>
        </div>
      </div>
    </section>
  )
}

function Input({ label, value, onChange, type = 'text', required, full }: {
  label: string
  value: string
  onChange: (v: string) => void
  type?: string
  required?: boolean
  full?: boolean
}) {
  const id = useId()
  return (
    <div style={{ gridColumn: full ? '1 / -1' : undefined }}>
      <label className="co__field-label" htmlFor={id}>
        {label}{required && ' *'}
      </label>
      <input
        id={id}
        type={type}
        value={value}
        onChange={(e) => onChange(e.target.value)}
      />
    </div>
  )
}

/** The confirmation once the payment has succeeded. A held order (spec 13) is
    told it is being checked, and is not promised to activate or ship. */
export function OrderPlaced({ orderRef, email, held, onComplete }: {
  orderRef: string; email: string; held: boolean; onComplete: () => void
}) {
  return (
    <section className="co-empty">
      <div className="container co-done__inner" >
        <div className="co-done__icon">
          <Check size={32} />
        </div>
        <h1 className="c-text-3xl c-w-700 c-mb-3">
          Order confirmed!
        </h1>
        {/* Plural when the basket spanned sellers, because it produced one
            order each and both references are real. Saying "your order
            reference" and showing two is how somebody quotes the wrong one at
            support. */}
        <p className="c-text-subtle c-mb-2">
          {orderRef.includes(' · ')
            ? 'Your basket covered more than one seller, so it was placed as separate orders'
            : 'Your order reference is'}
        </p>
        <p className="c-text-xl c-text-accent c-w-700 c-mb-6">
          {orderRef}
        </p>
        {held && (
          <p role="status" className="c-text-ink c-w-600 c-mb-4">{HELD_FOR_BUYER}</p>
        )}
        <p className="c-text-subtle c-mb-8">
          {/* A held order goes nowhere until it is checked, so it is not promised
              to activate or ship. */}
          We've sent a confirmation to {email}.
          {!held && ' Digital services will activate immediately, and physical items will ship within 2-3 business days.'}
        </p>
        <button onClick={onComplete} className="btn btn-primary btn-lg">
          Continue Shopping
        </button>
      </div>
    </section>
  )
}
