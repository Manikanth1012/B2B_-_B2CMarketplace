import { describe, it, expect } from 'vitest'
import {
  ROW_CAP, capRows, cellText, chartCurrencies, chartSeries, countTotal, csvColumns, csvName, defaultFilters,
  monthLabel, moneyTotals, parseFilters, rangeProblem, reportCsv, reportsFor, serialiseFilters, sortRows,
} from './framework'
import type { ReportDef, ReportRow } from './types'

const DEF: Pick<ReportDef, 'filters' | 'columns' | 'chart' | 'id' | 'personas'> = {
  id: 'demo',
  personas: ['operator'],
  filters: ['dateRange', 'market', 'currency'],
  columns: [
    { key: 'month', label: 'Month', kind: 'month' },
    { key: 'market', label: 'Market', kind: 'id' },
    { key: 'lines', label: 'Lines', kind: 'int' },
    { key: 'gross', label: 'Gross', kind: 'money' },
  ],
  chart: { type: 'column', label: 'month', value: 'gross', title: 'Gross' },
}

const ROWS: ReportRow[] = [
  { month: '2026-06-01', market: 'IN', currency: 'INR', lines: 3, gross: 1000 },
  { month: '2026-06-01', market: 'AE', currency: 'AED', lines: 1, gross: 250.5 },
  { month: '2026-07-01', market: 'IN', currency: 'INR', lines: 2, gross: 500 },
  { month: '2026-07-01', market: 'KE', currency: 'INR', lines: 1, gross: 20 },
]

describe('filters', () => {
  it('opens on the last twelve months, or as of today', () => {
    expect(defaultFilters(DEF, '2026-12-15')).toEqual({ from: '2025-12-16', to: '2026-12-15' })
    expect(defaultFilters({ filters: ['asOf'] }, '2026-12-15')).toEqual({ to: '2026-12-15' })
    expect(defaultFilters({ filters: ['market'] }, '2026-12-15')).toEqual({})
  })

  it('refuses more than 24 months, a backwards range and a bad date', () => {
    expect(rangeProblem({ from: '2024-12-16', to: '2026-12-15' })).toBeNull()
    expect(rangeProblem({ from: '2024-12-14', to: '2026-12-15' })).toMatch(/24 months/)
    expect(rangeProblem({ from: '2026-12-16', to: '2026-12-15' })).toMatch(/after/)
    expect(rangeProblem({ from: '15/12/2026' })).toMatch(/YYYY-MM-DD/)
  })

  it('serialises only the filters a report offers, only those set, in a fixed order', () => {
    const s = serialiseFilters(DEF, { to: '2026-12-15', from: '2026-01-01', seller: 'P1', market: ' ', currency: 'INR' })
    expect(s).toEqual({ from: '2026-01-01', to: '2026-12-15', currency: 'INR' })
    expect(Object.keys(s)).toEqual(['from', 'to', 'currency'])
    expect(serialiseFilters({ filters: ['asOf'] }, { from: '2026-01-01', to: '2026-12-15' })).toEqual({ to: '2026-12-15' })
  })

  it('reads a saved view back, dropping what does not belong', () => {
    expect(parseFilters(DEF, { from: '2026-01-01', to: 'nope', market: 'IN', seller: 'P1', currency: 5 })).toEqual({ from: '2026-01-01', market: 'IN' })
    expect(parseFilters(DEF, null)).toEqual({})
    expect(parseFilters(DEF, ['x'])).toEqual({})
    const f = { from: '2026-01-01', to: '2026-06-30', market: 'IN', currency: 'INR' }
    expect(parseFilters(DEF, serialiseFilters(DEF, f))).toEqual(f)
  })
})

describe('rows', () => {
  it('caps at 5,000 and says so', () => {
    const many = Array.from({ length: ROW_CAP + 1 }, (_, i) => i)
    expect(capRows(many)).toEqual({ rows: many.slice(0, ROW_CAP), capped: true })
    expect(capRows([1, 2]).capped).toBe(false)
  })

  it('sorts numbers as numbers and puts empty values last', () => {
    const col = { key: 'gross', label: 'Gross', kind: 'money' as const }
    const rows: ReportRow[] = [{ gross: 9 }, { gross: null }, { gross: 100 }, { gross: '20' }]
    expect(sortRows(rows, col, 'desc').map(r => r.gross)).toEqual([100, '20', 9, null])
    expect(sortRows(rows, col, 'asc').map(r => r.gross)).toEqual([9, '20', 100, null])
    expect(sortRows(ROWS, DEF.columns[1], 'asc').map(r => r.market)).toEqual(['AE', 'IN', 'IN', 'KE'])
  })
})

describe('totals by currency', () => {
  it('never adds two currencies together', () => {
    const groups = moneyTotals(ROWS, DEF.columns[3])
    expect(groups.map(g => [g.currency, g.total.amount, g.count])).toEqual([['INR', 1520, 3], ['AED', 250.5, 1]])
    expect(countTotal(ROWS, DEF.columns[2])).toBe(7)
  })

  it('reads a money column\'s currency from its own field', () => {
    const col = { key: 'paid', label: 'Paid', kind: 'money' as const, currencyKey: 'payout_currency' }
    expect(moneyTotals([{ paid: 5, payout_currency: 'USD', currency: 'INR' }], col).map(g => g.currency)).toEqual(['USD'])
  })
})

describe('cells', () => {
  const fmt = (n: number, c: string) => `${c} ${n.toFixed(2)}`
  it('formats by kind', () => {
    expect(cellText(DEF.columns[0], ROWS[0], fmt)).toBe('Jun 2026')
    expect(cellText(DEF.columns[3], ROWS[1], fmt)).toBe('AED 250.50')
    expect(cellText({ key: 'r', label: 'Rate', kind: 'percent' }, { r: 12.5 }, fmt)).toBe('12.50%')
    expect(cellText({ key: 'd', label: 'Day', kind: 'date' }, { d: '2026-07-04' }, fmt)).toBe('4 Jul 2026')
    expect(cellText({ key: 'n', label: 'N', kind: 'int' }, { n: 12345 }, fmt)).toBe('12,345')
    expect(cellText({ key: 'x', label: 'X', kind: 'text' }, { x: null }, fmt)).toBe('—')
    expect(monthLabel('2026-12-01')).toBe('Dec 2026')
  })
})

describe('CSV', () => {
  it('exports exactly the rows, ISO dates, raw numbers and a currency column for amounts', () => {
    const csv = reportCsv(DEF, ROWS.slice(0, 2)).split('\n')
    expect(csv[0]).toBe('Month,Market,Lines,Gross,Currency')
    expect(csv[1]).toBe('2026-06-01,IN,3,1000,INR')
    expect(csv[2]).toBe('2026-06-01,AE,1,250.5,AED')
    expect(csv).toHaveLength(3)
  })

  it('does not repeat a currency column the report already shows, and quotes commas', () => {
    const def = { columns: [{ key: 'currency', label: 'Currency', kind: 'id' as const }, { key: 'reason', label: 'Reason', kind: 'text' as const }, { key: 'v', label: 'Value', kind: 'money' as const }] }
    expect(csvColumns(def).map(c => c.label)).toEqual(['Currency', 'Reason', 'Value'])
    expect(reportCsv(def, [{ currency: 'INR', reason: 'late, broken', v: null }]).split('\n')[1]).toBe('INR,"late, broken",')
  })

  it('names the file after the report and its dates', () => {
    expect(csvName({ id: 'demo' }, { from: '2026-01-01', to: '2026-06-30' })).toBe('report_demo_2026-01-01_2026-06-30.csv')
  })
})

describe('chart', () => {
  it('plots money one currency at a time, adding rows that share a label', () => {
    expect(chartCurrencies(DEF, ROWS)).toEqual(['INR', 'AED'])
    expect(chartSeries(DEF, ROWS, 'INR')).toEqual([{ label: 'Jun 2026', value: 1000 }, { label: 'Jul 2026', value: 520 }])
    expect(chartSeries(DEF, ROWS, 'AED')).toEqual([{ label: 'Jun 2026', value: 250.5 }])
  })

  it('plots a count across every row, reversed when asked', () => {
    const def = { ...DEF, chart: { type: 'bar' as const, label: 'market', value: 'lines', title: 'Lines', reverse: true } }
    expect(chartCurrencies(def, ROWS)).toEqual([])
    expect(chartSeries(def, ROWS, null)).toEqual([{ label: 'KE', value: 1 }, { label: 'AE', value: 1 }, { label: 'IN', value: 5 }])
  })
})

describe('personas', () => {
  it('lists only the reports a persona may run', () => {
    const all = [{ id: 'a', personas: ['operator' as const] }, { id: 'b', personas: ['partner' as const] }]
    expect(reportsFor(all, 'operator').map(r => r.id)).toEqual(['a'])
  })
})
