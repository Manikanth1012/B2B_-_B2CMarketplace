import { useEffect, useMemo, useState } from 'react'
import { ArrowLeft, Download } from 'lucide-react'
import {
  Btn, DateRangeFilter, EmptyState, FilterBar, FormField, Modal, PageHeader, SectionCard, Select, StatusPill,
  Table, Td, TextInput, fmtInt, isoDay, toast,
} from '../operator/shared'
import type { Header, TdKind } from '../operator/shared'
import { KpiCard, KpiRow, groupsToKpi } from '../ui/KpiCard'
import { BarChart, ColumnChart, DonutChart, LineChart } from '../ui/charts'
import { Pager, usePaging } from '../Pager'
import { useMarket } from '../../lib/MarketContext'
import { saveBlob } from '../../lib/billPdf'
import {
  ROW_CAP, cellText, chartCurrencies, chartLines, chartSeries, contextCount, csvName, defaultFilters, kpisFromRows, kpisFromTotals,
  parseFilters, presentColumns, rangeProblem, reportCsv, serialiseFilters, sortRows,
} from '../../lib/reports/framework'
import type { KpiFigure } from '../../lib/reports/framework'
import type { ColumnKind, FilterKey, Option, ReportColumn, ReportDef, ReportFilters, ReportOptions, ReportRow, TotalRow } from '../../lib/reports/types'
import { deleteReportView, loadReportTotals, loadReportViews, runReport, saveReportView } from '../../lib/reportsRepo'
import type { SavedView } from '../../lib/reportsRepo'

/* One report on screen (spec 28): the header, a filter bar built from the
   definition, headline totals per currency, the chart, a sortable paged table
   and the CSV. Any report definition renders here; nothing in this file knows
   which report it is showing. */

type State =
  | { kind: 'loading' }
  | { kind: 'ok'; rows: ReportRow[]; capped: boolean }
  | { kind: 'missing' }
  | { kind: 'error'; error: string }

const TD_KIND: Record<ColumnKind, TdKind> = {
  text: 'text', id: 'id', status: 'status', date: 'date', month: 'date', int: 'num', money: 'num', percent: 'num', number: 'num',
}

const SELECTS: { key: Exclude<FilterKey, 'dateRange' | 'asOf'>; label: string; all: string; from?: keyof ReportOptions }[] = [
  { key: 'market', label: 'Market', all: 'All markets', from: 'markets' },
  { key: 'currency', label: 'Currency', all: 'All currencies', from: 'currencies' },
  { key: 'seller', label: 'Seller', all: 'All sellers', from: 'sellers' },
  { key: 'account', label: 'Account', all: 'All accounts', from: 'accounts' },
  { key: 'category', label: 'Category', all: 'All categories', from: 'categories' },
  { key: 'status', label: 'Status', all: 'Any status' },
  { key: 'unit', label: 'Unit', all: 'All my units', from: 'units' },
]

const NO_OPTIONS: ReportOptions = { markets: [], currencies: [], sellers: [], accounts: [], categories: [] }

export function ReportPage({ def, options = NO_OPTIONS, onBack, today }: {
  def: ReportDef
  options?: ReportOptions
  /** Back to the list of reports. */
  onBack?: () => void
  /** `YYYY-MM-DD`; defaults to the browser's today. The database's defaults use
      its own date (UTC), so near midnight the two can differ by a day; the
      page always sends its dates, so what is shown is what was asked for. */
  today?: string
}) {
  const { fmtIn } = useMarket()
  const now = today ?? isoDay(new Date())
  const [filters, setFilters] = useState<ReportFilters>(() => defaultFilters(def, now))
  const [state, setState] = useState<State>({ kind: 'loading' })
  /* Totals over every row, from the database; null while loading or when they could not be read. */
  const [totals, setTotals] = useState<TotalRow[] | null>(null)
  const [sort, setSort] = useState<{ key: string; dir: 'asc' | 'desc' } | null>(def.defaultSort ?? null)
  const [chartCur, setChartCur] = useState<string | null>(null)
  /* null: saved views are not available (the table is not there yet). */
  const [views, setViews] = useState<SavedView[] | null>(null)
  const [viewId, setViewId] = useState('')
  const [naming, setNaming] = useState(false)
  const [name, setName] = useState('')

  const problem = rangeProblem(filters)
  const wire = useMemo(() => serialiseFilters(def, filters), [def, filters])
  const key = JSON.stringify(wire)

  useEffect(() => {
    if (problem) return
    let live = true
    setState({ kind: 'loading' })
    setTotals(null)
    runReport(def, wire).then(r => {
      if (!live) return
      if (r.ok) setState({ kind: 'ok', rows: r.rows, capped: r.capped })
      else if (r.missing) setState({ kind: 'missing' })
      else setState({ kind: 'error', error: r.error })
    })
    if (def.kpis.length > 0 && !def.load) {
      loadReportTotals(def, wire).then(t => { if (live) setTotals(t.ok ? t.value : null) })
    }
    return () => { live = false }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [def.id, key, problem])

  useEffect(() => {
    let live = true
    loadReportViews(def.id).then(r => { if (live) setViews(r.ok ? r.value : null) })
    return () => { live = false }
  }, [def.id])

  const rows = useMemo(() => (state.kind === 'ok' ? state.rows : []), [state])
  /* Optional columns (a unit, spec 31) only when the rows carry them. */
  const shown = useMemo(() => presentColumns(def, rows), [def, rows])
  const sortCol = sort ? def.columns.find(c => c.key === sort.key) : undefined
  const sorted = useMemo(() => (sort && sortCol ? sortRows(rows, sortCol, sort.dir) : rows), [rows, sort, sortCol])
  const page = usePaging(sorted, { resetKey: `${key}|${sort?.key ?? ''}|${sort?.dir ?? ''}` })

  const currencies = useMemo(() => chartCurrencies(def, rows), [def, rows])
  const plotCur = chartCur && currencies.includes(chartCur) ? chartCur : currencies[0] ?? null
  const series = useMemo(() => chartSeries(def, rows, plotCur), [def, rows, plotCur])
  const lines = useMemo(() => chartLines(def, rows, plotCur), [def, rows, plotCur])

  const set = (patch: Partial<ReportFilters>) => { setViewId(''); setFilters(f => ({ ...f, ...patch })) }

  const applyView = (id: string) => {
    setViewId(id)
    const v = views?.find(x => x.id === id)
    if (v) setFilters({ ...parseFilters(def, v.filters) })
  }

  const save = async () => {
    const r = await saveReportView(def.id, name, wire)
    if (!r.ok) { toast(r.error, 'error'); return }
    setViews(vs => [...(vs ?? []), r.value].sort((a, b) => a.name.localeCompare(b.name)))
    setViewId(r.value.id)
    setNaming(false)
    setName('')
    toast(`Saved "${r.value.name}".`)
  }

  const removeView = async () => {
    const r = await deleteReportView(viewId)
    if (!r.ok) { toast(r.error, 'error'); return }
    setViews(vs => (vs ?? []).filter(v => v.id !== viewId))
    setViewId('')
    toast('Saved view deleted.')
  }

  const download = () => saveBlob(new Blob([reportCsv(shown, sorted)], { type: 'text/csv' }), csvName(def, filters))

  const optionsFor = (s: typeof SELECTS[number]): Option[] =>
    s.key === 'status' ? def.statuses ?? [] : s.from ? options[s.from] ?? [] : []

  const headerFor = (c: ReportColumn): Header => ({
    label: c.label,
    sort: {
      active: sort?.key === c.key,
      dir: sort?.key === c.key ? sort.dir : 'asc',
      onSort: () => setSort(s => (s?.key === c.key ? { key: c.key, dir: s.dir === 'asc' ? 'desc' : 'asc' } : { key: c.key, dir: TD_KIND[c.kind] === 'num' ? 'desc' : 'asc' })),
    },
  })

  /* The headline figures: from the database over every row when it answered;
     otherwise added up from the rows in hand, and said to be so when those are
     not all of them. */
  const capped = state.kind === 'ok' && state.capped
  const figures: KpiFigure[] = totals ? kpisFromTotals(def, totals) : kpisFromRows(def, rows)
  const excluded = totals ? contextCount(def, { totals }) : contextCount(def, { rows })
  const kpiContext = [
    def.kpiContext && excluded > 0 ? def.kpiContext.text(excluded) : null,
    !totals && capped ? `Totals of the ${fmtInt(ROW_CAP)} rows shown only.` : null,
  ].filter(Boolean).join(' ') || undefined

  const chartCol = def.chart ? def.columns.find(c => c.key === def.chart!.value) : undefined
  const chartFmt = (n: number) => (chartCol?.kind === 'money' && plotCur ? fmtIn(n, plotCur) : fmtInt(n))

  return (
    <div className="op-report">
      <PageHeader title={def.title} description={def.answers}
        actions={
          <>
            {onBack && <Btn variant="tertiary" onClick={onBack}><ArrowLeft size={14} aria-hidden="true" /> All reports</Btn>}
            {views !== null && (
              <>
                <Select aria-label="Saved views" value={viewId} onChange={e => applyView(e.target.value)}>
                  <option value="">{views.length ? 'Saved views' : 'No saved views'}</option>
                  {views.map(v => <option key={v.id} value={v.id}>{v.name}</option>)}
                </Select>
                {viewId && <Btn variant="tertiary" onClick={removeView}>Delete view</Btn>}
                <Btn variant="secondary" onClick={() => setNaming(true)}>Save view</Btn>
              </>
            )}
            <Btn variant="primary" onClick={download} disabled={state.kind !== 'ok' || rows.length === 0}>
              <Download size={14} aria-hidden="true" /> Download CSV
            </Btn>
          </>
        } />

      <FilterBar ariaLabel={`${def.title} filters`}
        summary={problem
          ? <span role="alert">{problem}</span>
          : state.kind === 'ok'
            ? (state.capped
                ? `Capped at ${fmtInt(ROW_CAP)} rows: the table and the CSV hold those rows only${totals ? '; the totals cover every row' : ''}. Narrow the filters to see the rest.`
                : `${fmtInt(rows.length)} ${rows.length === 1 ? 'row matches' : 'rows match'} the filters`)
            : null}>
        {def.filters.includes('dateRange') && (
          <DateRangeFilter from={filters.from ?? ''} to={filters.to ?? ''} today={now}
            quick={[30, 90, 365]} quickLabel={n => (n === 365 ? '12 months' : `${n} days`)}
            onChange={r => set(r)} />
        )}
        {def.filters.includes('asOf') && (
          <TextInput type="date" aria-label="As of" value={filters.to ?? ''}
            onChange={e => set({ to: e.target.value })} />
        )}
        {SELECTS.filter(s => def.filters.includes(s.key) && (s.key !== 'unit' || (options.units ?? []).length > 0)).map(s => {
          const label = s.key === 'status' && def.statusLabel ? def.statusLabel : s.label
          return (
            <Select key={s.key} aria-label={label} value={filters[s.key] ?? ''} onChange={e => set({ [s.key]: e.target.value } as Partial<ReportFilters>)}>
              <option value="">{s.key === 'status' && def.statusLabel ? `Any ${def.statusLabel.toLowerCase()}` : s.all}</option>
              {optionsFor(s).map(o => <option key={o.value} value={o.value}>{o.label}</option>)}
            </Select>
          )
        })}
      </FilterBar>

      {def.note && state.kind !== 'missing' && <p className="op-report__note">{def.note}</p>}

      {state.kind === 'missing' && (
        <EmptyState title="Not available yet"
          message="This report is not set up on this marketplace yet. It appears here once the reports update has been applied." />
      )}
      {state.kind === 'error' && (
        <div role="alert" className="op-report__error">The report could not be run: {state.error}</div>
      )}
      {state.kind === 'loading' && !problem && <p role="status" className="op-report__note">Running the report…</p>}

      {state.kind === 'ok' && rows.length === 0 && (
        <EmptyState title="Nothing to report" message="Nothing matches these filters. Widen the dates or clear a filter." />
      )}

      {state.kind === 'ok' && rows.length > 0 && (
        <>
          <KpiRow label={`${def.title} totals`}>
            {figures.map(f => {
              if (f.money) {
                const k = groupsToKpi(f.groups, fmtIn)
                return <KpiCard key={f.kpi.id} label={f.kpi.label} variant="money" value={k.value} unit={k.unit} breakdown={k.breakdown} context={kpiContext} />
              }
              return <KpiCard key={f.kpi.id} label={f.kpi.label} variant="ops" value={fmtInt(f.count)} context={kpiContext} />
            })}
          </KpiRow>

          {def.chart && series.length > 0 && (
            <SectionCard title={def.chart.title} level={2}
              subtitle={plotCur ? `In ${plotCur}. Amounts in other currencies are charted separately.` : undefined}
              action={currencies.length > 1 ? (
                <Select aria-label="Chart currency" value={plotCur ?? ''} onChange={e => setChartCur(e.target.value)}>
                  {currencies.map(c => <option key={c} value={c}>{c}</option>)}
                </Select>
              ) : undefined}>
              {def.chart.type === 'column' && (
                <ColumnChart data={series} label={def.chart.title} format={chartFmt} />
              )}
              {def.chart.type === 'bar' && (
                <BarChart data={series} label={def.chart.title} format={chartFmt} max={12} sort={def.chart.sort ?? true} />
              )}
              {def.chart.type === 'line' && (
                <LineChart labels={lines.labels} series={lines.series} label={def.chart.title} format={chartFmt} />
              )}
              {def.chart.type === 'donut' && (
                <DonutChart data={series} label={def.chart.title} format={chartFmt}
                  centre={chartFmt(series.reduce((s, d) => s + d.value, 0))} centreSub="Total" />
              )}
            </SectionCard>
          )}

          <SectionCard title="Rows" level={2}>
            <Table headers={shown.columns.map(headerFor)}>
              {page.rows.map((r, i) => (
                <tr key={`${page.from}-${i}`}>
                  {shown.columns.map(c => (
                    <Td key={c.key} kind={TD_KIND[c.kind]}>
                      {c.kind === 'status' && r[c.key]
                        ? <StatusPill status={String(r[c.key])} label={String(r[c.key]).replace(/[_-]/g, ' ')} />
                        : cellText(c, r, fmtIn)}
                    </Td>
                  ))}
                </tr>
              ))}
            </Table>
            <Pager page={page} noun="rows" />
          </SectionCard>
        </>
      )}

      <Modal open={naming} onClose={() => setNaming(false)} title="Save this view"
        footer={
          <>
            <Btn variant="secondary" onClick={() => setNaming(false)}>Cancel</Btn>
            <Btn variant="primary" onClick={save}>Save view</Btn>
          </>
        }>
        <FormField label="Name" hint="Keeps the current filters. Only you see your saved views.">
          <TextInput value={name} maxLength={80} onChange={e => setName(e.target.value)} />
        </FormField>
      </Modal>
    </div>
  )
}
