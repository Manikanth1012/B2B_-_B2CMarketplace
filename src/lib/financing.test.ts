import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'
import {
  financingQuote, aprConsistent, termsFor, basketProblem, DEVICES_ONLY, prescreenText, prescreenProblem,
  declineText, arrearsText, holdUntil, pollDelay, applicationStatus, planStatus, wouldApply, mapStatus,
  canSimulate, canGoLive, retryDelayMinutes, fundedByLine,
} from './financing'
import type { RateCardRow } from './financing'
import { financingProblem } from './gateway'
import type { PaymentMethod } from './gateway'

const row = (over: Partial<RateCardRow> = {}): RateCardRow => ({
  id: 'sandbox-IN-12', provider_id: 'sandbox', provider: 'Aventa Sandbox Financier', sandbox: true,
  complaints_url: 'https://x/complaints', help_phone: null, market: 'IN', currency: 'INR', term_months: 12,
  interest_rate_pct: 15.24, apr_pct: 16, upfront_fee: 199, monthly_fee: 0, funded_by: 'buyer',
  min_amount: 5000, max_amount: 200000, category_ids: ['device'], cooling_off_days: 14,
  representative_amount: 50000, representative_example: 'x', ...over,
})

/* The seeded rate card, read from the migration so the two cannot drift. */
const sql = readFileSync(new URL('../../supabase/migrations/20261220200000_device_financing.sql', import.meta.url), 'utf8')
const seeded = [...sql.matchAll(/\('(sandbox-[A-Z]{2}-\d+)',\s*'([A-Z]{2})',\s*(\d+),\s*([\d.]+),\s*([\d.]+),\s*([\d.]+),\s*([\d.]+),\s*'(\w+)',\s*([\d.]+),\s*([\d.]+),\s*([\d.]+),\s*\n\s*'([^']+)'\)/g)]

describe('financingQuote', () => {
  it('gives the annuity at the nominal rate, with the fee, and the representative figures', () => {
    const q = financingQuote(50000, row())!
    expect(q.monthly).toBe(4518.58)
    expect(q.total_payable).toBe(54421.96)
    expect(q.cost_of_credit).toBe(4421.96)
    expect(Math.abs(q.apr - 16)).toBeLessThanOrEqual(0.1)
  })

  it('is exact at 0%: the instalments add up to the price, the last taking the rounding', () => {
    const q = financingQuote(50000, row({ term_months: 3, interest_rate_pct: 0, upfront_fee: 0, apr_pct: 0 }))!
    expect(q.monthly).toBe(16666.67)
    expect(q.last).toBe(16666.66)
    expect(q.total_payable).toBe(50000)
    expect(q.cost_of_credit).toBe(0)
    expect(q.apr).toBe(0)
    const six = financingQuote(50000, row({ term_months: 6, interest_rate_pct: 0, upfront_fee: 0 }))!
    expect(six.monthly * 5 + six.last).toBeCloseTo(50000, 2)
  })

  it('counts a fee on a 0% plan as a cost of credit, with an APR above 0', () => {
    const q = financingQuote(10000, row({ term_months: 6, interest_rate_pct: 0, upfront_fee: 100 }))!
    expect(q.total_payable).toBe(10100)
    expect(q.apr).toBeGreaterThan(0)
  })

  it('adds a monthly fee to every instalment', () => {
    const q = financingQuote(1200, row({ term_months: 12, interest_rate_pct: 0, upfront_fee: 0, monthly_fee: 5 }))!
    expect(q.total_payable).toBe(1260)
  })

  it('refuses nonsense', () => {
    expect(financingQuote(0, row())).toBeNull()
    expect(financingQuote(100, row({ term_months: 0 }))).toBeNull()
  })

  it('every seeded rate-card row states an APR its figures give, within 0.1 points', () => {
    expect(seeded.length).toBe(12)
    for (const m of seeded) {
      const r = row({ id: m[1], term_months: Number(m[3]), interest_rate_pct: Number(m[4]), apr_pct: Number(m[5]),
        upfront_fee: Number(m[6]), funded_by: m[8] as RateCardRow['funded_by'], representative_amount: Number(m[11]) })
      expect(aprConsistent(r), m[1]).toBe(true)
      const q = financingQuote(Number(m[11]), r)!
      /* The example text carries the same monthly and total figures. */
      expect(m[12], m[1]).toContain(q.monthly.toLocaleString('en-US', { minimumFractionDigits: 2 }))
    }
  })

  it('hides a row whose stated APR disagrees with its figures', () => {
    const bad = row({ id: 'bad', apr_pct: 12 })
    expect(aprConsistent(bad)).toBe(false)
    expect(termsFor(50000, [row(), bad]).map(r => r.id)).toEqual(['sandbox-IN-12'])
    expect(termsFor(1000, [row()])).toEqual([])
  })

  it('says who pays the interest', () => {
    expect(fundedByLine(row({ funded_by: 'marketplace', interest_rate_pct: 0 }))).toBe('0%: interest paid by Aventa')
    expect(fundedByLine(row({ funded_by: 'promotion', interest_rate_pct: 0 }))).toBe('0%: launch offer')
    expect(fundedByLine(row())).toBe('Interest paid by you')
  })
})

describe('the basket and the pre-screen', () => {
  it('covers devices bought once, and nothing else', () => {
    expect(basketProblem([{ category_id: 'device', model: 'oneoff' }])).toBeNull()
    expect(basketProblem([{ category_id: 'device', model: 'oneoff' }, { category_id: 'plan', model: 'monthly' }])).toBe(DEVICES_ONLY)
    expect(basketProblem([{ category_id: 'device', model: 'monthly' }])).toBe(DEVICES_ONLY)
    expect(basketProblem([{ category_id: 'iot', model: 'oneoff' }], ['device', 'iot'])).toBeNull()
    expect(basketProblem([])).not.toBeNull()
  })

  it('names what the buyer can do, and never a score', () => {
    expect(prescreenText('sign_in')).toBe('Sign in to apply.')
    expect(prescreenText('open_application', 'Acme')).toContain('waiting on Acme')
    expect(prescreenText('verify_identity')).toBe('Instalments need a verified identity. Verify your account to apply.')
    expect(prescreenText('account_standing')).toBe('Instalments are not available on this account at the moment. Contact support.')
    for (const c of ['sign_in', 'open_application', 'account_standing', 'failed_payments', 'not_offered', 'amount_range', 'verify_identity', 'network_tenure'] as const) {
      expect(prescreenText(c)).not.toMatch(/\d{2,}|score/i)
    }
    expect(prescreenProblem({ eligible: true, reasons: [] })).toBeNull()
    expect(prescreenProblem({ eligible: false, reasons: [{ code: 'sign_in', text: '' }] })).toBe('Sign in to apply.')
  })

  it('puts device_plan through financingProblem like the other financed methods, and the old ones unchanged', () => {
    const dp = { id: 'device_plan', label: 'Device plan: pay monthly', kind: 'financing', blurb: '', redirects: true, asks_for: '', typical: '', sort_order: 10, financed: true, tenures: [3, 6, 12, 24], credit_note: 'x', one_off_only: true } as PaymentMethod
    expect(financingProblem(dp, 10000, { min: 5000, max: 200000 })).toBeNull()
    expect(financingProblem(dp, 1000, { min: 5000, max: 200000 }, { recurring: false }, n => String(n))).toBe('Device plan: pay monthly starts at 5000. This basket is under that.')
    expect(financingProblem(dp, 10000, { min: 5000, max: 200000 }, { recurring: true })).toMatch(/subscription cannot be spread/)
  })
})

describe('the wording', () => {
  it('a decline names who decided, where to ask and what to do next', () => {
    const t = declineText('Acme', 'https://acme/complaints', 'affordability')
    expect(t).toBe('Acme could not approve this plan. The decision was Acme\'s, not Aventa\'s. You can ask them why at https://acme/complaints. You can still pay another way. They said the plan did not look affordable on what they know.')
    expect(declineText('Acme', null, null)).toContain('at their website.')
  })

  it('the decline wording is the database\'s own', () => {
    expect(sql).toContain("format('%s could not approve this plan. The decision was %s''s, not Aventa''s. You can ask them why at %s. You can still pay another way.'")
  })

  it('arrears are the financier\'s report, with no fees or threats', () => {
    const t = arrearsText('Acme', 'INR 4,518.58', '1 Feb 2027')
    expect(t).toBe('Acme reports a missed payment of INR 4,518.58 due 1 Feb 2027. Contact Acme to arrange it.')
    expect(t).not.toMatch(/fee|penalt|legal|collect/i)
  })
})

describe('hold and expiry times', () => {
  const at = new Date('2026-12-23T10:00:00Z')
  it('holds 30 minutes while deciding, and a referral until the earlier of the financier\'s date and 48 hours', () => {
    expect(holdUntil('submitted', at).toISOString()).toBe('2026-12-23T10:30:00.000Z')
    expect(holdUntil('referred', at).toISOString()).toBe('2026-12-25T10:00:00.000Z')
    expect(holdUntil('referred', at, new Date('2026-12-24T09:00:00Z')).toISOString()).toBe('2026-12-24T09:00:00.000Z')
    expect(holdUntil('referred', at, new Date('2026-12-30T09:00:00Z')).toISOString()).toBe('2026-12-25T10:00:00.000Z')
  })
  it('polls every 5 seconds, then every minute', () => {
    expect(pollDelay(0)).toBe(5000)
    expect(pollDelay(59_000)).toBe(5000)
    expect(pollDelay(61_000)).toBe(60_000)
  })
  it('retries a call at 1, 5, 30, 120 and 720 minutes, then gives up', () => {
    expect([1, 2, 3, 4, 5, 6].map(retryDelayMinutes)).toEqual([1, 5, 30, 120, 720, null])
  })
})

describe('the status map', () => {
  const map = [
    { kind: 'application' as const, provider_status: 'APPROVED', our_status: 'approved' },
    { kind: 'plan' as const, provider_status: 'IN_ARREARS', our_status: 'in_arrears' },
  ]
  it('maps a financier\'s word to ours, or leaves it unmapped', () => {
    expect(mapStatus(map, 'application', ' approved ')).toBe('approved')
    expect(mapStatus(map, 'plan', 'IN_ARREARS')).toBe('in_arrears')
    expect(mapStatus(map, 'application', 'WIBBLE')).toBeNull()
    expect(mapStatus(map, 'plan', 'APPROVED')).toBeNull()
  })
  it('never moves a record back, and never moves a terminal one', () => {
    expect(wouldApply('application', 'pending', 'approved')).toBe(true)
    expect(wouldApply('application', 'approved', 'pending')).toBe(false)
    expect(wouldApply('application', 'declined', 'approved')).toBe(false)
    expect(wouldApply('application', 'accepted', 'accepted')).toBe(true)
    expect(wouldApply('plan', 'active', 'in_arrears')).toBe(true)
    expect(wouldApply('plan', 'in_arrears', 'active')).toBe(true)
    expect(wouldApply('plan', 'completed', 'active')).toBe(false)
  })
  it('matches the database\'s ranks', () => {
    expect(sql).toContain("when 'referred' then 3 when 'approved' then 4")
    expect(sql).toContain("when 'active' then 2 when 'in_arrears' then 2")
  })
  it('labels every state and decides who may act', () => {
    expect(applicationStatus('referred').label).toBe('Referred to the financier')
    expect(planStatus('in_arrears').tone).toBe('warning')
    expect(canSimulate({ sandbox: true, state: 'referred' })).toBe(true)
    expect(canSimulate({ sandbox: false, state: 'referred' })).toBe(false)
    expect(canGoLive({ last_test_ok: true, mode: 'sandbox' }, false)).toBe(true)
    expect(canGoLive({ last_test_ok: null, mode: 'sandbox' }, false)).toBe(false)
    expect(canGoLive({ last_test_ok: true, mode: 'sandbox' }, true)).toBe(false)
  })
})
