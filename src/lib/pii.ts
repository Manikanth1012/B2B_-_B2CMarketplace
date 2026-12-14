/**
 * Personal data: the classes, kinds and masking rules (spec 25).
 *
 * The database masks; this module mirrors its rules (`pii_mask` in
 * 20261215100000) so the Data protection screen can show a masked example,
 * and so a screen can tell a masked value from a real one and offer "Show".
 * It never masks anything on the way to the screen: what the database sends
 * is what is shown.
 */

export type PiiClass = 'pi' | 'pii'
export type PiiKind = 'name' | 'email' | 'phone' | 'address' | 'gov_id' | 'bank' | 'document' | 'free_text'
export type PiiRule = 'partial_email' | 'partial_phone' | 'initials' | 'city_only' | 'last4' | 'redact' | 'hash'
export type SubjectKind = 'shopper' | 'business' | 'seller' | 'application' | 'telco'
export type UnmaskScope = 'field' | 'record'

export const PII_CLASSES: PiiClass[] = ['pi', 'pii']
export const PII_KINDS: PiiKind[] = ['name', 'email', 'phone', 'address', 'gov_id', 'bank', 'document', 'free_text']
export const PII_RULES: PiiRule[] = ['partial_email', 'partial_phone', 'initials', 'city_only', 'last4', 'redact', 'hash']
export const UNMASK_MINUTES = [15, 60, 1440] as const
export type UnmaskMinutes = typeof UNMASK_MINUTES[number]

export const CLASS_LABEL: Record<PiiClass, string> = { pi: 'PI', pii: 'PII' }
export const KIND_LABEL: Record<PiiKind, string> = {
  name: 'Name', email: 'Email', phone: 'Phone', address: 'Address', gov_id: 'Government or tax ID',
  bank: 'Bank details', document: 'Document', free_text: 'Free text',
}
export const RULE_LABEL: Record<PiiRule, string> = {
  partial_email: 'Partial email', partial_phone: 'Last two digits', initials: 'Initials',
  city_only: 'City and country', last4: 'Last four', redact: 'Hidden', hash: 'Matching hash',
}
export const MINUTES_LABEL: Record<UnmaskMinutes, string> = { 15: '15 minutes', 60: '1 hour', 1440: '1 day' }

/** A stand-in value per kind, for the masked example on the Columns tab. */
export const SAMPLE: Record<PiiKind, string> = {
  name: 'Asha Sharma', email: 'asha.sharma@gmail.com', phone: '+91 98450 12312',
  address: '12 MG Road, Bengaluru, India', gov_id: 'ABCDE1234F', bank: 'GB29 NWBK 6016 1331 9268 19',
  document: 'evidence/APP-1042/passport.pdf', free_text: 'Something personal',
}

/** md5 is what the database uses; the screen only needs a stable stand-in. */
function shortHash(s: string): string {
  let h = 2166136261
  for (let i = 0; i < s.length; i++) {
    h ^= s.charCodeAt(i)
    h = Math.imul(h, 16777619)
  }
  return (h >>> 0).toString(16).padStart(8, '0').slice(0, 8)
}

/** The same rules as `pii_mask`. Anything not in the set redacts. */
export function maskValue(rule: string, value: string | null | undefined): string | null {
  if (value == null) return null
  if (value.trim() === '') return value
  switch (rule) {
    case 'partial_email': {
      const at = value.indexOf('@')
      return at > 0 ? `${value[0]}•••${value.slice(at)}` : `${value[0]}•••`
    }
    case 'partial_phone': {
      const digits = value.replace(/[^0-9]/g, '')
      return digits.length < 4 ? '•••• ••' : `•••• ••${digits.slice(-2)}`
    }
    case 'initials':
      return value.trim().split(/\s+/).filter(Boolean).slice(0, 3)
        .map(w => `${w[0].toUpperCase()}.`).join(' ')
    case 'city_only': {
      const parts = value.split(/\s*,\s*/)
      if (parts.length >= 3) return `${parts[parts.length - 2].trim()}, ${parts[parts.length - 1].trim()}`
      if (parts.length === 2) return parts[1].trim()
      return '[hidden]'
    }
    case 'last4': {
      const alnum = value.replace(/[^A-Za-z0-9]/g, '')
      return alnum.length <= 4 ? '••••' : `•••• ${alnum.slice(-4)}`
    }
    case 'hash':
      return `#${shortHash(value.trim().toLowerCase())}`
    default:
      return '[hidden]'
  }
}

/**
 * Whether a value the database sent is a masked one. Bullets and `[hidden]`
 * appear in no real value the marketplace stores; a hash is `#` and eight hex
 * digits. Initials ("A. S.") are recognised only when the caller says the
 * column is a masked name, because a real name can look like that.
 */
export function isMasked(value: unknown, opts: { initials?: boolean } = {}): boolean {
  if (typeof value === 'object' && value !== null) {
    const v = value as Record<string, unknown>
    return Object.values(v).some(x => isMasked(x))
  }
  if (typeof value !== 'string') return false
  if (value.includes('•') || value === '[hidden]') return true
  if (/^#[0-9a-f]{8}$/.test(value)) return true
  if (opts.initials && /^([A-Z]\.)( [A-Z]\.){0,2}$/.test(value)) return true
  return false
}

export interface UnmaskDraft {
  reason: string
  scope: UnmaskScope
  minutes: UnmaskMinutes
}

/** What is wrong with an unmask request, or null when it can be sent. */
export function unmaskProblem(d: UnmaskDraft): string | null {
  if (d.reason.trim().length < 10) return 'Give a reason of at least 10 characters.'
  if (d.scope !== 'field' && d.scope !== 'record') return 'Choose this field or this person’s record.'
  if (!UNMASK_MINUTES.includes(d.minutes)) return 'Choose 15 minutes, 1 hour or 1 day.'
  return null
}

/** Whether a request needs a second operator: a pii field, or a whole record. */
export function needsApproval(scope: UnmaskScope, cls: PiiClass | null): boolean {
  return scope === 'record' || cls === 'pii'
}

export interface GrantLike {
  status: 'pending' | 'active' | 'refused' | 'revoked'
  expires_at: string | null
}

/** pending, active, expired, refused or revoked — expiry is read off the clock. */
export function grantState(g: GrantLike, now: Date = new Date()): 'pending' | 'active' | 'expired' | 'refused' | 'revoked' {
  if (g.status === 'active') {
    return g.expires_at && new Date(g.expires_at).getTime() > now.getTime() ? 'active' : 'expired'
  }
  return g.status
}
