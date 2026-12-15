import { describe, it, expect } from 'vitest'
import {
  COMMISSION_BY_SELLER, EINVOICE_CLEARANCE, FINANCE_REPORTS, RECEIVABLES_AGEING, REFUNDS_DISPUTES,
  REVENUE_BY_MARKET, SETTLEMENTS,
} from './finance'
import { REPORTS, reportsForPersona } from './index'
import type { ReportDef } from './types'

const shape = (d: ReportDef) => d.columns.map(c => `${c.key}:${c.kind}`)

describe('the Finance reports', () => {
  it('are six operator reports with unique ids that name their SQL function', () => {
    expect(FINANCE_REPORTS.map(r => r.id)).toEqual([
      'revenue_by_market', 'commission_by_seller', 'settlements', 'receivables_ageing', 'refunds_disputes', 'einvoice_clearance',
    ])
    expect(new Set(REPORTS.map(r => r.id)).size).toBe(REPORTS.length)
    for (const r of FINANCE_REPORTS) {
      expect(r.id).toMatch(/^[a-z][a-z0-9_]{1,60}$/)
      expect(r.section).toBe('finance')
      expect(r.personas).toEqual(['operator'])
      expect(r.answers.length).toBeGreaterThan(20)
    }
    expect(reportsForPersona('operator')).toHaveLength(6)
    expect(reportsForPersona('partner')).toHaveLength(0)
  })

  it('show a currency beside every amount, and chart a column they have', () => {
    for (const r of FINANCE_REPORTS) {
      const keys = r.columns.map(c => c.key)
      if (r.columns.some(c => c.kind === 'money')) expect(keys, r.id).toContain('currency')
      if (r.chart) {
        expect(keys, r.id).toContain(r.chart.label)
        expect(['money', 'int']).toContain(r.columns.find(c => c.key === r.chart!.value)?.kind)
      }
      if (r.defaultSort) expect(keys).toContain(r.defaultSort.key)
      if (r.filters.includes('status')) expect(r.statuses?.length, r.id).toBeGreaterThan(0)
      expect(r.columns.some(c => c.kpi), r.id).toBe(true)
    }
  })

  it('never show a person: no name, email or address columns', () => {
    for (const r of FINANCE_REPORTS) {
      for (const c of r.columns) expect(c.key).not.toMatch(/buyer|email|address|contact|claimant|customer/)
    }
  })

  it('1. revenue by market and month', () => {
    expect(shape(REVENUE_BY_MARKET)).toEqual([
      'month:month', 'market:id', 'currency:id', 'lines:int', 'gross:money', 'commission:money', 'fees:money', 'refunds:money', 'net:money',
    ])
    expect(REVENUE_BY_MARKET.filters).toEqual(['dateRange', 'market', 'currency', 'seller', 'category'])
  })

  it('2. commission by seller and category, beside the agreed plan', () => {
    expect(shape(COMMISSION_BY_SELLER)).toEqual([
      'seller:text', 'seller_id:id', 'category:text', 'currency:id', 'lines:int', 'gross:money', 'commission:money',
      'effective_rate:percent', 'plan:text', 'plan_rate:percent',
    ])
  })

  it('3. settlements by period and status, withholding included', () => {
    expect(shape(SETTLEMENTS)).toContain('withholding:money')
    expect(shape(SETTLEMENTS).slice(0, 4)).toEqual(['period:text', 'period_end:date', 'status:status', 'currency:id'])
    expect(SETTLEMENTS.statuses!.map(s => s.value)).toEqual(['open', 'pending', 'approved', 'paid', 'disputed', 'void'])
  })

  it('4. ageing as of one day, per currency', () => {
    expect(RECEIVABLES_AGEING.filters).toContain('asOf')
    expect(RECEIVABLES_AGEING.filters).not.toContain('dateRange')
    expect(shape(RECEIVABLES_AGEING)).toEqual(['band:text', 'currency:id', 'invoices:int', 'outstanding:money', 'overdue:int', 'oldest_days:int'])
  })

  it('5. refunds and disputes, count and value by reason and outcome', () => {
    expect(shape(REFUNDS_DISPUTES)).toEqual(['kind:status', 'reason:text', 'outcome:status', 'currency:id', 'cases:int', 'value:money'])
    expect(REFUNDS_DISPUTES.statusLabel).toBe('Outcome')
  })

  it('6. clearance by market and status, counts only', () => {
    expect(shape(EINVOICE_CLEARANCE)).toEqual([
      'market:id', 'doc_kind:text', 'audience:id', 'status:status', 'documents:int', 'attempts:int', 'failed:int',
    ])
    expect(EINVOICE_CLEARANCE.statuses!.map(s => s.value)).toEqual(['pending', 'cleared', 'failed', 'cancelled', 'not-required'])
  })
})
