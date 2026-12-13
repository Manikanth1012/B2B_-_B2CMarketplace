/* Commission plans and the plan agreed per category (spec 23): the one read
 * path and the one write path. Every write is a function in 20261213100000;
 * before that migration is applied the reads say so (`missing`) and the
 * screens carry on as they were.
 */
import { supabase } from './supabase'
import { isMissing } from './basketRepo'
import type { Category } from '../types'
import { recordedRates } from './commissionPlans'
import type { CategoryPlanRow, ManagedPlan, PlanDraft } from './commissionPlans'

export type Got<T> = { ok: true; value: T } | { ok: false; missing: boolean; error: string }

type PgError = { message?: string; code?: string } | null | undefined

function fail<T>(error: PgError | unknown): Got<T> {
  if (error && typeof error === 'object' && 'message' in (error as object)) {
    const e = error as { message?: string; code?: string }
    return { ok: false, missing: isMissing(e), error: e.message ?? 'The request failed.' }
  }
  return { ok: false, missing: false, error: error instanceof Error ? error.message : 'The request failed.' }
}

/* ------------------------------------------------------------ reads ---- */

export interface PlansBook {
  plans: ManagedPlan[]
  categories: Category[]
  rows: Pick<CategoryPlanRow, 'partner_id' | 'plan_id' | 'state'>[]
  partners: { id: string; plan_id: string | null }[]
}

/** Every plan, with what the operator needs to count who is on each. */
export async function loadPlansBook(): Promise<Got<PlansBook>> {
  try {
    const [planRes, catRes, rowRes, ptRes] = await Promise.all([
      supabase.from('commission_plans').select('*').order('sort_order'),
      supabase.from('categories').select('*').order('sort_order'),
      supabase.from('partner_category_plans').select('partner_id,plan_id,state'),
      supabase.from('partners').select('id,plan_id'),
    ])
    if (rowRes.error) return fail(rowRes.error)
    const err = planRes.error ?? catRes.error ?? ptRes.error
    if (err) return fail(err)
    return {
      ok: true,
      value: {
        plans: (planRes.data ?? []) as ManagedPlan[],
        categories: (catRes.data ?? []) as Category[],
        rows: (rowRes.data ?? []) as PlansBook['rows'],
        partners: (ptRes.data ?? []) as PlansBook['partners'],
      },
    }
  } catch (e) {
    return fail(e)
  }
}

export interface CategoryPlansBook {
  partnerId: string
  ownPlanId: string | null
  rows: CategoryPlanRow[]
  requested: string[]
  plans: ManagedPlan[]
  categories: Category[]
  /** Trailing twelve-month gross from the seller's settlement lines, or null if it did not load. */
  volume: number | null
  /** The rate each category's latest line was recorded at. */
  recorded: Record<string, number>
  /** Requested categories named in the application that match no category. */
  unmatched: string[]
  waiver: Waiver | null
}

export interface Waiver {
  reason: string
  waived_by: string
  waived_at: string
  confirmed_by: string | null
  confirmed_at: string | null
}

/** One seller's agreements, every state, newest first. */
export async function loadCategoryPlans(partnerId: string): Promise<Got<CategoryPlansBook>> {
  try {
    const yearAgo = new Date(Date.now() - 365 * 86_400_000).toISOString().slice(0, 10)
    const [rowRes, reqRes, planRes, catRes, ptRes, volRes, wvRes, unRes] = await Promise.all([
      supabase.from('partner_category_plans').select('*').eq('partner_id', partnerId).order('proposed_at', { ascending: false }),
      supabase.rpc('commission_categories_requested', { p_partner: partnerId }),
      supabase.from('commission_plans').select('*').order('sort_order'),
      supabase.from('categories').select('*').order('sort_order'),
      supabase.from('partners').select('id,plan_id').eq('id', partnerId).maybeSingle(),
      supabase.from('settlement_lines').select('gross,category_id,commission_rate,occurred_on').eq('partner_id', partnerId).gte('occurred_on', yearAgo),
      supabase.from('commission_agreement_waivers').select('reason,waived_by,waived_at,confirmed_by,confirmed_at').eq('partner_id', partnerId).maybeSingle(),
      supabase.rpc('commission_unmatched_requests', { p_partner: partnerId }),
    ])
    if (rowRes.error) return fail(rowRes.error)
    if (reqRes.error) return fail(reqRes.error)
    const err = planRes.error ?? catRes.error ?? ptRes.error
    if (err) return fail(err)
    const requested = ((reqRes.data ?? []) as ({ category_id: string } | string)[])
      .map(r => (typeof r === 'string' ? r : r.category_id))
    return {
      ok: true,
      value: {
        partnerId,
        ownPlanId: (ptRes.data as { plan_id: string | null } | null)?.plan_id ?? null,
        rows: (rowRes.data ?? []) as CategoryPlanRow[],
        requested: [...new Set(requested)],
        plans: (planRes.data ?? []) as ManagedPlan[],
        categories: (catRes.data ?? []) as Category[],
        volume: volRes.error ? null
          : ((volRes.data ?? []) as { gross: number }[]).reduce((n, l) => n + Number(l.gross), 0),
        recorded: volRes.error ? {}
          : recordedRates((volRes.data ?? []) as { category_id: string | null; commission_rate: number; occurred_on: string }[]),
        unmatched: unRes.error ? []
          : ((unRes.data ?? []) as ({ answer: string } | string)[]).map(r => (typeof r === 'string' ? r : r.answer)),
        waiver: wvRes.error ? null : (wvRes.data as Waiver | null) ?? null,
      },
    }
  } catch (e) {
    return fail(e)
  }
}

/* ----------------------------------------------------------- writes ---- */

async function call<T>(fn: string, args: Record<string, unknown>): Promise<Got<T>> {
  try {
    const { data, error } = await supabase.rpc(fn, args)
    if (error) return fail(error)
    return { ok: true, value: data as T }
  } catch (e) {
    return fail(e)
  }
}

export interface SavedPlan { id: string; versioned: boolean; proposed: number; from?: string; unchanged?: boolean }

export const savePlan = (draft: PlanDraft) => call<SavedPlan>('save_commission_plan', { p: draft })

export const retirePlan = (id: string, note: string) =>
  call<{ id: string; withdrawn: number }>('retire_commission_plan', { p_id: id, p_note: note })

export const proposePlan = (a: { partnerId: string; categoryId: string; planId: string; effective: string | null; note: string }) =>
  call<string>('propose_category_plan', {
    p_partner: a.partnerId, p_category: a.categoryId, p_plan: a.planId,
    p_effective: a.effective || null, p_note: a.note.trim() || null,
  })

export const withdrawProposal = (id: string, note: string) =>
  call<{ id: string }>('withdraw_category_plan', { p_id: id, p_note: note })

export const acceptProposal = (id: string, note: string | null) =>
  call<{ id: string; effective_from: string | null }>('accept_category_plan', { p_id: id, p_note: note && note.trim() ? note.trim() : null })

/** Asks for a waiver; a second operator confirms it before it counts. */
export const waiveAgreements = (partnerId: string, reason: string) =>
  call<{ partner_id: string; confirmed: boolean }>('waive_category_plans', { p_partner: partnerId, p_reason: reason })

export const confirmWaiver = (partnerId: string) =>
  call<{ partner_id: string; confirmed: boolean }>('confirm_commission_waiver', { p_partner: partnerId })

export const revokeWaiver = (partnerId: string, reason: string) =>
  call<{ partner_id: string }>('revoke_commission_waiver', { p_partner: partnerId, p_reason: reason })

/** Whether saving a rate change to this plan makes a new version: the database's own rule. */
export const planInUse = (planId: string) => call<boolean>('commission_plan_in_use', { p_plan: planId })

/** A seller's agreements only, for screens that need to know what is accepted (Approve). Null when not migrated or not loaded. */
export async function loadAgreements(partnerId: string): Promise<CategoryPlanRow[] | null> {
  try {
    const { data, error } = await supabase.from('partner_category_plans').select('*').eq('partner_id', partnerId)
    if (error) return null
    return (data ?? []) as CategoryPlanRow[]
  } catch {
    return null
  }
}
