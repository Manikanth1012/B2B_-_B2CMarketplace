import { useMemo, useState } from 'react'
import { Pencil, Archive } from 'lucide-react'
import { Drawer } from '../ui/Drawer'
import { StatusBadge } from '../ui/StatusBadge'
import { Callout } from '../OnboardingJourney'
import {
  SectionCard, Btn, FormField, TextInput, TextArea, Select, Table, Td, EmptyState, RowActions, FieldRow,
  Modal, toast,
} from './shared'
import { savePlaceholder, retirePlaceholder } from '../../lib/notificationRepo'
import type { PlaceholderBook } from '../../lib/notificationRepo'
import type { NotificationEvent, Rule, Template } from '../../lib/notifications'
import type { RuleStep } from '../../lib/remindersRepo'
import {
  BLANK_DRAFT, FORMAT_LABEL, PERSONAL_LABEL, SOURCE_LABEL, formatSample, isLive, isPersonal, retireBlock, toDraft,
  validateDraft,
} from '../../lib/placeholders'
import type { Placeholder, PlaceholderDraft, PlaceholderFormat, PlaceholderSource, PersonalData, WordingRef } from '../../lib/placeholders'

/* Notifications > Placeholders (spec 26): every {key} a template may use, what
   fills it and which events provide it. Writes go through the database's two
   functions; before the migration the list is today's fixed keys, read only. */

/** The live wording, by name: a rule's own on a rule that is on, a step's on a step that is on of a rule that is on. */
export function liveWording(rules: readonly Rule[], templates: readonly Template[], steps: readonly RuleStep[]): WordingRef[] {
  const on = new Map(rules.filter(r => r.enabled).map(r => [r.id, r]))
  const own = templates.flatMap(t => {
    const r = on.get(t.rule_id)
    return r ? [{ id: t.id, label: `${r.name} (${t.kind_id})`, text: `${t.subject} ${t.body}` }] : []
  })
  const stepped = steps.filter(s => s.enabled && on.has(s.rule_id)).flatMap(s =>
    s.templates.map(t => ({
      id: t.id, label: `${on.get(s.rule_id)?.name ?? s.rule_id} (step ${s.offset_days}, ${t.kind_id})`, text: `${t.subject} ${t.body}`,
    })))
  return [...own, ...stepped]
}

export function PlaceholdersTab({ cat, events, wording, currency = 'USD', adding, onAddClose, onReload }: {
  cat: PlaceholderBook
  events: readonly NotificationEvent[]
  wording: readonly WordingRef[]
  /** The currency a money sample is shown in (the reporting currency). */
  currency?: string
  adding: boolean
  onAddClose: () => void
  onReload: () => Promise<void>
}) {
  const [editing, setEditing] = useState<Placeholder | null>(null)
  const [retiring, setRetiring] = useState<Placeholder | null>(null)
  const [why, setWhy] = useState('')
  const [retireBusy, setRetireBusy] = useState(false)
  const eventName = useMemo(() => new Map(events.map(e => [e.id, e.label])), [events])
  const rows = [...cat.placeholders].sort((a, b) => Number(!isLive(a)) - Number(!isLive(b)) || a.key.localeCompare(b.key))
  /* Before the migration the rows are the fallback; after a failed read they are the fallback
     too, and saving over them would overwrite real rows. Read only either way. */
  const readOnly = cat.missing || !!cat.error

  const closeRetire = () => { setRetiring(null); setWhy('') }
  const retire = async () => {
    if (!retiring || !why.trim()) return
    setRetireBusy(true)
    const res = await retirePlaceholder(retiring.key, why.trim())
    setRetireBusy(false)
    toast(res.ok ? res.note ?? 'Retired' : res.reason, res.ok ? 'success' : 'error')
    if (res.ok) { closeRetire(); await onReload() }
  }

  return (
    <div className="op-rules">
      {cat.missing && (
        <Callout tone="info" title="Placeholders are not managed here yet">
          These are the keys the editor has always known. Apply the placeholder migration to add, edit and retire them.
        </Callout>
      )}
      {cat.error && <Callout tone="danger" title="The catalogue did not load">{cat.error}</Callout>}
      <Callout tone="info" title="A key never changes once it exists">
        Templates hold a key as text, so it can be retired but not renamed. A retired key cannot go into new wording,
        and cannot be retired while wording that is switched on still uses it.
      </Callout>

      <SectionCard title={`${rows.length} placeholders`} subtitle="What a template can say between braces, and what fills it.">
        {rows.length === 0 ? <EmptyState message="No placeholders yet." /> : (
          <Table headers={['Placeholder', 'Source', 'Events', 'Personal data', 'Sample', 'Actions']}>
            {rows.map(p => {
              const block = retireBlock(p, wording)
              return (
                <tr key={p.key}>
                  <Td kind="text">
                    <strong>{`{${p.key}}`}</strong> {p.label !== p.key && <span>{p.label}</span>}
                    {!isLive(p) && <> <StatusBadge tone="neutral">Retired</StatusBadge></>}
                  </Td>
                  <Td kind="text">{SOURCE_LABEL[p.source]}</Td>
                  <Td kind="text">
                    {p.events.length === 0 ? 'Every event' : (
                      <span className="op-rules__chips">
                        {p.events.slice(0, 3).map(id => <StatusBadge key={id} tone="neutral" icon={null}>{eventName.get(id) ?? id}</StatusBadge>)}
                        {p.events.length > 3 && <StatusBadge tone="neutral" icon={null}>{`+${p.events.length - 3} more`}</StatusBadge>}
                      </span>
                    )}
                  </Td>
                  <Td kind="status">
                    {isPersonal(p) ? <StatusBadge tone="warning">Contains personal data</StatusBadge> : '—'}
                  </Td>
                  <Td kind="text">{formatSample(p, currency)}</Td>
                  <Td>
                    <RowActions label={`{${p.key}}`} actions={[
                      readOnly || !isLive(p) ? null
                        : { id: 'edit', label: 'Edit', variant: 'secondary', icon: <Pencil size={12} />, srOnly: `{${p.key}}`, onClick: () => setEditing(p) },
                      readOnly || !isLive(p) ? null
                        : { id: 'retire', label: 'Retire', variant: 'danger', icon: <Archive size={12} />, srOnly: `{${p.key}}`,
                            disabled: block !== null, title: block ?? undefined, onClick: () => setRetiring(p) },
                    ]} />
                    {block && isLive(p) && !readOnly && <div className="sr-only">{`Cannot retire {${p.key}}: ${block}`}</div>}
                  </Td>
                </tr>
              )
            })}
          </Table>
        )}
      </SectionCard>

      {(adding || editing) && (
        <PlaceholderDrawer key={editing?.key ?? 'new'} existing={cat.placeholders} events={events} placeholder={editing}
          onClose={() => { setEditing(null); onAddClose() }}
          onSaved={async () => { setEditing(null); onAddClose(); await onReload() }} />
      )}
      <Modal open={retiring !== null} onClose={closeRetire} title={`Retire {${retiring?.key ?? ''}}?`}
        footer={<>
          <Btn variant="secondary" size="sm" onClick={closeRetire}>Cancel</Btn>
          <Btn variant="danger" size="sm" onClick={() => { void retire() }} disabled={retireBusy || !why.trim()}>
            {retireBusy ? 'Retiring…' : 'Retire'}
          </Btn>
        </>}>
        <p className="c-modal__message">
          It stays on record but can no longer be used in new wording. This cannot be undone here.
        </p>
        {retiring?.source === 'fixed' && (
          <Callout tone="warning" title="A fixed value stops being filled in">
            Once retired, {`{${retiring.key}}`} is no longer filled in, including by the nightly reminders: anything
            still written with it would be sent as written.
          </Callout>
        )}
        <FormField label="Why is it being retired?" required>
          <TextArea rows={2} value={why} onChange={e => setWhy(e.target.value)} />
        </FormField>
      </Modal>
    </div>
  )
}

const SOURCES: PlaceholderSource[] = ['event', 'recipient', 'fixed']
const FORMATS: PlaceholderFormat[] = ['text', 'date', 'money', 'number', 'link']
const PERSONAL: PersonalData[] = ['none', 'pi', 'pii']

function PlaceholderDrawer({ existing, events, placeholder, onClose, onSaved }: {
  existing: readonly Placeholder[]
  events: readonly NotificationEvent[]
  placeholder: Placeholder | null
  onClose: () => void
  onSaved: () => Promise<void>
}) {
  const isNew = placeholder === null
  const [d, setD] = useState<PlaceholderDraft>(placeholder ? toDraft(placeholder) : BLANK_DRAFT)
  const [busy, setBusy] = useState(false)
  const [problem, setProblem] = useState<string | null>(null)
  const check = validateDraft(d, existing, isNew)
  const patch = (p: Partial<PlaceholderDraft>) => { setD(x => ({ ...x, ...p })); setProblem(null) }
  const flip = (id: string) => patch({ events: d.events.includes(id) ? d.events.filter(e => e !== id) : [...d.events, id] })

  const submit = async () => {
    setBusy(true)
    const res = await savePlaceholder(d)
    setBusy(false)
    if (!res.ok) { setProblem(res.reason); return }
    toast(res.note ?? 'Saved', 'success')
    await onSaved()
  }

  return (
    <Drawer open onClose={onClose} title={isNew ? 'Add a placeholder' : `Edit {${d.key}}`}
      description="What a template writes between braces, and what fills it."
      footer={<>
        <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
        <Btn size="sm" onClick={() => { void submit() }} disabled={busy || !check.ok}>{busy ? 'Saving…' : 'Save'}</Btn>
      </>}>
      <FormField label="Key" required hint="Lower-case words joined by underscores. It cannot be changed later.">
        <TextInput value={d.key} disabled={!isNew} onChange={e => patch({ key: e.target.value })} />
      </FormField>
      <FormField label="Label" required>
        <TextInput value={d.label} onChange={e => patch({ label: e.target.value })} />
      </FormField>
      <FormField label="Description">
        <TextArea rows={2} value={d.description} onChange={e => patch({ description: e.target.value })} />
      </FormField>
      <FieldRow className="c-field-row--form">
        <FormField label="Filled by" compact>
          <Select value={d.source} onChange={e => patch({ source: e.target.value as PlaceholderSource })}>
            {SOURCES.map(s => <option key={s} value={s}>{SOURCE_LABEL[s]}</option>)}
          </Select>
        </FormField>
        <FormField label="Format" compact>
          <Select value={d.format} onChange={e => patch({ format: e.target.value as PlaceholderFormat })}>
            {FORMATS.map(f => <option key={f} value={f}>{FORMAT_LABEL[f]}</option>)}
          </Select>
        </FormField>
      </FieldRow>
      {d.source === 'fixed' && (
        <FormField label="Fixed value" required hint="Every message gets this wherever the key is used.">
          <TextInput value={d.fixed_value} onChange={e => patch({ fixed_value: e.target.value })} />
        </FormField>
      )}
      {d.source !== 'fixed' && (
        <FormField label="Sample" required hint="What the preview shows.">
          <TextInput value={d.sample} onChange={e => patch({ sample: e.target.value })} />
        </FormField>
      )}
      <FormField label="Personal data">
        <Select value={d.personal} onChange={e => patch({ personal: e.target.value as PersonalData })}>
          {PERSONAL.map(p => <option key={p} value={p}>{PERSONAL_LABEL[p]}</option>)}
        </Select>
      </FormField>
      <FormField label="Provided by" hint={d.events.length === 0 ? 'No event picked: every event provides it.' : `${d.events.length} picked.`}>
        <div className="op-rules__chipset">
          {events.map(e => (
            <Btn key={e.id} variant={d.events.includes(e.id) ? 'primary' : 'secondary'} size="sm"
              aria-pressed={d.events.includes(e.id)} onClick={() => flip(e.id)}>{e.label}</Btn>
          ))}
        </div>
      </FormField>
      {!check.ok && <Callout tone="danger" title="Not saved yet">{check.reason}</Callout>}
      {problem && <p role="alert" className="op-rules__refused">Not saved: {problem}</p>}
    </Drawer>
  )
}
