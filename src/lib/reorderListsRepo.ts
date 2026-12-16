/**
 * The only module that reads and writes reorder lists (migration
 * 20261216300000). Tables are read under RLS; every write is a function call.
 * Before the migration is applied each call fails with "does not exist" and
 * `missing` says so, so the screens say it is not set up yet instead of failing.
 */
import { supabase } from './supabase'
import { isMissing } from './basketRepo'
import type { AddResult, ReorderLine, ReorderList } from './reorderLists'

export type Done<T> = { ok: true; value: T } | { ok: false; missing: boolean; error: string }

const fail = <T>(e: unknown): Done<T> => {
  if (e && typeof e === 'object' && 'message' in (e as object)) {
    const x = e as { message?: string; code?: string }
    return { ok: false, missing: isMissing(x), error: x.message ?? 'The request failed.' }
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
export async function saveReorderList(listId: string | null, name: string, lines: readonly ReorderLine[]): Promise<Done<{ id: string }>> {
  try {
    const { data, error } = await supabase.rpc('save_reorder_list', {
      p_list_id: listId, p_name: name.trim(),
      p_lines: lines.map(l => ({ product_id: l.product_id, quantity: l.quantity, cost_centre: l.cost_centre || null, note: l.note?.trim() || null })),
    })
    if (error) return fail(error)
    return { ok: true, value: { id: String((data as { id?: string } | null)?.id ?? '') } }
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
      added: d.added ?? [], skipped: d.skipped ?? [], flagged: d.flagged ?? [],
      currency: d.currency ?? '', cost_centres: d.cost_centres ?? [],
    } }
  } catch (e) {
    return fail(e)
  }
}

/** What can be put on a list: live listings sold to business accounts, by name. */
export async function loadBuyableProducts(): Promise<Done<{ id: string; name: string }[]>> {
  try {
    const { data, error } = await supabase.from('products').select('id, name')
      .contains('audiences', ['enterprise']).eq('status', 'live').order('name').limit(1000)
    if (error) return fail(error)
    return { ok: true, value: (data ?? []) as { id: string; name: string }[] }
  } catch (e) {
    return fail(e)
  }
}
