/* The parts the seller's and the operator's Usage screens share (spec 32):
   the meter editor, the records table with "Correct…" and "Record usage",
   and the ingest log. Built only from the shared design system. */
import { useMemo, useState } from 'react'
import {
  Table, Td, Id, StatusPill, EmptyState, Modal, FormField, TextInput, Btn, RowActions, toast, fmtDateTime, Select, FilterBar,
} from '../operator/shared'
import { Callout } from '../OnboardingJourney'
import { ladderProblems, monthLabel, priceText, rateLadder, usageNum } from '../../lib/usage'
import type { Offer, Tier } from '../../lib/usage'
import { manualId, recordUsage } from '../../lib/usageRepo'
import type { IngestLog, RecordResult, UsageRecord } from '../../lib/usageRepo'

/* ------------------------------------------------------------ meters -- */

export interface MeterDraft extends Offer { meter: string }

const blankDraft = (currency: string): MeterDraft => ({
  meter: '', label: '', unit: '', currency, included_per_unit: 0, included_fixed: 0,
  tiers: [{ up_to: null, unit_price: 0 }],
})

const toNum = (s: string): number | null => (s.trim() === '' ? null : Number(s))

/** The ladder editor: name, unit, allowance and tiers, checked as they are typed and priced at a sample quantity. */
export function MeterEditor({ title, start, currency, onClose, onSave }: {
  title: string
  start?: MeterDraft | null
  currency: string
  onClose: () => void
  onSave: (d: MeterDraft) => Promise<{ ok: true } | { ok: false; reason: string }>
}) {
  const [d, setD] = useState<MeterDraft>(start ?? blankDraft(currency))
  const [sample, setSample] = useState('100')
  const [busy, setBusy] = useState(false)
  const [refused, setRefused] = useState<string | null>(null)
  const problems = useMemo(() => [
    ...(/^[a-z][a-z0-9_]{0,39}$/.test(d.meter) ? [] : ['A meter\'s name is lower-case letters, digits and underscores, such as data_gb.']),
    ...(d.label.trim() && d.unit.trim() ? [] : ['Give the meter a name buyers read and a unit.']),
    ...ladderProblems(d),
  ], [d])
  const priced = problems.length === 0 ? rateLadder(Number(sample) || 0, d.included_fixed, d.tiers) : null
  const setTier = (i: number, t: Partial<Tier>) => setD({ ...d, tiers: d.tiers.map((x, j) => (j === i ? { ...x, ...t } : x)) })

  const save = async () => {
    setBusy(true)
    const r = await onSave(d)
    setBusy(false)
    if (r.ok) { toast(`${d.label} saved`); onClose() } else setRefused(r.reason)
  }

  return (
    <Modal open onClose={onClose} title={title}
      footer={<>
        <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
        <Btn size="sm" onClick={save} disabled={busy || problems.length > 0}>{busy ? 'Saving…' : 'Save meter'}</Btn>
      </>}>
      <FormField label="Meter" required hint="Its name in records, such as data_gb">
        <TextInput aria-label="Meter" value={d.meter} disabled={!!start} onChange={e => setD({ ...d, meter: e.target.value })} />
      </FormField>
      <FormField label="Name buyers read" required>
        <TextInput aria-label="Name buyers read" value={d.label} onChange={e => setD({ ...d, label: e.target.value })} />
      </FormField>
      <FormField label="Unit" required hint="GB, SMS, minutes">
        <TextInput aria-label="Unit" value={d.unit} onChange={e => setD({ ...d, unit: e.target.value })} />
      </FormField>
      <FormField label="Included per unit of the subscription" hint="Pooled across the subscription; 0 for none">
        <TextInput aria-label="Included per unit" inputMode="decimal" value={String(d.included_per_unit)}
          onChange={e => setD({ ...d, included_per_unit: Number(e.target.value) })} />
      </FormField>
      <FormField label="Included in total" hint="A fixed allowance on top">
        <TextInput aria-label="Included in total" inputMode="decimal" value={String(d.included_fixed)}
          onChange={e => setD({ ...d, included_fixed: Number(e.target.value) })} />
      </FormField>
      <Table headers={['Tier', 'Up to', `Price per unit (${d.currency})`, '']}>
        {d.tiers.map((t, i) => (
          <tr key={i}>
            <Td kind="num">{i + 1}</Td>
            <Td><TextInput aria-label={`Tier ${i + 1} up to`} inputMode="decimal" placeholder="Open"
              value={t.up_to === null ? '' : String(t.up_to)} onChange={e => setTier(i, { up_to: toNum(e.target.value) })} /></Td>
            <Td><TextInput aria-label={`Tier ${i + 1} price`} inputMode="decimal"
              value={String(t.unit_price)} onChange={e => setTier(i, { unit_price: Number(e.target.value) })} /></Td>
            <Td>{d.tiers.length > 1 && (
              <Btn variant="tertiary" size="sm" onClick={() => setD({ ...d, tiers: d.tiers.filter((_, j) => j !== i) })}>Remove</Btn>
            )}</Td>
          </tr>
        ))}
      </Table>
      <Btn variant="secondary" size="sm" onClick={() => setD({ ...d, tiers: [...d.tiers, { up_to: null, unit_price: 0 }] })}>Add a tier</Btn>
      {problems.length > 0 && (
        <Callout tone="warning" title="The ladder is not ready">{problems.join(' ')}</Callout>
      )}
      {priced && (
        <FormField label="Try a quantity beyond the allowance" hint="How a month at this usage would be priced">
          <TextInput aria-label="Sample quantity" inputMode="decimal" value={sample} onChange={e => setSample(e.target.value)} />
        </FormField>
      )}
      {priced && (
        <p className="c-sub">
          {priced.breakdown.length === 0 ? 'Nothing beyond the allowance.' :
            priced.breakdown.map(t => `${usageNum(t.quantity)} ${d.unit} at ${priceText(t.unit_price)}`).join(', ')} · {d.currency} {priced.amount.toFixed(2)}
        </p>
      )}
      {refused && <Callout tone="danger" title="Not saved">{refused}</Callout>}
    </Modal>
  )
}

export function ladderText(m: { tiers: Tier[]; unit: string }): string {
  let from = 0
  return m.tiers.map(t => {
    const s = t.up_to === null ? `beyond ${usageNum(from)}` : `to ${usageNum(t.up_to)}`
    if (t.up_to !== null) from = t.up_to
    return `${s} ${m.unit} at ${priceText(t.unit_price)}`
  }).join(', ')
}

/* ----------------------------------------------------------- records -- */

export interface SubChoice { id: string; name: string; meters: string[] }

/** Records with their state: corrected, a correction, or billed next month. */
export function RecordsTable({ records, subs, canRecord, onChanged }: {
  records: readonly UsageRecord[]
  subs: readonly SubChoice[]
  canRecord: boolean
  onChanged: () => void
}) {
  const [sub, setSub] = useState('all')
  const [meter, setMeter] = useState('all')
  const [month, setMonth] = useState('all')
  const [correcting, setCorrecting] = useState<UsageRecord | null>(null)
  const [adding, setAdding] = useState(false)
  const corrected = new Set(records.map(r => r.corrects).filter(Boolean) as string[])
  const months = [...new Set(records.map(r => r.occurred_on.slice(0, 7)))].sort().reverse()
  const meters = [...new Set(records.map(r => r.meter))].sort()
  const shown = records.filter(r => (sub === 'all' || r.subscription_id === sub) && (meter === 'all' || r.meter === meter)
    && (month === 'all' || r.occurred_on.startsWith(month)))
  const name = (id: string) => subs.find(s => s.id === id)?.name ?? id

  return (
    <>
      <FilterBar ariaLabel="Filter records" summary={`${shown.length} of ${records.length} records`}
        actions={canRecord ? <Btn size="sm" onClick={() => setAdding(true)} disabled={subs.length === 0}>Record usage</Btn> : undefined}>
        <Select aria-label="Subscription" value={sub} onChange={e => setSub(e.target.value)}>
          <option value="all">Every subscription</option>
          {subs.map(s => <option key={s.id} value={s.id}>{s.name}</option>)}
        </Select>
        <Select aria-label="Meter" value={meter} onChange={e => setMeter(e.target.value)}>
          <option value="all">Every meter</option>
          {meters.map(m => <option key={m} value={m}>{m}</option>)}
        </Select>
        <Select aria-label="Month" value={month} onChange={e => setMonth(e.target.value)}>
          <option value="all">Every month</option>
          {months.map(m => <option key={m} value={m}>{monthLabel(`${m}-01`)}</option>)}
        </Select>
      </FilterBar>
      {shown.length === 0 ? <EmptyState message="No records match" /> : (
        <Table headers={['Day', 'Subscription', 'Meter', 'Quantity', 'External id', 'State', 'Actions']}>
          {shown.map(r => (
            <tr key={r.id}>
              <Td kind="date">{r.occurred_on}</Td>
              <Td kind="text" clamp>{name(r.subscription_id)}</Td>
              <Td kind="id">{r.meter}</Td>
              <Td kind="num">{usageNum(r.quantity)}</Td>
              <Td kind="id"><Id>{r.external_id}</Id></Td>
              <Td kind="status">
                {corrected.has(r.id) ? <StatusPill status="closed" label="Corrected" />
                  : r.corrects ? <StatusPill status="open" label="Correction" /> : <StatusPill status="active" label="Counts" />}
                {r.late && <> <StatusPill status="pending" label="Billed next month" /></>}
                {r.reason && <div className="c-sub">{r.reason}</div>}
              </Td>
              <Td>
                <RowActions label={r.external_id} actions={[
                  !corrected.has(r.id) && { id: 'correct', label: 'Correct…', variant: 'secondary' as const, onClick: () => setCorrecting(r) },
                ]} />
              </Td>
            </tr>
          ))}
        </Table>
      )}
      {correcting && <CorrectModal record={correcting} onClose={() => setCorrecting(null)} onDone={() => { setCorrecting(null); onChanged() }} />}
      {adding && <RecordModal subs={subs} onClose={() => setAdding(false)} onDone={() => { setAdding(false); onChanged() }} />}
    </>
  )
}

function answer(results: RecordResult[]): { ok: boolean; text: string } {
  const r = results[0]
  if (!r) return { ok: false, text: 'Nothing came back.' }
  if (r.status === 'refused') return { ok: false, text: r.reason ?? 'Refused.' }
  if (r.status === 'duplicate') return { ok: true, text: 'Already on file; nothing was written.' }
  return { ok: true, text: r.billed_next_month ? 'Recorded. Its month is already billed, so it is billed next month.' : 'Recorded.' }
}

/** "Correct…": the true figure for the day, with a required reason. */
export function CorrectModal({ record, onClose, onDone }: { record: UsageRecord; onClose: () => void; onDone: () => void }) {
  const [qty, setQty] = useState(String(record.quantity))
  const [reason, setReason] = useState('')
  const [busy, setBusy] = useState(false)
  const [refused, setRefused] = useState<string | null>(null)
  const ready = reason.trim().length > 0 && qty.trim() !== '' && Number(qty) >= 0
  const send = async () => {
    setBusy(true)
    const r = await recordUsage([{ corrects: record.id, quantity: Number(qty), reason: reason.trim(), external_id: manualId('corr') }])
    setBusy(false)
    if (!r.ok) { setRefused(r.reason); return }
    const a = answer(r.results)
    if (!a.ok) { setRefused(a.text); return }
    toast(a.text)
    onDone()
  }
  return (
    <Modal open onClose={onClose} title={`Correct ${record.external_id}`}
      footer={<>
        <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
        <Btn size="sm" onClick={send} disabled={!ready || busy}>{busy ? 'Sending…' : 'Send the correction'}</Btn>
      </>}>
      <p className="c-sub">{record.meter} on {record.occurred_on}: {usageNum(record.quantity)} on file. The correction replaces it; 0 cancels it.</p>
      <FormField label="The true quantity" required>
        <TextInput aria-label="The true quantity" inputMode="decimal" value={qty} onChange={e => setQty(e.target.value)} />
      </FormField>
      <FormField label="Reason" required hint="Kept with the record, and shown to the buyer">
        <TextInput aria-label="Reason" value={reason} onChange={e => setReason(e.target.value)} />
      </FormField>
      {refused && <Callout tone="danger" title="Refused">{refused}</Callout>}
    </Modal>
  )
}

/** "Record usage": one record, typed in. */
export function RecordModal({ subs, onClose, onDone }: { subs: readonly SubChoice[]; onClose: () => void; onDone: () => void }) {
  const [sub, setSub] = useState(subs[0]?.id ?? '')
  const meters = subs.find(s => s.id === sub)?.meters ?? []
  const [meter, setMeter] = useState(meters[0] ?? '')
  const [day, setDay] = useState(new Date().toISOString().slice(0, 10))
  const [qty, setQty] = useState('')
  const [busy, setBusy] = useState(false)
  const [refused, setRefused] = useState<string | null>(null)
  const send = async () => {
    setBusy(true)
    const r = await recordUsage([{ subscription_id: sub, meter: meter || meters[0], occurred_on: day, quantity: Number(qty), external_id: manualId() }])
    setBusy(false)
    if (!r.ok) { setRefused(r.reason); return }
    const a = answer(r.results)
    if (!a.ok) { setRefused(a.text); return }
    toast(a.text)
    onDone()
  }
  return (
    <Modal open onClose={onClose} title="Record usage"
      footer={<>
        <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
        <Btn size="sm" onClick={send} disabled={busy || !sub || qty.trim() === ''}>{busy ? 'Sending…' : 'Record'}</Btn>
      </>}>
      <FormField label="Subscription" required>
        <Select aria-label="Subscription to record" value={sub} onChange={e => { setSub(e.target.value); setMeter('') }}>
          {subs.map(s => <option key={s.id} value={s.id}>{s.name}</option>)}
        </Select>
      </FormField>
      <FormField label="Meter" required>
        <Select aria-label="Meter to record" value={meter || meters[0] || ''} onChange={e => setMeter(e.target.value)}>
          {meters.map(m => <option key={m} value={m}>{m}</option>)}
        </Select>
      </FormField>
      <FormField label="Day" required>
        <TextInput aria-label="Day" type="date" value={day} onChange={e => setDay(e.target.value)} />
      </FormField>
      <FormField label="Quantity" required>
        <TextInput aria-label="Quantity" inputMode="decimal" value={qty} onChange={e => setQty(e.target.value)} />
      </FormField>
      {refused && <Callout tone="danger" title="Refused">{refused}</Callout>}
    </Modal>
  )
}

/* -------------------------------------------------------- ingest log -- */

export function IngestLogTable({ log }: { log: readonly IngestLog[] }) {
  if (log.length === 0) return <EmptyState message="No batches have been sent yet" />
  return (
    <Table headers={['When', 'From', 'Received', 'Accepted', 'Duplicate', 'Refused', 'Why refused']}>
      {log.map(l => (
        <tr key={l.id}>
          <Td kind="date">{fmtDateTime(l.called_at)}</Td>
          <Td kind="text" clamp>{l.called_by}</Td>
          <Td kind="num">{l.received}</Td>
          <Td kind="num">{l.accepted}</Td>
          <Td kind="num">{l.duplicate}</Td>
          <Td kind="num">{l.refused}</Td>
          <Td kind="text">{(l.refusals ?? []).slice(0, 3).map(r => `${r.external_id ?? `#${r.index}`}: ${r.reason}`).join(' · ')}</Td>
        </tr>
      ))}
    </Table>
  )
}
