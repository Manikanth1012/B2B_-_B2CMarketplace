import { describe, it, expect } from 'vitest'
import { statusTone, priceStandingStatus } from './consoleTone'

/* Every key the console's StatusPill and PriorityPill have ever coloured, with
   the tone it carried before the restyle (green = success, amber = warning,
   red = danger, blue = info, grey = neutral). */
const expected: Record<string, string> = {
  pending: 'warning', approved: 'success', rejected: 'danger', cleared: 'success',
  current: 'info', open: 'info', resolved: 'success', active: 'success',
  paused: 'warning', escalated: 'danger', degraded: 'warning', healthy: 'success',
  live: 'success', draft: 'neutral', deprecated: 'warning', sunset: 'danger',
  supported: 'info', retired: 'danger', revoked: 'danger', expired: 'neutral',
  rotating: 'warning', refused: 'danger', suspended: 'danger', sandbox: 'info',
  production: 'success', required: 'warning', delivered: 'success',
  unhandled: 'danger', timeout: 'danger', not_configured: 'neutral',
  configured: 'info', verified: 'success', failing: 'danger', passed: 'success',
  failed: 'danger',
  P1: 'danger', P2: 'warning', P3: 'info', P4: 'neutral',
}

/* The account screens' words: orders, subscriptions, refunds, bills, team
   members and tickets. Done is green, moving is blue, waiting is amber,
   refused or broken is red. */
const account: Record<string, string> = {
  placed: 'info', processing: 'info', shipped: 'info', 'in-transit': 'info',
  'partly-failed': 'danger', refunded: 'success', cancelled: 'danger',
  requested: 'warning', declined: 'danger', partial: 'info',
  paid: 'success', overdue: 'danger',
  invited: 'warning',
  new: 'warning', inprogress: 'info', closed: 'success',
  waiting: 'warning',
}

/* Enquiries. `requested`, `open`, `declined`, `closed` and `expired` were
   already mapped above and keep what they had (a demo `requested` is amber, as
   a refund `requested` is — waiting on somebody). `quoted` and `answered` are
   amber because the ball is with the buyer. */
const enquiries: Record<string, string> = {
  submitted: 'info', quoted: 'warning', accepted: 'success',
  scheduled: 'success', done: 'success', answered: 'warning', withdrawn: 'neutral',
}

const prices: Record<string, string> = { 'in force': 'success', ended: 'neutral', 'starts later': 'info' }

describe('statusTone', () => {
  for (const [status, tone] of Object.entries(prices)) {
    it(`price: ${status} -> ${tone}`, () => expect(statusTone(status)).toBe(tone))
  }
  for (const [status, tone] of Object.entries(enquiries)) {
    it(`enquiry: ${status} -> ${tone}`, () => expect(statusTone(status)).toBe(tone))
  }
  for (const [status, tone] of Object.entries(expected)) {
    it(`${status} -> ${tone}`, () => expect(statusTone(status)).toBe(tone))
  }
  for (const [status, tone] of Object.entries(account)) {
    it(`account: ${status} -> ${tone}`, () => expect(statusTone(status)).toBe(tone))
  }
  for (const [status, tone] of [['retiring', 'warning'], ['dropped', 'neutral'], ['disabled', 'danger'], ['sent', 'success']] as const) {
    it(`TM Forum: ${status} -> ${tone}`, () => expect(statusTone(status)).toBe(tone))
  }
  it('unknown statuses are neutral', () => {
    expect(statusTone('something_new')).toBe('neutral')
    expect(statusTone('')).toBe('neutral')
  })
  it('does not trip over object prototype keys', () => {
    expect(statusTone('constructor')).toBe('neutral')
  })
})

describe('priceStandingStatus', () => {
  it('renames only a scheduled price, and its tone is info', () => {
    expect(priceStandingStatus('scheduled')).toBe('starts later')
    expect(statusTone(priceStandingStatus('scheduled'))).toBe('info')
    expect(priceStandingStatus('in force')).toBe('in force')
    expect(statusTone(priceStandingStatus('in force'))).toBe('success')
    expect(statusTone(priceStandingStatus('ended'))).toBe('neutral')
    expect(statusTone(priceStandingStatus('withdrawn'))).toBe('neutral')
  })
  it('leaves the enquiry reading of scheduled alone', () => {
    expect(statusTone('scheduled')).toBe('success')
  })
})
