/**
 * The only module that reads and writes reorder lists (migration
 * 20261216300000). Tables are read under RLS; every write is a function call.
 * Before the migration is applied each call fails with "does not exist" and
 * `missing` says so, so the screens say it is not set up yet instead of failing.
 */
import { supabase } from './supabase'
import { isMissing } from './basketRepo'
import type { AddResult, ReorderLine, ReorderList } from './reorderLists'

export type Done<T> = { ok: true; value: T } | { ok: false; missing: boolean; error: string; conflict?: boolean }

const fail = <T>(e: unknown): Done<T> => {
  if (e && typeof e === 'object' && 'message' in (e as object)) {
    const x = e as { message?: string; code?: string }
    return { ok: false, missing: isMissing(x), error: x.message ?? 'The request failed.', ...(x.code === '40001' ? { conflict: true } : {}) }
  }
  return { ok: false, missing: false, error: e instanceof Error ? e.message : 'The request failed.' }
}

export const NOT_SET_UP = 'Reorder lists are not set up yet. They will be here once the latest database update is applied.'

const LIST_COLUMNS = 'id, account_id, name, created_by_name, updated_by_name, updated_at, last_used_at, lines:reorder_list_lines(product_id, quantity, cost_centre, note, sort_order)'

/** The account's lists, by name, each with its lines in order. */
export async function loadReorderLists(): Promise<Done<ReorderList[]>> {
  try {
    const { data, error } = await supabase.from('reorder_lists').select(LIST_COLUMNS).order('name')
    if (error) return fail(error)
    type Row = Omit<ReorderList, 'lines'> & { lines: (ReorderLine & { sort_order: number })[] | null }
    const lists = ((data ?? []) as unknown as Row[]).map(r => ({
      ...r,
      lines: (r.lines ?? []).slice().sort((a, b) => a.sort_order - b.sort_order)
        .map(l => ({ product_id: l.product_id, quantity: l.quantity, cost_centre: l.cost_centre, note: l.note })),
    }))
    return { ok: true, value: lists }
  } catch (e) {
    return fail(e)
  }
}

export interface ProductName { id: string; name: string; live: boolean }

/** Names (and whether still on sale) for the products on lists. */
export async function loadProductNames(ids: readonly string[]): Promise<Done<ProductName[]>> {
  if (ids.length === 0) return { ok: true, value: [] }
  try {
    const { data, error } = await supabase.from('products').select('id, name, status').in('id', [...new Set(ids)])
    if (error) return fail(error)
    return { ok: true, value: ((data ?? []) as { id: string; name: string; status: string }[])
      .map(p => ({ id: p.id, name: p.name, live: p.status === 'live' })) }
  } catch (e) {
    return fail(e)
  }
}

/** Create a list (listId null) or replace a list's name and lines. */
export async function saveReorderList(
  listId: string | null, name: string, lines: readonly ReorderLine[] | null, expectedUpdatedAt: string | null = null,
): Promise<Done<{ id: string; updated_at: string | null }>> {
  try {
    const { data, error } = await supabase.rpc('save_reorder_list', {
      p_list_id: listId, p_name: name.trim(), p_expected_updated_at: expectedUpdatedAt,
      /* Null keeps the stored lines: a rename never sends a copy that may be stale. */
      p_lines: lines === null ? null : lines.map(l => ({ product_id: l.product_id, quantity: l.quantity, cost_centre: l.cost_centre || null, note: l.note?.trim() || null })),
    })
    if (error) return fail(error)
    const d = (data ?? null) as { id?: string; updated_at?: string } | null
    return { ok: true, value: { id: String(d?.id ?? ''), updated_at: d?.updated_at ?? null } }
  } catch (e) {
    return fail(e)
  }
}

export async function deleteReorderList(listId: string): Promise<Done<number>> {
  try {
    const { data, error } = await supabase.rpc('delete_reorder_list', { p_list_id: listId })
    if (error) return fail(error)
    return { ok: true, value: Number((data as { deleted?: number } | null)?.deleted ?? 0) }
  } catch (e) {
    return fail(e)
  }
}

/** Every line that can still be bought goes into the requisition basket; the rest are named. */
export async function addListToRequisition(listId: string): Promise<Done<AddResult>> {
  try {
    const { data, error } = await supabase.rpc('add_list_to_requisition', { p_list_id: listId })
    if (error) return fail(error)
    const d = (data ?? {}) as Partial<AddResult>
    return { ok: true, value: {
      added: d.added ?? [], skipped: d.skipped ?? [], capped: d.capped ?? [], flagged: d.flagged ?? [],
      currency: d.currency ?? '', cost_centres: d.cost_centres ?? [], cost_centre: d.cost_centre ?? null,
      cost_centre_dropped: d.cost_centre_dropped ?? [],
    } }
  } catch (e) {
    return fail(e)
  }
}

const PAGE = 1000

/** Every row of a query, a thousand at a time (PostgREST's own limit). */
async function allRows<T>(page: (from: number, to: number) => PromiseLike<{ data: T[] | null; error: { message?: string; code?: string } | null }>): Promise<Done<T[]>> {
  const out: T[] = []
  for (let from = 0; ; from += PAGE) {
    const { data, error } = await page(from, from + PAGE - 1)
    if (error) return fail(error)
    out.push(...(data ?? []))
    if ((data ?? []).length < PAGE) return { ok: true, value: out }
  }
}

/** What can be put on a list: live listings sold to business accounts in the account's market, by name. */
export async function loadBuyableProducts(market: string | null): Promise<Done<{ id: string; name: string }[]>> {
  try {
    const products = await allRows<{ id: string; name: string }>((a, b) => supabase.from('products').select('id, name')
      .contains('audiences', ['enterprise']).eq('status', 'live').order('name').order('id').range(a, b))
    if (!products.ok || !market) return products
    const sold = await allRows<{ product_id: string; market_code: string }>((a, b) => supabase.from('product_markets')
      .select('product_id, market_code').order('product_id').order('market_code').range(a, b))
    if (!sold.ok) return sold
    /* A listing with no market rows is sold everywhere. */
    const markets = new Map<string, Set<string>>()
    for (const m of sold.value) markets.set(m.product_id, (markets.get(m.product_id) ?? new Set()).add(m.market_code))
    return { ok: true, value: products.value.filter(p => !markets.has(p.id) || markets.get(p.id)!.has(market)) }
  } catch (e) {
    return fail(e)
  }
}
