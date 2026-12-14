/* The placeholder catalogue (spec 26), as rules. No React and no Supabase.

   `notification_placeholders` says which `{key}` a template may use, what fills
   it, which events provide it and what the preview shows. Before the migration
   is applied the screens use `fallbackCatalogue()` (in notifications.ts), built
   from the fixed list they had. */

export type PlaceholderSource = 'event' | 'recipient' | 'fixed'
export type PlaceholderFormat = 'text' | 'date' | 'money' | 'number' | 'link'
export type PersonalData = 'none' | 'pi' | 'pii'

export interface Placeholder {
  key: string
  label: string
  description: string
  source: PlaceholderSource
  fixed_value: string | null
  format: PlaceholderFormat
  sample: string
  /** Notification event ids that provide it; empty means every event. */
  events: string[]
  personal: PersonalData
  retired_at: string | null
  updated_by: string | null
  updated_at: string | null
}

export const SOURCE_LABEL: Record<PlaceholderSource, string> = {
  event: 'Passed by the event', recipient: 'The person being told', fixed: 'A fixed value',
}
export const FORMAT_LABEL: Record<PlaceholderFormat, string> = {
  text: 'Text', date: 'Date', money: 'Money', number: 'Number', link: 'Link',
}
export const PERSONAL_LABEL: Record<PersonalData, string> = {
  none: 'No personal data', pi: 'Personal information', pii: 'Identifies a person',
}

const KEY = /^[a-z]+(_[a-z]+)*$/

export const isLive = (p: Placeholder): boolean => p.retired_at === null
export const isPersonal = (p: Placeholder): boolean => p.personal !== 'none'

/** Whether the event can fill it. No event (a template not yet tied to one) is not a reason to refuse. */
export function providedBy(p: Placeholder, eventId: string | null | undefined): boolean {
  return !eventId || p.events.length === 0 || p.events.includes(eventId)
}

/** What the editor's picker offers: live keys the event provides. */
export function pickable(cat: readonly Placeholder[], eventId: string | null | undefined): Placeholder[] {
  return cat.filter(p => isLive(p) && providedBy(p, eventId))
}

const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec']

/** The sample as the preview shows it, by format: an ISO date as '04 Dec 2026',
    a bare number as money to two places in the given currency (the same shape
    as `money()` in notifications.ts, never a bare symbol), anything else as written. */
export function formatSample(
  p: Pick<Placeholder, 'format' | 'sample' | 'fixed_value' | 'source'>, currency = 'USD',
): string {
  const raw = (p.source === 'fixed' && p.fixed_value ? p.fixed_value : p.sample).trim()
  if (p.format === 'date') {
    const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(raw)
    if (m && Number(m[2]) >= 1 && Number(m[2]) <= 12) return `${m[3]} ${MONTHS[Number(m[2]) - 1]} ${m[1]}`
    return raw
  }
  if (p.format === 'money' && /^-?\d+(\.\d+)?$/.test(raw)) return `${currency} ${Number(raw).toFixed(2)}`
  return raw
}

/** The map `preview()` fills from: every live key's formatted sample. */
export function sampleMap(cat: readonly Placeholder[], currency = 'USD'): Record<string, string> {
  return Object.fromEntries(cat.filter(isLive).map(p => [p.key, formatSample(p, currency)]))
}

export const keysIn = (text: string): string[] =>
  [...new Set((text.match(/\{([a-z_]+)\}/g) ?? []).map(f => f.slice(1, -1)))]

export interface Verdict { errors: string[]; warnings: string[] }

/** Unknown or retired keys are errors; a live key the event does not provide is a warning. */
export function checkPlaceholders(
  text: string, cat: readonly Placeholder[], eventId: string | null | undefined, eventLabel?: string,
): Verdict {
  const errors: string[] = []
  const warnings: string[] = []
  for (const k of keysIn(text)) {
    const p = cat.find(x => x.key === k)
    if (!p) errors.push(`Nothing fills in {${k}} — it would be sent as written`)
    else if (!isLive(p)) errors.push(`{${k}} is retired — it would be sent as written`)
    else if (!providedBy(p, eventId)) {
      warnings.push(`{${k}} is not provided by '${eventLabel ?? eventId}'; it would be sent as written`)
    }
  }
  return { errors, warnings }
}

export interface WordingRef { id: string; label: string; text: string }

/** The live wording that uses a key, by name, so a refusal can say where. */
export function usedBy(key: string, wording: readonly WordingRef[]): string[] {
  return wording.filter(w => w.text.includes(`{${key}}`)).map(w => w.label)
}

/** Why a key cannot be retired now, or null. */
export function retireBlock(p: Placeholder, wording: readonly WordingRef[]): string | null {
  if (!isLive(p)) return 'Already retired'
  const used = usedBy(p.key, wording)
  if (used.length === 0) return null
  const shown = used.slice(0, 3).join('; ')
  return `Used by ${shown}${used.length > 3 ? ` and ${used.length - 3} more` : ''}`
}

export interface PlaceholderDraft {
  key: string
  label: string
  description: string
  source: PlaceholderSource
  fixed_value: string
  format: PlaceholderFormat
  sample: string
  events: string[]
  personal: PersonalData
}

export function toDraft(p: Placeholder): PlaceholderDraft {
  return {
    key: p.key, label: p.label, description: p.description, source: p.source,
    fixed_value: p.fixed_value ?? '', format: p.format, sample: p.sample, events: [...p.events], personal: p.personal,
  }
}

export const BLANK_DRAFT: PlaceholderDraft = {
  key: '', label: '', description: '', source: 'event', fixed_value: '', format: 'text', sample: '', events: [], personal: 'none',
}

export type Check = { ok: true } | { ok: false; reason: string }

/** Mirrors save_notification_placeholder, so the drawer explains a refusal in words. */
export function validateDraft(d: PlaceholderDraft, existing: readonly Placeholder[], isNew: boolean): Check {
  const key = d.key.trim()
  if (!KEY.test(key) || key.length > 40) return { ok: false, reason: 'A key is lower-case words joined by underscores, for example support_email' }
  if (isNew && existing.some(p => p.key === key)) return { ok: false, reason: `{${key}} already exists` }
  if (!d.label.trim()) return { ok: false, reason: 'Give the placeholder a label' }
  if (d.source === 'fixed' && !d.fixed_value.trim()) return { ok: false, reason: 'A fixed placeholder needs its value' }
  if (d.source !== 'fixed' && !d.sample.trim()) return { ok: false, reason: 'Give a sample for the preview' }
  return { ok: true }
}

/** The payload save_notification_placeholder takes. */
export function toPayload(d: PlaceholderDraft): Record<string, unknown> {
  const fixed = d.source === 'fixed'
  return {
    key: d.key.trim(), label: d.label.trim(), description: d.description.trim(), source: d.source,
    fixed_value: fixed ? d.fixed_value.trim() : null, format: d.format,
    sample: d.sample.trim() || (fixed ? d.fixed_value.trim() : ''), events: d.events, personal: d.personal,
  }
}
