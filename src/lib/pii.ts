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
export type SubjectKind = 'shopper' | 'business' | 'seller' | 'application' | 'telco' | 'ticket'
export type Visibility = 'full' | 'masked' | 'hidden'
export const VISIBILITIES: Visibility[] = ['full', 'masked', 'hidden']
export const VISIBILITY_LABEL: Record<Visibility, string> = { full: 'Full', masked: 'Masked', hidden: 'Hidden' }

/**
 * The tagged columns, per table: the same list the migration seeds into
 * `pii_columns` (20261215100000). The guardrail test reads it to refuse a
 * base-table read of any of them, so a column tagged in a migration is added
 * here in the same change.
 */
export const PII_TAGGED: Record<string, readonly string[]> = {
  consumer_profile: ['name', 'email', 'msisdn', 'dob'],
  consumer_addresses: ['line1', 'pin', 'phone'],
  consumer_household: ['name', 'email'],
  consumer_payment_methods: ['holder'],
  consumer_documents: ['path'],
  orders: ['buyer_name', 'buyer_email', 'shipping_address'],
  support_tickets: ['opened_by'],
  enterprise_users: ['name', 'email', 'phone'],
  enterprise_billing: ['holder', 'account_number', 'mandate_signed_by', 'billing_contact'],
  partners: ['contact', 'email'],
  partner_users: ['name', 'email'],
  partner_bank: ['holder', 'account', 'iban', 'tax_id', 'pending_holder', 'pending_account'],
  partner_contacts: ['value'],
  onboarding_documents: ['path'],
  applications: ['contact_name', 'email', 'phone'],
  application_documents: ['path'],
  telco_identities: ['name', 'email', 'msisdn', 'line1', 'pin', 'dob', 'kyc_id_masked'],
}

/**
 * Tags added by later migrations, which the guardrail also holds src/ to:
 * spec 37's notification_log.recipient (20261224100000) and spec 38 part 8's
 * refunds, units and message bodies (20261231300000). pii.test.ts holds the
 * part 8 entries to that migration's seed.
 */
export const PII_TAGGED_LATER: Record<string, readonly string[]> = {
  notification_log: ['recipient', 'body'],
  refunds: ['customer', 'detail', 'evidence'],
  stock_unit: ['customer'],
}

/** The defaults for an audience a field's grid does not name (pii_default_visibility). */
export function defaultVisibility(audience: string, cls: PiiClass, kind: PiiKind): Visibility {
  if (audience === 'business_colleague') return 'full'
  if (audience === 'seller_counterparty') {
    if (cls === 'pii') return 'hidden'
    if (kind === 'email') return 'masked'
    if (kind === 'name' || kind === 'phone' || kind === 'address') return 'full'
  }
  return 'masked'
}

/** What one role sees of one field: its grid entry, else its class capability. */
export function roleVisibility(grid: Record<string, string> | null | undefined, roleId: string,
  cls: PiiClass, sees: { pi: boolean; pii: boolean }): { value: Visibility; fromGrid: boolean } {
  const v = grid?.[`role:${roleId}`]
  if (v === 'full' || v === 'masked' || v === 'hidden') return { value: v, fromGrid: true }
  return { value: (cls === 'pi' ? sees.pi : sees.pii) ? 'full' : 'masked', fromGrid: false }
}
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

/* MD5 of the UTF-8 bytes, as hex: the same digest Postgres's md5() gives, so
   the `hash` example on the Columns tab is the value the database shows. */
const MD5_S = [7, 12, 17, 22, 5, 9, 14, 20, 4, 11, 16, 23, 6, 10, 15, 21]
const MD5_K = Array.from({ length: 64 }, (_, i) => Math.floor(Math.abs(Math.sin(i + 1)) * 2 ** 32) >>> 0)

export function md5Hex(text: string): string {
  const bytes = Array.from(new TextEncoder().encode(text))
  const bitLen = bytes.length * 8
  bytes.push(0x80)
  while (bytes.length % 64 !== 56) bytes.push(0)
  for (let i = 0; i < 8; i++) bytes.push(i < 4 ? (bitLen >>> (8 * i)) & 0xff : 0)
  let a0 = 0x67452301, b0 = 0xefcdab89, c0 = 0x98badcfe, d0 = 0x10325476
  for (let chunk = 0; chunk < bytes.length; chunk += 64) {
    const m = Array.from({ length: 16 }, (_, i) =>
      bytes[chunk + i * 4] | (bytes[chunk + i * 4 + 1] << 8) | (bytes[chunk + i * 4 + 2] << 16) | (bytes[chunk + i * 4 + 3] << 24))
    let a = a0, b = b0, c = c0, d = d0
    for (let i = 0; i < 64; i++) {
      let f: number, g: number
      if (i < 16) { f = (b & c) | (~b & d); g = i }
      else if (i < 32) { f = (d & b) | (~d & c); g = (5 * i + 1) % 16 }
      else if (i < 48) { f = b ^ c ^ d; g = (3 * i + 5) % 16 }
      else { f = c ^ (b | ~d); g = (7 * i) % 16 }
      const s = MD5_S[(i >> 4) * 4 + (i % 4)]
      const sum = (a + f + MD5_K[i] + m[g]) | 0
      a = d; d = c; c = b
      b = (b + ((sum << s) | (sum >>> (32 - s)))) | 0
    }
    a0 = (a0 + a) | 0; b0 = (b0 + b) | 0; c0 = (c0 + c) | 0; d0 = (d0 + d) | 0
  }
  return [a0, b0, c0, d0].map(w => {
    let out = ''
    for (let i = 0; i < 4; i++) out += ((w >>> (8 * i)) & 0xff).toString(16).padStart(2, '0')
    return out
  }).join('')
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
      return `#${md5Hex(value.trim().toLowerCase()).slice(0, 8)}`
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
export function isMasked(value: unknown, opts: { initials?: boolean; cityOnly?: boolean } = {}): boolean {
  if (typeof value === 'object' && value !== null) {
    const v = value as Record<string, unknown>
    /* `city_only` keeps an address's city and country and drops the rest, so
       an address with nothing else in it is a masked one. */
    if (opts.cityOnly && Object.keys(v).length > 0 && Object.keys(v).every(k => k === 'city' || k === 'country')) return true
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
