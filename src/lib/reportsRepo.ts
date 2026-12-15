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
import { capRows } from './reports/framework'
import type { Option, ReportDef, ReportLoad, ReportOptions, ReportRow, SerialisedFilters } from './reports/types'

type Wire = { code?: string | null; message?: string | null } | null

export async function runReport(def: ReportDef, filters: SerialisedFilters): Promise<ReportLoad> {
  if (def.load) return def.load(filters)
  try {
    const { data, error, status } = await supabase.rpc(def.rpc ?? `report_${def.id}`, { filters })
    if (error) return { ok: false, missing: isMissing(error as Wire, status), error: error.message ?? 'The report could not be run.' }
    return { ok: true, ...capRows((data ?? []) as ReportRow[]) }
  } catch (e) {
    return { ok: false, missing: false, error: e instanceof Error ? e.message : 'The report could not be run.' }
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
  const [markets, currencies, sellers, accounts, categories] = await Promise.all([
    options('markets', 'code, name', r => ({ value: s(r.code), label: `${s(r.name)} (${s(r.code)})` }), 'sort_order'),
    options('currencies', 'code', r => ({ value: s(r.code), label: s(r.code) }), 'code'),
    /* A seller's business name, never a contact. */
    options('partners', 'id, name', r => ({ value: s(r.id), label: s(r.name) }), 'name'),
    /* An account's company name, never a person. */
    options('enterprise_accounts', 'id, company', r => ({ value: s(r.id), label: s(r.company) }), 'company'),
    options('categories', 'id, name', r => ({ value: s(r.id), label: s(r.name) }), 'name'),
  ])
  return { markets, currencies, sellers, accounts, categories }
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
