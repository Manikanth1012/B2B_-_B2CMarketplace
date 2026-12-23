/* Billing › Usage this month (spec 32): one card per meter on the metered
   subscriptions this person can see (spec 31's unit scope decides which),
   used against included, the estimate to date and the last record received.
   Each opens a drawer with the month's records by day and the corrections with
   their reasons. Before the migration there is no section at all. */
import { useEffect, useState } from 'react'
import { SectionCard, Table, Td, StatusPill, EmptyState, fmtDateTime } from '../operator/shared'
import { KpiCard, KpiRow } from '../ui/KpiCard'
import { Drawer } from '../ui/Drawer'
import { ColumnChart } from '../ui/charts'
import { Callout } from '../OnboardingJourney'
import { useMarket } from '../../lib/MarketContext'
import { loadUsageBook, loadUsageToDate } from '../../lib/usageRepo'
import type { RunningMeter, UsageBook, UsageRecord } from '../../lib/usageRepo'
import { usageNum, usedPct } from '../../lib/usage'

export interface MeteredSub { id: string; name: string; seller: string }

interface Card { sub: MeteredSub; m: RunningMeter }

const monthStart = (d = new Date()) => `${d.toISOString().slice(0, 7)}-01`

export function UsageThisMonth({ subscriptions }: { subscriptions: readonly MeteredSub[] }) {
  const { fmtIn } = useMarket()
  const [book, setBook] = useState<UsageBook | null>(null)
  const [cards, setCards] = useState<Card[]>([])
  const [open, setOpen] = useState<Card | null>(null)
  const ids = subscriptions.map(s => s.id).join(',')

  useEffect(() => {
    let live = true
    void (async () => {
      const b = await loadUsageBook({ subscriptionIds: ids ? ids.split(',') : [], since: monthStart() })
      if (!live) return
      setBook(b)
      if (!b.available) return
      const metered = subscriptions.filter(s => b.meters.some(m => m.subscription_id === s.id))
      const out: Card[] = []
      for (const s of metered) {
        const run = await loadUsageToDate(s.id)
        for (const m of run ?? []) out.push({ sub: s, m })
      }
      if (live) setCards(out)
    })()
    return () => { live = false }
  }, [ids])

  if (!book || !book.available) return null
  if (!book.meters.length) return null

  return (
    <SectionCard title="Usage this month" subtitle="Running usage on your metered subscriptions. An estimate until the month is rated on the 1st.">
      {cards.length === 0 ? <EmptyState message="No usage has been recorded this month yet" /> : (
        <KpiRow label="Usage this month">
          {cards.map(c => {
            const pct = usedPct(c.m.used, c.m.included)
            return (
              <KpiCard key={`${c.sub.id}-${c.m.meter}`} variant="ops" label={`${c.sub.name} · ${c.m.label}`}
                value={`${usageNum(c.m.used)} ${c.m.unit}`}
                unit={c.m.included > 0 ? `of ${usageNum(c.m.included)} included` : undefined}
                status={pct === null ? undefined : `${pct}% of the allowance`}
                tone={pct !== null && pct > 100 ? 'warning' : undefined}
                context={`Estimated ${fmtIn(c.m.estimate, c.m.currency)} so far · last record ${c.m.last_received ? fmtDateTime(c.m.last_received) : 'none yet'}`}
                link={{ label: 'Records', onClick: () => setOpen(c), srOnly: `for ${c.sub.name} ${c.m.label}` }} />
            )
          })}
        </KpiRow>
      )}
      {open && <UsageDrawer card={open} records={book.records} onClose={() => setOpen(null)} />}
    </SectionCard>
  )
}

/** The records behind one meter this month, by day, and the corrections with their reasons. */
export function UsageDrawer({ card, records, onClose }: { card: Card; records: readonly UsageRecord[]; onClose: () => void }) {
  const mine = records.filter(r => r.subscription_id === card.sub.id && r.meter === card.m.meter)
  const corrected = new Set(mine.map(r => r.corrects).filter(Boolean) as string[])
  const effective = mine.filter(r => !corrected.has(r.id))
  const byDay = new Map<string, number>()
  for (const r of effective) byDay.set(r.occurred_on, (byDay.get(r.occurred_on) ?? 0) + r.quantity)
  const days = [...byDay.entries()].sort(([a], [b]) => a.localeCompare(b))
  const corrections = mine.filter(r => r.corrects)
  const late = mine.filter(r => r.late)
  return (
    <Drawer open onClose={onClose} title={`${card.sub.name} · ${card.m.label}`}
      description={`${usageNum(card.m.used)} ${card.m.unit} this month from ${card.sub.seller}`}>
      {days.length === 0 ? <EmptyState message="No records this month" /> : (
        <ColumnChart label={`${card.m.label} by day`} yLabel={card.m.unit} xLabel="Day"
          format={v => `${usageNum(v)} ${card.m.unit}`} tickFormat={v => usageNum(v)}
          data={days.map(([d, v]) => ({ label: d.slice(8), value: v }))} />
      )}
      {late.length > 0 && (
        <Callout tone="info" title="Billed next month">
          {late.length} record{late.length === 1 ? '' : 's'} arrived after {late.length === 1 ? 'its' : 'their'} month was billed, so {late.length === 1 ? 'it is' : 'they are'} billed next month as an adjustment.
        </Callout>
      )}
      <h3 className="c-subhead">Corrections</h3>
      {corrections.length === 0 ? <EmptyState message="Nothing has been corrected" /> : (
        <Table headers={['Day', 'Now', 'Reason', 'By']}>
          {corrections.map(r => (
            <tr key={r.id}>
              <Td kind="date">{r.occurred_on}</Td>
              <Td kind="num">{usageNum(r.quantity)} {card.m.unit}</Td>
              <Td kind="text">{r.reason}{r.late && <> <StatusPill status="pending" label="Billed next month" /></>}</Td>
              <Td kind="text" clamp>{r.recorded_by}</Td>
            </tr>
          ))}
        </Table>
      )}
    </Drawer>
  )
}
