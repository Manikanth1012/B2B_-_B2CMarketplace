/* The only module that reads or writes the reseller programme (spec 35).
   Every write is one of the calls in 20261225100000_channel_reseller_sales.sql;
   the reseller reads its customers, sales and disputes through definer
   functions that return labels, never ids. Before that migration every read
   answers null ("Couldn't load"), never demo figures. */
import { supabase } from './supabase'
import type { LadderStep } from './resellerCommission'

export type Done = { ok: true; value?: unknown } | { ok: false; reason: string }

export interface RoleStep {
  step_key: string; name: string; owner: 'applicant' | 'marketplace'; status: 'pending' | 'submitted' | 'cleared' | 'waived'
  note: string | null; purpose: string | null
  documents: { doc_key: string; label: string; required: boolean; file_name: string | null; uploaded_at: string | null }[]
}
export interface ResellerMe {
  enrolled: boolean
  eligible?: boolean
  role?: { id: string; state: 'applied' | 'active' | 'suspended' | 'ended'; applied_at: string; approved_at: string | null; suspended_reason: string | null; end_reason: string | null }
  plan_id?: string | null
  plan_name?: string | null
  tiers?: LadderStep[]
  rate?: number | null
  value_12m?: number
  next_from?: number | null
  next_rate?: number | null
  earned_open?: number
  payable_next?: number
  clawed_12m?: number
  wholesale_period?: number
  steps?: RoleStep[]
}
export interface ResellerCustomer { customer_key: string; label: string; kind: 'business' | 'shopper'; basis: string; since: string; ends_on: string; state: string; holder: string | null }
export interface ResellerSale { order_ref: string; sale_on: string; customer: string; product: string; category_id: string | null; sale_value: number; rate: number; commission: number; clawed_back: number; state: string; month_no: number | null; capped: boolean }
export interface ResellerLink { id: string; code: string; label: string; target: 'home' | 'category' | 'product'; target_id: string | null; created_at: string; retired_at: string | null }
export interface LinkStats { link_id: string; referrals: number; conversions: number }
export interface ResellerDispute { id: string; customer: string; order_refs: string[]; reason: string; state: 'open' | 'upheld' | 'rejected'; raised_at: string; decided_at: string | null; decision_note: string | null; as_claimant: boolean }
export interface ProgrammeRow { role_id: string; partner_id: string; partner: string; state: string; plan_id: string | null; customers: number; value_12m: number; payable: number; applied_at: string; approved_at: string | null; steps_open: number }
export interface OperatorCustomer { id: string; reseller_id: string; reseller: string; customer: string; customer_kind: string; account_id: string | null; basis: string; starts_on: string; ends_on: string; state: string; note: string | null }
export interface OperatorDispute { id: string; claimant_id: string; claimant: string; holder_id: string | null; holder: string | null; customer: string; order_refs: string[]; reason: string; evidence_note: string | null; state: string; raised_at: string; decided_at: string | null; decision_note: string | null; history: { referrals: { reseller: string; state: string; first_seen: string; expires: string }[]; assignments: { reseller: string; basis: string; starts_on: string; ends_on: string; ended: string | null }[] } }
export interface OperatorStep { id: string; role_id: string; step_key: string; name: string; owner: string; status: string; dual_control: boolean; waivable: boolean; first_by: string | null; note: string | null; sort_order: number }
export interface ResellerPlanRow { id: string; reseller_id: string; category_id: string | null; plan_id: string; state: string; effective_from: string | null; accepted_on_behalf: boolean }
export interface OrderChannel { order_ref: string; channel: 'direct' | 'reseller'; reseller: string | null }

const num = (v: unknown) => Number(v ?? 0)

async function rpcRows<T>(fn: string, args: Record<string, unknown> = {}): Promise<T[] | null> {
  try {
    const { data, error } = await supabase.rpc(fn, args)
    if (error || !Array.isArray(data)) return null
    return data as T[]
  } catch {
    return null
  }
}

async function call(fn: string, args: Record<string, unknown>): Promise<Done> {
  try {
    const { data, error } = await supabase.rpc(fn, args)
    if (error) return { ok: false, reason: (error as { message?: string }).message ?? 'The request was refused.' }
    return { ok: true, value: data }
  } catch (e) {
    return { ok: false, reason: e instanceof Error ? e.message : 'The request could not be sent.' }
  }
}

async function tableRows<T>(table: string, cols: string, filter?: (q: any) => any): Promise<T[] | null> { // eslint-disable-line @typescript-eslint/no-explicit-any
  try {
    let q = supabase.from(table).select(cols)
    if (filter) q = filter(q)
    const { data, error } = await q
    if (error || !data) return null
    return data as T[]
  } catch {
    return null
  }
}

/* ------------------------------------------------------- the reseller -- */

export async function loadResellerMe(): Promise<ResellerMe | null> {
  try {
    const { data, error } = await supabase.rpc('reseller_me')
    if (error || !data || typeof data !== 'object') return null
    return data as ResellerMe
  } catch {
    return null
  }
}

export const loadMyCustomers = () => rpcRows<ResellerCustomer>('reseller_my_customers')
export async function loadMySales(): Promise<ResellerSale[] | null> {
  const r = await rpcRows<ResellerSale>('reseller_my_sales')
  return r && r.map(s => ({ ...s, sale_value: num(s.sale_value), rate: num(s.rate), commission: num(s.commission), clawed_back: num(s.clawed_back) }))
}
export const loadMyDisputes = () => rpcRows<ResellerDispute>('reseller_my_disputes')
export const loadMyLinks = () => tableRows<ResellerLink>('reseller_links', 'id, code, label, target, target_id, created_at, retired_at',
  q => q.order('created_at', { ascending: false }))
export async function loadLinkStats(): Promise<LinkStats[] | null> {
  const r = await rpcRows<LinkStats>('reseller_link_stats')
  return r && r.map(s => ({ ...s, referrals: num(s.referrals), conversions: num(s.conversions) }))
}

export const applyToResell = () => call('apply_partner_role', { p_role: 'reseller' })
export const createLink = (label: string, target: string, targetId: string | null) =>
  call('create_reseller_link', { p_label: label, p_target: target, p_target_id: targetId, p_code: null })
export const retireLink = (id: string) => call('retire_reseller_link', { p_id: id })
export const raiseDispute = (customerKey: string, orderRefs: string[], reason: string, evidence: string) =>
  call('raise_attribution_dispute', { p_customer_key: customerKey, p_order_refs: orderRefs, p_reason: reason, p_evidence: evidence || null })
export const acceptResellerPlan = (id: string) => call('accept_reseller_plan', { p_id: id, p_note: null })

/** Uploads a role document under roles/<partner>/ in the evidence bucket, then files it. */
export async function fileRoleDocument(partnerId: string, roleId: string, docKey: string, file: File): Promise<Done> {
  const path = `roles/${partnerId}/${docKey}-${Date.now()}-${file.name.replace(/[^A-Za-z0-9._-]/g, '_')}`
  try {
    const { error } = await supabase.storage.from('evidence').upload(path, file)
    if (error) return { ok: false, reason: error.message }
  } catch (e) {
    return { ok: false, reason: e instanceof Error ? e.message : 'The file could not be sent.' }
  }
  return call('submit_partner_role_document', { p_role: roleId, p_doc_key: docKey, p_file_name: file.name, p_path: path, p_size: file.size })
}

/* ------------------------------------------------------- the operator -- */

export async function loadProgramme(): Promise<ProgrammeRow[] | null> {
  const r = await rpcRows<ProgrammeRow>('reseller_programme')
  return r && r.map(x => ({ ...x, customers: num(x.customers), value_12m: num(x.value_12m), payable: num(x.payable), steps_open: num(x.steps_open) }))
}
export const loadOperatorCustomers = () => rpcRows<OperatorCustomer>('operator_reseller_customers')
export const loadOperatorDisputes = () => rpcRows<OperatorDispute>('operator_reseller_disputes')
export const loadRoleSteps = () => tableRows<OperatorStep>('partner_role_steps',
  'id, role_id, step_key, name, owner, status, dual_control, waivable, first_by, note, sort_order', q => q.order('sort_order'))
export const loadResellerPlans = (partnerId?: string) => tableRows<ResellerPlanRow>('reseller_category_plans',
  'id, reseller_id, category_id, plan_id, state, effective_from, accepted_on_behalf',
  q => (partnerId ? q.eq('reseller_id', partnerId) : q).order('proposed_at', { ascending: false }))

export const assignCustomer = (reseller: string, account: string, note: string) =>
  call('assign_reseller_customer', { p_reseller: reseller, p_account: account, p_note: note })
export const endCustomer = (id: string, note: string) => call('end_reseller_customer', { p_id: id, p_note: note })
export const decideStep = (stepId: string, outcome: 'clear' | 'waive' | 'return', note: string) =>
  call('decide_partner_role_step', { p_step: stepId, p_outcome: outcome, p_note: note || null })
export const activateRole = (roleId: string) => call('activate_partner_role', { p_role: roleId })
export const suspendRole = (roleId: string, reason: string) => call('suspend_partner_role', { p_role: roleId, p_reason: reason })
export const endRole = (roleId: string, reason: string) => call('end_partner_role', { p_role: roleId, p_reason: reason })
export const decideDispute = (id: string, outcome: 'upheld' | 'rejected', note: string) =>
  call('decide_attribution_dispute', { p_id: id, p_outcome: outcome, p_note: note })
export interface PayoutPlan { id: string; name: string; category_id: string | null; retired_at: string | null; supersedes: string | null; recurring_months: number | null }
/** The payout plans the operator can offer: not retired, and the latest version of themselves. */
export async function loadPayoutPlans(): Promise<PayoutPlan[] | null> {
  const r = await tableRows<PayoutPlan>('commission_plans', 'id, name, category_id, retired_at, supersedes, recurring_months',
    q => q.eq('kind', 'payout').order('sort_order'))
  if (!r) return null
  const superseded = new Set(r.map(p => p.supersedes).filter(Boolean))
  return r.filter(p => !p.retired_at && !superseded.has(p.id))
}
export const proposeResellerPlan = (reseller: string, category: string | null, plan: string, note: string) =>
  call('propose_reseller_plan', { p_reseller: reseller, p_category: category, p_plan: plan, p_effective: null, p_note: note || null })

/* -------------------------------------------- the seller, the business -- */

export async function loadOrderChannels(refs: string[]): Promise<Map<string, OrderChannel> | null> {
  if (refs.length === 0) return new Map()
  const r = await rpcRows<OrderChannel>('order_channels', { p_refs: refs })
  return r && new Map(r.map(x => [x.order_ref, x]))
}

export async function loadAccountReseller(): Promise<{ reseller: string; since: string; ends_on: string } | null | 'none'> {
  const r = await rpcRows<{ reseller: string; since: string; ends_on: string }>('account_reseller')
  if (r === null) return null
  return r[0] ?? 'none'
}

/** On sign-in: the referral the storefront kept. Never fails the sign-in. */
export async function recordReferral(code: string): Promise<void> {
  try { await supabase.rpc('record_referral', { p_code: code }) } catch { /* the referral only is lost */ }
}
