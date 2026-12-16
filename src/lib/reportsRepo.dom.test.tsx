import { beforeEach, describe, expect, it, vi } from 'vitest'

/* A stand-in for PostgREST: a set-returning RPC answers at most 1,000 rows a
   read (max_rows), whatever range is asked for. */
const db = vi.hoisted(() => ({ rows: [] as Record<string, unknown>[], calls: [] as [string, number, number][], error: null as null | { code: string; message: string }, totals: [] as unknown[], rpcArgs: [] as unknown[] }))
vi.mock('./supabase', () => ({
  supabase: {
    rpc: (fn: string, args: unknown) => {
      db.rpcArgs.push({ fn, args })
      if (fn === 'report_totals') return Promise.resolve({ data: db.totals, error: db.error, status: 200 })
      return {
        range: (from: number, to: number) => {
          db.calls.push([fn, from, to])
          if (db.error) return Promise.resolve({ data: null, error: db.error, status: 404 })
          const end = Math.min(to + 1, from + 1000)
          return Promise.resolve({ data: db.rows.slice(from, end), error: null, status: 200 })
        },
      }
    },
  },
}))

import { loadReportTotals, runReport } from './reportsRepo'
import { REVENUE_BY_MARKET, SETTLEMENTS } from './reports/finance'

const make = (n: number) => Array.from({ length: n }, (_, i) => ({ i }))

beforeEach(() => { db.rows = []; db.calls = []; db.error = null; db.totals = []; db.rpcArgs = [] })

describe('runReport', () => {
  it('reads past PostgREST\'s 1,000 rows, a page at a time, and is not capped under 5,000', async () => {
    db.rows = make(2500)
    const r = await runReport(REVENUE_BY_MARKET, { from: '2026-01-01' })
    expect(r).toMatchObject({ ok: true, capped: false })
    expect(r.ok && r.rows.length).toBe(2500)
    expect(db.calls).toEqual([
      ['report_revenue_by_market', 0, 999], ['report_revenue_by_market', 1000, 1999], ['report_revenue_by_market', 2000, 2999],
    ])
  })

  it('reads exactly 1,000 rows as 1,000, asking once more to be sure', async () => {
    db.rows = make(1000)
    const r = await runReport(REVENUE_BY_MARKET, {})
    expect(r.ok && r.rows.length).toBe(1000)
    expect(r.ok && r.capped).toBe(false)
    expect(db.calls.map(c => c[1])).toEqual([0, 1000])
  })

  it('stops one row past 5,000 and says it was capped', async () => {
    db.rows = make(7000)
    const r = await runReport(REVENUE_BY_MARKET, {})
    expect(r.ok && r.rows.length).toBe(5000)
    expect(r.ok && r.capped).toBe(true)
    expect(db.calls[db.calls.length - 1]).toEqual(['report_revenue_by_market', 5000, 5000])
  })

  it('says a function that is not there yet is missing', async () => {
    db.error = { code: 'PGRST202', message: 'Could not find the function public.report_revenue_by_market' }
    expect(await runReport(REVENUE_BY_MARKET, {})).toMatchObject({ ok: false, missing: true })
  })
})

describe('loadReportTotals', () => {
  it('asks report_totals for the report\'s figures over every row', async () => {
    db.totals = [{ id: 'paid_out', currency: 'INR', total: 10 }]
    const r = await loadReportTotals(SETTLEMENTS, { from: '2026-01-01' })
    expect(r).toEqual({ ok: true, value: [{ id: 'paid_out', currency: 'INR', total: 10 }] })
    const call = db.rpcArgs[0] as { fn: string; args: { p_report: string; filters: unknown; p_spec: { id: string }[] } }
    expect(call.fn).toBe('report_totals')
    expect(call.args.p_report).toBe('settlements')
    expect(call.args.filters).toEqual({ from: '2026-01-01' })
    expect(call.args.p_spec.map(s => s.id)).toEqual(['statements', 'withholding', 'paid_out', 'payable', '__context'])
  })
})
