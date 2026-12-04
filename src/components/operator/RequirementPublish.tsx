import { useEffect, useState } from 'react'
import { StatusBadge } from '../ui/StatusBadge'
import { Toggle } from '../ui/Toggle'
import { Callout } from '../OnboardingJourney'
import { Btn, FormField, Modal, SectionCard, Table, Td, TextArea, TextInput } from './shared'
import { requirementOf } from '../../lib/onboardingRequirements'
import type {
  ApplicantDocument, ApplicantView, FieldChange, RequirementDocument, VersionDiff,
} from '../../lib/onboardingRequirements'
import type { PublishResult } from '../../lib/onboardingRequirementsRepo'

/* What a draft changes, what an applicant would see, and publishing it
   (spec 21). Publishing takes effect the day it is done: the database sets
   effective_from to today. */

/* ----------------------------------------------------------------- badges -- */

/** Required / Conditional / Optional, Sensitive and Valid N months, as words. */
export function DocumentBadges({ doc }: { doc: Pick<RequirementDocument, 'required' | 'condition' | 'sensitive' | 'validity_months'> }) {
  const r = requirementOf(doc)
  return (
    <span className="op-req__badges">
      {r === 'required' && <StatusBadge tone="info">Required</StatusBadge>}
      {r === 'conditional' && <StatusBadge tone="warning">Conditional: {doc.condition}</StatusBadge>}
      {r === 'optional' && <StatusBadge tone="neutral">Optional</StatusBadge>}
      {doc.sensitive && <StatusBadge tone="danger">Sensitive</StatusBadge>}
      {doc.validity_months ? <StatusBadge tone="neutral">Valid {doc.validity_months} month{doc.validity_months === 1 ? '' : 's'}</StatusBadge> : null}
    </span>
  )
}

/* ------------------------------------------------------------------- diff -- */

const FIELD: Record<string, string> = {
  name: 'Name', purpose: 'Purpose', owner: 'Who acts', decided_by: 'Decided by', is_gate: 'Gate',
  target_days: 'Target days', dual_control: 'Dual control', waivable: 'Waivable', sort_order: 'Order',
  label: 'Label', applicant_note: 'Note', regulatory_reference: 'Regulatory reference', required: 'Required',
  condition: 'Condition', validity_months: 'Valid (months)', accepted_types: 'File types', max_mb: 'Largest file (MB)',
  sensitive: 'Sensitive', unlocks: 'Unlocks',
}

const shown = (v: unknown): string => {
  if (v === null || v === undefined || v === '') return 'none'
  if (typeof v === 'boolean') return v ? 'yes' : 'no'
  if (Array.isArray(v)) return v.join(', ')
  return String(v)
}

const changeText = (changes: FieldChange[]) =>
  changes.map(c => `${FIELD[c.field] ?? c.field}: ${shown(c.before)} → ${shown(c.after)}`).join('; ')

/** A diff as a table; a required document newly asked of everyone is flagged. */
export function DiffTable({ diff, against, stepName }: {
  diff: VersionDiff
  /** "version 3 (published)", "Default". */
  against: string
  stepName: (key: string) => string
}) {
  if (diff.same) return <p className="op-req__sub">No changes against {against}.</p>
  const rows: { id: string; change: string; item: string; step: string; detail: string; requiredAdded: boolean }[] = []
  for (const s of diff.steps.added) rows.push({ id: `sa-${s.key}`, change: 'Step added', item: s.name, step: '', detail: '', requiredAdded: false })
  for (const s of diff.steps.removed) rows.push({ id: `sr-${s.key}`, change: 'Step removed', item: s.name, step: '', detail: '', requiredAdded: false })
  for (const s of diff.steps.changed) {
    rows.push({
      id: `sc-${s.key}`, change: 'Step changed', item: s.name, step: '',
      detail: [changeText(s.changes), s.tasksChanged ? 'Tasks changed' : ''].filter(Boolean).join('; '), requiredAdded: false,
    })
  }
  for (const d of diff.documents.added) rows.push({ id: `da-${d.key}`, change: 'Document added', item: d.label, step: stepName(d.step), detail: '', requiredAdded: d.requiredAdded })
  for (const d of diff.documents.removed) {
    rows.push({ id: `dr-${d.key}`, change: 'Document removed', item: d.label, step: stepName(d.step), detail: 'No longer asked; evidence already given is kept.', requiredAdded: false })
  }
  for (const d of diff.documents.changed) {
    rows.push({
      id: `dc-${d.key}`, change: 'Document changed', item: d.label, step: stepName(d.step),
      detail: [d.movedFrom ? `Moved from ${stepName(d.movedFrom)}` : '', changeText(d.changes)].filter(Boolean).join('; '),
      requiredAdded: d.requiredAdded,
    })
  }
  const added = rows.filter(r => r.requiredAdded).length
  return (
    <>
      <p className="op-req__sub">
        {rows.length} change{rows.length === 1 ? '' : 's'} against {against}
        {added > 0 && <> · <strong className="op-req__flag">{added} required document{added === 1 ? '' : 's'} added</strong></>}
      </p>
      <Table headers={['Change', 'Item', 'Step', 'Detail']}>
        {rows.map(r => (
          <tr key={r.id} className={r.requiredAdded ? 'op-req__row--flag' : undefined}>
            <Td kind="status">{r.change}</Td>
            <Td>
              {r.item}
              {r.requiredAdded && <> <StatusBadge tone="warning">Required added</StatusBadge></>}
            </Td>
            <Td>{r.step || '—'}</Td>
            <Td clamp title={r.detail}>{r.detail || '—'}</Td>
          </tr>
        ))}
      </Table>
    </>
  )
}

/* ------------------------------------------------- what an applicant sees -- */

function PreviewDocument({ d }: { d: ApplicantDocument }) {
  return (
    <li className="op-req__pv-doc">
      <span className="op-req__pv-label">{d.label}</span>{' '}
      <span className="op-req__sub">
        {d.requirement === 'required' ? 'required' : d.requirement === 'conditional' ? `conditional: ${d.condition}` : 'only if it applies'}
        {' · '}{d.accepts}, up to {d.maxMb} MB{d.unlocks ? ` · unlocks ${d.unlocks}` : ''}
      </span>
      {d.note && <span className="op-req__pv-note">{d.note}</span>}
    </li>
  )
}

/** The application form a draft describes, as an applicant in the market would see it. */
export function ApplicantPreview({ view }: { view: ApplicantView }) {
  return (
    <SectionCard title={view.title}
      subtitle={`${view.requiredCount} required · ${view.conditionalCount} conditional · ${view.optionalCount} optional${view.targetDays ? ` · ${view.targetDays} target days` : ''}`}>
      <div className="op-req__pad">
        {view.audience === 'shopper' ? (
          view.documents.length === 0
            ? <p className="op-req__sub">A shopper is asked for no documents.</p>
            : <ul className="op-req__pv-list">{view.documents.map(d => <PreviewDocument key={d.key} d={d} />)}</ul>
        ) : (
          <ol className="op-req__pv-steps">
            {view.steps.map(s => (
              <li key={s.key}>
                <span className="op-req__pv-label">{s.name}</span>{' '}
                <span className="op-req__sub">{s.actor} · {s.isGate ? `${s.targetDays} days` : 'diary entry'}</span>
                {s.purpose && <span className="op-req__pv-note">{s.purpose}</span>}
                {s.documents.length > 0 && <ul className="op-req__pv-list">{s.documents.map(d => <PreviewDocument key={d.key} d={d} />)}</ul>}
              </li>
            ))}
          </ol>
        )}
      </div>
    </SectionCard>
  )
}

/* ---------------------------------------------------------------- publish -- */

export function PublishModal({ open, version, replaces, audienceLabel, marketLabel, isDefault, repaper, onClose, onPublish, onDone }: {
  open: boolean
  version: number
  /** The published version this one retires, if any. */
  replaces: number | null
  audienceLabel: string
  marketLabel: string
  isDefault: boolean
  /** Required documents new or changed against what approved accounts were asked. */
  repaper: { key: string; label: string }[]
  onClose: () => void
  onPublish: (note: string, applyToExisting: boolean, deadlineDays: number) => Promise<{ ok: true; value: PublishResult } | { ok: false; error: string }>
  onDone: () => void
}) {
  const [note, setNote] = useState('')
  const [apply, setApply] = useState(false)
  const [days, setDays] = useState('30')
  const [busy, setBusy] = useState(false)
  const [refused, setRefused] = useState<string | null>(null)
  const [result, setResult] = useState<PublishResult | null>(null)

  useEffect(() => {
    if (open) { setNote(''); setApply(false); setDays('30'); setRefused(null); setResult(null) }
  }, [open])

  const deadline = Number(days)
  const badDays = apply && (!Number.isInteger(deadline) || deadline < 1 || deadline > 365)
  const where = isDefault ? 'every market that uses Default' : marketLabel

  const go = async () => {
    setBusy(true)
    setRefused(null)
    const r = await onPublish(note.trim(), apply && repaper.length > 0, apply ? deadline : 30)
    setBusy(false)
    if (r.ok) setResult(r.value)
    else setRefused(r.error)
  }

  const finish = () => { onClose(); if (result) onDone() }

  return (
    <Modal open={open} onClose={finish} title={result ? `Version ${result.version || version} published` : `Publish version ${version}`}
      footer={result
        ? <Btn size="sm" onClick={finish}>Done</Btn>
        : <>
            <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
            <Btn size="sm" loading={busy} disabled={!note.trim() || badDays} onClick={() => { void go() }}>Publish</Btn>
          </>}>
      {result ? (
        <div className="op-req__form" role="status">
          <p className="op-req__lead">
            {audienceLabel} in {marketLabel} are asked version {result.version || version} from today.
            {result.retired ? ' The version before it is retired.' : ''}
          </p>
          <p className="op-req__lead">
            {result.followups} follow-up{result.followups === 1 ? '' : 's'} created.
          </p>
          {result.unplaced.length > 0 && (
            <Callout tone="warning" title={`${result.unplaced.length} account${result.unplaced.length === 1 ? '' : 's'} with no market on record`}>
              <ul className="op-rules__list" aria-label="Accounts with no market">
                {result.unplaced.map(u => <li key={u}>{u}</li>)}
              </ul>
              {result.unplacedIncluded
                ? 'They were asked too, because Default covers an account whose market cannot be told.'
                : 'They were not asked. Set their market, then ask them from the desk.'}
            </Callout>
          )}
        </div>
      ) : (
        <div className="op-req__form">
          <p className="op-req__lead">
            Version {version} {replaces ? `replaces version ${replaces}` : 'becomes the rules'} for {audienceLabel.toLowerCase()} in {marketLabel}.
            {' '}It takes effect when published, today. Applications already started keep the version they started on.
          </p>
          <FormField label="Note for the audit log" required hint="Why this changes, and what you checked it against.">
            <TextArea rows={3} value={note} onChange={e => setNote(e.target.value)} />
          </FormField>

          {repaper.length > 0 ? (
            <div className="op-req__apply">
              <p className="op-req__sub">
                This adds or changes {repaper.length === 1 ? 'a required document' : `${repaper.length} required documents`}:{' '}
                {repaper.map(r => r.label).join(', ')}.
              </p>
              <Toggle label={`Ask everyone already approved in ${where} for the new required documents`}
                checked={apply} onChange={setApply} />
              {apply && (
                <>
                  <FormField label="Deadline (days)" required hint="1 to 365. Missing it flags the account; it never suspends it.">
                    <TextInput type="number" min={1} max={365} className="op-req__num" value={days} onChange={e => setDays(e.target.value)}
                      aria-invalid={badDays ? true : undefined} aria-describedby={badDays ? 'req-publish-days-err' : undefined} />
                  </FormField>
                  {badDays && <span id="req-publish-days-err" className="c-field__error op-req__err" role="alert">The deadline is 1 to 365 whole days.</span>}
                </>
              )}
            </div>
          ) : (
            <p className="op-req__sub">No required document is added or changed, so nobody already approved is asked for anything.</p>
          )}
          {refused && <p role="alert" className="op-req__refused">Not published: {refused}</p>}
        </div>
      )}
    </Modal>
  )
}
