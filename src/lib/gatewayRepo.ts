/* Starting a payment at a provider, and turning back from one.

   The rules are in `gateway.ts` so they can be tested without a network. The
   part that moves money is in the database and not here, on purpose: the
   amount is the server's (`start_payment`) and the outcome is the provider's
   (a signed webhook, or the sandbox in sandbox mode). The browser only asks,
   waits, and may cancel. */
import { supabase } from './supabase'
import { startOrderPayment, startTopUp } from './payments/paymentsRepo'
import type { PaymentMethod, MethodMarket, PaymentAttempt } from './gateway'

export interface PaymentCatalogue {
  methods: PaymentMethod[]
  links: MethodMarket[]
  loadError?: string
}

export async function loadPaymentCatalogue(): Promise<PaymentCatalogue> {
  const [mRes, lRes] = await Promise.all([
    supabase.from('payment_methods').select('*').order('sort_order'),
    supabase.from('payment_method_markets').select('*').order('sort_order'),
  ])
  const errors: string[] = []
  if (mRes.error) errors.push(`methods: ${mRes.error.message}`)
  if (lRes.error) errors.push(`markets: ${lRes.error.message}`)
  return {
    methods: (mRes.data ?? []) as PaymentMethod[],
    links: (lRes.data ?? []) as MethodMarket[],
    ...(errors.length > 0 ? { loadError: `Could not load the ways to pay (${errors.join('; ')}).` } : {}),
  }
}

/**
 * Close out anything nobody is going to answer.
 *
 * There is no scheduler, so the wallet screens call this when they load — the
 * same arrangement `publish_due_listings` uses. Forgetting to call it reports a
 * stale attempt as still waiting, which is only ever more cautious than the
 * truth, so the failure mode is one-sided by design.
 */
export async function expireStale(): Promise<number> {
  const { data } = await supabase.rpc('expire_stale_payments')
  return Number(data ?? 0)
}

/** One payment, by the reference the shopper's orders carry. */
export async function loadAttemptByRef(reference: string): Promise<PaymentAttempt | null> {
  const { data } = await supabase.from('payment_attempts')
    .select('*').eq('reference', reference).maybeSingle()
  return data ? { ...(data as PaymentAttempt), amount: Number((data as PaymentAttempt).amount) } : null
}

/** This wallet's payments, most recent first — the failed ones included. */
export async function loadAttempts(walletId: string): Promise<PaymentAttempt[]> {
  await expireStale()
  const { data } = await supabase.from('payment_attempts')
    .select('*').eq('wallet_id', walletId).order('started_at', { ascending: false }).limit(20)
  return ((data ?? []) as PaymentAttempt[]).map(a => ({ ...a, amount: Number(a.amount) }))
}

/** A reference the checkout can put on its orders before the attempt exists. */
export function newReference(now = new Date(), random: (n: number) => Uint8Array = n => crypto.getRandomValues(new Uint8Array(n))): string {
  /* Spec 38 fix round 1 (M1): twelve random base-36 characters (about 62
     bits), not four, so nobody can guess today's references and write orders
     under them first. The date stays readable; start_payment takes up to 64
     characters. */
  const stamp = now.toISOString().slice(2, 10).replace(/-/g, '')
  const ALPHABET = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ'
  const tail = [...random(12)].map(b => ALPHABET[b % 36]).join('')
  return `PAY-${stamp}-${tail}`
}

/**
 * Book the intention before leaving.
 *
 * The row exists before the customer goes anywhere, so that a customer who
 * never comes back has left a record of what they were trying to do.
 *
 * Spec 38: the attempt is started by the server (`start_payment`), which
 * works out the amount itself: a basket's from the orders that carry
 * `reference` (priced by the database), a top-up's from the wallet's limits.
 * `amount` is what the shopper was shown; a different server figure is
 * refused ("The price changed..."), so nothing is charged at a figure nobody
 * saw. The browser no longer writes `payment_attempts`.
 */
export async function startPayment(
  { walletId, reference, amount, method }: {
    /* A payment is for a wallet or for a basket, never both. */
    walletId?: string
    /* The basket's payment reference: the one its orders carry. */
    reference?: string
    amount: number
    method: PaymentMethod
  },
): Promise<{ ok: true; attempt: PaymentAttempt } | { ok: false; reason: string }> {
  if ((walletId == null) === (reference == null)) {
    return { ok: false, reason: 'A payment is for a wallet or for an order, not both and not neither.' }
  }
  const r = walletId
    ? await startTopUp({ walletId, methodId: method.id, amount })
    : await startOrderPayment({ reference: reference!, methodId: method.id, expected: amount })
  if (!r.ok) {
    return {
      ok: false,
      reason: /not yours/i.test(r.reason) || /permission denied/i.test(r.reason)
        ? (walletId ? 'That wallet is not yours to top up.' : 'That basket is not yours to pay for.')
        : r.reason,
    }
  }
  return { ok: true, attempt: r.value }
}

/** The database's answer to a settle: the state the attempt is now in, and
    why, when it failed. */
export type Settled =
  | { ok: true; state?: string; note?: string; failure?: string; already?: boolean }
  | { ok: false; reason: string }

/**
 * The shopper turned back.
 *
 * Spec 38: the browser may only cancel. A payment's result comes from the
 * provider (a signed webhook) or, in sandbox mode, from the sandbox
 * (`simulateSandbox`); `settle_payment_attempt` refuses anything else with
 * 42501. A second call is answered rather than refused.
 */
export async function settle(
  { attemptId, outcome }: { attemptId: string; outcome: 'cancelled' },
): Promise<Settled> {
  const { data, error } = await supabase.rpc('settle_payment_attempt', {
    p_attempt: attemptId,
    p_outcome: outcome,
  })
  if (error) {
    const m = error.message.replace(/^.*?\bERROR:\s*/i, '').replace(/^P0001:\s*/, '').trim()
    return { ok: false, reason: m }
  }

  /* `state` is the database's answer and the one that counts: a success the
     provider reported can come back `failed` (a bundle not bought whole, a
     wallet past its ceiling), with the reason in `reason` or `note`. */
  const out = (data ?? {}) as { state?: string; note?: string; reason?: string; already?: boolean }
  return { ok: true, state: out.state, note: out.note, failure: out.reason, already: out.already }
}
