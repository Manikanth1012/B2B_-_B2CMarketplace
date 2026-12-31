import { describe, expect, it } from 'vitest'
import { nights, health, summarise, filterNights, filterSummary, JOB_NAMES } from './jobLog'
import type { JobLogRow } from './jobLog'

const row = (job: string, ran_on: string, over: Partial<JobLogRow> = {}): JobLogRow => ({
  id: 1, job, ran_on, started_at: `${ran_on}T00:30:02Z`, finished_at: `${ran_on}T00:30:03.5Z`,
  ok: true, result: null, error: null, ...over,
})

describe('nights', () => {
  it('groups by night, newest first, and keeps the latest row per job', () => {
    const rows = [
      row('a', '2026-11-12', { id: 1 }),
      row('a', '2026-11-13', { id: 2, started_at: '2026-11-13T00:30:00Z' }),
      row('a', '2026-11-13', { id: 3, started_at: '2026-11-13T09:00:00Z', ok: false, error: 'boom' }),
      row('b', '2026-11-13', { id: 4 }),
    ]
    const n = nights(rows)
    expect(n.map(x => x.ranOn)).toEqual(['2026-11-13', '2026-11-12'])
    expect(n[0].jobs.map(j => j.job).sort()).toEqual(['a', 'b'])
    const a = n[0].jobs.find(j => j.job === 'a')!
    expect(a.ok).toBe(false)
    expect(a.error).toBe('boom')
  })
  it('works out milliseconds and survives a missing finish', () => {
    const n = nights([row('a', '2026-11-13'), row('b', '2026-11-13', { finished_at: null })])
    expect(n[0].jobs.find(j => j.job === 'a')!.ms).toBe(1500)
    expect(n[0].jobs.find(j => j.job === 'b')!.ms).toBeNull()
  })
  it('is empty for no rows', () => { expect(nights([])).toEqual([]) })
})

describe('health', () => {
  const now = new Date('2026-11-13T08:00:00Z')
  it('never ran', () => {
    expect(health([], now)).toEqual({ tone: 'danger', says: 'The night has never run' })
  })
  it('stale beyond 26 hours', () => {
    const h = health([row('a', '2026-11-11')], now)
    expect(h.tone).toBe('danger')
    expect(h.says).toBe('The night has not run since 11 Nov')
  })
  it('warns with failures', () => {
    const h = health([row('a', '2026-11-13'), row('b', '2026-11-13', { ok: false, error: 'x' }), row('c', '2026-11-13')], now)
    expect(h).toEqual({ tone: 'warning', says: '1 of 3 jobs failed on 13 Nov' })
  })
  it('succeeds', () => {
    const h = health([row('a', '2026-11-13'), row('b', '2026-11-13')], now)
    expect(h).toEqual({ tone: 'success', says: 'Last night ran at 00:30 UTC on 13 Nov — 2 jobs, all succeeded' })
  })
})

describe('summarise', () => {
  it('says Done for unknown jobs and shapes', () => {
    expect(summarise('mystery', { a: 1 })).toBe('Done')
    expect(summarise('agreements', null)).toBe('Done')
    expect(summarise('agreements', 'x')).toBe('Done')
  })
  it('agreements', () => {
    expect(summarise('agreements', { renewed: [{}, {}], skipped: [{}] })).toBe('2 renewed, 1 skipped')
    expect(summarise('agreements', { renewed: [], skipped: [] })).toBe('Nothing to renew')
  })
  it('enterprise subscriptions', () => {
    expect(summarise('enterprise subscriptions', { renewed: [{}], ended: [{}, {}], waiting: [] })).toBe('1 renewed, 2 ended')
  })
  it('subscriptions', () => {
    expect(summarise('subscriptions', { charged: 3, already: 1, rolled: 0, skipped: [{}], awaiting: [] })).toBe('3 charged, 1 already done, 1 skipped')
  })
  it('documents', () => {
    expect(summarise('documents', { lapsed: [{}, {}] })).toBe('2 documents lapsed')
    expect(summarise('documents', { lapsed: [{}] })).toBe('1 document lapsed')
    expect(summarise('documents', { lapsed: [] })).toBe('No documents lapsed')
  })
  it('settlements', () => {
    expect(summarise('settlements', { closed: [{}], caught_up: [{ settled: 2 }], today: { settled: 3 } }))
      .toBe('3 partners settled, 1 statement closed, 1 month caught up')
    expect(summarise('settlements', { closed: [], caught_up: [], today: { settled: 0 } })).toBe('No partners settled')
  })
  it('payments and bundle selections', () => {
    expect(summarise('payments', { expired: 4 })).toBe('4 stale payments expired')
    expect(summarise('payments', { expired: 0 })).toBe('No stale payments')
    expect(summarise('bundle selections', { deleted: 1 })).toBe('1 unused bundle selection deleted')
    expect(summarise('bundle selections', { deleted: 0 })).toBe('No unused bundle selections')
  })
  it('invoices', () => {
    expect(summarise('invoices', { ran_on: '2026-12-01', period: 'Nov 2026', invoices: 3, orders: 7, lines: 9 }))
      .toBe('3 invoices raised, 7 orders billed')
    expect(summarise('invoices', { ran_on: '2026-12-02', period: 'Nov 2026', invoices: 0, orders: 0, lines: 0 }))
      .toBe('Nothing to invoice')
  })

  it('invoices, as run_invoicing reports them', () => {
    const night = (orders: number, subs: number, overdue: number) => ({
      ran_on: '2026-12-01',
      orders: { ran_on: '2026-12-01', period: 'Nov 2026', invoices: orders, orders: 7, lines: 9, skipped: [] },
      subscriptions: { ran_on: '2026-12-01', period: 'Nov 2026', invoices: subs, subscriptions: 12, skipped: [] },
      overdue: { ran_on: '2026-12-01', overdue },
    })
    expect(summarise('invoices', night(3, 6, 2))).toBe('3 order invoices, 6 subscription invoices, 2 now overdue')
    expect(summarise('invoices', night(1, 1, 0))).toBe('1 order invoice, 1 subscription invoice')
    expect(summarise('invoices', night(0, 0, 4))).toBe('4 now overdue')
    expect(summarise('invoices', night(0, 0, 0))).toBe('Nothing to invoice')
  })

  it('invoices, with supplementary invoices and part months (20261128100000)', () => {
    const r = {
      ran_on: '2026-12-01',
      orders: { invoices: 0 },
      subscriptions: { invoices: 4, subscriptions: 9, supplementary: 1, part_months: 2, skipped: [] },
      overdue: { overdue: 0 },
    }
    expect(summarise('invoices', r)).toBe('4 subscription invoices, 1 supplementary invoice, 2 part-month lines')
    expect(summarise('invoices', { ...r, subscriptions: { invoices: 0, supplementary: 0, part_months: 0 } }))
      .toBe('Nothing to invoice')
  })

  it('risk', () => {
    expect(summarise('risk', { ran_on: '2026-11-13', scored: 40, review: 3, high: 1 }))
      .toBe('40 accounts scored, 3 to review, 1 high')
    expect(summarise('risk', { scored: 0, review: 0, high: 0 })).toBe('No accounts to score')
    expect(summarise('risk', {})).toBe('Done')
  })

  it('baskets', () => {
    expect(summarise('baskets', { ran_on: '2026-11-13', flagged: 3, cleared: 2, cleared_baskets: 1, cleared_carts: 1 }))
      .toBe('3 basket lines flagged, 2 untouched baskets cleared')
    expect(summarise('baskets', { flagged: 1, cleared: 0 })).toBe('1 basket line flagged')
    expect(summarise('baskets', { flagged: 0, cleared: 0 })).toBe('No baskets to flag or clear')
    expect(summarise('baskets', {})).toBe('Done')
  })
  it('skips keys that are missing', () => {
    expect(summarise('payments', {})).toBe('Done')
    expect(summarise('enterprise subscriptions', { renewed: [{}] })).toBe('1 renewed')
  })
})

describe('filterNights', () => {
  const rows = [
    row('a', '2026-11-13', { id: 1 }), row('b', '2026-11-13', { id: 2, ok: false, error: 'x' }),
    row('a', '2026-11-12', { id: 3 }), row('b', '2026-11-12', { id: 4 }),
    row('a', '2026-11-01', { id: 5 }),
  ]
  const all = { from: '', to: '', job: 'all', status: 'all' as const }

  it('lists the sixteen jobs run_nightly runs, reminders first, tax-rules then usage before invoices, protection after risk, financing before settlements, retention last', () => {
    expect(JOB_NAMES).toHaveLength(16)
    expect(JOB_NAMES[15]).toBe('retention')
    expect(JOB_NAMES[0]).toBe('reminders')
    expect(JOB_NAMES[1]).toBe('agreements')
    expect(JOB_NAMES.indexOf('tax-rules')).toBe(JOB_NAMES.indexOf('usage') - 1)
    expect(JOB_NAMES.indexOf('usage')).toBe(JOB_NAMES.indexOf('invoices') - 1)
    expect(JOB_NAMES[14]).toBe('settlements')
    expect(JOB_NAMES.indexOf('financing')).toBe(JOB_NAMES.indexOf('settlements') - 1)
    expect(JOB_NAMES.indexOf('risk')).toBe(JOB_NAMES.indexOf('protection') - 1)
  })
  it('retention', () => {
    expect(summarise('retention', { deleted: 12, cleared: 1, policies: [] })).toBe('12 rows deleted, 1 value cleared')
    expect(summarise('retention', { deleted: 0, cleared: 0, policies: [] })).toBe('Nothing was due')
    expect(summarise('retention', { skipped: 'Retention runs only on the schedule.' })).toBe('Skipped: runs only on the schedule')
  })
  it('protection', () => {
    expect(summarise('protection', { released: 3, closed: 1, reminded: 0, faults: 0 })).toBe('3 protections released, 1 closed')
    expect(summarise('protection', { released: 1, closed: 0, reminded: 2, faults: 0 })).toBe('1 protection released, 2 buyers reminded')
    expect(summarise('protection', { released: 0, closed: 0, reminded: 0, faults: 0 })).toBe('No protections due')
  })
  it('usage', () => {
    expect(summarise('usage', { rated: 2, restated: 0, adjustments: 1, skipped: [] })).toBe('2 meters rated, 1 adjustment')
    expect(summarise('usage', { rated: 0, restated: 0, adjustments: 0, skipped: [] })).toBe('Nothing to rate')
    expect(summarise('usage', { rated: 1, adjustments: 0, skipped: [{ reason: 'x' }] })).toBe('1 meter rated, 0 adjustments, 1 could not be rated')
  })
  it('financing', () => {
    expect(summarise('financing', { expired: 2, dropped: 0, payouts: 1, late: 0, purged: 0, failed: 0 })).toBe('2 applications expired, 1 payout recorded')
    expect(summarise('financing', { expired: 0, dropped: 0, payouts: 0, late: 0, failed: 0 })).toBe('Nothing to expire or record')
  })
  it('tax-rules', () => {
    expect(summarise('tax-rules', { applied: 2 })).toBe('2 rule changes applied')
    expect(summarise('tax-rules', { applied: 0 })).toBe('No rule changes due')
  })
  it('reminders', () => {
    expect(summarise('reminders', { sent: 3, already_sent: 1, skipped: 2 })).toBe('3 reminders sent, 1 already sent, 2 skipped')
    expect(summarise('reminders', { sent: 2, delivered: 1, suppressed: 2, already_sent: 0, deferred: 1, skipped: 0 }))
      .toBe('2 reminders sent, 1 delivered in-app, 2 not sent (no gateway), 1 held for tomorrow')
    expect(summarise('reminders', { sent: 1, already_sent: 2, deferred: 0, expired: 3, skipped: 0 }))
      .toBe('1 reminder sent, 2 already sent, 3 held too long, dropped')
    expect(summarise('reminders', { sent: 1, already_sent: 0, skipped: 0 })).toBe('1 reminder sent')
    expect(summarise('reminders', { sent: 0, already_sent: 0, skipped: 0 })).toBe('No reminders due')
  })

  it('keeps everything with no filters', () => {
    expect(filterSummary(filterNights(nights(rows), all))).toBe('3 nights · 5 runs')
  })
  it('bounds by date, inclusive', () => {
    const r = filterNights(nights(rows), { ...all, from: '2026-11-12', to: '2026-11-13' })
    expect(r.map(n => n.ranOn)).toEqual(['2026-11-13', '2026-11-12'])
  })
  it('filters by job and drops nights left empty', () => {
    const r = filterNights(nights(rows), { ...all, job: 'b' })
    expect(r.map(n => n.ranOn)).toEqual(['2026-11-13', '2026-11-12'])
    expect(r.every(n => n.jobs.every(j => j.job === 'b'))).toBe(true)
  })
  it('filters by status', () => {
    const failed = filterNights(nights(rows), { ...all, status: 'failed' })
    expect(failed.map(n => n.ranOn)).toEqual(['2026-11-13'])
    expect(filterSummary(failed)).toBe('1 night · 1 run')
    expect(filterSummary(filterNights(nights(rows), { ...all, status: 'ok' }))).toBe('3 nights · 4 runs')
  })
  it('matches nothing cleanly', () => {
    expect(filterSummary(filterNights(nights(rows), { ...all, job: 'zzz' }))).toBe('0 nights · 0 runs')
  })
})
