/**
 * The only module that runs reports and keeps saved views (spec 28).
 *
 * A report reads its `report_<id>(filters jsonb)` function. Before migration
 * 20261215200000 is applied the function is not there (PGRST202 / 42883), and
 * the result says `missing`, so the page shows "Not available yet" rather than
 * an error. Saved views (`report_views`) degrade the same way: none to show,
 * and saving says why it cannot.
 */
import { supabase } from './supabase'
import { isMissing } from './priceBookPayload'
import { PAGE_ROWS, ROW_CAP, capRows, totalsReportOf, totalsSpec } from './reports/framework'
import type { Option, ReportDef, ReportLoad, ReportOptions, ReportRow, SerialisedFilters, TotalRow } from './reports/types'

type Wire = { code?: string | null; message?: string | null } | null

/**
 * A report's rows, read in pages of 1,000 (PostgREST's max_rows would cut a
 * single read there and say nothing), until a page comes back short or one
 * row past the cap has arrived, which is how the page knows it was capped.
 */
export async function runReport(def: ReportDef, filters: SerialisedFilters): Promise<ReportLoad> {
  if (def.load) return def.load(filters)
  const fn = def.rpc ?? `report_${def.id}`
  const rows: ReportRow[] = []
  try {
    for (let from = 0; from <= ROW_CAP; from += PAGE_ROWS) {
      const to = Math.min(from + PAGE_ROWS, ROW_CAP + 1) - 1
      const { data, error, status } = await supabase.rpc(fn, { filters }).range(from, to)
      if (error) return { ok: false, missing: isMissing(error as Wire, status), error: error.message ?? 'The report could not be run.' }
      const page = (data ?? []) as ReportRow[]
      rows.push(...page)
      if (page.length < to - from + 1) break
    }
    return { ok: true, ...capRows(rows) }
  } catch (e) {
    return { ok: false, missing: false, error: e instanceof Error ? e.message : 'The report could not be run.' }
  }
}

/** The headline totals over every row, from `report_totals`. */
export async function loadReportTotals(def: ReportDef, filters: SerialisedFilters):
  Promise<{ ok: true; value: TotalRow[] } | { ok: false; missing: boolean; error: string }> {
  try {
    const { data, error, status } = await supabase.rpc('report_totals', { p_report: totalsReportOf(def), filters, p_spec: totalsSpec(def) })
    if (error) return { ok: false, missing: isMissing(error as Wire, status), error: error.message ?? 'The totals could not be read.' }
    return { ok: true, value: (data ?? []) as TotalRow[] }
  } catch (e) {
    return { ok: false, missing: false, error: e instanceof Error ? e.message : 'The totals could not be read.' }
  }
}

async function options(table: string, select: string, map: (r: Record<string, unknown>) => Option, order: string): Promise<Option[]> {
  try {
    const { data, error } = await supabase.from(table).select(select).order(order)
    if (error || !data) return []
    return (data as unknown as Record<string, unknown>[]).map(map)
  } catch {
    return []
  }
}

/** The filters' choices. Any list that cannot be read is empty, and its filter offers only "All". */
export async function loadReportOptions(): Promise<ReportOptions> {
  const s = (v: unknown) => (typeof v === 'string' ? v : String(v ?? ''))
  const [markets, currencies, sellers, accounts, categories, units] = await Promise.all([
    options('markets', 'code, name', r => ({ value: s(r.code), label: `${s(r.name)} (${s(r.code)})` }), 'sort_order'),
    options('currencies', 'code', r => ({ value: s(r.code), label: s(r.code) }), 'code'),
    /* A seller's business name, never a contact. */
    options('partners', 'id, name', r => ({ value: s(r.id), label: s(r.name) }), 'name'),
    /* An account's company name, never a person. */
    options('enterprise_accounts', 'id, company', r => ({ value: s(r.id), label: s(r.company) }), 'company'),
    options('categories', 'id, name', r => ({ value: s(r.id), label: s(r.name) }), 'name'),
    /* A business account's own units (spec 31); none before that migration. */
    options('enterprise_units', 'id, name', r => ({ value: s(r.id), label: s(r.name) }), 'name'),
  ])
  return { markets, currencies, sellers, accounts, categories, units }
}

export interface SavedView { id: string; report_id: string; name: string; filters: unknown }

export type ViewsResult = { ok: true; value: SavedView[] } | { ok: false; missing: boolean; error: string }

export async function loadReportViews(reportId: string): Promise<ViewsResult> {
  try {
    const { data, error, status } = await supabase.from('report_views')
      .select('id, report_id, name, filters').eq('report_id', reportId).order('name')
    if (error) return { ok: false, missing: isMissing(error as Wire, status), error: error.message ?? 'Saved views could not be read.' }
    return { ok: true, value: (data ?? []) as SavedView[] }
  } catch (e) {
    return { ok: false, missing: false, error: e instanceof Error ? e.message : 'Saved views could not be read.' }
  }
}

export async function saveReportView(reportId: string, name: string, filters: SerialisedFilters): Promise<{ ok: true; value: SavedView } | { ok: false; error: string }> {
  const n = name.trim()
  if (n === '') return { ok: false, error: 'Give the view a name.' }
  try {
    const { data, error, status } = await supabase.from('report_views')
      .insert({ report_id: reportId, name: n, filters }).select('id, report_id, name, filters').single()
    if (error) {
      if (isMissing(error as Wire, status)) return { ok: false, error: 'Saved views are not available yet.' }
      if (error.code === '23505') return { ok: false, error: 'You already have a view with that name.' }
      return { ok: false, error: error.message ?? 'The view could not be saved.' }
    }
    return { ok: true, value: data as SavedView }
  } catch (e) {
    return { ok: false, error: e instanceof Error ? e.message : 'The view could not be saved.' }
  }
}

export async function deleteReportView(id: string): Promise<{ ok: true } | { ok: false; error: string }> {
  try {
    const { error } = await supabase.from('report_views').delete().eq('id', id)
    return error ? { ok: false, error: error.message ?? 'The view could not be deleted.' } : { ok: true }
  } catch (e) {
    return { ok: false, error: e instanceof Error ? e.message : 'The view could not be deleted.' }
  }
}
