/* The one module that talks to Supabase about wallets. The rules live in
   wallet.ts; this is the read path they sit on and the write path that applies
   them.

   Every write here moves two rows — the wallet and a ledger entry — because a
   balance that changed with nothing recording why is the thing this table
   exists to prevent. */

import { supabase } from './supabase'
import { settleOnClosure, canCloseWallet, limitFor } from './wallet'
import type { Wallet, WalletPolicy, WalletLimit, LedgerEntry } from './wallet'
import { format as formatMoney, money as asMoney } from './money'
import type { Currency } from './money'

/* Every refusal and every confirmation below quotes a figure, and each one used
   to quote it with a `$`. The wallet knows what it is in; this turns that into
   a formatter, using the same `format` the screens use rather than a second
   copy of the rules for where a mark goes. */
const writer = (currency: string, currencies: readonly Currency[]) =>
  (n: number) => formatMoney(asMoney(n, currency), currencies)

export interface WalletSource {
  id: string
  label: string
  pot: 'cash' | 'promo'
  direction: 'in' | 'out'
  note: string
  sort_order: number
}

export interface WalletClosure {
  id: string
  wallet_id: string
  requested_at: string
  instrument: string
  cash_returned: number
  promo_written_off: number
  state: 'requested' | 'returned' | 'failed'
  completed_at: string | null
  note: string | null
}

const DEFAULT_POLICY: WalletPolicy = {
  max_balance: 2000, min_topup: 5, dormancy_months: 24,
  cash_refundable: '', non_refundable: '', dormancy_note: '',
}

/* ------------------------------------------------------------- the book -- */

export interface WalletBookSnapshot {
  wallets: Wallet[]
  ledger: LedgerEntry[]
  sources: WalletSource[]
  policy: WalletPolicy
  /* One ceiling and floor per currency. The single dollar pair on
     `wallet_policy` is still there for the prose it carries — what is
     refundable and what is not — but the numbers come from here. */
  limits: WalletLimit[]
  currencies: Currency[]
  closures: WalletClosure[]
  loadError?: string
}

/** Everything the operator sees: the whole book, because it is their liability. */
export async function loadWalletBook(): Promise<WalletBookSnapshot> {
  const [wRes, lRes, sRes, pRes, cRes, xRes, curRes] = await Promise.all([
    supabase.from('wallets').select('*').order('sort_order'),
    supabase.from('wallet_ledger').select('*').order('when_date', { ascending: false }),
    supabase.from('wallet_sources').select('*').order('sort_order'),
    supabase.from('wallet_policy').select('*').eq('id', 'marketplace').maybeSingle(),
    supabase.from('wallet_closures').select('*').order('requested_at', { ascending: false }),
    supabase.from('wallet_limits').select('*'),
    supabase.from('currencies').select('*').order('sort_order'),
  ])

  const errors: string[] = []
  const note = (label: string, e: { message: string } | null) => { if (e) errors.push(`${label}: ${e.message}`) }
  note('wallets', wRes.error); note('ledger', lRes.error); note('sources', sRes.error)
  note('policy', pRes.error); note('closures', cRes.error); note('limits', xRes.error)

  return {
    wallets: (wRes.data ?? []) as Wallet[],
    ledger: (lRes.data ?? []) as LedgerEntry[],
    sources: (sRes.data ?? []) as WalletSource[],
    policy: (pRes.data as WalletPolicy | null) ?? DEFAULT_POLICY,
    limits: numericLimits((xRes.data ?? []) as WalletLimit[]),
    currencies: (curRes.data ?? []) as Currency[],
    closures: (cRes.data ?? []) as WalletClosure[],
    ...(errors.length > 0 ? { loadError: `Could not load the wallet book (${errors.join('; ')}).` } : {}),
  }
}

/* PostgREST hands numerics back as strings, and a ceiling that is a string
   compares as text — "500" > "200000" — so a top-up would be refused for
   crossing a limit it is nowhere near. */
const numericLimits = (rows: WalletLimit[]): WalletLimit[] =>
  rows.map(l => ({ ...l, max_balance: Number(l.max_balance), min_topup: Number(l.min_topup) }))

export interface MyWallet {
  wallet: Wallet | null
  ledger: LedgerEntry[]
  sources: WalletSource[]
  policy: WalletPolicy
  limits: WalletLimit[]
  currencies: Currency[]
  loadError?: string
}

/** What the signed-in customer sees: their own wallet and nothing else. RLS
    does the narrowing, so this is the same query the operator runs. */
export async function loadMyWallet(): Promise<MyWallet> {
  const [wRes, sRes, pRes, xRes, curRes] = await Promise.all([
    supabase.from('wallets').select('*').maybeSingle(),
    supabase.from('wallet_sources').select('*').order('sort_order'),
    supabase.from('wallet_policy').select('*').eq('id', 'marketplace').maybeSingle(),
    supabase.from('wallet_limits').select('*'),
    supabase.from('currencies').select('*').order('sort_order'),
  ])
  const wallet = (wRes.data as Wallet | null) ?? null

  const lRes = wallet
    ? await supabase.from('wallet_ledger').select('*')
        .eq('wallet_id', wallet.id).order('when_date', { ascending: false })
    : { data: [], error: null }

  const errors: string[] = []
  if (wRes.error) errors.push(`wallet: ${wRes.error.message}`)
  if (lRes.error) errors.push(`statement: ${lRes.error.message}`)

  return {
    wallet,
    ledger: (lRes.data ?? []) as LedgerEntry[],
    sources: (sRes.data ?? []) as WalletSource[],
    policy: (pRes.data as WalletPolicy | null) ?? DEFAULT_POLICY,
    limits: numericLimits((xRes.data ?? []) as WalletLimit[]),
    currencies: (curRes.data ?? []) as Currency[],
    ...(errors.length > 0 ? { loadError: `Could not load your wallet (${errors.join('; ')}).` } : {}),
  }
}

/* Re-read before deciding. The ceiling is checked against what the wallet holds
   now, not what the screen was showing when the form opened. */
async function fresh(walletId: string): Promise<
  { wallet: Wallet; policy: WalletPolicy; limit: WalletLimit; fmt: (n: number) => string } | null
> {
  const [w, p, x, cur] = await Promise.all([
    supabase.from('wallets').select('*').eq('id', walletId).maybeSingle(),
    supabase.from('wallet_policy').select('*').eq('id', 'marketplace').maybeSingle(),
    supabase.from('wallet_limits').select('*'),
    supabase.from('currencies').select('*').order('sort_order'),
  ])
  if (w.error || !w.data) return null
  const wallet = w.data as Wallet
  const policy = (p.data as WalletPolicy | null) ?? DEFAULT_POLICY
  const currencies = (cur.data ?? []) as Currency[]
  return {
    wallet, policy,
    limit: limitFor(numericLimits((x.data ?? []) as WalletLimit[]), wallet.currency, policy),
    fmt: writer(wallet.currency, currencies),
  }
}

export type Result = { ok: true; note?: string } | { ok: false; reason: string }

/* Spec 38 part 3 (SEC-02): the browser no longer writes a wallet, its ledger
   or its closures. Every movement is a database function that locks the
   wallet, decides from what the wallet holds now, and writes the ledger row
   and the balance together. These are the calls; the rules in wallet.ts are
   still asked first where a screen wants a sentence before the button. */

/** The database's sentence, without the Postgres wrapper. */
export function reasonOf(error: { message?: string; details?: string } | null | undefined): string {
  const m = (error?.message ?? '').replace(/^.*?\bERROR:\s*/i, '').replace(/^P0001:\s*/, '').trim()
  if (/permission denied/i.test(m)) return 'That is not yours to change.'
  return m || 'Something went wrong. Try again.'
}

const missing = (m: string) => /could not find the function|does not exist|schema cache/i.test(m)
const BEFORE = 'This needs migration 20261229300000. Ask an operator to apply it.'

type Rpc = (fn: string, args: Record<string, unknown>) => Promise<{ data: unknown; error: { message?: string; details?: string } | null }>
const rpc: Rpc = async (fn, args) => {
  const { data, error } = await supabase.rpc(fn, args)
  return { data, error }
}

async function call<T>(fn: string, args: Record<string, unknown>): Promise<{ ok: true; value: T } | { ok: false; reason: string }> {
  const { data, error } = await rpc(fn, args)
  if (error) {
    const why = reasonOf(error)
    return { ok: false, reason: missing(why) ? BEFORE : (error.details ? `${why} ${error.details}` : why) }
  }
  return { ok: true, value: (data ?? {}) as T }
}

/**
 * Points converted to spendable credit.
 *
 * Lands in the *promotional* pot: the customer did not pay for these points,
 * so converting them must not create money they can withdraw to a card. The
 * figure is the one `redeem_points()` recorded on the loyalty row, read by
 * the database (`credit_wallet_from_redemption`), once per redemption.
 */
export async function creditWalletFromRewards(
  { ledgerId }: { ledgerId: string },
): Promise<Result & { credit?: number }> {
  const r = await call<{ amount?: number; already?: boolean }>('credit_wallet_from_redemption', { p_ledger: ledgerId })
  if (!r.ok) return r
  return {
    ok: true,
    credit: Number(r.value.amount ?? 0),
    note: r.value.already
      ? 'That credit was already in your wallet.'
      : 'Credit added. It is spendable in the marketplace but cannot be paid out as cash.',
  }
}

/** Money out, against a purchase. Promotional credit is drawn down first; the
    database refuses a wallet that is short ("Not enough in the wallet"), and a
    repeat of the same reference answers the first payment.
    Not callable from the browser yet (spec 38 part 3, fix round 1 M7):
    `spend_from_wallet` is granted to no client role until checkout pays from
    the wallet; a basket is paid through `payWithWallet`. */
export async function spendFromWallet(
  { walletId, amount, what, ref }: { walletId: string; amount: number; what: string; ref: string },
): Promise<Result & { fromPromo?: number; fromCash?: number }> {
  const r = await call<{ from_promo?: number; from_cash?: number; amount?: number; currency?: string; already?: boolean }>(
    'spend_from_wallet', { p_wallet: walletId, p_amount: +amount.toFixed(2), p_ref: ref, p_purpose: what })
  if (!r.ok) return r
  const fromPromo = Number(r.value.from_promo ?? 0)
  const fromCash = Number(r.value.from_cash ?? 0)
  const paid = Number(r.value.amount ?? amount)
  const cur = r.value.currency ?? ''
  return {
    ok: true, fromPromo, fromCash,
    note: r.value.already
      ? `That payment was already made (${cur} ${paid.toFixed(2)}).`
      : fromPromo > 0 && fromCash > 0
        ? `Paid ${cur} ${paid.toFixed(2)}: ${fromPromo.toFixed(2)} of credit first, then ${fromCash.toFixed(2)} of your own money.`
        : `Paid ${cur} ${paid.toFixed(2)} from your wallet.`,
  }
}

/** A basket paid from the wallet: the attempt was started by `start_payment`
    with the `aventa_wallet` method; the database spends and places it at
    once, or does neither. */
export async function payWithWallet(attemptId: string): Promise<Result & { state?: string }> {
  const r = await call<{ state?: string; reason?: string; already?: boolean }>('pay_with_wallet', { p_attempt: attemptId })
  if (!r.ok) return r
  return { ok: true, state: r.value.state, note: r.value.already ? 'That basket was already paid.' : 'Paid from your wallet.' }
}

/**
 * The customer has scheduled their account to close.
 *
 * Nothing moves yet: closure is thirty days out and can be withdrawn. The
 * database records the split from what the wallet holds now and freezes it.
 * The prose comes from `settleOnClosure`, for the screen only.
 */
export async function requestWalletReturn(
  { walletId, instrument, effective }: {
    walletId: string; instrument: string | null; effective: string
  },
): Promise<Result & { cashReturned?: number; promoWrittenOff?: number }> {
  const now = await fresh(walletId)
  if (now) {
    const verdict = canCloseWallet(now.wallet, instrument, now.fmt)
    if (!verdict.ok) return verdict
  }
  const r = await call<{ cash_returned?: number; promo_written_off?: number; note?: string }>(
    'request_wallet_return', { p_wallet: walletId, p_instrument: instrument, p_effective: effective })
  if (!r.ok) return r
  const lines = now ? settleOnClosure(now.wallet, instrument, now.fmt).lines.join(' ') : (r.value.note ?? '')
  return {
    ok: true,
    cashReturned: Number(r.value.cash_returned ?? 0),
    promoWrittenOff: Number(r.value.promo_written_off ?? 0),
    note: lines,
  }
}

/** They changed their mind. The wallet goes back to normal and the pending
    return is dropped — nothing was paid, so there is nothing to reverse. */
export async function cancelWalletReturn(walletId: string): Promise<Result> {
  const r = await call('cancel_wallet_return', { p_wallet: walletId })
  if (!r.ok) return r
  return { ok: true, note: 'Your wallet is active again.' }
}

/**
 * Billing has actually paid the money back (`billing` at full).
 *
 * The database writes both pots as movements before the wallet is zeroed, so
 * the statement still explains how it got to nothing, and audits it.
 */
export async function markReturnPaid(
  { closureId }: { closureId: string; actor?: string },
): Promise<Result> {
  const r = await call<{ cash_returned?: number; currency?: string; instrument?: string }>(
    'mark_wallet_return_paid', { p_closure: closureId })
  if (!r.ok) return r
  return {
    ok: true,
    note: `${r.value.currency ?? ''} ${Number(r.value.cash_returned ?? 0).toFixed(2)} returned to ${r.value.instrument ?? 'the customer'}. The marketplace no longer holds it.`.trim(),
  }
}
