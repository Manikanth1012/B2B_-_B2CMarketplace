/* The report framework's arithmetic (spec 28): filters, the row cap, sorting,
   totals per currency, the chart's series and the CSV. Pure, so every rule is
   tested without a browser or a database. */
import { toCsv } from '../ledger'
import { byCurrency, money } from '../money'
import type { Money } from '../money'
import type { ReportColumn, ReportDef, ReportFilters, ReportKpi, ReportRow, RowSelect, SerialisedFilters, TotalRow } from './types'

/** The page shows and exports at most this many rows; it reads one more to know when it stopped. */
export const ROW_CAP = 5000
/** PostgREST's max_rows on Supabase: a read returns at most this many, so the page reads in pages of it. */
export const PAGE_ROWS = 1000
/** The longest date range a report covers. */
export const MAX_MONTHS = 24

const ISO = /^\d{4}-\d{2}-\d{2}$/
const pad = (n: number) => String(n).padStart(2, '0')
const iso = (y: number, m: number, d: number) => {
  const t = new Date(Date.UTC(y, m - 1, d))
  return `${t.getUTCFullYear()}-${pad(t.getUTCMonth() + 1)}-${pad(t.getUTCDate())}`
}
const parts = (s: string) => s.split('-').map(Number) as [number, number, number]

/** `months` calendar months before an ISO day. */
export function monthsBefore(day: string, months: number): string {
  const [y, m, d] = parts(day)
  return iso(y, m - months, d)
}

/** What a report opens with: the last twelve months to today, or as of today. */
export function defaultFilters(def: Pick<ReportDef, 'filters'>, today: string): ReportFilters {
  const f: ReportFilters = {}
  if (def.filters.includes('dateRange')) {
    const [y, m, d] = parts(monthsBefore(today, 12))
    f.from = iso(y, m, d + 1)
    f.to = today
  } else if (def.filters.includes('asOf')) {
    f.to = today
  }
  return f
}

/** Why a range cannot run, or null. Mirrors `report_range` in the migration. */
export function rangeProblem(f: ReportFilters): string | null {
  const { from, to } = f
  if ((from && !ISO.test(from)) || (to && !ISO.test(to))) return 'Enter dates as YYYY-MM-DD.'
  if (from && to && from > to) return 'The start date is after the end date.'
  if (from && to && from < monthsBefore(to, MAX_MONTHS)) return `A report covers at most ${MAX_MONTHS} months.`
  return null
}

const SIMPLE = ['market', 'currency', 'seller', 'account', 'category', 'status', 'unit'] as const

/**
 * The filters a report takes, as sent to its function and kept in a saved
 * view: only the ones it offers, only those set, keys in a fixed order.
 */
export function serialiseFilters(def: Pick<ReportDef, 'filters'>, f: ReportFilters): SerialisedFilters {
  const out: SerialisedFilters = {}
  const put = (k: keyof SerialisedFilters, v: string | undefined) => {
    const t = (v ?? '').trim()
    if (t !== '') out[k] = t
  }
  if (def.filters.includes('dateRange')) { put('from', f.from); put('to', f.to) }
  else if (def.filters.includes('asOf')) put('to', f.to)
  for (const k of SIMPLE) if (def.filters.includes(k)) put(k, f[k])
  return out
}

/** The definition with its optional columns kept only when some row carries them. */
export function presentColumns<T extends Pick<ReportDef, 'columns'>>(def: T, rows: readonly ReportRow[]): T {
  if (!def.columns.some(c => c.optional)) return def
  return { ...def, columns: def.columns.filter(c => !c.optional || rows.some(r => c.key in r)) }
}

/** A saved view's filters read back: unknown keys, non-strings and bad dates dropped. */
export function parseFilters(def: Pick<ReportDef, 'filters'>, raw: unknown): ReportFilters {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return {}
  const r = raw as Record<string, unknown>
  const str = (k: string) => (typeof r[k] === 'string' ? (r[k] as string) : undefined)
  const f: ReportFilters = {}
  for (const k of ['from', 'to'] as const) {
    const v = str(k)
    if (v && ISO.test(v)) f[k] = v
  }
  for (const k of SIMPLE) {
    const v = str(k)
    if (v !== undefined) f[k] = v
  }
  return serialiseFilters(def, f) as ReportFilters
}

/** The rows a function returned, cut to the cap, and whether the cap was hit. */
export function capRows<T>(rows: readonly T[]): { rows: T[]; capped: boolean } {
  return { rows: rows.slice(0, ROW_CAP), capped: rows.length > ROW_CAP }
}

const num = (v: unknown): number | null => {
  if (v === null || v === undefined || v === '') return null
  const n = typeof v === 'number' ? v : Number(v)
  return Number.isFinite(n) ? n : null
}

const NUMERIC = new Set(['int', 'money', 'percent', 'number'])

/** Rows in a column's order; empty values last whichever way. */
export function sortRows(rows: readonly ReportRow[], col: ReportColumn, dir: 'asc' | 'desc'): ReportRow[] {
  const sign = dir === 'asc' ? 1 : -1
  return [...rows].sort((a, b) => {
    const x = a[col.key], y = b[col.key]
    const xe = x === null || x === undefined || x === '', ye = y === null || y === undefined || y === ''
    if (xe || ye) return xe === ye ? 0 : xe ? 1 : -1
    if (NUMERIC.has(col.kind)) return sign * ((num(x) ?? 0) - (num(y) ?? 0))
    return sign * String(x).localeCompare(String(y))
  })
}

export const currencyKeyOf = (col: ReportColumn): string => col.currencyKey ?? 'currency'

/** A money column's total, one bucket per currency: nothing is ever added across currencies. */
export function moneyTotals(rows: readonly ReportRow[], col: ReportColumn): { currency: string; total: Money; count: number }[] {
  const list: Money[] = []
  for (const r of rows) {
    const n = num(r[col.key])
    const c = r[currencyKeyOf(col)]
    if (n === null || typeof c !== 'string' || c === '') continue
    list.push(money(n, c))
  }
  return byCurrency(list)
}

/** A count column's total. */
export function countTotal(rows: readonly ReportRow[], col: ReportColumn): number {
  return rows.reduce((s, r) => s + (num(r[col.key]) ?? 0), 0)
}

/** The function a report reads: its own `report_<id>`, or the one it reuses (`rpc`). */
export const rpcOf = (def: Pick<ReportDef, 'id' | 'rpc'>): string => def.rpc ?? `report_${def.id}`

/** The report name `report_totals` is asked about: the function's, so a reused report totals like its source. */
export const totalsReportOf = (def: Pick<ReportDef, 'id' | 'rpc'>): string => rpcOf(def).replace(/^report_/, '')

/** The id `report_totals` answers the context count under. */
export const CONTEXT_ID = '__context'

/** What `report_totals` is asked for: one entry per KPI (and the context count). */
export function totalsSpec(def: Pick<ReportDef, 'columns' | 'kpis' | 'kpiContext'>): Record<string, unknown>[] {
  const spec: Record<string, unknown>[] = def.kpis.map(k => {
    const col = def.columns.find(c => c.key === k.key)
    return {
      id: k.id,
      key: k.key,
      ...(col?.kind === 'money' ? { currency_key: currencyKeyOf(col) } : {}),
      ...(k.exclude ? { exclude: k.exclude } : {}),
      ...(k.only ? { only: k.only } : {}),
    }
  })
  if (def.kpiContext) spec.push({ id: CONTEXT_ID, key: def.kpiContext.key, only: def.kpiContext.only })
  return spec
}

/** A headline figure: per-currency groups for money (as `groupsToKpi` takes them), a number for a count. */
export type KpiFigure =
  | { kpi: ReportKpi; money: true; groups: { currency: string; total: { amount: number } }[] }
  | { kpi: ReportKpi; money: false; count: number }

const isMoney = (def: Pick<ReportDef, 'columns'>, k: ReportKpi) => def.columns.find(c => c.key === k.key)?.kind === 'money'

/** The headline figures from `report_totals`, largest currency first. */
export function kpisFromTotals(def: Pick<ReportDef, 'columns' | 'kpis'>, totals: readonly TotalRow[]): KpiFigure[] {
  return def.kpis.map(k => {
    const mine = totals.filter(t => t.id === k.id)
    if (isMoney(def, k)) {
      const groups = mine
        .filter(t => typeof t.currency === 'string' && t.currency !== '' && num(t.total) !== null)
        .map(t => ({ currency: t.currency as string, total: { amount: num(t.total)! } }))
        .sort((a, b) => b.total.amount - a.total.amount)
      return { kpi: k, money: true as const, groups }
    }
    return { kpi: k, money: false as const, count: mine.reduce((s, t) => s + (num(t.total) ?? 0), 0) }
  })
}

const picks = (r: ReportRow, sel: RowSelect | undefined, keep: boolean) =>
  !sel || sel.values.includes(String(r[sel.key] ?? '')) === keep

/** The same figures added up from rows in hand: the fallback, and what `report_totals` must agree with. */
export function kpisFromRows(def: Pick<ReportDef, 'columns' | 'kpis'>, rows: readonly ReportRow[]): KpiFigure[] {
  return def.kpis.map(k => {
    const col = def.columns.find(c => c.key === k.key) ?? { key: k.key, label: k.label, kind: 'int' as const }
    const chosen = rows.filter(r => picks(r, k.exclude, false) && picks(r, k.only, true))
    return col.kind === 'money'
      ? { kpi: k, money: true as const, groups: moneyTotals(chosen, col).map(g => ({ currency: g.currency, total: { amount: g.total.amount } })) }
      : { kpi: k, money: false as const, count: countTotal(chosen, col) }
  })
}

/** The context count from `report_totals`, or from rows in hand. */
export function contextCount(def: Pick<ReportDef, 'kpiContext'>, from: { totals: readonly TotalRow[] } | { rows: readonly ReportRow[] }): number {
  const c = def.kpiContext
  if (!c) return 0
  if ('totals' in from) return from.totals.filter(t => t.id === CONTEXT_ID).reduce((s, t) => s + (num(t.total) ?? 0), 0)
  return from.rows.filter(r => picks(r, c.only, true)).reduce((s, r) => s + (num(r[c.key]) ?? 0), 0)
}

const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec']

/** "2026-07-01" as "Jul 2026", read from the text so no time zone moves it. */
export function monthLabel(day: string): string {
  if (!ISO.test(day.slice(0, 10))) return day
  const [y, m] = parts(day.slice(0, 10))
  return `${MONTHS[m - 1]} ${y}`
}

/** "2026-07-04" as "4 Jul 2026". */
export function dayLabel(day: string): string {
  if (!ISO.test(day.slice(0, 10))) return day
  const [y, m, d] = parts(day.slice(0, 10))
  return `${d} ${MONTHS[m - 1]} ${y}`
}

/** A cell as text on screen. `fmtMoney` is the page's money formatter. */
export function cellText(col: ReportColumn, row: ReportRow, fmtMoney: (n: number, currency: string) => string): string {
  const v = row[col.key]
  if (v === null || v === undefined || v === '') return '—'
  switch (col.kind) {
    case 'money': {
      const n = num(v)
      const c = row[currencyKeyOf(col)]
      return n === null ? '—' : typeof c === 'string' && c !== '' ? fmtMoney(n, c) : n.toFixed(2)
    }
    case 'int': { const n = num(v); return n === null ? '—' : n.toLocaleString('en-US') }
    case 'percent': { const n = num(v); return n === null ? '—' : `${n.toFixed(2)}%` }
    case 'number': { const n = num(v); return n === null ? '—' : n.toLocaleString('en-US', { minimumFractionDigits: 1, maximumFractionDigits: 1 }) }
    case 'month': return monthLabel(String(v))
    case 'date': return dayLabel(String(v))
    default: return String(v)
  }
}

/** The CSV's columns: the report's, plus a currency column for any amount whose currency is not shown. */
export function csvColumns(def: Pick<ReportDef, 'columns'>): { key: string; label: string; kind: ReportColumn['kind'] }[] {
  const shown = new Set(def.columns.map(c => c.key))
  const extra: { key: string; label: string; kind: ReportColumn['kind'] }[] = []
  for (const c of def.columns) {
    if (c.kind !== 'money') continue
    const k = currencyKeyOf(c)
    if (!shown.has(k) && !extra.some(e => e.key === k)) extra.push({ key: k, label: k === 'currency' ? 'Currency' : `${c.label} currency`, kind: 'id' })
  }
  return [...def.columns, ...extra]
}

/**
 * Exactly the rows given, as CSV: ISO dates and raw numbers (no symbols, no
 * grouping), a currency column wherever amounts appear, empty for no value.
 */
export function reportCsv(def: Pick<ReportDef, 'columns'>, rows: readonly ReportRow[]): string {
  const cols = csvColumns(def)
  const cell = (kind: ReportColumn['kind'], v: unknown): string => {
    if (v === null || v === undefined) return ''
    if (kind === 'date' || kind === 'month') return String(v).slice(0, 10)
    if (NUMERIC.has(kind)) { const n = num(v); return n === null ? '' : String(n) }
    return String(v)
  }
  return toCsv([cols.map(c => c.label), ...rows.map(r => cols.map(c => cell(c.kind, r[c.key])))])
}

export const csvName = (def: Pick<ReportDef, 'id'>, f: ReportFilters): string =>
  `report_${def.id}${f.from ? `_${f.from}` : ''}${f.to ? `_${f.to}` : ''}.csv`

/** The currencies the chart could be drawn in, largest first. Empty when the plotted value is not money. */
export function chartCurrencies(def: Pick<ReportDef, 'chart' | 'columns'>, rows: readonly ReportRow[]): string[] {
  const col = def.chart && def.columns.find(c => c.key === def.chart!.value)
  if (!col || col.kind !== 'money') return []
  return moneyTotals(rows, col).map(g => g.currency)
}

/**
 * The chart's marks: rows sharing a label added together, in the order the
 * rows came (reversed when the chart says so). Money is plotted one currency
 * at a time, so `currency` picks the rows; a count is plotted across all.
 */
export function chartSeries(
  def: Pick<ReportDef, 'chart' | 'columns'>, rows: readonly ReportRow[], currency: string | null,
): { label: string; value: number }[] {
  const chart = def.chart
  if (!chart) return []
  const valueCol = def.columns.find(c => c.key === chart.value)
  const labelCol = def.columns.find(c => c.key === chart.label)
  if (!valueCol) return []
  const useRows = valueCol.kind === 'money'
    ? rows.filter(r => r[currencyKeyOf(valueCol)] === currency)
    : rows
  const order: string[] = []
  const sums = new Map<string, number>()
  for (const r of useRows) {
    const raw = r[chart.label]
    const base = raw === null || raw === undefined || raw === ''
      ? '—'
      : labelCol?.kind === 'month' ? monthLabel(String(raw)) : labelCol?.kind === 'date' ? dayLabel(String(raw)) : String(raw)
    const extra = chart.labelWith ? r[chart.labelWith] : null
    const label = extra === null || extra === undefined || extra === '' ? base : `${base} (${extra})`
    if (!sums.has(label)) order.push(label)
    sums.set(label, (sums.get(label) ?? 0) + (num(r[chart.value]) ?? 0))
  }
  const series = order.map(label => ({ label, value: Math.round((sums.get(label) ?? 0) * 100) / 100 }))
  return chart.reverse ? series.reverse() : series
}

/**
 * A chart with named series (`chart.series`): the labels of every row in the
 * currency, and for each series the same marks over only its rows, 0 where it
 * has none, so the series line up label for label.
 */
export function chartLines(
  def: Pick<ReportDef, 'chart' | 'columns'>, rows: readonly ReportRow[], currency: string | null,
): { labels: string[]; series: { key: string; label: string; values: number[] }[] } {
  const chart = def.chart
  if (!chart?.series) return { labels: [], series: [] }
  const all = chartSeries(def, rows, currency)
  const labels = all.map(p => p.label)
  return {
    labels,
    series: chart.series.map(s => {
      const own = s.value ? { ...def, chart: { ...chart, value: s.value } } : def
      const mine = new Map(chartSeries(own, rows.filter(r => picks(r, s.only, true)), currency).map(p => [p.label, p.value]))
      return { key: s.key, label: s.label, values: labels.map(l => mine.get(l) ?? 0) }
    }),
  }
}

/** The reports a persona may run, in a section's order. */
export function reportsFor<T extends Pick<ReportDef, 'personas'>>(all: readonly T[], persona: T['personas'][number]): T[] {
  return all.filter(r => r.personas.includes(persona))
}
