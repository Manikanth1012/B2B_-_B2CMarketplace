/**
 * The only module that reads and writes onboarding requirements (spec 21,
 * migration 20261201100000): sets per audience and market, their versions,
 * a version's steps and documents, the templates a market's draft can start
 * from, and the follow-ups asked of accounts already approved.
 *
 * A draft's steps and documents are written straight to their tables; row
 * level security lets only the operator write, and the database's guards
 * refuse any change to a published or retired version. Drafting, publishing
 * and retiring go through functions (`create_requirement_draft`,
 * `publish_requirement_version`, `retire_requirement_version`), which stamp
 * who and when and write the audit log. Before the migration is applied every
 * call fails with "does not exist" (or PostgREST's "could not find … in the
 * schema cache"), and `missing` says so, as in basketRepo. Rules live in
 * onboardingRequirements.ts.
 */
import { supabase } from './supabase'
import { isMissing } from './basketRepo'
import type { Kept } from './basketRepo'
import { AUDIENCES } from './onboardingRequirements'
import type {
  Audience, PublishedSet, RequirementDocument, RequirementSet, RequirementStep, RequirementTask,
  RequirementVersion, VersionContent, VersionState,
} from './onboardingRequirements'

type PgError = { message?: string; code?: string } | null | undefined

const fail = <T>(error: PgError | unknown): Kept<T> => {
  if (error && typeof error === 'object' && 'message' in (error as object)) {
    const e = error as { message?: string; code?: string }
    return { ok: false, missing: isMissing(e), error: e.message ?? 'The request failed.' }
  }
  return { ok: false, missing: false, error: error instanceof Error ? error.message : 'The request failed.' }
}

const str = (v: unknown): string | null => (v === null || v === undefined ? null : String(v))
const num = (v: unknown): number | null => (v === null || v === undefined || v === '' ? null : Number(v))

/* ----------------------------------------------------------- mapping -- */

const VERSION = 'id, set_id, version, state, effective_from, based_on, template_id, note, created_at, created_by, published_at, published_by, retired_at, retired_by'
const STEP = 'id, version_id, key, name, purpose, owner, decided_by, is_gate, target_days, dual_control, waivable, sort_order, tasks'
const DOCUMENT = 'id, step_id, version_id, key, label, applicant_note, regulatory_reference, required, condition, validity_months, accepted_types, max_mb, sensitive, unlocks, sort_order'

function toVersion(r: Record<string, unknown>): RequirementVersion {
  return {
    id: String(r.id), set_id: String(r.set_id), version: Number(r.version), state: String(r.state) as VersionState,
    effective_from: str(r.effective_from), based_on: str(r.based_on), template_id: str(r.template_id),
    note: str(r.note), created_at: str(r.created_at), created_by: str(r.created_by),
    published_at: str(r.published_at), published_by: str(r.published_by),
    retired_at: str(r.retired_at), retired_by: str(r.retired_by),
  }
}

function toTasks(v: unknown): RequirementTask[] {
  if (!Array.isArray(v)) return []
  return v.map(t => {
    const o = (t ?? {}) as Record<string, unknown>
    return {
      key: String(o.key ?? ''), title: String(o.title ?? ''), detail: String(o.detail ?? ''),
      owner: o.owner === 'Marketplace' ? 'Marketplace' : 'Partner', days: Number(o.days ?? 0),
    }
  })
}

function toDocument(r: Record<string, unknown>): RequirementDocument {
  return {
    id: str(r.id) ?? undefined, key: String(r.key), label: String(r.label),
    applicant_note: str(r.applicant_note), regulatory_reference: str(r.regulatory_reference),
    required: Boolean(r.required), condition: str(r.condition), validity_months: num(r.validity_months),
    accepted_types: Array.isArray(r.accepted_types) ? (r.accepted_types as unknown[]).map(String) : [],
    max_mb: Number(r.max_mb ?? 0), sensitive: Boolean(r.sensitive), unlocks: str(r.unlocks),
    sort_order: Number(r.sort_order ?? 0),
  }
}

function toStep(r: Record<string, unknown>, documents: RequirementDocument[]): RequirementStep {
  return {
    id: str(r.id) ?? undefined, key: String(r.key), name: String(r.name), purpose: str(r.purpose),
    owner: r.owner === 'marketplace' ? 'marketplace' : 'applicant', decided_by: str(r.decided_by),
    is_gate: r.is_gate !== false, target_days: Number(r.target_days ?? 0),
    dual_control: Boolean(r.dual_control), waivable: Boolean(r.waivable),
    sort_order: Number(r.sort_order ?? 0), tasks: toTasks(r.tasks), documents,
  }
}

const bySort = <T extends { sort_order: number; key: string }>(a: T, b: T) =>
  a.sort_order - b.sort_order || a.key.localeCompare(b.key)

/* ------------------------------------------------------ sets, versions -- */

/** Every set, with its published version (if any). */
export async function listSets(): Promise<Kept<PublishedSet[]>> {
  try {
    const [sets, published] = await Promise.all([
      supabase.from('onboarding_requirement_sets').select('id, audience, market').order('market'),
      supabase.from('onboarding_requirement_versions').select('id, set_id').eq('state', 'published'),
    ])
    if (sets.error) return fail(sets.error)
    if (published.error) return fail(published.error)
    const pub = new Map(((published.data ?? []) as Record<string, unknown>[]).map(v => [String(v.set_id), String(v.id)]))
    const rows = ((sets.data ?? []) as Record<string, unknown>[]).map(s => ({
      id: String(s.id), audience: String(s.audience) as Audience, market: String(s.market),
      published: pub.get(String(s.id)) ?? null,
    }))
    /* Default first, then by audience (seller, business, shopper), then market. */
    const aud = (a: Audience) => AUDIENCES.indexOf(a)
    rows.sort((a, b) => (Number(b.market === 'default') - Number(a.market === 'default'))
      || aud(a.audience) - aud(b.audience) || a.market.localeCompare(b.market))
    return { ok: true, value: rows }
  } catch (e) {
    return fail(e)
  }
}

/** A set's versions, newest first. */
export async function listVersions(setId: string): Promise<Kept<RequirementVersion[]>> {
  try {
    const { data, error } = await supabase.from('onboarding_requirement_versions')
      .select(VERSION).eq('set_id', setId).order('version', { ascending: false })
    if (error) return fail(error)
    return { ok: true, value: ((data ?? []) as Record<string, unknown>[]).map(toVersion) }
  } catch (e) {
    return fail(e)
  }
}

export interface LoadedVersion {
  version: RequirementVersion
  set: RequirementSet
  content: VersionContent
}

/** One version with its set, steps (in order) and each step's documents (in order). */
export async function loadVersion(versionId: string): Promise<Kept<LoadedVersion>> {
  try {
    const v = await supabase.from('onboarding_requirement_versions')
      .select(`${VERSION}, set:onboarding_requirement_sets(id, audience, market)`)
      .eq('id', versionId).single()
    if (v.error) return fail(v.error)
    const [steps, docs] = await Promise.all([
      supabase.from('onboarding_requirement_steps').select(STEP).eq('version_id', versionId).order('sort_order'),
      supabase.from('onboarding_requirement_documents').select(DOCUMENT).eq('version_id', versionId).order('sort_order'),
    ])
    if (steps.error) return fail(steps.error)
    if (docs.error) return fail(docs.error)
    const docRows = (docs.data ?? []) as Record<string, unknown>[]
    const content = ((steps.data ?? []) as Record<string, unknown>[])
      .map(s => toStep(s, docRows.filter(d => d.step_id === s.id).map(toDocument).sort(bySort)))
      .sort(bySort)
    const row = v.data as Record<string, unknown>
    const set = (row.set ?? {}) as Record<string, unknown>
    return {
      ok: true,
      value: {
        version: toVersion(row),
        set: { id: String(set.id ?? row.set_id), audience: String(set.audience) as Audience, market: String(set.market) },
        content,
      },
    }
  } catch (e) {
    return fail(e)
  }
}

/* ----------------------------------------------------------- drafting -- */

/**
 * A draft for (audience, market): a copy of `from` (default: what the market
 * uses now), or of default's published version with a template applied.
 * Makes the market's set if it has none. Returns the draft's id.
 */
export async function createDraft(
  { audience, market, from = null, template = null, note = null }:
  { audience: Audience; market: string; from?: string | null; template?: string | null; note?: string | null },
): Promise<Kept<string>> {
  try {
    const { data, error } = await supabase.rpc('create_requirement_draft', {
      p_audience: audience, p_market: market, p_from: from, p_template: template, p_note: note,
    })
    if (error) return fail(error)
    return { ok: true, value: String(data) }
  } catch (e) {
    return fail(e)
  }
}

/** Throw a draft away. Only a draft can be removed; the database refuses the rest. */
export async function discardDraft(versionId: string): Promise<Kept<number>> {
  try {
    const { data, error } = await supabase.from('onboarding_requirement_versions')
      .delete().eq('id', versionId).eq('state', 'draft').select('id')
    if (error) return fail(error)
    return { ok: true, value: (data ?? []).length }
  } catch (e) {
    return fail(e)
  }
}

type StepFields = Omit<RequirementStep, 'id' | 'documents'>
type DocumentFields = Omit<RequirementDocument, 'id'>

const stepRow = (s: Partial<StepFields>) => {
  const out: Record<string, unknown> = {}
  for (const k of ['key', 'name', 'purpose', 'owner', 'decided_by', 'is_gate', 'target_days', 'dual_control', 'waivable', 'sort_order', 'tasks'] as const) {
    if (s[k] !== undefined) out[k] = s[k]
  }
  return out
}

const documentRow = (d: Partial<DocumentFields>) => {
  const out: Record<string, unknown> = {}
  for (const k of ['key', 'label', 'applicant_note', 'regulatory_reference', 'required', 'condition', 'validity_months',
    'accepted_types', 'max_mb', 'sensitive', 'unlocks', 'sort_order'] as const) {
    if (d[k] !== undefined) out[k] = d[k]
  }
  return out
}

/** Add a step to a draft. */
export async function addStep(versionId: string, step: StepFields): Promise<Kept<RequirementStep>> {
  try {
    const { data, error } = await supabase.from('onboarding_requirement_steps')
      .insert({ version_id: versionId, ...stepRow(step) }).select(STEP).single()
    if (error) return fail(error)
    return { ok: true, value: toStep(data as Record<string, unknown>, []) }
  } catch (e) {
    return fail(e)
  }
}

/** Change a draft's step. */
export async function updateStep(stepId: string, patch: Partial<StepFields>): Promise<Kept<RequirementStep>> {
  try {
    const { data, error } = await supabase.from('onboarding_requirement_steps')
      .update(stepRow(patch)).eq('id', stepId).select(STEP).single()
    if (error) return fail(error)
    return { ok: true, value: toStep(data as Record<string, unknown>, []) }
  } catch (e) {
    return fail(e)
  }
}

/** Remove a draft's step and its documents (evidence already given is never touched). */
export async function removeStep(stepId: string): Promise<Kept<number>> {
  try {
    const { data, error } = await supabase.from('onboarding_requirement_steps').delete().eq('id', stepId).select('id')
    if (error) return fail(error)
    return { ok: true, value: (data ?? []).length }
  } catch (e) {
    return fail(e)
  }
}

/** Add a document under a draft's step. */
export async function addDocument(stepId: string, doc: DocumentFields): Promise<Kept<RequirementDocument>> {
  try {
    const { data, error } = await supabase.from('onboarding_requirement_documents')
      /* version_id is set from the step by the database's guard. */
      .insert({ step_id: stepId, ...documentRow(doc) }).select(DOCUMENT).single()
    if (error) return fail(error)
    return { ok: true, value: toDocument(data as Record<string, unknown>) }
  } catch (e) {
    return fail(e)
  }
}

/** Change a draft's document (moving it to another step with `stepId`). */
export async function updateDocument(
  documentId: string, patch: Partial<DocumentFields> & { stepId?: string },
): Promise<Kept<RequirementDocument>> {
  try {
    const row = documentRow(patch)
    if (patch.stepId) {
      /* A document moves between steps of its own version only (the database refuses the rest too). */
      const [doc, step] = await Promise.all([
        supabase.from('onboarding_requirement_documents').select('version_id').eq('id', documentId).single(),
        supabase.from('onboarding_requirement_steps').select('version_id').eq('id', patch.stepId).single(),
      ])
      if (doc.error) return fail(doc.error)
      if (step.error) return fail(step.error)
      const from = (doc.data as Record<string, unknown> | null)?.version_id
      const to = (step.data as Record<string, unknown> | null)?.version_id
      if (!from || from !== to) {
        return { ok: false, missing: false, error: 'A document moves between steps of its own version only.' }
      }
      row.step_id = patch.stepId
    }
    const { data, error } = await supabase.from('onboarding_requirement_documents')
      .update(row).eq('id', documentId).select(DOCUMENT).single()
    if (error) return fail(error)
    return { ok: true, value: toDocument(data as Record<string, unknown>) }
  } catch (e) {
    return fail(e)
  }
}

export async function removeDocument(documentId: string): Promise<Kept<number>> {
  try {
    const { data, error } = await supabase.from('onboarding_requirement_documents').delete().eq('id', documentId).select('id')
    if (error) return fail(error)
    return { ok: true, value: (data ?? []).length }
  } catch (e) {
    return fail(e)
  }
}

/** Write new sort orders (after `move`) for a draft's steps or documents. */
export async function saveOrder(
  table: 'steps' | 'documents', rows: readonly { id?: string; sort_order: number }[],
): Promise<Kept<number>> {
  const name = table === 'steps' ? 'onboarding_requirement_steps' : 'onboarding_requirement_documents'
  try {
    let n = 0
    for (const r of rows) {
      if (!r.id) continue
      const { error } = await supabase.from(name).update({ sort_order: r.sort_order }).eq('id', r.id)
      if (error) return fail(error)
      n++
    }
    return { ok: true, value: n }
  } catch (e) {
    return fail(e)
  }
}

/* ------------------------------------------------ publishing, retiring -- */

export interface PublishResult {
  versionId: string
  version: number
  retired: string | null
  /** Accounts whose market could not be told. */
  unplaced: string[]
  /** True for a default set, which asks them too. */
  unplacedIncluded: boolean
  /** Required documents new or changed against what the accounts were asked. */
  repaper: { key: string; label: string }[]
  followups: number
}

/** Publish a draft: retires the one before it, audited, and optionally asks everyone already approved. */
export async function publishVersion(
  versionId: string, note: string, applyToExisting: boolean, deadlineDays = 30,
): Promise<Kept<PublishResult>> {
  try {
    const { data, error } = await supabase.rpc('publish_requirement_version', {
      p_version: versionId, p_note: note, p_apply_to_existing: applyToExisting, p_deadline_days: deadlineDays,
    })
    if (error) return fail(error)
    const r = (data ?? {}) as Record<string, unknown>
    return {
      ok: true,
      value: {
        versionId: String(r.version_id ?? versionId), version: Number(r.version ?? 0), retired: str(r.retired),
        repaper: Array.isArray(r.repaper)
          ? (r.repaper as Record<string, unknown>[]).map(x => ({ key: String(x.key), label: String(x.label) }))
          : [],
        followups: Number(r.followups ?? 0),
        unplaced: Array.isArray(r.unplaced) ? (r.unplaced as unknown[]).map(String) : [],
        unplacedIncluded: r.unplaced_included === true,
      },
    }
  } catch (e) {
    return fail(e)
  }
}

/** Retire a market's published version: the market falls back to default. Default's own cannot be retired. */
export async function retireVersion(versionId: string, note: string): Promise<Kept<true>> {
  try {
    const { error } = await supabase.rpc('retire_requirement_version', { p_version: versionId, p_note: note })
    if (error) return fail(error)
    return { ok: true, value: true }
  } catch (e) {
    return fail(e)
  }
}

/* --------------------------------------------------------- templates -- */

export interface RequirementTemplate {
  id: string
  audience: Audience
  market: string
  name: string
  note: string
}

export async function listTemplates(audience?: Audience): Promise<Kept<RequirementTemplate[]>> {
  try {
    let q = supabase.from('onboarding_requirement_templates').select('id, audience, market, name, note')
    if (audience) q = q.eq('audience', audience)
    const { data, error } = await q.order('id')
    if (error) return fail(error)
    return {
      ok: true,
      value: ((data ?? []) as Record<string, unknown>[]).map(t => ({
        id: String(t.id), audience: String(t.audience) as Audience, market: String(t.market),
        name: String(t.name), note: String(t.note),
      })),
    }
  } catch (e) {
    return fail(e)
  }
}

/* --------------------------------------------------------- follow-ups -- */

export type FollowupState = 'open' | 'done' | 'overdue'

export interface Followup {
  id: string
  audience: 'seller' | 'business'
  partner_id: string | null
  account_id: string | null
  market: string | null
  version_id: string
  document_key: string
  document_label: string
  reason: string
  due_on: string
  state: FollowupState
  note: string | null
  created_at: string | null
  created_by: string | null
  done_at: string | null
  done_by: string | null
  /** The seller's or account's name: the operator's read only (`withNames`). */
  name: string | null
}

/* What a seller or an account reads of its own: no note, which is the
   marketplace's. The operator's read adds the note and who it is for. */
const FOLLOWUP = 'id, audience, partner_id, account_id, market, version_id, document_key, document_label, reason, due_on, state, created_at, created_by, done_at, done_by'
const FOLLOWUP_OPERATOR = `${FOLLOWUP}, note, partner:partners(name), account:enterprise_accounts(company)`

function toFollowup(r: Record<string, unknown>): Followup {
  return {
    id: String(r.id), audience: r.audience === 'business' ? 'business' : 'seller',
    partner_id: str(r.partner_id), account_id: str(r.account_id), market: str(r.market),
    version_id: String(r.version_id), document_key: String(r.document_key), document_label: String(r.document_label),
    reason: String(r.reason ?? 'Document needed'), due_on: String(r.due_on), state: String(r.state) as FollowupState,
    note: str(r.note), created_at: str(r.created_at), created_by: str(r.created_by),
    done_at: str(r.done_at), done_by: str(r.done_by),
    name: str((r.partner as Record<string, unknown> | null)?.name ?? (r.account as Record<string, unknown> | null)?.company),
  }
}

/**
 * Follow-ups, soonest due first; filtered by state, seller or account.
 * `withNames` is the operator's read: the note, and the seller's or account's
 * name. A seller's or account's own read has neither.
 */
export async function listFollowups(
  filter: { state?: FollowupState | FollowupState[]; partnerId?: string; accountId?: string; withNames?: boolean } = {},
): Promise<Kept<Followup[]>> {
  try {
    let q = supabase.from('onboarding_followups').select(filter.withNames ? FOLLOWUP_OPERATOR : FOLLOWUP)
    if (Array.isArray(filter.state)) q = q.in('state', filter.state)
    else if (filter.state) q = q.eq('state', filter.state)
    if (filter.partnerId) q = q.eq('partner_id', filter.partnerId)
    if (filter.accountId) q = q.eq('account_id', filter.accountId)
    const { data, error } = await q.order('due_on')
    if (error) return fail(error)
    return { ok: true, value: ((data ?? []) as unknown as Record<string, unknown>[]).map(toFollowup) }
  } catch (e) {
    return fail(e)
  }
}

/** The document came in: the follow-up is closed (who and when are stamped by the database). */
export async function closeFollowup(id: string, note?: string): Promise<Kept<Followup>> {
  try {
    const patch: Record<string, unknown> = { state: 'done' }
    if (note !== undefined) patch.note = note
    const { data, error } = await supabase.from('onboarding_followups').update(patch).eq('id', id).select(FOLLOWUP_OPERATOR).single()
    if (error) return fail(error)
    return { ok: true, value: toFollowup(data as Record<string, unknown>) }
  } catch (e) {
    return fail(e)
  }
}
