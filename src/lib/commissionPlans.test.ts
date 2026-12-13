import { describe, expect, it } from 'vitest'
import {
  tiersValid, planFits, offerable, plansFor, ladderText, sellersOnPlan, formFrom, readPlanForm,
  categoryLines, stateLabel, missingAgreements, rateAffecting, recordedRates, commissionBlock, round2,
} from './commissionPlans'
import type { CategoryPlanRow, ManagedPlan } from './commissionPlans'

describe('fix round 1', () => {
  const base = { base_rate: 11, model: 'Commission on sale', tiers: [{ from: 0, rate: 11 }, { from: 200000, rate: 9 }] }

  it('makes a new version only when the base rate, ladder or model moves', () => {
    expect(rateAffecting(base, { ...base })).toBe(false)
    expect(rateAffecting(base, { ...base, base_rate: 12, tiers: [{ from: 0, rate: 12 }, { from: 200000, rate: 9 }] })).toBe(true)
    expect(rateAffecting(base, { ...base, tiers: [{ from: 0, rate: 11 }, { from: 250000, rate: 9 }] })).toBe(true)
    expect(rateAffecting(base, { ...base, model: 'Wholesale discount off list' })).toBe(true)
  })

  it('keeps rates to two decimals', () => {
    expect(round2(7.125)).toBe(7.13)
    expect(round2(9)).toBe(9)
  })

  it('reads the latest recorded rate per category', () => {
    expect(recordedRates([
      { category_id: 'iot', commission_rate: 11, occurred_on: '2026-11-01' },
      { category_id: 'iot', commission_rate: 9.5, occurred_on: '2026-12-01' },
      { category_id: null, commission_rate: 3, occurred_on: '2026-12-02' },
    ])).toEqual({ iot: 9.5 })
  })

  it('asks for a plan before a trading seller\'s category is approved, and waits on one proposed', () => {
    const r = (over: Partial<CategoryPlanRow>) => ({ ...({} as CategoryPlanRow), category_id: 'iot', state: 'accepted', ...over }) as CategoryPlanRow
    expect(commissionBlock('onboarding', 'iot', [])).toBeNull()
    expect(commissionBlock('live', 'iot', null)).toBeNull()
    expect(commissionBlock('live', 'iot', [r({})])).toBeNull()
    expect(commissionBlock('live', 'iot', [])?.reason).toMatch(/Propose one first/)
    expect(commissionBlock('suspended', 'iot', [r({ state: 'proposed' })])?.pending?.state).toBe('proposed')
  })
})

const plan = (id: string, over: Partial<ManagedPlan> = {}): ManagedPlan => ({
  id, name: id, category_id: 'iot', model: 'Commission on sale', base_rate: 11,
  tiers: [{ from: 0, rate: 11 }, { from: 200000, rate: 9 }], fees: 'None', payment_fee_pct: 0, payment_fee_flat: 0,
  cycle: 'Monthly, net 30', hold: 'None', sort_order: 1, supersedes: null, retired_at: null, ...over,
})
const row = (over: Partial<CategoryPlanRow>): CategoryPlanRow => ({
  id: 'R', partner_id: 'PTR-1', category_id: 'iot', plan_id: 'A', state: 'accepted', proposed_by: 'Desk',
  proposed_at: '2026-01-01T00:00:00Z', accepted_by: 'Seller', accepted_at: '2026-01-02T00:00:00Z',
  accepted_on_behalf: false, accept_note: null, effective_from: '2026-01-02', ended_at: null, note: null,
  withdrawn_by: null, withdrawn_at: null, withdraw_note: null, ...over,
})
const NOW = new Date('2026-12-06T12:00:00Z')

describe('plans', () => {
  it('reads a ladder as valid only when each step starts above the last and rates are 0-100', () => {
    expect(tiersValid([{ from: 0, rate: 10 }, { from: 100, rate: 8 }])).toBe(true)
    expect(tiersValid([{ from: 0, rate: 10 }, { from: 0, rate: 8 }])).toBe(false)
    expect(tiersValid([{ from: 0, rate: 101 }])).toBe(false)
    expect(tiersValid([{ from: -1, rate: 1 }])).toBe(false)
  })

  it('fits a plan to its own category or to every category', () => {
    expect(planFits({ category_id: 'iot' }, 'iot')).toBe(true)
    expect(planFits({ category_id: null }, 'iot')).toBe(true)
    expect(planFits({ category_id: 'device' }, 'iot')).toBe(false)
  })

  it('offers only the latest, unretired version', () => {
    const a = plan('A'), b = plan('A-v2', { supersedes: 'A' }), c = plan('C', { retired_at: '2026-01-01' })
    const all = [a, b, c]
    expect(offerable(a, all)).toBe(false)
    expect(offerable(b, all)).toBe(true)
    expect(offerable(c, all)).toBe(false)
    expect(plansFor('iot', [...all, plan('D', { category_id: 'device' })]).map(p => p.id)).toEqual(['A-v2'])
  })

  it('says the ladder in words', () => {
    expect(ladderText(plan('A'))).toBe('11% from the first sale · 9% from $200,000')
    expect(ladderText({ tiers: [], base_rate: 5 })).toBe('5% flat')
  })

  it('counts each seller on a plan once', () => {
    expect(sellersOnPlan('A',
      [{ partner_id: 'P1', plan_id: 'A', state: 'accepted' }, { partner_id: 'P1', plan_id: 'A', state: 'accepted' },
       { partner_id: 'P2', plan_id: 'A', state: 'proposed' }],
      [{ id: 'P1', plan_id: 'A' }, { id: 'P3', plan_id: 'A' }])).toBe(2)
  })

  it('reads the form, taking the base rate from the first step', () => {
    const f = { ...formFrom(null), name: 'IoT', category_id: 'iot', tiers: [{ from: '0', rate: '12' }, { from: '1000', rate: '10' }] }
    const r = readPlanForm(f)
    expect(r.ok).toBe(true)
    if (r.ok) {
      expect(r.draft.base_rate).toBe(12)
      expect(r.draft.tiers).toEqual([{ from: 0, rate: 12 }, { from: 1000, rate: 10 }])
      expect(r.draft.id).toBeUndefined()
    }
    expect(readPlanForm({ ...f, tiers: [{ from: '0', rate: '12' }, { from: '0', rate: '10' }] })).toEqual({ ok: false, error: 'Each step starts above the one before.' })
    expect(readPlanForm({ ...f, tiers: [{ from: '5', rate: '12' }] }).ok).toBe(false)
    expect(readPlanForm({ ...f, name: ' ' }).ok).toBe(false)
    expect(readPlanForm(formFrom(plan('A'))).ok).toBe(true)
  })
})

describe('commission by category', () => {
  const plans = [plan('A'), plan('B', { base_rate: 15, tiers: [{ from: 0, rate: 15 }] }), plan('OWN', { category_id: null, base_rate: 9, tiers: [] })]
  const order = [{ id: 'iot', sort_order: 1 }, { id: 'device', sort_order: 2 }]

  it('shows the agreed plan, the seller\'s own plan where nothing is agreed, and what is waiting', () => {
    const lines = categoryLines({
      requested: ['device', 'iot'],
      rows: [row({ plan_id: 'A' }), row({ id: 'P', state: 'proposed', plan_id: 'B', effective_from: '2026-12-20', accepted_at: null })],
      plans, order, ownPlanId: 'OWN', volume: 250000, now: NOW,
    })
    expect(lines.map(l => l.categoryId)).toEqual(['iot', 'device'])
    expect(lines[0].plan?.id).toBe('A')
    expect(lines[0].rateNow).toBe(9)
    expect(lines[0].pendingPlan?.id).toBe('B')
    expect(stateLabel(lines[0]).text).toBe('Proposal waiting')
    expect(lines[1].plan?.id).toBe('OWN')
    expect(lines[1].fallback).toBe(true)
    expect(stateLabel(lines[1]).text).toBe('Seller\'s plan')
    expect(missingAgreements(lines, ['device', 'iot'])).toEqual(['device'])
  })

  it('keeps the old plan until a future-dated one takes effect', () => {
    const lines = categoryLines({
      requested: ['iot'],
      rows: [
        row({ id: 'OLD', plan_id: 'A', state: 'superseded', ended_at: '2027-01-01' }),
        row({ id: 'NEW', plan_id: 'B', effective_from: '2027-01-01' }),
      ],
      plans, order, ownPlanId: 'OWN', volume: 0, now: NOW,
    })
    expect(lines[0].plan?.id).toBe('A')
    expect(lines[0].current?.id).toBe('NEW')
    expect(stateLabel(lines[0], NOW).text).toBe('Accepted, effective 2027-01-01')
  })

  it('settles a carried-over category at its recorded rate and an agreement on its ladder', () => {
    const lines = categoryLines({
      requested: ['iot', 'device'],
      rows: [row({ plan_id: 'A', seeded: true }), row({ id: 'X', category_id: 'device', plan_id: 'OWN' })],
      plans, order, ownPlanId: 'OWN', volume: 250000, recorded: { iot: 10.5 }, now: NOW,
    })
    expect(lines[0].agreed).toBe(false)
    expect(lines[0].rateNow).toBe(10.5)
    expect(stateLabel(lines[0], NOW).text).toBe('Carried over from the seller\'s plan')
    /* Device is on the seller's own plan, but by an agreement: the ladder applies. */
    expect(lines[1].agreed).toBe(true)
    expect(lines[1].rateNow).toBe(9)
    expect(lines[1].planIsFor).toBeNull()
  })

  it('says when a carried-over plan is for another category', () => {
    const lines = categoryLines({
      requested: [], rows: [row({ category_id: 'device', plan_id: 'A', seeded: true })],
      plans, order, ownPlanId: 'A', volume: 0, now: NOW,
    })
    expect(lines[0].planIsFor).toBe('iot')
  })

  it('an acceptance at onboarding waits for Agreements', () => {
    const lines = categoryLines({ requested: ['iot'], rows: [row({ effective_from: null })], plans, order, ownPlanId: null, volume: null, now: NOW })
    expect(lines[0].plan).toBeNull()
    expect(stateLabel(lines[0]).text).toBe('Accepted, effective when Agreements clears')
    expect(missingAgreements(lines, ['iot'])).toEqual([])
  })
})
