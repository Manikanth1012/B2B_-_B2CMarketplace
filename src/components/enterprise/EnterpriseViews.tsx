import { useState, useEffect, useCallback } from 'react'
import { SquareCheck as CheckSquare, X, Shield, Cpu } from 'lucide-react'
import { SectionCard, Table, Td, StatusPill, fmtInt, Btn, toast, Modal, PageHeader, RowActions } from '../operator/shared'
import { KpiCard, KpiRow, groupsToKpi } from '../ui/KpiCard'
import { byCurrency, money as asMoney, formatGroups, rankingIn } from '../../lib/money'
import { Callout } from '../OnboardingJourney'
import { VERTICAL_NAMES } from './data'
import { loadAccount, loadEnterpriseCatalogue, setAutoRenew } from '../../lib/enterpriseRepo'
import type { AccountBook, EnterpriseListing } from '../../lib/enterpriseRepo'
import type { Subscription } from '../../lib/enterprise'
import { Pager, usePaging } from '../Pager'
import { idleSeats, renewingWithin, day } from '../../lib/enterprise'
import { useAccountMoney } from './money'
/* Same rows, same photos as the Business Catalogue and the storefront — the
   vertical screens are a filtered view of the one shelf, not a second one. */
import { getProductImage } from '../../lib/images'
import { useRequisition } from '../../lib/RequisitionContext'
import { lineFor } from './EnterpriseBrowse'
import { pricedFor } from '../../lib/storefront'
import { orderShelf } from '../../lib/accountPrices'
import { ShelfBadges, shelfPriceTag } from './EnterpriseListingModal'
import { heldCurrencyNote } from '../../lib/bundleLines'
import { EnterpriseListingModal } from './EnterpriseListingModal'
import { useMarket } from '../../lib/MarketContext'
import { BundleCards, useHasBundles } from '../bundles/BundleCard'
import { ListingGrid } from '../ui'

/* EnterpriseApprovals moved to EnterpriseApprovals.tsx when requisitions
   became rows rather than a constant. Deciding one here filtered a React array,
   so an approval survived until the next refresh and no colleague ever saw it. */

/* EnterpriseOrders moved to EnterpriseOrders.tsx when orders became rows.
   The five constants here named order references that existed nowhere else,
   while the refunds, the notification log and a support ticket all pointed at
   orders this screen had never heard of. */

/* Subscriptions the account actually holds.
 *
 * This screen read `ENTERPRISE_SUBS` from `data.ts` — six objects with dollar
 * prices — while `enterprise_subscriptions` held the same six as rows in the
 * account's own currency. So it reported $17,875 a month committed against an
 * account whose Billing screen, reading the invoices, said ₹5,82,229. Two
 * screens, one fact, no shared source.
 *
 * Relabelling the constant's figures as rupees would have been worse than
 * leaving them: $825.55 marked ₹825.55 is a dollar figure wearing a rupee
 * label, and nothing on the page could tell. The table is the answer because
 * the table is what the invoices are raised from.
 */
export function EnterpriseSubs() {
  const [book, setBook] = useState<AccountBook | null>(null)
  /* The subscription a buyer asked to manage. "Manage" was a toast printing the
     contract reference into a bubble that vanished after four seconds. */
  const [managing, setManaging] = useState<Subscription | null>(null)
  const [saving, setSaving] = useState(false)

  const reload = useCallback(async () => { setBook(await loadAccount()) }, [])
  useEffect(() => { void reload() }, [reload])

  /* Subscriptions are billed in their own currency (an account may buy in a
     second one its market takes), so sums are grouped and rows print their own. */
  const { fmtIn, book: moneyBook } = useMarket()

  /* Above the loading guard: `usePaging` is a hook, and a hook after an early
     return runs on some renders and not others. */
  const page = usePaging(book?.subscriptions ?? [])

  if (!book) {
    return <div style={{ textAlign: 'center', padding: '40px' }}><div className="spinner" style={{ margin: '0 auto' }} /></div>
  }

  const renew = async (sub: Subscription, on: boolean) => {
    setSaving(true)
    const r = await setAutoRenew(sub, on)
    setSaving(false)
    toast(r.ok ? r.note ?? 'Saved' : r.reason, r.ok ? 'success' : 'error')
    if (r.ok) { setManaging(null); await reload() }
  }

  const subs = book.subscriptions
  const activeSubs = subs.filter(s => s.status === 'active')
  const home = book.account?.currency ?? 'USD'
  const subCur = (s: Subscription) => s.currency || home
  const rank = rankingIn(home, moneyBook.rates, new Date().toISOString().slice(0, 10))
  const mrcBy = byCurrency(activeSubs.map(s => asMoney(Number(s.monthly), subCur(s))))
  const mrcKpi = groupsToKpi(mrcBy, fmtIn, '—', rank)
  const idleBy = byCurrency(activeSubs.map(s => asMoney((s.quantity - s.seats_used) * s.unit_price, subCur(s))))
    .filter(g => g.total.amount > 0)
  /* Idle seats and what they cost, from the rules module rather than counted
     again here — the Dashboard shows the same figure and the two disagreeing
     is how a renewal conversation goes wrong. */
  const idle = idleSeats(subs)
  const suspended = subs.filter(s => s.status === 'suspended')
  const nextUp = renewingWithin(subs, 400, new Date().toISOString().slice(0, 10))[0] ?? null

  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: '20px' }}>
      <PageHeader title="Subscriptions"
        description={<>{activeSubs.length} active · {formatGroups(mrcBy, fmtIn, fmtIn(0, home))}/month committed · {fmtInt(idle.seats)} unassigned seats</>} />

      {book.loadError && <Callout tone="danger" title="Some of this did not load">{book.loadError}</Callout>}

      {/* The suspension notice, written from the row rather than into the
          markup. It named one product and one date in prose, so a second
          suspension would have been invisible and this one would have outlived
          itself. */}
      {suspended.map(s => (
        <Callout key={s.id} tone="danger" title={`${s.name} is suspended.`}>
          {s.why_suspended ?? `Your ${fmtInt(s.quantity)} licences run to contract end (${day(s.renews)}) and will not renew.`}
        </Callout>
      ))}

      <KpiRow label="Subscriptions summary">
        <KpiCard variant="money" label="Monthly committed" value={mrcKpi.value} unit={mrcKpi.unit}
                 breakdown={mrcKpi.breakdown}
                 context={`${activeSubs.length} active subscriptions`} />
        <KpiCard variant="ops" label="Unassigned seats" value={fmtInt(idle.seats)}
                 context={`${formatGroups(idleBy, fmtIn, fmtIn(0, home))}/mo at risk${idle.worst ? ` · worst on ${idle.worst.name}` : ''}`}
                 tone={idle.seats > 0 ? 'warning' : undefined} />
        <KpiCard variant="ops" label="Suspended" value={fmtInt(suspended.length)}
                 context={suspended.length ? 'Needs replacement decision' : 'None'}
                 tone={suspended.length ? 'danger' : undefined} />
        <KpiCard variant="ops" label="Next renewal" value={nextUp ? day(nextUp.renews) : '—'}
                 context={nextUp ? nextUp.name : 'Nothing renewing'}
                 tone={nextUp ? 'warning' : undefined} />
      </KpiRow>

      <SectionCard title="What the account holds" subtitle={`${subs.length} subscriptions, active and suspended`}>
        <><Table headers={['Service', 'Seller', 'Licensed', 'Assigned', 'Each', 'Monthly', 'Renews', 'State', 'Actions']}>
          {page.rows.map(s => (
            <tr key={s.id}>
              <Td kind="text">
                <div style={{ fontWeight: 600 }}>{s.name}</div>
                <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>{s.unit}</div>
              </Td>
              <Td kind="text" clamp>{s.seller}</Td>
              <Td kind="num">{fmtInt(s.quantity)}</Td>
              <Td kind="num">
                {s.status === 'suspended'
                  ? <span style={{ color: 'var(--text-tertiary)', fontSize: 'var(--text-xs)' }}>Not assignable</span>
                  : (
                    <div>
                      <div>{s.seats_used} / {s.quantity}</div>
                      <div aria-hidden="true" style={{ height: '6px', borderRadius: 'var(--radius-sm)', background: 'var(--bg-alt)', overflow: 'hidden', marginTop: '4px' }}>
                        <div style={{ height: '100%', width: `${Math.min(100, (s.seats_used / s.quantity) * 100)}%`, background: 'var(--brand-accent-dark)', borderRadius: 'var(--radius-sm)' }} />
                      </div>
                    </div>
                  )}
              </Td>
              <Td kind="num">{fmtIn(Number(s.unit_price), subCur(s))}</Td>
              <Td kind="num">{fmtIn(Number(s.monthly), subCur(s), { decimals: false })}</Td>
              <Td kind="date">
                {day(s.renews)}
                {!s.auto_renew && (
                  <div style={{ fontSize: 'var(--text-xs)', color: 'var(--warning)' }}>then stops</div>
                )}
              </Td>
              <Td kind="status"><StatusPill status={s.status} /></Td>
              <Td>
                <RowActions label={s.name} actions={[{
                  id: 'manage', label: 'Manage', variant: 'secondary', srOnly: s.name, onClick: () => setManaging(s),
                }]} />
              </Td>
            </tr>
          ))}
        </Table>
        <div style={{ padding: '0 18px 12px' }}><Pager page={page} noun="subscriptions" /></div></>
      </SectionCard>

      <Modal
        open={!!managing}
        onClose={() => setManaging(null)}
        title={managing ? managing.name : ''}
        footer={
          <div style={{ display: 'flex', gap: '8px' }}>
            <Btn variant="secondary" onClick={() => setManaging(null)}>Close</Btn>
            {managing && (
              <Btn variant={managing.auto_renew ? 'secondary' : 'primary'} disabled={saving}
                   onClick={() => void renew(managing, !managing.auto_renew)}>
                {saving ? 'Saving…' : managing.auto_renew ? 'Stop it renewing' : 'Let it renew'}
              </Btn>
            )}
          </div>
        }>
        {managing && (
          <div style={{ display: 'flex', flexDirection: 'column', gap: '14px' }}>
            <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: '10px 20px' }}>
              <SubFact label="Seller" value={managing.seller} />
              <SubFact label="Contract" value={managing.contract_ref ?? 'No contract reference on this one'} />
              <SubFact label="Cost centre" value={managing.cost_centre ?? 'Not allocated'} />
              <SubFact label="Started" value={day(managing.started)} />
              <SubFact label="Licensed" value={`${fmtInt(managing.quantity)} ${managing.unit}`} />
              <SubFact label="Assigned"
                       value={managing.status === 'suspended'
                         ? 'Not assignable while suspended'
                         : `${managing.seats_used} of ${managing.quantity}${
                             managing.seats_used < managing.quantity
                               ? ` — ${managing.quantity - managing.seats_used} sitting idle`
                               : ''}`} />
              <SubFact label="Each" value={fmtIn(Number(managing.unit_price), subCur(managing))} />
              <SubFact label="Monthly" value={fmtIn(Number(managing.monthly), subCur(managing), { decimals: false })} />
            </div>

            {managing.status === 'suspended' && (
              <Callout tone="danger" title="This is suspended">
                {managing.why_suspended ?? 'The marketplace has suspended it.'} It cannot be set to renew
                until that is cleared, because the renewal would be refused.
              </Callout>
            )}

            <Callout tone={managing.auto_renew ? 'info' : 'warning'}
                     title={managing.auto_renew ? `Renews on ${day(managing.renews)}` : `Runs to ${day(managing.renews)} and stops`}>
              {managing.auto_renew
                ? 'Stopping the renewal changes nothing today — the term runs to its end date either way, and nothing is switched off before then.'
                : 'Nothing is switched off before the end date. After it, seats stop being assignable and the service ends.'}
            </Callout>

            <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', lineHeight: 1.6 }}>
              Seats, price and term are what was agreed with {managing.seller} and are changed by them, not here.
              Ask through Support if any of them is wrong.
            </div>
          </div>
        )}
      </Modal>
    </div>
  )
}

function SubFact({ label, value }: { label: string; value: string }) {
  return (
    <div>
      <div style={{ fontSize: 'var(--text-xs)', fontWeight: 800, textTransform: 'uppercase', letterSpacing: '0.06em', color: 'var(--text-tertiary)' }}>{label}</div>
      <div style={{ fontSize: 'var(--text-sm)', color: 'var(--text)', marginTop: '2px' }}>{value}</div>
    </div>
  )
}

/* One vertical of the business catalogue.
 *
 * The listings were eight objects written into this file, priced in dollars,
 * with SKU ids that named different products in `products` — and "what you
 * already hold" came from the same constant the Subscriptions screen used. Both
 * now read the account: the catalogue from `products` filtered by `audiences`
 * and priced from `product_prices`, the holdings from
 * `enterprise_subscriptions`.
 */
export function EnterpriseMarketplace({ vertical }: { vertical: string }) {
  const [book, setBook] = useState<AccountBook | null>(null)
  const [listings, setListings] = useState<EnterpriseListing[] | null>(null)
  const [viewing, setViewing] = useState<EnterpriseListing | null>(null)
  const [show, setShow] = useState<'preferred' | 'contract' | null>(null)
  const req = useRequisition()

  useEffect(() => {
    void loadAccount().then(setBook)
  }, [])

  /* The currency the header picker is on, exactly as Browse Catalogue reads it.

     This screen used to price at the account's primary currency and ignore the
     picker, so a Nairobi account switching to dollars saw dollars on Browse and
     shillings here — and a requisition filled from both would have been holding
     two currencies, which the basket has to refuse. One shelf, one answer. */
  const { currency: chosen, fmtIn } = useMarket()
  const primary = book?.account?.currency ?? null
  const offered = book?.currencies ?? []
  const currency = primary === null ? null
    : chosen && offered.includes(chosen.code) ? chosen.code
    : primary

  useEffect(() => {
    if (!currency) return
    let live = true
    setListings(null)
    void loadEnterpriseCatalogue(currency).then(rows => { if (live) setListings(rows) })
    return () => { live = false }
  }, [currency])

  /* Same re-pricing rule as Browse: the basket follows the shelf rather than
     being multiplied by a rate. */
  useEffect(() => {
    if (!currency || !listings || !req.basket.lines.length) return
    if (req.basket.currency === currency) return
    const held = heldCurrencyNote(req.basket, currency)
    if (held) {
      toast(held, 'info')
      return
    }
    const dropped = req.reprice(currency, listings)
    if (dropped.length) {
      toast(`${dropped.join(' and ')} ${dropped.length === 1 ? 'is' : 'are'} not sold in ${currency}, so ${dropped.length === 1 ? 'it was' : 'they were'} taken out of your requisition.`, 'error')
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [currency, listings])

  /* The shelf's currency for prices; the account's own for the threshold, which
     is a chosen figure and does not move when the shelf does. */
  const { money } = useAccountMoney(currency)
  const hasBundles = useHasBundles('enterprise', vertical)
  const { money0 } = useAccountMoney(primary)

  if (!book || !listings) {
    return <div style={{ textAlign: 'center', padding: '40px' }}><div className="spinner" style={{ margin: '0 auto' }} /></div>
  }

  /* Only what this currency prices, as Browse shows it (`pricedFor`): a listing
     the book does not price here carries its base figure in another money. */
  const onShelf = orderShelf(pricedFor(listings, currency ?? '').filter(l => l.category_id === vertical), book.preferences)
  const nPreferred = onShelf.filter(l => l.preferred).length
  const nContract = onShelf.filter(l => l.on_contract).length
  const filtered = onShelf.filter(l => show === 'preferred' ? l.preferred : show === 'contract' ? l.on_contract : true)
  const byCat: Record<string, EnterpriseListing[]> = {}
  filtered.forEach(l => { (byCat[l.sub_category ?? 'Other'] = byCat[l.sub_category ?? 'Other'] || []).push(l) })

  const mine = book.subscriptions.filter(s => s.vertical === vertical)
  const policy = book.policy

  const addOne = (p: EnterpriseListing) => {
    if (!currency) return
    const r = req.add(lineFor(p), currency)
    toast(r.ok ? (r.note ?? `${p.name} added`) : r.reason, r.ok ? 'success' : 'error')
  }

  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: '20px' }}>
      <PageHeader title={VERTICAL_NAMES[vertical]}
        description={<>
          {filtered.length} listings from {new Set(filtered.map(l => l.seller)).size} sellers
          {policy ? ` · anything at or above ${money0(Number(policy.threshold))} needs finance approval` : ''}
        </>} />

      {/* Only when the account has preferences or prices of its own. */}
      {(nPreferred > 0 || nContract > 0 || show !== null) && (
        <div role="group" aria-label="Show" style={{ display: 'flex', flexWrap: 'wrap', gap: '8px' }}>
          {([['preferred', 'Preferred', nPreferred], ['contract', 'On your price book', nContract]] as const)
            .filter(([k, , n]) => n > 0 || show === k)
            .map(([k, label, n]) => (
              <button key={k} type="button" className="c-chip pb-target" aria-pressed={show === k}
                      onClick={() => setShow(show === k ? null : k)}>{label} ({n})</button>
            ))}
        </div>
      )}

      {/* Read from the policy rather than asserted about one vertical: an
          account that turns security sign-off off would otherwise still be told
          it was on. */}
      {vertical === 'security' && policy?.security_signoff && (
        <Callout tone="warning" title="Security purchases need IT sign-off">
          Regardless of value, on top of the usual finance threshold. That is your own policy, not a marketplace rule.
        </Callout>
      )}

      {mine.length > 0 && (
        <SectionCard title="What you already hold" subtitle={`${mine.length} subscriptions on this account`}>
          <Table headers={['Service', 'Seller', 'Licensed', 'Each', 'Monthly', 'Renews', 'State']}>
            {mine.map(s => (
              <tr key={s.id}>
                <Td kind="text"><strong>{s.name}</strong></Td>
                <Td kind="text" clamp>{s.seller}</Td>
                <Td kind="num">{fmtInt(s.quantity)}</Td>
                <Td kind="num">{fmtIn(Number(s.unit_price), s.currency || primary || 'USD')}</Td>
                <Td kind="num">{fmtIn(Number(s.monthly), s.currency || primary || 'USD', { decimals: false })}</Td>
                <Td kind="date">{day(s.renews)}</Td>
                <Td kind="status"><StatusPill status={s.status} /></Td>
              </tr>
            ))}
          </Table>
        </SectionCard>
      )}

      {/* Configurable bundles with a part on this marketplace; nothing at all
          when there are none or bundles did not load. */}
      {hasBundles && (
        <SectionCard title="Configurable bundles" subtitle="Choose the parts; one price for the whole bundle">
          <div style={{ padding: '20px' }}>
            <ListingGrid><BundleCards audience="enterprise" category={vertical} /></ListingGrid>
          </div>
        </SectionCard>
      )}

      {Object.entries(byCat).map(([cat, items]) => (
        <SectionCard key={cat} title={cat} subtitle={`${items.length} listings`}>
          <div style={{ padding: '20px', display: 'grid', gridTemplateColumns: 'repeat(auto-fill, minmax(260px, 1fr))', gap: '14px' }}>
            {items.map(p => (
              /* Clickable for the same reason the Browse cards are: a buyer
                 signing off spend against a name and a price has read neither
                 the specification nor whether the account already holds it. */
              <div key={p.id} onClick={() => setViewing(p)} title="Open this listing"
                   style={{ background: 'var(--surface)', border: '1px solid var(--border)', borderRadius: 'var(--radius-md)', overflow: 'hidden', display: 'flex', flexDirection: 'column', cursor: 'pointer' }}>
                <div style={{ height: '100px', background: 'var(--bg-alt)' }}>
                  <img src={getProductImage(p.id)} alt="" loading="lazy" style={{ width: '100%', height: '100%', objectFit: 'cover', display: 'block' }} />
                </div>
                <div style={{ padding: '12px', flex: 1 }}>
                  <div style={{ fontWeight: 600, fontSize: 'var(--text-sm)' }}>{p.name}</div>
                  <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>{p.seller}</div>
                  <ShelfBadges l={p} />
                  <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', marginTop: '4px' }}>{p.description}</div>
                </div>
                <div style={{ padding: '10px 12px', borderTop: '1px solid var(--border-light)', background: 'var(--bg-alt)', display: 'flex', justifyContent: 'space-between', alignItems: 'center' }}>
                  <span style={{ fontWeight: 700 }}>{shelfPriceTag(p, true) ?? money(p.price)}{p.model === 'monthly' ? (p.unit ? ` ${p.unit}/mo` : '/mo') : ''}</span>
                  <Btn variant="primary" size="sm" onClick={e => { e.stopPropagation(); addOne(p) }}>Add</Btn>
                </div>
              </div>
            ))}
          </div>
        </SectionCard>
      ))}

      <EnterpriseListingModal
        listing={viewing}
        held={viewing ? book.subscriptions.filter(x => x.product_id === viewing.id) : []}
        money={money}
        onClose={() => setViewing(null)}
        onAdd={addOne}
      />
    </div>
  )
}
