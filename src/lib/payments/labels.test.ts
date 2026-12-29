// The UPI and M-Pesa masks, the instrument labels and the PAN-shaped guard
// (spec 38 part 2, SEC-13 and SEC-30). The same cases are pinned on the server
// side: the migration's self-check asserts them against
// payment_instrument_label, and the text check below keeps the two in step.
import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'
import { PAN_SHAPED, looksLikePan, maskUpi, maskMsisdn, instrumentLabelFor } from './labels'

const migration = readFileSync(new URL('../../../supabase/migrations/20261229200000_payments_are_decided_by_the_server.sql', import.meta.url), 'utf8')

describe('the masks', () => {
  it('shows the first three characters of a UPI ID and its handle', () => {
    expect(maskUpi('priya@okhdfcbank')).toBe('pri…@okhdfcbank')
    expect(maskUpi('  ab@ybl ')).toBe('ab…@ybl')
    expect(maskUpi('9886041127@paytm')).toBe('988…@paytm')
    expect(maskUpi('no-at-sign')).toBe('…')
    expect(maskUpi(null)).toBe('…')
  })

  it('shows the last four digits of a mobile number', () => {
    expect(maskMsisdn('254722000123')).toBe('•••• 0123')
    expect(maskMsisdn('0722 431 908')).toBe('•••• 1908')
    expect(maskMsisdn('+254 (722) 431-908')).toBe('•••• 1908')
    expect(maskMsisdn('123')).toBe('••••')
    expect(maskMsisdn(undefined)).toBe('••••')
  })
})

describe('the instrument label', () => {
  /* The table the self-check of 20261229200000 asserts for payment_instrument_label. */
  const SERVER: [string, string, { brand?: string; last4?: string; handle?: string }, string][] = [
    ['upi', 'UPI', { handle: 'priya@okhdfcbank' }, 'UPI pri…@okhdfcbank'],
    ['mobile_money', 'M-Pesa', { handle: '254722000123' }, 'M-Pesa •••• 0123'],
    ['card', 'Card', { brand: 'Visa', last4: '1234' }, 'card ending 1234'],
    ['netbanking', 'Net banking', { handle: '4111111111111111' }, '•••• net banking'],
  ]
  it.each(SERVER)('%s is labelled as the server labels it', (kind, label, parts, want) => {
    expect(instrumentLabelFor(kind, label, parts)).toBe(want)
  })

  it('the server asserts the same table', () => {
    expect(migration).toContain("public.payment_instrument_label('upi', 'UPI', null, null, 'priya@okhdfcbank') is distinct from 'UPI pri…@okhdfcbank'")
    expect(migration).toContain("public.payment_instrument_label('mobile_money', 'M-Pesa', null, null, '254722000123') is distinct from 'M-Pesa •••• 0123'")
    expect(migration).toContain("public.payment_instrument_label('card', 'Card', 'Visa', '1234', null) is distinct from 'card ending 1234'")
    expect(migration).toContain("public.payment_instrument_label('netbanking', 'Net banking', null, null, '4111111111111111') is distinct from '•••• net banking'")
  })

  it('labels the other rails without the whole number', () => {
    expect(instrumentLabelFor('emi', 'EMI', { last4: '9876' })).toBe('EMI on the card ending 9876')
    expect(instrumentLabelFor('card', 'Card', { last4: '12' })).toBe('card')
    expect(instrumentLabelFor('mobile_wallet', 'Wallet', { brand: 'PayTM', handle: '9886041127' })).toBe('PayTM wallet •••• 1127')
    expect(instrumentLabelFor('carrier_billing', 'Bill', { handle: '9886041127' })).toBe('the Aventa bill for •••• 1127')
    expect(instrumentLabelFor('bnpl', 'BNPL', { handle: '9886041127' })).toBe('instalments on •••• 1127')
    expect(instrumentLabelFor('netbanking', 'Net banking', { handle: 'HDFC Bank' })).toBe('HDFC Bank net banking')
    expect(instrumentLabelFor('financing', 'Device plan', {})).toBe('a device plan with the financier')
    expect(instrumentLabelFor('bank_transfer', 'Bank transfer', { last4: '4321' })).toBe('bank transfer from 4321')
    for (const k of ['card', 'emi', 'upi', 'mobile_money', 'netbanking', 'mobile_wallet', 'carrier_billing', 'bnpl', 'bank_transfer', 'other']) {
      expect(looksLikePan(instrumentLabelFor(k, 'x', { handle: '4111111111111111@x', last4: '4111111111111111' }))).toBe(false)
    }
  })
})

describe('the PAN-shaped guard', () => {
  it('matches twelve digits in a row and nothing shorter or broken up', () => {
    expect(looksLikePan('4111111111111111')).toBe(true)
    expect(looksLikePan('card 411111111111')).toBe(true)
    expect(looksLikePan('41111111111')).toBe(false)
    expect(looksLikePan('4111 1111 1111 1111')).toBe(false)
    expect(looksLikePan('•••• 4242')).toBe(false)
    expect(looksLikePan('+91 98860 41127')).toBe(false)
    expect(looksLikePan(null)).toBe(false)
  })

  it('is the pattern of the database check constraints', () => {
    expect(PAN_SHAPED.source).toBe('[0-9]{12,}')
    expect(migration).toContain("check (instrument is null or instrument !~ '[0-9]{12,}')")
    expect(migration).toContain("check (kind !~ '[0-9]{12,}' and detail !~ '[0-9]{12,}')")
  })
})
