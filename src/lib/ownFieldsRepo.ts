/* The owner-field functions of spec 38 part 4 (20261231100000), from the
   browser.

   Since that migration a shopper, a seller and an operator update only the
   columns the database grants them. Status, price, market, closure dates and
   a seller's status move through these functions, which check who is asking
   and work the values out on the server. Nothing here decides anything. */
import { supabase } from './supabase'
import { reasonOf } from './payments/paymentsRepo'

export type Res<T> = { ok: true; value: T } | { ok: false; reason: string }

export const BEFORE_PART_4 = 'This needs migration 20261231100000. Ask an operator to apply it.'

const missing = (m: string) => /could not find the function|does not exist|schema cache/i.test(m)

async function call<T>(fn: string, args: Record<string, unknown>): Promise<Res<T>> {
  try {
    const { data, error } = await supabase.rpc(fn, args)
    if (error) {
      const why = reasonOf(error)
      return { ok: false, reason: missing(why) ? BEFORE_PART_4 : why }
    }
    return { ok: true, value: data as T }
  } catch (e) {
    return { ok: false, reason: e instanceof Error ? e.message : 'Something went wrong.' }
  }
}

/* ------------------------------------------------------- subscriptions ---- */

/** What a status function leaves on the row; the screen mirrors exactly this. */
export interface SubscriptionChange {
  id: string
  status: 'active' | 'paused' | 'cancelled'
  auto_renew: boolean
  next_renewal?: string | null
  ends_at?: string | null
  resumes_at?: string | null
}

export const cancelMySubscription = (id: string) =>
  call<SubscriptionChange>('cancel_my_subscription', { p_id: id })

export const pauseMySubscription = (id: string, resumesOn: string) =>
  call<SubscriptionChange>('pause_my_subscription', { p_id: id, p_resumes: resumesOn })

export const resumeMySubscription = (id: string) =>
  call<SubscriptionChange>('resume_my_subscription', { p_id: id })

/** Checkout's clean-up: the subscriptions written with orders that were never
    paid. Answers how many went. */
export const discardUnpaidSubscriptions = (refs: string[]) =>
  call<number>('discard_unpaid_subscriptions', { p_refs: refs })

/* ------------------------------------------------------------- profile ---- */

export interface MarketChange {
  market: string
  currency: string
  changed: boolean
  was?: string | null
  tax_rate: number | null
  tax_label: string | null
}

export const changeMyMarket = (market: string) =>
  call<MarketChange>('change_my_market', { p_market: market })

export interface ClosureRequest {
  requested: string
  effective: string
  already: boolean
}

export const requestAccountClosure = (reason: string) =>
  call<ClosureRequest>('request_account_closure', { p_reason: reason })

export const cancelAccountClosure = () =>
  call<{ cancelled: boolean }>('cancel_account_closure', {})

/* ------------------------------------------------------------ partners ---- */

export interface PartnerStatusChange {
  partner: string
  from: string
  to: string
  changed: boolean
}

export const setPartnerStatus = (partnerId: string, status: string, reason: string) =>
  call<PartnerStatusChange>('set_partner_status', { p_partner: partnerId, p_status: status, p_reason: reason })
