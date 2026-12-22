/* The shape of a report (spec 28). A report is a definition: what it answers,
   who may run it, its filters, where its rows come from, its columns and an
   optional chart. The shared report page renders any definition; nothing here
   knows React or Supabase. */
import type { Persona } from '../../types/view'

/** The filters a report may offer. `dateRange` is from and to; `asOf` is one day (the `to`). */
export type FilterKey = 'dateRange' | 'asOf' | 'market' | 'currency' | 'seller' | 'account' | 'category' | 'status' | 'unit'

/** Filter values as the page holds them: ISO dates, ids and codes, '' for "all". */
export interface ReportFilters {
  from?: string
  to?: string
  market?: string
  currency?: string
  seller?: string
  account?: string
  category?: string
  status?: string
  /** A business unit (spec 31): it and the units below it. */
  unit?: string
}

/** Filters as sent to a `report_<id>(filters jsonb)` function and kept in a saved view. */
export type SerialisedFilters = Partial<Record<'from' | 'to' | 'market' | 'currency' | 'seller' | 'account' | 'category' | 'status' | 'unit', string>>

/**
 *   text     a name or a label
 *   id       a short reference or a code
 *   status   a state, shown as a badge
 *   date     an ISO date
 *   month    the first day of a month, shown as "Jul 2026"
 *   int      a count
 *   money    an amount, in the currency named by `currencyKey` (default `currency`)
 *   percent  a rate
 *   number   a measure that is not money or a count (a median of days), one decimal
 */
export type ColumnKind = 'text' | 'id' | 'status' | 'date' | 'month' | 'int' | 'money' | 'percent' | 'number'

export interface ReportColumn {
  key: string
  label: string
  kind: ColumnKind
  /** For money: the row field holding its currency. */
  currencyKey?: string
  /** Shown only when the rows carry it (a column a database before its migration does not return). */
  optional?: boolean
}

/** Rows chosen by one field's value. */
export interface RowSelect { key: string; values: string[] }

/**
 * A headline figure over the table: the sum of a column over every row the
 * report returns (computed in the database by `report_totals`, so the page cap
 * does not touch it), per currency for money. `exclude` and `only` choose rows.
 */
export interface ReportKpi {
  id: string
  label: string
  key: string
  exclude?: RowSelect
  only?: RowSelect
}

/** One line of `report_totals`: a KPI's total in one currency (null for a count). */
export interface TotalRow { id: string; currency: string | null; total: number | string | null }

export interface ReportChart {
  /** `line` draws `series`: one line per named set of rows. */
  type: 'column' | 'bar' | 'donut' | 'line'
  /** For `line`: the series, each the rows its `only` picks, plotting its own
      `value` field when it names one (else the chart's). */
  series?: { key: string; label: string; only?: RowSelect; value?: string }[]
  /** For `bar`: false keeps the rows' order rather than largest first. */
  sort?: boolean
  /** The field each mark is labelled by. Rows sharing a label are added (within one currency). */
  label: string
  /** A second field shown after the label, so two things with one name stay apart. */
  labelWith?: string
  /** The field plotted: a money or int column. */
  value: string
  title: string
  /** Rows arrive newest first: plot them oldest first. */
  reverse?: boolean
}

export type ReportRow = Record<string, string | number | null>

export type ReportLoad =
  | { ok: true; rows: ReportRow[]; capped: boolean }
  | { ok: false; missing: boolean; error: string }

export interface ReportDef {
  /** Also the SQL function's suffix: `report_<id>`. */
  id: string
  title: string
  /** One line: the question it answers. */
  answers: string
  section: 'finance' | 'operations' | 'sales' | 'spend'
  personas: Persona[]
  filters: FilterKey[]
  /** The choices for the status filter, when it has one. */
  statuses?: { value: string; label: string }[]
  /** What the status filter is called, when it is not "Status". */
  statusLabel?: string
  columns: ReportColumn[]
  kpis: ReportKpi[]
  /** A count shown on every headline card when it is not zero, e.g. the rows the totals leave out. */
  kpiContext?: { key: string; only: RowSelect; text: (n: number) => string }
  /** A line under the filters that the reader needs to read the figures right. */
  note?: string
  chart?: ReportChart
  defaultSort?: { key: string; dir: 'asc' | 'desc' }
  /** The aggregation function it reads (default `report_<id>`). */
  rpc?: string
  /** A loader of its own, for a report read from a repo rather than a function. */
  load?: (filters: SerialisedFilters) => Promise<ReportLoad>
}

export interface Option { value: string; label: string }

/** The choices the filters offer, loaded once per page. */
export interface ReportOptions {
  markets: Option[]
  currencies: Option[]
  sellers: Option[]
  accounts: Option[]
  categories: Option[]
  /** The business account's units (spec 31); absent or empty before the units migration. */
  units?: Option[]
}
