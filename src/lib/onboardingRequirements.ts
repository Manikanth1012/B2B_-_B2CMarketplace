/**
 * Onboarding requirements by audience and market (spec 21, migration
 * 20261201100000), as rules with no network: which version applies, what
 * changed between two versions, what an applicant sees, and whether a draft
 * can be published. onboardingRequirementsRepo.ts reads and writes them.
 *
 * The database is the authority on every one of these (its guards refuse an
 * edit to a published version, a duplicate key, a validity under a month);
 * these say the same thing earlier, in the screen, in words.
 */

export type Audience = 'seller' | 'business' | 'shopper' | 'reseller'
export type VersionState = 'draft' | 'published' | 'retired'
export type StepOwner = 'applicant' | 'marketplace'
export type TaskOwner = 'Partner' | 'Marketplace'

/* Spec 35: the reseller role on a live partner, with its own steps. */
export const AUDIENCES: readonly Audience[] = ['seller', 'business', 'shopper', 'reseller']
export const DEFAULT_MARKET = 'default'

export interface RequirementSet {
  id: string
  audience: Audience
  /** A market code, or 'default'. */
  market: string
}

export interface RequirementVersion {
  id: string
  set_id: string
  version: number
  state: VersionState
  effective_from: string | null
  based_on: string | null
  template_id: string | null
  note: string | null
  created_at: string | null
  created_by: string | null
  published_at: string | null
  published_by: string | null
  retired_at: string | null
  retired_by: string | null
}

export interface RequirementTask {
  key: string
  title: string
  detail: string
  owner: TaskOwner
  days: number
}

export interface RequirementDocument {
  id?: string
  key: string
  label: string
  applicant_note: string | null
  regulatory_reference: string | null
  required: boolean
  /** Null: always asked. Otherwise asked only when this holds; the desk decides. */
  condition: string | null
  /** Null: never expires. */
  validity_months: number | null
  accepted_types: string[]
  max_mb: number
  sensitive: boolean
  /** Shoppers: what holding it unlocks. */
  unlocks: string | null
  sort_order: number
}

export interface RequirementStep {
  id?: string
  key: string
  name: string
  purpose: string | null
  owner: StepOwner
  /** The desk team that decides it. */
  decided_by: string | null
  /** False for a diary entry (a yearly review), which is not a gate. */
  is_gate: boolean
  target_days: number
  dual_control: boolean
  waivable: boolean
  sort_order: number
  tasks: RequirementTask[]
  documents: RequirementDocument[]
}

/** A version's content: its steps in order, each with its documents. */
export type VersionContent = RequirementStep[]

/* ---------------------------------------------------------- resolution -- */

export interface PublishedSet extends RequirementSet {
  /** The published version's id, or null when the set has none published. */
  published: string | null
}

export interface Resolution {
  /** The set whose version applies. */
  set: PublishedSet | null
  version: string | null
  /** True when the market has no published set and uses default. */
  inherited: boolean
}

/**
 * Which version applies to an audience in a market: the market's own
 * published version, else default's. As `resolve_requirement_version`.
 */
export function resolveVersion(sets: readonly PublishedSet[], audience: Audience, market: string | null | undefined): Resolution {
  const m = (market ?? '').trim() || DEFAULT_MARKET
  const own = sets.find(s => s.audience === audience && s.market === m && s.published)
  if (own) return { set: own, version: own.published, inherited: false }
  const def = sets.find(s => s.audience === audience && s.market === DEFAULT_MARKET && s.published) ?? null
  return { set: def, version: def?.published ?? null, inherited: m !== DEFAULT_MARKET }
}

/* ----------------------------------------------------------------- diff -- */

const STEP_FIELDS = ['name', 'purpose', 'owner', 'decided_by', 'is_gate', 'target_days', 'dual_control', 'waivable', 'sort_order'] as const
const DOC_FIELDS = ['label', 'applicant_note', 'regulatory_reference', 'required', 'condition', 'validity_months',
  'accepted_types', 'max_mb', 'sensitive', 'unlocks', 'sort_order'] as const
/* What makes a required document a different ask of someone who already
   gave it. Kept equal to `requirement_repaper_keys` in the migration. */
const REPAPER_FIELDS = ['label', 'validity_months', 'regulatory_reference'] as const

export interface FieldChange { field: string; before: unknown; after: unknown }

export interface StepDiff {
  added: RequirementStep[]
  removed: RequirementStep[]
  changed: { key: string; name: string; changes: FieldChange[]; tasksChanged: boolean }[]
}

export interface DocumentDiffEntry {
  key: string
  label: string
  step: string
  /** Required (and unconditional) now, and not before: newly asked of everyone. */
  requiredAdded: boolean
}

export interface DocumentDiff {
  added: DocumentDiffEntry[]
  removed: DocumentDiffEntry[]
  changed: (DocumentDiffEntry & { changes: FieldChange[]; movedFrom: string | null })[]
}

export interface VersionDiff {
  steps: StepDiff
  documents: DocumentDiff
  /** Documents an already approved account would be asked for (apply to everyone). */
  repaperKeys: string[]
  /** Nothing differs. */
  same: boolean
}

const norm = (v: unknown): unknown => (Array.isArray(v) ? [...v].map(String).sort().join(',') : v ?? null)
const differs = (a: unknown, b: unknown) => norm(a) !== norm(b)

function docsOf(content: VersionContent): Map<string, { doc: RequirementDocument; step: string }> {
  const out = new Map<string, { doc: RequirementDocument; step: string }>()
  for (const s of content) for (const d of s.documents) out.set(d.key, { doc: d, step: s.key })
  return out
}

/* A blank condition is no condition, as the database trims it to null. */
const unconditionallyRequired = (d: RequirementDocument | undefined) => !!d && d.required && !d.condition?.trim()

/** What changed from `before` (null: nothing published) to `after`. */
export function diffVersions(before: VersionContent | null, after: VersionContent): VersionDiff {
  const prev = before ?? []
  const prevSteps = new Map(prev.map(s => [s.key, s]))
  const nextSteps = new Map(after.map(s => [s.key, s]))

  const steps: StepDiff = { added: [], removed: [], changed: [] }
  for (const s of after) {
    const p = prevSteps.get(s.key)
    if (!p) { steps.added.push(s); continue }
    const changes: FieldChange[] = STEP_FIELDS
      .filter(f => differs(p[f], s[f]))
      .map(f => ({ field: f, before: p[f] ?? null, after: s[f] ?? null }))
    const tasksChanged = JSON.stringify(p.tasks ?? []) !== JSON.stringify(s.tasks ?? [])
    if (changes.length || tasksChanged) steps.changed.push({ key: s.key, name: s.name, changes, tasksChanged })
  }
  for (const p of prev) if (!nextSteps.has(p.key)) steps.removed.push(p)

  const prevDocs = docsOf(prev)
  const nextDocs = docsOf(after)
  const documents: DocumentDiff = { added: [], removed: [], changed: [] }
  const repaperKeys: string[] = []
  for (const [key, { doc, step }] of nextDocs) {
    const p = prevDocs.get(key)
    const requiredAdded = unconditionallyRequired(doc) && !unconditionallyRequired(p?.doc)
    const entry = { key, label: doc.label, step, requiredAdded }
    if (unconditionallyRequired(doc)
        && (!unconditionallyRequired(p?.doc) || REPAPER_FIELDS.some(f => differs(p!.doc[f], doc[f])))) {
      repaperKeys.push(key)
    }
    if (!p) { documents.added.push(entry); continue }
    const changes: FieldChange[] = DOC_FIELDS
      .filter(f => differs(p.doc[f], doc[f]))
      .map(f => ({ field: f, before: p.doc[f] ?? null, after: doc[f] ?? null }))
    const movedFrom = p.step !== step ? p.step : null
    if (changes.length || movedFrom) documents.changed.push({ ...entry, changes, movedFrom })
  }
  for (const [key, { doc, step }] of prevDocs) {
    if (!nextDocs.has(key)) documents.removed.push({ key, label: doc.label, step, requiredAdded: false })
  }

  const same = !steps.added.length && !steps.removed.length && !steps.changed.length
    && !documents.added.length && !documents.removed.length && !documents.changed.length
  return { steps, documents, repaperKeys, same }
}

/* ------------------------------------------------ what an applicant sees -- */

export type Requirement = 'required' | 'conditional' | 'optional'

export function requirementOf(d: Pick<RequirementDocument, 'required' | 'condition'>): Requirement {
  if (d.condition && d.condition.trim()) return 'conditional'
  return d.required ? 'required' : 'optional'
}

/** The badges the screen shows on a document. */
export function documentBadges(d: RequirementDocument): string[] {
  const out: string[] = []
  const r = requirementOf(d)
  out.push(r === 'required' ? 'Required' : r === 'conditional' ? 'Conditional' : 'Optional')
  if (d.sensitive) out.push('Sensitive')
  if (d.validity_months) out.push(`Valid for ${d.validity_months} month${d.validity_months === 1 ? '' : 's'}`)
  return out
}

export function acceptLabel(types: readonly string[]): string {
  const names = types.map(t => t.replace(/^\./, '').toUpperCase())
  if (names.length <= 1) return names[0] ?? ''
  return `${names.slice(0, -1).join(', ')} or ${names[names.length - 1]}`
}

export interface ApplicantDocument {
  key: string
  label: string
  note: string | null
  requirement: Requirement
  condition: string | null
  badges: string[]
  accepts: string
  maxMb: number
  unlocks: string | null
}

export interface ApplicantStep {
  key: string
  name: string
  purpose: string | null
  /** Who has to act: "You" or "The marketplace". */
  actor: string
  targetDays: number
  isGate: boolean
  tasks: { title: string; detail: string; byYou: boolean }[]
  documents: ApplicantDocument[]
}

export interface ApplicantView {
  audience: Audience
  market: string
  /** "What an applicant in <market> sees". */
  title: string
  /** Shoppers have no steps on screen; their documents are listed flat. */
  steps: ApplicantStep[]
  documents: ApplicantDocument[]
  requiredCount: number
  conditionalCount: number
  optionalCount: number
  /** The sum of the gates' target days (the published SLA). */
  targetDays: number
}

const bySort = <T extends { sort_order: number; key: string }>(a: T, b: T) =>
  a.sort_order - b.sort_order || a.key.localeCompare(b.key)

function toApplicantDocument(d: RequirementDocument): ApplicantDocument {
  return {
    key: d.key, label: d.label, note: d.applicant_note, requirement: requirementOf(d),
    condition: d.condition, badges: documentBadges(d), accepts: acceptLabel(d.accepted_types),
    maxMb: d.max_mb, unlocks: d.unlocks,
  }
}

/** The application form a version describes, as an applicant in `marketName` would see it. */
export function applicantView(content: VersionContent, audience: Audience, marketName: string): ApplicantView {
  const ordered = [...content].sort(bySort)
  const steps: ApplicantStep[] = ordered.map(s => ({
    key: s.key, name: s.name, purpose: s.purpose,
    actor: s.owner === 'applicant' ? 'You' : 'The marketplace',
    targetDays: s.target_days, isGate: s.is_gate,
    tasks: (s.tasks ?? []).map(t => ({ title: t.title, detail: t.detail, byYou: t.owner === 'Partner' })),
    documents: [...s.documents].sort(bySort).map(toApplicantDocument),
  }))
  const documents = steps.flatMap(s => s.documents)
  const count = (r: Requirement) => documents.filter(d => d.requirement === r).length
  const who = audience === 'seller' ? 'a seller' : audience === 'business' ? 'a business' : audience === 'reseller' ? 'a reseller' : 'a shopper'
  return {
    audience, market: marketName,
    title: `What ${who} in ${marketName} sees`,
    steps: audience === 'shopper' ? [] : steps,
    documents,
    requiredCount: count('required'), conditionalCount: count('conditional'), optionalCount: count('optional'),
    targetDays: ordered.filter(s => s.is_gate).reduce((n, s) => n + s.target_days, 0),
  }
}

/* ----------------------------------------------------------- validation -- */

const KEY = /^[a-z0-9][a-z0-9_-]*$/

/** Why a version cannot be published as it stands; empty when it can. */
export function validateVersion(content: VersionContent, audience: Audience): string[] {
  const out: string[] = []
  if (content.length === 0) out.push('A version needs at least one step.')
  if (audience === 'shopper' && content.length > 1) out.push('Shopper requirements list documents only, under one step.')

  const stepKeys = new Set<string>()
  const docKeys = new Set<string>()
  for (const s of content) {
    const name = s.name?.trim() || s.key || 'A step'
    if (!s.name?.trim()) out.push(`Step ${s.key || '(no key)'} has no name.`)
    if (!KEY.test(s.key ?? '')) out.push(`${name}: the key must be lower-case letters, digits, - or _.`)
    else if (stepKeys.has(s.key)) out.push(`Two steps have the key ${s.key}.`)
    stepKeys.add(s.key)
    if (!Number.isInteger(s.target_days) || s.target_days < 0) out.push(`${name}: target days must be a whole number, 0 or more.`)

    const taskKeys = new Set<string>()
    for (const t of s.tasks ?? []) {
      if (!KEY.test(t.key ?? '')) out.push(`${name}: task ${t.title || '(untitled)'} needs a key of lower-case letters, digits, - or _.`)
      else if (taskKeys.has(t.key)) out.push(`${name}: two tasks have the key ${t.key}.`)
      taskKeys.add(t.key)
      if (!t.title?.trim()) out.push(`${name}: a task has no title.`)
      if (!Number.isInteger(t.days) || t.days < 0) out.push(`${name}: task ${t.title || t.key} needs whole days, 0 or more.`)
    }

    for (const d of s.documents) {
      const label = d.label?.trim() || d.key || 'A document'
      if (!d.label?.trim()) out.push(`${name}: document ${d.key || '(no key)'} has no label.`)
      if (!KEY.test(d.key ?? '')) out.push(`${label}: the key must be lower-case letters, digits, - or _.`)
      else if (docKeys.has(d.key)) out.push(`Two documents have the key ${d.key}.`)
      docKeys.add(d.key)
      if (d.validity_months !== null && d.validity_months !== undefined
          && (!Number.isInteger(d.validity_months) || d.validity_months < 1)) {
        out.push(`${label}: validity is at least 1 month, or none.`)
      }
      if (!(typeof d.max_mb === 'number' && d.max_mb > 0)) out.push(`${label}: the maximum size must be more than 0 MB.`)
      if (!d.accepted_types?.some(t => t.trim())) out.push(`${label}: say which file types are accepted.`)
    }
  }
  return out
}

/* ----------------------------------------------------------- ordering -- */

/** Move an item up (-1) or down (+1), renumbering sort_order 1..n. Unchanged at the ends. */
export function move<T extends { sort_order: number }>(items: readonly T[], index: number, dir: -1 | 1): T[] {
  const list = [...items]
  const to = index + dir
  if (index < 0 || index >= list.length || to < 0 || to >= list.length) return list.map((x, i) => ({ ...x, sort_order: i + 1 }))
  ;[list[index], list[to]] = [list[to], list[index]]
  return list.map((x, i) => ({ ...x, sort_order: i + 1 }))
}

/** A step can be removed unless it is the only one. */
export function canRemoveStep(content: VersionContent): boolean {
  return content.length > 1
}

/* ------------------------------------------------- one step, one document -- */

/** Field → what is wrong with it. Empty when the item can be saved. */
export type FieldErrors = Record<string, string>

/**
 * What is wrong with one step, field by field, as its drawer shows it.
 * `others` are the version's other steps (not this one), for the key check.
 */
export function validateStep(
  step: Pick<RequirementStep, 'key' | 'name' | 'target_days' | 'tasks'>,
  others: readonly Pick<RequirementStep, 'key'>[] = [],
): FieldErrors {
  const out: FieldErrors = {}
  const key = (step.key ?? '').trim()
  if (!key) out.key = 'Give the step a key.'
  else if (!KEY.test(key)) out.key = 'Lower-case letters, digits, - or _, starting with a letter or digit.'
  else if (others.some(o => o.key === key)) out.key = `Another step already has the key ${key}.`
  if (!step.name?.trim()) out.name = 'Give the step a name.'
  if (!Number.isInteger(step.target_days) || step.target_days < 0) out.target_days = 'A whole number of days, 0 or more.'

  const seen = new Set<string>()
  for (const [i, t] of (step.tasks ?? []).entries()) {
    const n = i + 1
    if (!KEY.test(t.key ?? '')) out[`tasks.${i}.key`] = `Task ${n}: lower-case letters, digits, - or _.`
    else if (seen.has(t.key)) out[`tasks.${i}.key`] = `Task ${n}: another task has the key ${t.key}.`
    seen.add(t.key)
    if (!t.title?.trim()) out[`tasks.${i}.title`] = `Task ${n}: give it a title.`
    if (!Number.isInteger(t.days) || t.days < 0) out[`tasks.${i}.days`] = `Task ${n}: a whole number of days, 0 or more.`
  }
  return out
}

const TYPE = /^[a-z0-9]+$/

/* What the evidence bucket stores (20260801880000): its MIME types as
   extensions, and its 20 MB limit. A document asking for anything else is one
   nobody could upload; the database's requirement_document_types_storable and
   requirement_document_size_storable say the same. */
export const STORABLE_TYPES: readonly string[] = ['pdf', 'png', 'jpg', 'jpeg', 'txt', 'csv', 'xlsx']
export const STORABLE_MAX_MB = 20
/** A new document's types: what a certificate arrives as. */
export const DEFAULT_TYPES: readonly string[] = ['pdf', 'jpg', 'png']

/**
 * What is wrong with one document, field by field, as its drawer shows it.
 * `otherKeys` are every other document key in the version: a key is unique
 * across the version, because an application keeps one file per key.
 */
export function validateDocument(
  doc: Pick<RequirementDocument, 'key' | 'label' | 'validity_months' | 'max_mb' | 'accepted_types'>,
  otherKeys: readonly string[] = [],
): FieldErrors {
  const out: FieldErrors = {}
  const key = (doc.key ?? '').trim()
  if (!key) out.key = 'Give the document a key.'
  else if (!KEY.test(key)) out.key = 'Lower-case letters, digits, - or _, starting with a letter or digit.'
  else if (otherKeys.includes(key)) out.key = `Another document in this version already has the key ${key}.`
  if (!doc.label?.trim()) out.label = 'Give the document a label.'
  if (doc.validity_months !== null && doc.validity_months !== undefined
      && (!Number.isInteger(doc.validity_months) || doc.validity_months < 1)) {
    out.validity_months = 'At least 1 whole month, or leave it empty for no expiry.'
  }
  if (!(typeof doc.max_mb === 'number' && Number.isFinite(doc.max_mb) && doc.max_mb > 0)) {
    out.max_mb = 'More than 0 MB.'
  } else if (doc.max_mb > STORABLE_MAX_MB) {
    out.max_mb = `At most ${STORABLE_MAX_MB} MB: the document store takes nothing larger.`
  }
  const types = (doc.accepted_types ?? []).map(t => t.trim()).filter(Boolean)
  if (types.length === 0) out.accepted_types = 'Name at least one file type, e.g. pdf.'
  else if (types.some(t => !TYPE.test(t))) out.accepted_types = 'File types are extensions without the dot, e.g. pdf, jpg.'
  else {
    const refused = types.filter(t => !STORABLE_TYPES.includes(t.toLowerCase()))
    if (refused.length) {
      out.accepted_types = `The document store cannot keep ${refused.join(', ')}. Use ${STORABLE_TYPES.join(', ')}.`
    }
  }
  return out
}

/** "pdf, .JPG png" → ['pdf', 'jpg', 'png']. */
export function parseTypes(text: string): string[] {
  return [...new Set(text.split(/[\s,;]+/).map(t => t.trim().replace(/^\./, '').toLowerCase()).filter(Boolean))]
}

/** How a market is named on screen. */
export function marketName(code: string, markets: readonly { code: string; name: string }[] = []): string {
  if (code === DEFAULT_MARKET) return 'Default'
  return markets.find(m => m.code === code)?.name ?? code
}
