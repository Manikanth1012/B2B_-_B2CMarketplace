// Delivery rules (spec 37, phase 1): the pure TS mirror of 20261224100000.
import { describe, it, expect } from 'vitest'
import {
  smsSegments, routeDecision, ianaOf, quietUntil, quietLine, retryDelayMinutes, nextAfterFailure, receiptOutcome,
  sandboxOutcome, sandboxDigits, waParams, keywordAction, liveBlockers, keyStatus, webhookUrl,
} from './notify'
import type { RouteInput } from './notify'

describe('SMS segments follow the encoding', () => {
  it('counts GSM-7 at 160 and 153', () => {
    expect(smsSegments('a'.repeat(160)).segments).toBe(1)
    expect(smsSegments('a'.repeat(161)).segments).toBe(2)
    expect(smsSegments('a'.repeat(306)).segments).toBe(2)
    expect(smsSegments('a'.repeat(307)).segments).toBe(3)
  })
  it('counts an extension character twice', () => {
    expect(smsSegments('€'.repeat(80)).segments).toBe(1)
    expect(smsSegments('€'.repeat(81)).segments).toBe(2)
  })
  it('switches to UCS-2 at 70 and 67 for Arabic or emoji', () => {
    expect(smsSegments('ب'.repeat(70))).toEqual({ encoding: 'UCS-2', units: 70, segments: 1 })
    expect(smsSegments('ب'.repeat(71)).segments).toBe(2)
    expect(smsSegments('ب'.repeat(134)).segments).toBe(2)
    expect(smsSegments('ب'.repeat(135)).segments).toBe(3)
    expect(smsSegments('ok 😀').encoding).toBe('UCS-2')
    expect(smsSegments('😀'.repeat(35)).units).toBe(70)
  })
})

const base = (over: Partial<RouteInput> = {}): RouteInput => ({
  kind: 'sms',
  rule: { name: 'Order updates', class: 'service', mandatory: false, enabled: true, kinds: ['sms', 'email'] },
  pref: null,
  gateway: k => `ch-sbx-${k}`,
  hasAddress: () => true,
  optedOut: () => false,
  ...over,
})

describe('the class and consent decision', () => {
  it('queues an ordinary row on its gateway, and a row with no rule is transactional', () => {
    expect(routeDecision(base())).toEqual({ state: 'queued', kind: 'sms', gateway: 'ch-sbx-sms', cls: 'service' })
    expect(routeDecision(base({ rule: null })).cls).toBe('transactional')
  })
  it('needs dated consent for marketing', () => {
    const rule = { name: 'Digest', class: 'marketing' as const, mandatory: false, enabled: true, kinds: ['sms'] }
    expect(routeDecision(base({ rule })).state).toBe('suppressed')
    expect(routeDecision(base({ rule, pref: { enabled: true, kinds: ['sms'], consented_at: null } })).state).toBe('suppressed')
    expect(routeDecision(base({ rule, pref: { enabled: true, kinds: ['sms'], consented_at: '2026-12-24' } })).state).toBe('queued')
  })
  it('suppresses by preference unless mandatory', () => {
    expect(routeDecision(base({ pref: { enabled: false, kinds: ['sms'], consented_at: null } })).state).toBe('suppressed')
    expect(routeDecision(base({ pref: { enabled: true, kinds: ['email'], consented_at: null } })).state).toBe('suppressed')
    const rule = { name: 'Failed', class: 'transactional' as const, mandatory: true, enabled: true, kinds: ['sms', 'email'] }
    expect(routeDecision(base({ rule, pref: { enabled: true, kinds: ['email'], consented_at: null } })).state).toBe('queued')
  })
  it('says why when there is no gateway or address', () => {
    expect(routeDecision(base({ gateway: () => null }))).toMatchObject({ state: 'suppressed', reason: 'No connected gateway for sms' })
    expect(routeDecision(base({ hasAddress: () => false }))).toMatchObject({ state: 'suppressed', reason: 'No address on file' })
  })
  it('stops a non-mandatory row on an opted-out kind and moves a mandatory one, or sends it in-app', () => {
    const optedOut = (k: string) => k === 'sms'
    expect(routeDecision(base({ optedOut })).state).toBe('suppressed')
    const rule = { name: 'Failed', class: 'transactional' as const, mandatory: true, enabled: true, kinds: ['sms', 'email'] }
    expect(routeDecision(base({ rule, optedOut }))).toMatchObject({ state: 'queued', kind: 'email', movedFrom: 'sms' })
    expect(routeDecision(base({ rule, optedOut: () => true }))).toMatchObject({ state: 'delivered', kind: 'inapp', movedFrom: 'sms' })
  })
  it('refuses a switched-off rule', () => {
    expect(routeDecision(base({ rule: { name: 'X', class: 'service', mandatory: false, enabled: false, kinds: ['sms'] } })).state).toBe('suppressed')
  })
})

describe('quiet hours', () => {
  const IN = { starts: '21:00', ends: '09:00', classes: ['service', 'marketing'] }
  it('reads the IANA name from the profile setting', () => {
    expect(ianaOf('Asia/Kolkata (IST)')).toBe('Asia/Kolkata')
    expect(ianaOf('Nowhere/Else')).toBeNull()
    expect(ianaOf('')).toBeNull()
  })
  it('holds a service SMS at 22:00 IST until 09:00 IST, across midnight', () => {
    const at = new Date('2026-12-24T22:00:00+05:30')
    expect(quietUntil('service', 'sms', IN, 'Asia/Kolkata', at)?.toISOString()).toBe(new Date('2026-12-25T09:00:00+05:30').toISOString())
    expect(quietUntil('service', 'sms', IN, 'Asia/Kolkata', new Date('2026-12-24T08:30:00+05:30'))?.toISOString())
      .toBe(new Date('2026-12-24T09:00:00+05:30').toISOString())
  })
  it('never holds transactional, email, or a message outside the window', () => {
    const at = new Date('2026-12-24T22:00:00+05:30')
    expect(quietUntil('transactional', 'sms', IN, 'Asia/Kolkata', at)).toBeNull()
    expect(quietUntil('service', 'email', IN, 'Asia/Kolkata', at)).toBeNull()
    expect(quietUntil('service', 'sms', IN, 'Asia/Kolkata', new Date('2026-12-24T12:00:00+05:30'))).toBeNull()
  })
  it('follows the recipient time zone (Nairobi 20:00 to 08:00)', () => {
    const KE = { starts: '20:00', ends: '08:00', classes: ['service'] }
    const until = quietUntil('service', 'push', KE, 'Africa/Nairobi', new Date('2026-12-24T21:30:00+03:00'))
    expect(until?.toISOString()).toBe(new Date('2026-12-25T08:00:00+03:00').toISOString())
  })
  it('states the line on the preferences page', () => {
    expect(quietLine({ starts: '21:00', ends: '09:00', market_name: 'India' })).toBe("We don't send non-urgent messages between 21:00 and 09:00 India time.")
  })
})

describe('retries and failover', () => {
  it('waits 1, 5, 30 and 120 minutes and stops after the 5th', () => {
    expect([1, 2, 3, 4, 5].map(retryDelayMinutes)).toEqual([1, 5, 30, 120, null])
  })
  it('fails over after the gateway attempts, and fails at the cap or on a refusal', () => {
    const o = { attempts: 0, onGateway: 0, retryAttempts: 2, permanent: false, failover: 'ch-002', failoverReady: true, gateway: 'ch-001' }
    expect(nextAfterFailure(o)).toEqual({ state: 'queued', gateway: 'ch-001', delayMinutes: 1, failedOver: false })
    expect(nextAfterFailure({ ...o, attempts: 1, onGateway: 1 })).toEqual({ state: 'queued', gateway: 'ch-002', delayMinutes: 5, failedOver: true })
    expect(nextAfterFailure({ ...o, attempts: 1, onGateway: 1, failoverReady: false })).toMatchObject({ gateway: 'ch-001' })
    expect(nextAfterFailure({ ...o, attempts: 4 })).toEqual({ state: 'failed' })
    expect(nextAfterFailure({ ...o, permanent: true })).toEqual({ state: 'failed' })
    expect(nextAfterFailure({ ...o, sandbox: true })).toMatchObject({ delayMinutes: 0 })
  })
})

describe('state ranks and receipts', () => {
  it('applies forward moves and refuses backward ones', () => {
    expect(receiptOutcome('sent', 'delivered')).toBe('applied')
    expect(receiptOutcome('delivered', 'read')).toBe('applied')
    expect(receiptOutcome('read', 'delivered')).toBe('stale')
    expect(receiptOutcome('sent', 'sent')).toBe('stale')
    expect(receiptOutcome('sent', 'failed')).toBe('applied')
    expect(receiptOutcome('delivered', 'failed')).toBe('stale')
    expect(receiptOutcome('failed', 'delivered')).toBe('stale')
    expect(receiptOutcome('sent', null)).toBe('unmapped')
  })
})

describe('the sandbox', () => {
  it('chooses by the last two digits', () => {
    expect(sandboxDigits('+91 98000 00013')).toBe('13')
    expect(sandboxDigits('demo13@example.com')).toBe('13')
    expect(sandboxDigits('demo@example.com')).toBeNull()
    expect(sandboxOutcome('+91 98000 00013', 'sms', 0)).toBe('permanent')
    expect(sandboxOutcome('+91 98000 00077', 'sms', 0)).toBe('transient')
    expect(sandboxOutcome('+91 98000 00077', 'sms', 2)).toBe('ok')
    expect(sandboxOutcome('fcm:user_13', 'push', 0)).toBe('ok')
  })
})

describe('templates, keywords and the mode', () => {
  it('reads WhatsApp parameters back from the filled body', () => {
    expect(waParams('Order {order} ships on {due}. {link}', 'Order ORD-1 ships on 25 Dec. https://x', ['order', 'due'])).toEqual(['ORD-1', '25 Dec'])
    expect(waParams('Hi {recipient}', 'Hello Priya', ['recipient'])).toBeNull()
    expect(waParams('Price (x) {amount}?', 'Price (x) INR 5?', ['amount'])).toEqual(['INR 5'])
    expect(waParams('Hi', 'Hi', [])).toEqual([])
  })
  it('matches keywords exactly, ignoring case and spaces, per market', () => {
    const words = [{ market: '*', word: 'STOP', action: 'stop' as const }, { market: 'IN', word: 'ROKO', action: 'stop' as const },
                   { market: '*', word: 'START', action: 'start' as const }]
    expect(keywordAction('  stop ', 'KE', words)).toBe('stop')
    expect(keywordAction('roko', 'IN', words)).toBe('stop')
    expect(keywordAction('roko', 'KE', words)).toBeNull()
    expect(keywordAction('please stop', 'IN', words)).toBeNull()
    expect(keywordAction('Start', 'AE', words)).toBe('start')
  })
  it('lists the kinds that block live mode', () => {
    const rules = [{ enabled: true, kinds: ['inapp', 'sms', 'email'] }, { enabled: false, kinds: ['whatsapp'] }]
    expect(liveBlockers(rules, [{ kind: 'email', mode: 'live', enabled: true, status: 'verified' },
                                { kind: 'sms', mode: 'sandbox', enabled: true, status: 'verified' }])).toEqual(['sms'])
  })
  it('shows a key as a hint and a date, never more', () => {
    expect(keyStatus('4821', '2026-12-12', false, true)).toBe('Set in Vault · ends 4821 · 12 Dec 2026')
    expect(keyStatus('4821', null, false, false)).toBe('Not set in Vault (hint ends 4821)')
    expect(keyStatus('4821', '2026-12-12', false)).toBe('Hint ends 4821 · 12 Dec 2026')
    expect(keyStatus(null, null, false)).toBe('Not set')
    expect(keyStatus('sk_live_abcdef4821', null, false, true)).toBe('Set in Vault · ends 4821')
    expect(keyStatus(null, null, true)).toBe('Sandbox: no key')
    expect(webhookUrl('https://p.supabase.co/', 'ch-002')).toBe('https://p.supabase.co/functions/v1/notify-webhook/ch-002/receipt')
  })
})
