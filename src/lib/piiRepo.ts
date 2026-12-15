/**
 * Personal data in the database (spec 25): where to read tagged tables from,
 * and the Data protection screen's reads and writes.
 *
 * After 20261215100000 the API can no longer read a tagged column from its
 * base table; every reader goes through `<table>_protected`, which returns
 * the same rows (the caller's own RLS decides) with personal data masked for
 * an operator whose role may not see it. Before that migration the views do
 * not exist and every screen reads the base table, as it always has.
 *
 * Which one is decided once per session by asking the database to mask a
 * value: only a database with the migration can answer `[hidden]`.
 */
import { supabase } from './supabase'
import { grantState } from './pii'
import type { PiiClass, PiiKind, PiiRule, SubjectKind, UnmaskScope, UnmaskMinutes } from './pii'

export type PiiTable =
  | 'consumer_profile' | 'consumer_addresses' | 'consumer_household' | 'consumer_payment_methods'
  | 'consumer_documents' | 'orders' | 'support_tickets' | 'enterprise_users' | 'enterprise_billing'
  | 'partners' | 'partner_users' | 'partner_bank' | 'partner_contacts' | 'onboarding_documents'
  | 'applications' | 'application_documents' | 'telco_identities'

type Wire = { message?: string; code?: string } | null | undefined

export function isMissingObject(error: Wire): boolean {
  if (!error) return false
  const m = (error.message ?? '').toLowerCase()
  return error.code === '42P01' || error.code === '42883' || error.code === 'PGRST202' || error.code === 'PGRST205'
    || m.includes('does not exist') || m.includes('could not find the')
}

let probe: Promise<boolean> | null = null

/** Whether the protected views exist. Settled once; an answer that is neither
    yes nor "not there" (a network failure) is asked again next time. */
export function protectedViewsReady(): Promise<boolean> {
  if (probe) return probe
  const attempt = (async () => {
    try {
      const { data, error } = await supabase.rpc('pii_mask', { p_kind: 'name', p_rule: 'redact', p_value: 'x' })
      if (!error && data === '[hidden]') return true
      if (error && !isMissingObject(error)) probe = null
      return false
    } catch {
      /* A failed request is asked again; a client with no rpc (a test double)
         throws before the first await, and stays answered. */
      probe = null
      return false
    }
  })()
  probe = attempt
  return attempt
}

/** For tests: forget the answer. */
export function resetPiiProbe(): void {
  probe = null
}

/** The relation to read a tagged table from. */
export async function piiSource(table: PiiTable): Promise<string> {
  return (await protectedViewsReady()) ? `${table}_protected` : table
}

/* ------------------------------------------------------ the screen --- */

export interface PiiTableRow {
  table_name: string
  area: string
  label: string
  pk_column: string
  subject_kinds: string[]
  sort_order: number
}

export interface PiiColumnRow {
  table_name: string
  column_name: string
  class: PiiClass
  kind: PiiKind
  rule: PiiRule
  note: string | null
  tagged_by: string
  tagged_at: string
  /** Audience → full, masked or hidden (addendum). Missing before it. */
  visibility?: Record<string, string>
}

export interface UnmaskGrant {
  id: string
  requested_by: string
  requested_by_name: string
  subject_kind: SubjectKind
  subject_id: string
  scope: UnmaskScope
  table_name: string | null
  column_name: string | null
  class: PiiClass
  reason: string
  minutes: UnmaskMinutes
  status: 'pending' | 'active' | 'refused' | 'revoked'
  requested_at: string
  decided_by_name: string | null
  decided_at: string | null
  decision_note: string | null
  starts_at: string | null
  expires_at: string | null
  revoked_by_name: string | null
  revoked_at: string | null
}

export interface AccessLogRow {
  id: number
  viewer: string
  viewer_name: string
  subject_kind: string
  subject_id: string
  table_name: string
  column_name: string
  grant_id: string | null
  read_at: string
}

export interface RoleSight {
  id: string
  name: string
  pi: boolean
  pii: boolean
}

export interface DataProtectionSnapshot {
  /** False before the migration: the screen says so and shows nothing else. */
  available: boolean
  tables: PiiTableRow[]
  columns: PiiColumnRow[]
  grants: UnmaskGrant[]
  log: AccessLogRow[]
  roles: RoleSight[]
  /** Who is looking: their user id, and whether their role sees PII (so
      the screen offers Approve, Refuse, tagging and the grid only to them). */
  me?: { id: string | null; canPii: boolean }
  loadError?: string
}

const held = (v: unknown) => typeof v === 'string' && v !== 'none' && v !== ''

async function whoIsLooking(): Promise<{ id: string | null; canPii: boolean }> {
  try {
    const [{ data: u }, can] = await Promise.all([
      supabase.auth.getUser(),
      supabase.rpc('operator_can', { p_capability: 'pii.view_pii' }),
    ])
    return { id: u?.user?.id ?? null, canPii: !can.error && can.data === true }
  } catch {
    return { id: null, canPii: false }
  }
}

export async function loadDataProtection(): Promise<DataProtectionSnapshot> {
  const mePromise = whoIsLooking()
  const [t, c, g, l, r] = await Promise.all([
    supabase.from('pii_tables').select('table_name, area, label, pk_column, subject_kinds, sort_order').order('sort_order'),
    supabase.from('pii_columns').select('*').order('table_name').order('column_name'),
    supabase.from('pii_unmask_grants').select('*').order('requested_at', { ascending: false }).limit(200),
    supabase.from('pii_access_log').select('*').order('read_at', { ascending: false }).limit(500),
    supabase.from('operator_roles').select('id, name, capabilities, sort_order').order('sort_order'),
  ])
  if (isMissingObject(t.error) || isMissingObject(c.error)) {
    return { available: false, tables: [], columns: [], grants: [], log: [], roles: [] }
  }
  const failed = t.error ?? c.error ?? g.error ?? l.error ?? r.error
  const roles = ((r.data ?? []) as { id: string; name: string; capabilities: Record<string, unknown> | null }[])
    .map(x => ({ id: x.id, name: x.name, pi: held(x.capabilities?.['pii.view_pi']), pii: held(x.capabilities?.['pii.view_pii']) }))
  return {
    available: true,
    tables: (t.data ?? []) as PiiTableRow[],
    columns: (c.data ?? []) as PiiColumnRow[],
    grants: (g.data ?? []) as UnmaskGrant[],
    log: (l.data ?? []) as AccessLogRow[],
    roles,
    me: await mePromise,
    ...(failed ? { loadError: `Data protection did not load (${failed.message}).` } : {}),
  }
}

export type Done<T = undefined> = { ok: true; value: T } | { ok: false; reason: string }

const fail = (error: Wire): { ok: false; reason: string } => ({
  ok: false,
  reason: isMissingObject(error)
    ? 'Masking is not switched on in this database yet (migration 20261215100000).'
    : (error?.message ?? 'That did not go through.'),
})

export interface UnmaskRequest {
  subjectKind: SubjectKind
  subjectId: string
  scope: UnmaskScope
  reason: string
  minutes: UnmaskMinutes
  table?: string
  column?: string
}

export interface UnmaskResult {
  id: string
  status: 'pending' | 'active'
  class: PiiClass
  expires_at: string | null
  existing: boolean
}

/** Ask. An active pii grant is opened at once, so the next read shows it. */
export async function requestUnmask(req: UnmaskRequest): Promise<Done<UnmaskResult>> {
  const { data, error } = await supabase.rpc('request_pii_unmask', {
    p_subject_kind: req.subjectKind, p_subject_id: req.subjectId, p_scope: req.scope,
    p_reason: req.reason.trim(), p_minutes: req.minutes,
    p_table: req.scope === 'field' ? (req.table ?? null) : null,
    p_column: req.scope === 'field' ? (req.column ?? null) : null,
  })
  if (error) return fail(error)
  const value = data as UnmaskResult
  if (value.status === 'active' && value.class === 'pii') {
    const opened = await supabase.rpc('open_pii_grant', { p_grant: value.id })
    if (opened.error) return fail(opened.error)
  }
  return { ok: true, value }
}

/** Where one request stands, read off the clock: pending, active, expired,
    refused or revoked. */
export async function grantStatus(id: string): Promise<Done<'pending' | 'active' | 'expired' | 'refused' | 'revoked'>> {
  const { data, error } = await supabase.from('pii_unmask_grants').select('status, expires_at').eq('id', id).maybeSingle()
  if (error) return fail(error)
  if (!data) return { ok: false, reason: 'That request is no longer on record.' }
  return { ok: true, value: grantState(data as { status: 'pending' | 'active' | 'refused' | 'revoked'; expires_at: string | null }) }
}

/** Open an approved pii grant of one's own, so its values show. */
export async function openGrant(id: string): Promise<Done> {
  const { error } = await supabase.rpc('open_pii_grant', { p_grant: id })
  return error ? fail(error) : { ok: true, value: undefined }
}

export async function approveUnmask(id: string, note?: string): Promise<Done> {
  const { error } = await supabase.rpc('approve_pii_unmask', { p_grant: id, p_note: note?.trim() || null })
  return error ? fail(error) : { ok: true, value: undefined }
}

export async function refuseUnmask(id: string, note?: string): Promise<Done> {
  const { error } = await supabase.rpc('refuse_pii_unmask', { p_grant: id, p_note: note?.trim() || null })
  return error ? fail(error) : { ok: true, value: undefined }
}

export async function revokeUnmask(id: string): Promise<Done> {
  const { error } = await supabase.rpc('revoke_pii_unmask', { p_grant: id })
  return error ? fail(error) : { ok: true, value: undefined }
}

export async function tagColumn(c: {
  table: string; column: string; cls: PiiClass; kind: PiiKind; rule: PiiRule; note?: string
}): Promise<Done> {
  const { error } = await supabase.rpc('tag_pii_column', {
    p_table: c.table, p_column: c.column, p_class: c.cls, p_kind: c.kind, p_rule: c.rule,
    p_note: c.note?.trim() || null,
  })
  return error ? fail(error) : { ok: true, value: undefined }
}

/** Replace one field's visibility grid (addendum). */
export async function setVisibility(table: string, column: string, grid: Record<string, string>): Promise<Done> {
  const { error } = await supabase.rpc('set_pii_visibility', { p_table: table, p_column: column, p_visibility: grid })
  return error ? fail(error) : { ok: true, value: undefined }
}

export async function untagColumn(table: string, column: string, note: string): Promise<Done> {
  const { error } = await supabase.rpc('untag_pii_column', { p_table: table, p_column: column, p_note: note.trim() })
  return error ? fail(error) : { ok: true, value: undefined }
}
