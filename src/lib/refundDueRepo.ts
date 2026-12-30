/**
 * Payments the provider took that the marketplace refused to place
 * (`payment_attempts.refund_due`, migration 20261128100000): the orders' total
 * did not match what was charged, so nothing was placed and the money has to
 * go back at the provider. The operator reads them (operator_read_payment_attempts).
 *
 * Before the migration the column does not exist and this reads as none.
 */
import { supabase } from './supabase'

export interface RefundDue {
  id: string
  reference: string
  amount: number
  currency: string
  provider: string | null
  gateway_ref: string | null
  instrument: string | null
  reason: string
  decided_at: string | null
  /* What it paid for: an order, a wallet top-up or (spec 38 part 3) an
     invoice. A late capture of any of them is due back (N1). */
  purpose: 'order' | 'wallet_topup' | 'invoice'
}

/** The operator marks a refund done at the provider. A note is required; the database audits it. */
export async function markProviderRefundDone(
  attemptId: string, note: string,
): Promise<{ ok: true } | { ok: false; reason: string }> {
  try {
    const { error } = await supabase.rpc('mark_provider_refund_done', { p_attempt_id: attemptId, p_note: note })
    if (error) return { ok: false, reason: error.message.replace(/^.*?\bERROR:\s*/i, '').trim() || 'It could not be marked refunded.' }
    return { ok: true }
  } catch (e) {
    return { ok: false, reason: e instanceof Error ? e.message : 'It could not be marked refunded.' }
  }
}

/** What the read found: the rows, or why they could not be read. */
export interface RefundsDueRead {
  rows: RefundDue[]
  /** Set when the read failed: "none" would then be a guess, so a screen says it could not check. */
  error: string | null
}

/* The column is added by 20261128100000. Before it is applied there is nothing
   to refund at the provider, which is an answer, not a failure. */
const notThereYet = (e: { code?: string; message?: string }) =>
  e.code === '42703' || e.code === 'PGRST204' || /refund_due/.test(e.message ?? '') && /does not exist|schema cache/.test(e.message ?? '')

/** Every payment with a refund due at the provider, newest first. Never throws. */
export async function loadRefundsDue(): Promise<RefundsDueRead> {
  try {
    const { data, error } = await supabase.from('payment_attempts')
      .select('id, reference, amount, currency, provider, gateway_ref, instrument, failure_reason, decided_at, purpose')
      .eq('refund_due', true)
      .order('decided_at', { ascending: false })
    if (error) return notThereYet(error) ? { rows: [], error: null } : { rows: [], error: error.message || 'The payments could not be read.' }
    const rows = ((data ?? []) as Record<string, unknown>[]).map(a => ({
      id: String(a.id),
      reference: String(a.reference),
      amount: Number(a.amount ?? 0),
      currency: String(a.currency ?? ''),
      provider: a.provider == null ? null : String(a.provider),
      gateway_ref: a.gateway_ref == null ? null : String(a.gateway_ref),
      instrument: a.instrument == null ? null : String(a.instrument),
      reason: String(a.failure_reason ?? 'The orders did not match what was charged.'),
      decided_at: a.decided_at == null ? null : String(a.decided_at),
      purpose: (a.purpose === 'wallet_topup' || a.purpose === 'invoice' ? a.purpose : 'order') as RefundDue['purpose'],
    }))
    return { rows, error: null }
  } catch (e) {
    return { rows: [], error: e instanceof Error ? e.message : 'The payments could not be read.' }
  }
}
