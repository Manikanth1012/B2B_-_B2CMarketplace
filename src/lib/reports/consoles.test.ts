import { describe, it, expect } from 'vitest'
import { ONBOARDING_FUNNEL, OPERATIONS_REPORTS, ORDERS_BY_STATUS, RISK, TICKET_SLA } from './operations'
import {
  BUSINESS_AGEING, BUSINESS_REPORTS, FULFILMENT_TIMES, REQUISITION_APPROVALS, SALES_BY_CATEGORY, SELLER_REFUNDS_DISPUTES,
  SELLER_REPORTS, SELLER_SETTLEMENTS, SPEND_AGAINST_BUDGET,
} from './consoles'
import { REPORTS, SECTION_LABEL, reportsForPersona } from './index'
import { cellText, chartLines, rpcOf, totalsReportOf } from './framework'
import type { ReportDef } from './types'

const shape = (d: ReportDef) => d.columns.map(c => `${c.key}:${c.kind}`)

describe('the Operations reports', () => {
  it('are four operator reports in the Operations section', () => {
    expect(OPERATIONS_REPORTS.map(r => r.id)).toEqual(['orders_by_status', 'ticket_sla', 'onboarding_funnel', 'risk'])
    for (const r of OPERATIONS_REPORTS) {
      expect(r.personas).toEqual(['operator'])
      expect(r.section).toBe('operations')
    }
    expect(reportsForPersona('operator').map(r => r.section)).toEqual([...Array(8).fill('finance'), ...Array(4).fill('operations')])
  })

  it('7. orders: status, stage and time to fulfil', () => {
    expect(shape(ORDERS_BY_STATUS)).toEqual([
      'month:month', 'market:id', 'status:status', 'stage:text', 'currency:id', 'orders:int', 'value:money',
      'fulfilled:int', 'median_days_to_fulfil:number', 'most_days_to_fulfil:int',
    ])
  })

  it('8. ticket SLA: met, breached, at risk and median first response, by priority and month', () => {
    expect(shape(TICKET_SLA)).toEqual([
      'month:month', 'priority:status', 'tickets:int', 'met:int', 'breached:int', 'at_risk:int', 'still_open:int',
      'median_first_response_mins:number',
    ])
    expect(TICKET_SLA.statuses!.map(s => s.value)).toEqual(['P1', 'P2', 'P3', 'P4'])
    expect(TICKET_SLA.chart!.series!.map(s => s.value)).toEqual(['met', 'breached'])
  })

  it('9. onboarding funnel: by stage and market, with days in each', () => {
    expect(shape(ONBOARDING_FUNNEL)).toEqual([
      'stage:text', 'kind:id', 'market:id', 'status:status', 'cases:int', 'median_days:number', 'most_days:int',
    ])
    expect(ONBOARDING_FUNNEL.chart!.sort).toBe(false)
  })

  it('10. risk: held and flagged orders, and account bands, and says bands are the latest only', () => {
    expect(shape(RISK)).toEqual(['month:month', 'subject:id', 'band:status', 'outcome:status', 'currency:id', 'cases:int', 'value:money'])
    expect(RISK.note).toMatch(/latest score/)
  })
})

describe('the seller\'s reports', () => {
  it('are the four the spec names, for the seller only, never filtering by seller, market or account', () => {
    expect(SELLER_REPORTS.map(r => r.title)).toEqual([
      'Sales and commission by category', 'Settlements and payouts', 'Refunds and disputes', 'Fulfilment times', 'Usage billing', 'Channel sales',
    ])
    expect(reportsForPersona('partner')).toEqual([...SELLER_REPORTS])
    for (const r of SELLER_REPORTS) {
      expect(r.personas).toEqual(['partner'])
      for (const f of ['seller', 'market', 'account'] as const) expect(r.filters, `${r.id} ${f}`).not.toContain(f)
    }
  })

  it('reuse the task 1 functions, and total them as the function they read', () => {
    expect(rpcOf(SELLER_SETTLEMENTS)).toBe('report_settlements')
    expect(totalsReportOf(SELLER_SETTLEMENTS)).toBe('settlements')
    expect(totalsReportOf(SELLER_REFUNDS_DISPUTES)).toBe('refunds_disputes')
    expect(rpcOf(SALES_BY_CATEGORY)).toBe('report_sales_by_category')
    expect(totalsReportOf(FULFILMENT_TIMES)).toBe('fulfilment_times')
  })
})

describe('the business buyer\'s reports', () => {
  it('are the three the spec names, for the account only', () => {
    expect(BUSINESS_REPORTS.map(r => r.title)).toEqual(['Spend against budget', 'Invoices and ageing', 'Requisition approval times', 'Usage billing'])
    expect(reportsForPersona('enterprise')).toEqual([...BUSINESS_REPORTS])
    for (const r of BUSINESS_REPORTS) {
      expect(r.personas).toEqual(['enterprise'])
      expect(r.filters).not.toContain('account')
    }
    expect(totalsReportOf(BUSINESS_AGEING)).toBe('receivables_ageing')
  })

  it('spend: the budget in the account\'s currency beside spend, never mixed', () => {
    expect(SPEND_AGAINST_BUDGET.columns.find(c => c.key === 'budget')).toEqual({
      key: 'budget', label: 'Cost centre budget (repeats)', kind: 'money', currencyKey: 'budget_currency',
    })
    expect(SPEND_AGAINST_BUDGET.kpis.map(k => k.key)).not.toContain('budget')
    expect(SPEND_AGAINST_BUDGET.kpis.map(k => k.key)).not.toContain('quarter_spend')
    expect(SPEND_AGAINST_BUDGET.note).toMatch(/never added/)
  })

  it("spend: the budget is a quarter's, set against that quarter's spend, and has no seller filter", () => {
    expect(SPEND_AGAINST_BUDGET.columns.map(c => c.key)).toEqual(expect.arrayContaining(['quarter', 'budget', 'quarter_spend', 'share_of_budget']))
    expect(SPEND_AGAINST_BUDGET.note).toMatch(/one quarter/)
    expect(SPEND_AGAINST_BUDGET.note).toMatch(/not known/)
    expect(SPEND_AGAINST_BUDGET.filters).not.toContain('seller')
  })

  it('requisitions: days to decide, by state', () => {
    expect(shape(REQUISITION_APPROVALS)).toContain('median_days_to_decide:number')
    expect(REQUISITION_APPROVALS.statuses!.map(s => s.value)).toEqual(['pending', 'approved', 'declined', 'withdrawn'])
  })
})

describe('the registry', () => {
  it('has unique ids, a label for every section, and no person in any column', () => {
    expect(new Set(REPORTS.map(r => r.id)).size).toBe(REPORTS.length)
    for (const r of REPORTS) {
      expect(SECTION_LABEL[r.section]).toBeTruthy()
      for (const c of r.columns) expect(c.key).not.toMatch(/buyer|email|address|contact|claimant|customer|owner|raised_by|decided_by|opened_by|phone/)
    }
  })

  it('formats a median of days to one decimal', () => {
    expect(cellText({ key: 'd', label: 'D', kind: 'number' }, { d: 2.25 }, () => '')).toBe('2.3')
  })

  it('draws a series from its own column when it names one', () => {
    const rows = [{ month: '2026-11-01', tickets: 5, met: 3, breached: 1 }, { month: '2026-12-01', tickets: 2, met: 2, breached: 0 }]
    expect(chartLines(TICKET_SLA, rows, null)).toEqual({
      labels: ['Nov 2026', 'Dec 2026'],
      series: [{ key: 'met', label: 'Met', values: [3, 2] }, { key: 'breached', label: 'Breached', values: [1, 0] }],
    })
  })
})
