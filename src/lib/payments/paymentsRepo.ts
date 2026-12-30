/* The payment functions of spec 38 part 2 (20261229200000), from the browser.

   Every call here asks the server; none decides anything. The amount of a
   payment, its owner and its outcome are the server's. */
import { supabase } from '../supabase'
import type { PaymentAttempt } from '../gateway'
import type { PaymentProvider } from './cardEntry'

export type PaymentMode = 'sandbox' | 'live'

type Res<T> = { ok: true; value: T } | { ok: false; reason: string }

/** The database's sentence, without the Postgres wrapper. */
export function reasonOf(error: { message?: string } | null | undefined): string {
  const m = (error?.message ?? 'Something went wrong.').replace(/^.*?\bERROR:\s*/i, '').replace(/^P0001:\s*/, '').trim()
  return m || 'Something went wrong.'
}

const missing = (m: string) => /could not find the function|does not exist|schema cache/i.test(m)

const asAttempt = (row: unknown): PaymentAttempt => {
  const a = row as PaymentAttempt
  return { ...a, amount: Number(a.amount) }
}

/** The payment mode. Before 20261229200000 there is no table: null. */
export async function loadPaymentMode(): Promise<PaymentMode | null> {
  try {
    const { data, error } = await supabase.from('payment_settings').select('mode').maybeSingle()
    if (error || !data) return null
    const mode = (data as { mode?: string }).mode
    return mode === 'live' || mode === 'sandbox' ? mode : null
  } catch {
    return null
  }
}

export interface PaymentSettings {
  mode: PaymentMode
  live_since: string | null
  providers: PaymentProvider[]
  sandboxAttempts: number | null
}

/** The operator's Payments settings screen. */
export async function loadPaymentSettings(): Promise<Res<PaymentSettings>> {
  const [s, p, n] = await Promise.all([
    supabase.from('payment_settings').select('mode, live_since').maybeSingle(),
    supabase.from('payment_providers').select('psp, label, hosted_origin, allowed_hosts, signature_scheme, verified_at').order('psp'),
    supabase.from('payment_attempts').select('id', { count: 'exact', head: true }).eq('sandbox', true),
  ])
  if (s.error || !s.data) {
    const why = s.error ? reasonOf(s.error) : 'no row'
    return { ok: false, reason: missing(why) ? 'Apply migration 20261229200000 to see the payment settings.' : `The payment settings could not be read (${why}).` }
  }
  const row = s.data as { mode: PaymentMode; live_since: string | null }
  return {
    ok: true,
    value: {
      mode: row.mode, live_since: row.live_since,
      providers: ((p.data ?? []) as PaymentProvider[]).map(x => ({ ...x, allowed_hosts: x.allowed_hosts ?? [] })),
      sandboxAttempts: n.error ? null : (n.count ?? 0),
    },
  }
}

/** Sandbox to live (the server refuses it, with the reason, while it may not). */
export async function savePaymentMode(mode: PaymentMode): Promise<Res<{ mode: PaymentMode; changed: boolean }>> {
  const { data, error } = await supabase.rpc('save_payment_mode', { p_mode: mode })
  if (error) return { ok: false, reason: reasonOf(error) }
  const out = (data ?? {}) as { mode?: PaymentMode; changed?: boolean }
  return { ok: true, value: { mode: out.mode ?? mode, changed: !!out.changed } }
}

/** Starts a payment for a basket whose orders carry `reference`. `expected` is
    the total the shopper saw; the server refuses a different one. */
export async function startOrderPayment(
  { reference, methodId, expected }: { reference: string; methodId: string; expected: number },
): Promise<Res<PaymentAttempt>> {
  const { data, error } = await supabase.rpc('start_payment', {
    p_purpose: 'order', p_ref: reference, p_method: methodId, p_expected_amount: +expected.toFixed(2),
  })
  if (error) return { ok: false, reason: reasonOf(error) }
  return { ok: true, value: asAttempt(data) }
}

/** Starts a wallet top-up of `amount`. */
export async function startTopUp(
  { walletId, methodId, amount }: { walletId: string; methodId: string; amount: number },
): Promise<Res<PaymentAttempt>> {
  const { data, error } = await supabase.rpc('start_payment', {
    p_purpose: 'topup', p_ref: walletId, p_method: methodId,
    p_expected_amount: +amount.toFixed(2), p_topup_amount: +amount.toFixed(2),
  })
  if (error) return { ok: false, reason: reasonOf(error) }
  return { ok: true, value: asAttempt(data) }
}

/** Starts the payment of a business invoice (spec 38 part 3). The server
    reads the invoice's open amount; `expected` is what the buyer was shown,
    and a different figure is refused. */
export async function startInvoicePayment(
  { invoiceId, methodId, expected }: { invoiceId: string; methodId: string; expected: number },
): Promise<Res<PaymentAttempt>> {
  const { data, error } = await supabase.rpc('start_payment', {
    p_purpose: 'invoice', p_ref: invoiceId, p_method: methodId, p_expected_amount: +expected.toFixed(2),
  })
  if (error) {
    const why = reasonOf(error)
    return { ok: false, reason: missing(why) ? 'Paying an invoice needs migration 20261229300000. Ask an operator to apply it.' : why }
  }
  return { ok: true, value: asAttempt(data) }
}

/** Sandbox only: asks the stand-in provider to answer. The outcome is the
    server's (it can still refuse a success: a bundle not bought whole). */
export async function simulateSandbox(
  { attemptId, outcome, tenure }: { attemptId: string; outcome: 'succeeded' | 'failed'; tenure?: number | null },
): Promise<Res<{ state?: string }>> {
  const { data, error } = await supabase.rpc('payment_sandbox_simulate', {
    p_attempt: attemptId, p_outcome: outcome, p_tenure: tenure ?? null,
  })
  if (error) return { ok: false, reason: reasonOf(error) }
  return { ok: true, value: (data ?? {}) as { state?: string } }
}

/** One attempt as the server has it now. */
export async function loadAttempt(id: string): Promise<PaymentAttempt | null> {
  const { data } = await supabase.from('payment_attempts').select('*').eq('id', id).maybeSingle()
  return data ? asAttempt(data) : null
}

export const OUTCOME_POLL_MS = 1500
export const OUTCOME_WAIT_MS = 120_000

/**
 * Waits for the server's outcome of an attempt: polls it until it is no
 * longer `initiated`. Returns the attempt as the server has it, still
 * `initiated` if nothing was decided in time (the provider may yet answer).
 */
export async function waitForOutcome(
  id: string,
  { pollMs = OUTCOME_POLL_MS, timeoutMs = OUTCOME_WAIT_MS, load = loadAttempt, sleep = (ms: number) => new Promise<void>(r => setTimeout(r, ms)) }: {
    pollMs?: number; timeoutMs?: number
    load?: (id: string) => Promise<PaymentAttempt | null>
    sleep?: (ms: number) => Promise<void>
  } = {},
): Promise<PaymentAttempt | null> {
  let waited = 0
  let last: PaymentAttempt | null = null
  for (;;) {
    last = await load(id)
    if (last && last.state !== 'initiated') return last
    if (waited >= timeoutMs) return last
    await sleep(pollMs)
    waited += pollMs
  }
}

/* ---------------------------------------------------------- saved cards -- */

/** Sandbox only: saves a card by its brand, last four and expiry. There is no
    card number to send. */
export async function tokeniseSandboxCard(
  { brand, last4, expMonth, expYear }: { brand: string; last4: string; expMonth: number; expYear: number },
): Promise<Res<{ id: string }>> {
  const { data, error } = await supabase.rpc('payment_sandbox_tokenise', {
    p_brand: brand, p_last4: last4, p_exp_month: expMonth, p_exp_year: expYear,
  })
  if (error) return { ok: false, reason: reasonOf(error) }
  return { ok: true, value: { id: String((data as { id?: string } | null)?.id ?? '') } }
}

export async function setPrimaryPaymentMethod(id: string): Promise<Res<true>> {
  const { error } = await supabase.rpc('set_primary_payment_method', { p_id: id })
  return error ? { ok: false, reason: reasonOf(error) } : { ok: true, value: true }
}

export async function removePaymentMethod(id: string): Promise<Res<true>> {
  const { error } = await supabase.rpc('remove_payment_method', { p_id: id })
  return error ? { ok: false, reason: reasonOf(error) } : { ok: true, value: true }
}
