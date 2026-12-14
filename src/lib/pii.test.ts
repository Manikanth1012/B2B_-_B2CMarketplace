import { describe, expect, it } from 'vitest'
import { grantState, isMasked, maskValue, needsApproval, unmaskProblem } from './pii'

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
