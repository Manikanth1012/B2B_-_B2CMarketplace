/* Operator › Finance › Usage (spec 32), next to Collections: what is not yet
   rated or invoiced, the subscriptions with meters (attach or change one from
   a month start), every record and correction with "Record usage" on behalf
   of a seller or Aventa, and the ingest log. Before the migration the screen
   says usage billing is not switched on. */
import { useCallback, useEffect, useState } from 'react'
import {
  PageHeader, SectionCard, Table, Td, Id, EmptyState, StatusPill, Modal, FormField, TextInput, Btn, RowActions, toast,
} from './shared'
import { Tabs } from '../ui/Tabs'
import { Callout } from '../OnboardingJourney'
import { useMarket } from '../../lib/MarketContext'
import { monthLabel, usageNum } from '../../lib/usage'
import {
  attachSubscriptionMeter, loadIngestLog, loadNotRated, loadProductMeters, loadSubscriptions, loadUsageBook, loadUsageSkips, subChoices,
} from '../../lib/usageRepo'
import type { IngestLog, InvoiceSkip, NotRated, ProductMeter, SubRow, UsageBook } from '../../lib/usageRepo'
import { IngestLogTable, RecordsTable, ladderText } from '../usage/UsagePieces'

type Tab = 'waiting' | 'meters' | 'records' | 'log'

const firstOfMonth = (d = new Date()) => `${d.toISOString().slice(0, 7)}-01`
const lastMonth = () => { const d = new Date(); d.setUTCDate(1); d.setUTCMonth(d.getUTCMonth() - 1); return firstOfMonth(d) }

export function OperatorUsage() {
  const { fmtIn } = useMarket()
  const [tab, setTab] = useState<Tab>('waiting')
  const [book, setBook] = useState<UsageBook | null>(null)
  const [notRated, setNotRated] = useState<NotRated[]>([])
  const [skips, setSkips] = useState<InvoiceSkip[]>([])
  const [subs, setSubs] = useState<SubRow[]>([])
  const [offers, setOffers] = useState<ProductMeter[]>([])
  const [log, setLog] = useState<IngestLog[]>([])
  const [attaching, setAttaching] = useState<SubRow | null>(null)

  const reload = useCallback(async () => {
    const b = await loadUsageBook()
    setBook(b)
    if (!b.available) return
    const [n, k, s, o, g] = await Promise.all([loadNotRated(), loadUsageSkips(), loadSubscriptions(), loadProductMeters(), loadIngestLog()])
    setNotRated(n ?? []); setSkips(k); setSubs(s); setOffers(o ?? []); setLog(g ?? [])
  }, [])
  useEffect(() => { void reload() }, [reload])

  if (!book) return <div style={{ textAlign: 'center', padding: '40px' }}><div className="spinner" style={{ margin: '0 auto' }} /></div>

  const pending = book.charges.filter(c => c.state === 'pending')
  const old = pending.filter(c => c.covers_month < lastMonth())
  const names = Object.fromEntries(subs.map(s => [s.id, s.name]))
  const metered = new Set(book.meters.map(m => m.subscription_id))
  const offerable = subs.filter(s => s.status !== 'cancelled' && s.product_id && offers.some(o => o.product_id === s.product_id))

  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: '20px' }}>
      <PageHeader title="Usage" description="Metered business subscriptions: what is rated, what waits, and every record behind it." />
      {!book.available ? (
        <Callout tone="info" title="Usage billing is not switched on yet">
          Migration 20261219100000 has not been applied to this database, so every subscription bills flat as before.
        </Callout>
      ) : (
        <>
          <Tabs ariaLabel="Usage" value={tab} onChange={v => setTab(v as Tab)} tabs={[
            { id: 'waiting', label: 'Not yet rated or invoiced', count: pending.length + notRated.length + skips.length },
            { id: 'meters', label: 'Subscriptions with meters', count: metered.size },
            { id: 'records', label: 'Records and corrections', count: book.records.length },
            { id: 'log', label: 'Ingest log', count: log.length },
          ]} />
          {tab === 'waiting' && (
            <>
              {skips.length > 0 && (
                <Callout tone="warning" title={`${skips.length} account${skips.length === 1 ? '' : 's'} held back by usage not rated yet`}>
                  {skips.map(s => `${s.account} (${s.currency}) on ${s.ran_on}`).join(', ')}. Held for two nights; on the third the invoice goes out with the flat charges only.
                </Callout>
              )}
              {old.length > 0 && (
                <Callout tone="danger" title={`${old.length} charge${old.length === 1 ? ' is' : 's are'} older than a month`}>
                  Pending since before {monthLabel(lastMonth())}. Usually a credit carried past an invoice it could not take below zero.
                </Callout>
              )}
              <SectionCard title="Not rated" subtitle="Meters in force in an ended month with no charge yet. The night's Usage job rates them.">
                {notRated.length === 0 ? <EmptyState message="Every ended month is rated" /> : (
                  <Table headers={['Month', 'Subscription', 'Meter', 'Account', 'Currency']}>
                    {notRated.map(n => (
                      <tr key={`${n.covers_month}-${n.subscription_id}-${n.meter}`}>
                        <Td kind="date">{monthLabel(n.covers_month)}</Td>
                        <Td kind="id"><Id>{n.subscription_id}</Id></Td>
                        <Td kind="id">{n.meter}</Td>
                        <Td kind="id">{n.account_id}</Td>
                        <Td kind="id">{n.currency}</Td>
                      </tr>
                    ))}
                  </Table>
                )}
              </SectionCard>
              <SectionCard title="Pending charges" subtitle="Rated, and waiting for the account's next -S invoice">
                {pending.length === 0 ? <EmptyState message="Nothing is waiting to be invoiced" /> : (
                  <Table headers={['Month', 'Account', 'Subscription', 'Meter', 'Kind', 'Used', 'Amount']}>
                    {pending.map(c => (
                      <tr key={c.id}>
                        <Td kind="date">{monthLabel(c.covers_month)}</Td>
                        <Td kind="text" clamp>{c.company ?? c.account_id}</Td>
                        <Td kind="text" clamp>{c.subscription_name ?? c.subscription_id}</Td>
                        <Td kind="text">{c.label}</Td>
                        <Td kind="status"><StatusPill status={c.amount < 0 ? 'pending' : 'open'} label={c.kind === 'usage' ? 'Usage' : c.amount < 0 ? 'Credit' : 'Adjustment'} /></Td>
                        <Td kind="num">{usageNum(c.quantity)} {c.unit}</Td>
                        <Td kind="num">{fmtIn(c.amount, c.currency)}</Td>
                      </tr>
                    ))}
                  </Table>
                )}
              </SectionCard>
            </>
          )}
          {tab === 'meters' && (
            <SectionCard title="Subscriptions with meters" subtitle="A meter is the contract's own copy of the listing's offer, from a month start. Attach or change one from this month on.">
              {offerable.length === 0 && metered.size === 0 ? <EmptyState message="No subscription's listing has a usage offer" /> : (
                <Table headers={['Subscription', 'Account', 'Meters', 'Actions']}>
                  {[...new Map([...offerable, ...subs.filter(s => metered.has(s.id))].map(s => [s.id, s])).values()].map(s => {
                    const ms = book.meters.filter(m => m.subscription_id === s.id)
                    return (
                      <tr key={s.id}>
                        <Td kind="text">{s.name}<div className="c-sub"><Id>{s.id}</Id></div></Td>
                        <Td kind="id">{s.account_id}</Td>
                        <Td kind="text">
                          {ms.length === 0 ? 'None yet — billed flat' : ms.map(m => (
                            <div key={m.id}>{m.label} from {monthLabel(m.effective_from)}: {usageNum(m.included_per_unit)} {m.unit} per unit included, {ladderText(m)}</div>
                          ))}
                        </Td>
                        <Td><RowActions label={s.name} actions={[
                          { id: 'attach', label: ms.length ? 'Change a meter' : 'Attach a meter', variant: 'secondary' as const, onClick: () => setAttaching(s) },
                        ]} /></Td>
                      </tr>
                    )
                  })}
                </Table>
              )}
            </SectionCard>
          )}
          {tab === 'records' && (
            <SectionCard title="Records and corrections" subtitle="Every subscription. Record on behalf of a seller, or for Aventa's own services.">
              <RecordsTable records={book.records} subs={subChoices(book, names)} canRecord onChanged={() => { void reload() }} />
            </SectionCard>
          )}
          {tab === 'log' && (
            <SectionCard title="Ingest log" subtitle="Each batch sent by a seller, the operator or an integration">
              <IngestLogTable log={log} />
            </SectionCard>
          )}
        </>
      )}
      {attaching && (
        <AttachModal sub={attaching} offers={offers.filter(o => o.product_id === attaching.product_id)}
          onClose={() => setAttaching(null)} onDone={async () => { setAttaching(null); await reload() }} />
      )}
    </div>
  )
}

function AttachModal({ sub, offers, onClose, onDone }: { sub: SubRow; offers: ProductMeter[]; onClose: () => void; onDone: () => Promise<void> }) {
  const meters = [...new Set(offers.map(o => o.meter))]
  const [meter, setMeter] = useState(meters[0] ?? '')
  const [from, setFrom] = useState(firstOfMonth().slice(0, 7))
  const [busy, setBusy] = useState(false)
  const [refused, setRefused] = useState<string | null>(null)
  const save = async () => {
    setBusy(true)
    const r = await attachSubscriptionMeter(sub.id, meter.trim(), { effective_from: `${from}-01` })
    setBusy(false)
    if (!r.ok) { setRefused(r.reason); return }
    toast(`${meter} attached to ${sub.name} from ${monthLabel(`${from}-01`)}`)
    await onDone()
  }
  return (
    <Modal open onClose={onClose} title={`Attach a meter to ${sub.name}`}
      footer={<>
        <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
        <Btn size="sm" onClick={save} disabled={busy || !meter.trim() || !/^\d{4}-\d{2}$/.test(from)}>{busy ? 'Attaching…' : 'Attach'}</Btn>
      </>}>
      <FormField label="Meter" required hint={meters.length ? `Offered on the listing: ${meters.join(', ')}` : 'The listing has no offer; the meter needs a ladder'}>
        <TextInput aria-label="Meter" value={meter} onChange={e => setMeter(e.target.value)} />
      </FormField>
      <FormField label="From the month" required hint="This month or later, as YYYY-MM">
        <TextInput aria-label="From the month" value={from} onChange={e => setFrom(e.target.value)} />
      </FormField>
      {refused && <Callout tone="danger" title="Not attached">{refused}</Callout>}
    </Modal>
  )
}
