/* Seller › Usage (spec 32): the usage offer on each of your listings, the
   records you have sent with "Correct…" and "Record usage", and the batches
   your integration sent with what was refused. Before the migration the
   screen says usage billing is not switched on yet. */
import { useCallback, useEffect, useState } from 'react'
import { PageHeader, SectionCard, Table, Td, EmptyState, RowActions, Btn } from '../operator/shared'
import { Tabs } from '../ui/Tabs'
import { Callout } from '../OnboardingJourney'
import { usageNum } from '../../lib/usage'
import {
  loadIngestLog, loadListings, loadProductMeters, loadUsageBook, saveProductMeter, subChoices,
} from '../../lib/usageRepo'
import type { IngestLog, Listing, ProductMeter, UsageBook } from '../../lib/usageRepo'
import { IngestLogTable, MeterEditor, RecordsTable, ladderText } from '../usage/UsagePieces'
import type { MeterDraft } from '../usage/UsagePieces'

type Tab = 'meters' | 'records' | 'log'

export function PartnerUsage({ partnerId }: { partnerId: string }) {
  const [tab, setTab] = useState<Tab>('meters')
  const [book, setBook] = useState<UsageBook | null>(null)
  const [offers, setOffers] = useState<ProductMeter[]>([])
  const [listings, setListings] = useState<Listing[]>([])
  const [log, setLog] = useState<IngestLog[]>([])
  const [editing, setEditing] = useState<{ listing: Listing; start: MeterDraft | null } | null>(null)

  const reload = useCallback(async () => {
    const [b, o, l, g] = await Promise.all([loadUsageBook(), loadProductMeters(), loadListings(partnerId), loadIngestLog()])
    setBook(b)
    setOffers((o ?? []).filter(m => m.partner_id === partnerId))
    setListings(l)
    setLog(g ?? [])
  }, [partnerId])
  useEffect(() => { void reload() }, [reload])

  if (!book) return <div style={{ textAlign: 'center', padding: '40px' }}><div className="spinner" style={{ margin: '0 auto' }} /></div>

  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: '20px' }}>
      <PageHeader title="Usage" description="Price what your buyers use, send what they used, and correct a figure." />
      {!book.available ? (
        <Callout tone="info" title="Usage billing is not switched on yet">
          The marketplace has not turned on metered billing on this database. Your listings bill as they always have.
        </Callout>
      ) : (
        <>
          <Tabs ariaLabel="Usage" value={tab} onChange={v => setTab(v as Tab)} tabs={[
            { id: 'meters', label: 'Meters', count: offers.length },
            { id: 'records', label: 'Records', count: book.records.length },
            { id: 'log', label: 'Ingest log', count: log.length },
          ]} />
          {tab === 'meters' && (
            <SectionCard title="Meters on your listings" subtitle="An allowance, then graduated tiers. A signed subscription keeps its own copy, so a change here prices new contracts only.">
              {listings.length === 0 ? <EmptyState message="You have no listings yet" /> : (
                <Table headers={['Listing', 'Meter', 'Included', 'Ladder', 'Actions']}>
                  {listings.flatMap(l => {
                    const mine = offers.filter(o => o.product_id === l.id)
                    const add = { id: 'add', label: 'Add a meter', variant: 'secondary' as const, onClick: () => setEditing({ listing: l, start: null }) }
                    if (mine.length === 0) {
                      return [(
                        <tr key={l.id}>
                          <Td kind="text">{l.name}</Td>
                          <Td kind="text" colSpan={3}>No usage offer — billed flat</Td>
                          <Td><RowActions label={l.name} actions={[add]} /></Td>
                        </tr>
                      )]
                    }
                    return mine.map(o => (
                      <tr key={o.id}>
                        <Td kind="text">{l.name}</Td>
                        <Td kind="text">{o.label}<div className="c-sub">{o.meter} · {o.currency}</div></Td>
                        <Td kind="text">{usageNum(o.included_per_unit)} {o.unit} per unit{o.included_fixed ? ` + ${usageNum(o.included_fixed)} ${o.unit}` : ''}</Td>
                        <Td kind="text">{ladderText(o)}</Td>
                        <Td><RowActions label={`${l.name} ${o.label}`} actions={[
                          { id: 'edit', label: 'Edit', variant: 'secondary' as const, onClick: () => setEditing({ listing: l, start: { ...o } }) },
                          add,
                        ]} /></Td>
                      </tr>
                    ))
                  })}
                </Table>
              )}
            </SectionCard>
          )}
          {tab === 'records' && (
            <SectionCard title="Records" subtitle="What you sent, by day. A correction replaces the record it names; a record for a month already billed is billed next month.">
              <RecordsTable records={book.records} subs={subChoices(book)} canRecord onChanged={() => { void reload() }} />
            </SectionCard>
          )}
          {tab === 'log' && (
            <SectionCard title="Ingest log" subtitle="Each batch your integration sent, and why anything was refused">
              <IngestLogTable log={log} />
            </SectionCard>
          )}
        </>
      )}
      {editing && (
        <MeterEditor title={`${editing.start ? 'Edit' : 'Add'} a meter on ${editing.listing.name}`} start={editing.start}
          currency={editing.start?.currency ?? editing.listing.currency ?? 'USD'}
          onClose={() => setEditing(null)}
          onSave={async d => {
            const r = await saveProductMeter(editing.listing.id, d.meter, {
              label: d.label, unit: d.unit, currency: d.currency, included_per_unit: d.included_per_unit,
              included_fixed: d.included_fixed, tiers: d.tiers,
            })
            if (r.ok) await reload()
            return r.ok ? { ok: true } : r
          }} />
      )}
      <Btn variant="tertiary" size="sm" onClick={() => { void reload() }}>Refresh</Btn>
    </div>
  )
}
