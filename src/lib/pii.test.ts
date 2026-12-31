import { describe, expect, it } from 'vitest'
import { readFileSync } from 'node:fs'
import {
  PII_TAGGED, PII_TAGGED_LATER, defaultVisibility, grantState, isMasked, maskValue, md5Hex, needsApproval, roleVisibility, unmaskProblem,
} from './pii'

describe('md5, as Postgres computes it', () => {
  it('matches the RFC 1321 test vectors', () => {
    expect(md5Hex('')).toBe('d41d8cd98f00b204e9800998ecf8427e')
    expect(md5Hex('abc')).toBe('900150983cd24fb0d6963f7d28e17f72')
    expect(md5Hex('message digest')).toBe('f96b697d7cb7938d525a2f31aaf161d0')
    expect(md5Hex('12345678901234567890123456789012345678901234567890123456789012345678901234567890'))
      .toBe('57edf4a22be3c955ac49da2e2107b67a')
  })
  it('is what the hash rule prints, on the trimmed lower-case value', () => {
    expect(maskValue('hash', ' Asha ')).toBe(`#${md5Hex('asha').slice(0, 8)}`)
  })
})

describe('who sees a field', () => {
  it('defaults sellers to what fulfilment needs, and colleagues to full', () => {
    expect(defaultVisibility('seller_counterparty', 'pi', 'name')).toBe('full')
    expect(defaultVisibility('seller_counterparty', 'pi', 'address')).toBe('full')
    expect(defaultVisibility('seller_counterparty', 'pi', 'email')).toBe('masked')
    expect(defaultVisibility('seller_counterparty', 'pii', 'bank')).toBe('hidden')
    expect(defaultVisibility('business_colleague', 'pii', 'bank')).toBe('full')
  })
  it('takes a role from the grid, else from its capability', () => {
    expect(roleVisibility({ 'role:r1': 'hidden' }, 'r1', 'pi', { pi: true, pii: true })).toEqual({ value: 'hidden', fromGrid: true })
    expect(roleVisibility({}, 'r1', 'pii', { pi: true, pii: false })).toEqual({ value: 'masked', fromGrid: false })
    expect(roleVisibility(null, 'r1', 'pi', { pi: true, pii: false })).toEqual({ value: 'full', fromGrid: false })
  })
  it('reads an address cut down to city and country as masked', () => {
    expect(isMasked({ city: 'Pune', country: 'IN' }, { cityOnly: true })).toBe(true)
    expect(isMasked({ address: '1 Road', city: 'Pune', country: 'IN' }, { cityOnly: true })).toBe(false)
  })
})

describe('the tagged-column list', () => {
  it('is the list the migration seeds', () => {
    const sql = readFileSync(new URL('../../supabase/migrations/20261215100000_personal_data_masked_by_role.sql', import.meta.url), 'utf8')
    const seed = sql.slice(sql.indexOf('insert into public.pii_columns (table_name, column_name, class, kind, rule, note)'),
      sql.indexOf(') as v(t, c, cls, k, r, n)'))
    const pairs = [...seed.matchAll(/\('([a-z_]+)',\s*'([a-z_0-9]+)',\s*'pii?'/g)].map(m => `${m[1]}.${m[2]}`).sort()
    const mine = Object.entries(PII_TAGGED).flatMap(([t, cs]) => cs.map(c => `${t}.${c}`)).sort()
    expect(mine).toEqual(pairs)
  })
  it('holds the later tags to their migrations: spec 37 and spec 38 part 8', () => {
    const p8 = readFileSync(new URL('../../supabase/migrations/20261231300000_links_and_personal_data.sql', import.meta.url), 'utf8')
    const seed = p8.slice(p8.indexOf('insert into public.pii_columns (table_name, column_name, class, kind, rule, note, tagged_by)'),
      p8.indexOf(') as v(t, c, cls, k, r, n)'))
    const pairs = [...seed.matchAll(/\('([a-z_]+)',\s*'([a-z_0-9]+)',\s*'pii?'/g)].map(m => `${m[1]}.${m[2]}`)
    const s37 = readFileSync(new URL('../../supabase/migrations/20261224100000_notifications_are_delivered.sql', import.meta.url), 'utf8')
    expect(s37).toContain("values ('notification_log', 'recipient', 'pi', 'free_text', 'redact',")
    const mine = Object.entries(PII_TAGGED_LATER).flatMap(([t, cs]) => cs.map(c => `${t}.${c}`)).sort()
    expect(mine).toEqual([...pairs, 'notification_log.recipient'].sort())
  })
})

describe('the masking rules (the same as pii_mask)', () => {
  it('keeps the first letter and the domain of an email', () => {
    expect(maskValue('partial_email', 'asha.rao@gmail.com')).toBe('a•••@gmail.com')
    expect(maskValue('partial_email', 'no-at-sign')).toBe('n•••')
  })
  it('keeps the last two digits of a phone', () => {
    expect(maskValue('partial_phone', '+91 98450 12312')).toBe('•••• ••12')
    expect(maskValue('partial_phone', '12')).toBe('•••• ••')
  })
  it('turns a name into up to three initials', () => {
    expect(maskValue('initials', 'Asha  Sharma')).toBe('A. S.')
    expect(maskValue('initials', 'priya devi raman iyer')).toBe('P. D. R.')
  })
  it('keeps the city and country of an address', () => {
    expect(maskValue('city_only', '12 MG Road, Bengaluru, India')).toBe('Bengaluru, India')
    expect(maskValue('city_only', 'Flat 4, Nairobi')).toBe('Nairobi')
    expect(maskValue('city_only', '12 MG Road')).toBe('[hidden]')
  })
  it('keeps the last four of an account or ID', () => {
    expect(maskValue('last4', 'GB29 NWBK 6016 1331 9268 19')).toBe('•••• 6819')
    expect(maskValue('last4', '1234')).toBe('••••')
  })
  it('redacts, and redacts any rule it does not know', () => {
    expect(maskValue('redact', 'ABCDE1234F')).toBe('[hidden]')
    expect(maskValue('something-else', 'x')).toBe('[hidden]')
  })
  it('hashes stably, ignoring case and spaces, so two rows can be matched', () => {
    expect(maskValue('hash', 'Asha')).toBe(maskValue('hash', ' asha '))
    expect(maskValue('hash', 'Asha')).not.toBe(maskValue('hash', 'Ravi'))
    expect(maskValue('hash', 'Asha')).toMatch(/^#[0-9a-f]{8}$/)
  })
  it('leaves nothing and blanks alone', () => {
    expect(maskValue('redact', null)).toBeNull()
    expect(maskValue('redact', '')).toBe('')
  })
})

describe('telling a masked value from a real one', () => {
  it('recognises bullets, [hidden] and a hash', () => {
    expect(isMasked('a•••@gmail.com')).toBe(true)
    expect(isMasked('[hidden]')).toBe(true)
    expect(isMasked('#0a1b2c3d')).toBe(true)
    expect(isMasked('asha@gmail.com')).toBe(false)
    expect(isMasked(null)).toBe(false)
  })
  it('reads initials as masked only when the column is masked that way', () => {
    expect(isMasked('A. S.')).toBe(false)
    expect(isMasked('A. S.', { initials: true })).toBe(true)
    expect(isMasked('Asha Sharma', { initials: true })).toBe(false)
  })
  it('looks inside an address object', () => {
    expect(isMasked({ address: '[hidden]' })).toBe(true)
    expect(isMasked({ city: 'Pune', country: 'IN' })).toBe(false)
  })
})

describe('an unmask request', () => {
  it('needs a reason of at least ten characters', () => {
    expect(unmaskProblem({ reason: 'too short', scope: 'field', minutes: 15 })).toMatch(/10 characters/)
    expect(unmaskProblem({ reason: '   checking a payout  ', scope: 'field', minutes: 60 })).toBeNull()
  })
  it('lasts 15 minutes, an hour or a day, never longer', () => {
    expect(unmaskProblem({ reason: 'checking a payout', scope: 'record', minutes: 120 as never })).toMatch(/15 minutes/)
    expect(unmaskProblem({ reason: 'checking a payout', scope: 'record', minutes: 1440 })).toBeNull()
  })
  it('waits for a second operator for PII or a whole record', () => {
    expect(needsApproval('field', 'pi')).toBe(false)
    expect(needsApproval('field', 'pii')).toBe(true)
    expect(needsApproval('record', 'pi')).toBe(true)
  })
  it('reads expiry off the clock', () => {
    const now = new Date('2026-12-14T10:00:00Z')
    expect(grantState({ status: 'active', expires_at: '2026-12-14T10:15:00Z' }, now)).toBe('active')
    expect(grantState({ status: 'active', expires_at: '2026-12-14T09:59:00Z' }, now)).toBe('expired')
    expect(grantState({ status: 'pending', expires_at: null }, now)).toBe('pending')
  })
})
