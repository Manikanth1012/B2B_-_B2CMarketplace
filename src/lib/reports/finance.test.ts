import { describe, it, expect } from 'vitest'
import {
  COMMISSION_BY_SELLER, EINVOICE_CLEARANCE, FINANCE_REPORTS, RECEIVABLES_AGEING, REFUNDS_DISPUTES,
  REVENUE_BY_MARKET, SETTLEMENTS,
} from './finance'
import { REPORTS, reportsForPersona } from './index'
import { currencyKeyOf, totalsSpec } from './framework'
import type { ReportDef } from './types'

const shape = (d: ReportDef) => d.columns.map(c => `${c.key}:${c.kind}`)
const kpiKeys = (d: ReportDef) => d.kpis.map(k => `${k.id}=${k.key}`)

describe('the Finance reports', () => {
  it('are eight operator reports (usage since spec 32, channel sales since spec 35) with unique ids that name their SQL function', () => {
    expect(FINANCE_REPORTS.map(r => r.id)).toEqual([
      'revenue_by_market', 'commission_by_seller', 'settlements', 'receivables_ageing', 'refunds_disputes', 'einvoice_clearance', 'usage', 'channel_sales',
    ])
    expect(new Set(REPORTS.map(r => r.id)).size).toBe(REPORTS.length)
    for (const r of FINANCE_REPORTS) {
      expect(r.id).toMatch(/^[a-z][a-z0-9_]{1,60}$/)
      expect(r.section).toBe('finance')
      expect(r.personas).toEqual(['operator'])
      expect(r.answers.length).toBeGreaterThan(20)
    }
    expect(reportsForPersona('operator').filter(r => r.section === 'finance')).toHaveLength(8)
    expect(reportsForPersona('partner').filter(r => r.section === 'finance')).toHaveLength(0)
  })

  it('every report: a currency beside every amount, totals and chart on columns it has', () => {
    for (const r of REPORTS) {
      const keys = r.columns.map(c => c.key)
      for (const c of r.columns.filter(x => x.kind === 'money')) expect(keys, `${r.id}.${c.key}`).toContain(currencyKeyOf(c))
      if (r.chart) {
        expect(keys, r.id).toContain(r.chart.label)
        if (r.chart.labelWith) expect(keys, r.id).toContain(r.chart.labelWith)
        for (const s of r.chart.series ?? []) {
          if (s.only) expect(keys, r.id).toContain(s.only.key)
          if (s.value) expect(keys, r.id).toContain(s.value)
        }
        expect(r.chart.type === 'line', r.id).toBe(!!r.chart.series)
        expect(['money', 'int']).toContain(r.columns.find(c => c.key === r.chart!.value)?.kind)
      }
      if (r.defaultSort) expect(keys).toContain(r.defaultSort.key)
      if (r.filters.includes('status')) expect(r.statuses?.length, r.id).toBeGreaterThan(0)
      expect(r.kpis.length, r.id).toBeGreaterThan(0)
      expect(new Set(r.kpis.map(k => k.id)).size, r.id).toBe(r.kpis.length)
      for (const k of r.kpis) {
        expect(keys, `${r.id} kpi ${k.id}`).toContain(k.key)
        expect(['money', 'int']).toContain(r.columns.find(c => c.key === k.key)?.kind)
        for (const sel of [k.exclude, k.only]) if (sel) expect(keys).toContain(sel.key)
      }
    }
  })

  it('never show a person: no name, email or address columns', () => {
    for (const r of FINANCE_REPORTS) {
      for (const c of r.columns) expect(c.key).not.toMatch(/buyer|email|address|contact|claimant|customer/)
    }
  })

  it('1. revenue: gross incl. tax, tax and net of tax apart; says where the figures come from', () => {
    expect(shape(REVENUE_BY_MARKET)).toEqual([
      'month:month', 'market:id', 'currency:id', 'lines:int', 'gross:money', 'tax:money', 'net_sales:money',
      'commission:money', 'fees:money', 'refunds:money', 'net:money',
    ])
    expect(REVENUE_BY_MARKET.columns.find(c => c.key === 'gross')!.label).toBe('Gross incl. tax')
    expect(REVENUE_BY_MARKET.columns.find(c => c.key === 'net_sales')!.label).toBe('Net of tax')
    expect(REVENUE_BY_MARKET.note).toMatch(/settlement lines/)
    expect(REVENUE_BY_MARKET.filters).toEqual(['dateRange', 'market', 'currency', 'seller', 'category'])
  })

  it('2. commission: the plan in force, and the chart keeps same-named sellers apart', () => {
    expect(shape(COMMISSION_BY_SELLER)).toEqual([
      'seller:text', 'seller_id:id', 'category:text', 'currency:id', 'lines:int', 'gross:money', 'tax:money', 'commission:money',
      'effective_rate:percent', 'plan:text', 'plan_rate:percent',
    ])
    expect(COMMISSION_BY_SELLER.columns.find(c => c.key === 'plan')!.label).toBe('Plan in force')
    expect(COMMISSION_BY_SELLER.chart!.labelWith).toBe('seller_id')
  })

  it('3. settlements: paid out in its own currency, totals leave out open and void', () => {
    expect(shape(SETTLEMENTS)).toContain('withholding:money')
    expect(SETTLEMENTS.columns.find(c => c.key === 'paid_out')).toEqual({ key: 'paid_out', label: 'Payout (payout currency)', kind: 'money', currencyKey: 'payout_currency' })
    expect(SETTLEMENTS.columns.find(c => c.key === 'net')!.label).toBe('Statement net (statement currency)')
    const kpi = (id: string) => SETTLEMENTS.kpis.find(k => k.id === id)!
    for (const id of ['statements', 'withholding']) expect(kpi(id).exclude).toEqual({ key: 'status', values: ['open', 'void'] })
    expect(kpi('paid_out')).toMatchObject({ label: 'Paid out', key: 'paid_out', only: { key: 'status', values: ['paid'] } })
    expect(kpi('payable')).toMatchObject({ label: 'Payable', key: 'paid_out', only: { key: 'status', values: ['pending', 'approved'] } })
    expect(SETTLEMENTS.chart!.type).toBe('line')
    expect(SETTLEMENTS.chart!.series!.map(s => [s.label, s.only?.values])).toEqual([['Paid out', ['paid']], ['Payable', ['pending', 'approved']]])
    expect(SETTLEMENTS.kpiContext!.text(3)).toBe('Leaves out 3 open or void statements.')
    expect(SETTLEMENTS.statuses!.map(s => s.value)).toEqual(['open', 'pending', 'approved', 'paid', 'disputed', 'void'])
  })

  it('4. ageing: as of one day, by days past due, footnoted on credits', () => {
    expect(RECEIVABLES_AGEING.filters).toContain('asOf')
    expect(RECEIVABLES_AGEING.filters).not.toContain('dateRange')
    expect(shape(RECEIVABLES_AGEING)).toEqual(['band:text', 'currency:id', 'invoices:int', 'outstanding:money', 'past_due:int', 'most_days_past_due:int'])
    expect(RECEIVABLES_AGEING.answers).toMatch(/Current, 1–30, 31–60, 61–90, 90\+/)
    expect(RECEIVABLES_AGEING.note).toMatch(/credited/)
    expect(RECEIVABLES_AGEING.kpis.find(k => k.id === 'past_due_amount')!.exclude).toEqual({ key: 'band', values: ['Current'] })
  })

  it('5. refunds and disputes: requested is a column, refunded is totalled per type', () => {
    expect(shape(REFUNDS_DISPUTES)).toEqual(['kind:status', 'reason:text', 'outcome:status', 'currency:id', 'cases:int', 'requested:money', 'refunded:money'])
    expect(kpiKeys(REFUNDS_DISPUTES)).toEqual(['cases=cases', 'refunded_refunds=refunded', 'refunded_disputes=refunded'])
    expect(REFUNDS_DISPUTES.filters).toContain('market')
    expect(REFUNDS_DISPUTES.note).toMatch(/partial counts as refunded in full/)
    expect(REFUNDS_DISPUTES.statusLabel).toBe('Outcome')
  })

  it('6. clearance by market and status, counts only, and says undated documents count everywhere', () => {
    expect(shape(EINVOICE_CLEARANCE)).toEqual([
      'market:id', 'doc_kind:text', 'audience:id', 'status:status', 'documents:int', 'attempts:int', 'failed:int',
    ])
    expect(EINVOICE_CLEARANCE.note).toMatch(/every date range/)
    expect(EINVOICE_CLEARANCE.statuses!.map(s => s.value)).toEqual(['pending', 'cleared', 'failed', 'cancelled', 'not-required'])
  })

  it('ask report_totals for each figure with its currency column', () => {
    expect(totalsSpec(SETTLEMENTS)).toEqual([
      { id: 'statements', key: 'statements', exclude: { key: 'status', values: ['open', 'void'] } },
      { id: 'withholding', key: 'withholding', currency_key: 'currency', exclude: { key: 'status', values: ['open', 'void'] } },
      { id: 'paid_out', key: 'paid_out', currency_key: 'payout_currency', only: { key: 'status', values: ['paid'] } },
      { id: 'payable', key: 'paid_out', currency_key: 'payout_currency', only: { key: 'status', values: ['pending', 'approved'] } },
      { id: '__context', key: 'statements', only: { key: 'status', values: ['open', 'void'] } },
    ])
  })
})
