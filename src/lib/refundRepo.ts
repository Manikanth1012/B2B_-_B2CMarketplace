/* The only module that reads or writes refunds.
   Rules live in refunds.ts so they can be tested without a network. */

import { supabase } from './supabase'
import {
  STATES, REASONS, canDecide, validateDecision, applyDecision, escalationDue, ownership,
} from './refunds'
import type { Refund, RefundPolicy, RefundReason, Decision, RefundThreshold } from './refunds'
import { format as formatMoney, money as asMoney } from './money'
import { isMissingObject } from './piiRepo'

export type Result = { ok: true; note?: string } | { ok: false; reason: string }

/* Raising a refund returns the id it was raised as, because the files that back
   it up cannot be uploaded until it exists. The caller needs the id in the same
   breath — going and looking it up again would race with anyone else raising
   one on the same account. */
export type RaiseResult =
  | { ok: true; note?: string; refund_id: string }
  | { ok: false; reason: string }

/**
 * A figure in the money it is actually in.
 *
 * The currency table is not loaded here — this module runs outside React and
 * has no market context — so `format` falls back to the ISO code and writes
 * "INR 549.00" rather than "₹549.00". That is the deliberate trade: a screen
 * with the context renders the symbol, and a toast or an audit line from here
 * says the code. Both are true. `$549.00` was neither.
 */
const mny = (n: number, currency: string): string =>
  formatMoney(asMoney(Number(n), currency), [])

export interface RefundWindow { category_id: string; days: number; note: string }

export interface RefundBook {
  refunds: Refund[]
  policy: RefundPolicy | null
  windows: RefundWindow[]
  /* Per-currency small-claim thresholds. Held with the book because every
     screen that offers "ask for a refund" has to quote the one that applies to
     the customer looking at it. */
  thresholds: RefundThreshold[]
  loadError?: string
}

/* Spec 38 part 8 (SEC-16): the buyer's name, what they wrote and what they
   offered as evidence are tagged, so every read goes through
   `refunds_protected` (the same rows, masked by role: a seller sees the
   buyer's initials). Before 20261231300000 the view is not there and the
   base table is read, as it always was. Writes stay on the base table. */
type Read = { data: unknown; error: { message: string; code?: string } | null }
async function readRefunds(q: (src: string) => PromiseLike<Read>): Promise<Read> {
  const p = await q('refunds_protected')
  if (p.error && isMissingObject(p.error)) return q('refunds')
  return p
}

/* The policy is the same for everybody, so it is fetched with every view rather
   than passed around — a screen that reasons about an SLA it has not read is a
   screen that will one day quote the wrong one. */
async function loadRules(): Promise<{
  policy: RefundPolicy | null; windows: RefundWindow[]
  thresholds: RefundThreshold[]; errors: string[]
}> {
  const [p, w, t] = await Promise.all([
    supabase.from('refund_policy').select('*').eq('id', 'current').maybeSingle(),
    supabase.from('refund_windows').select('*'),
    supabase.from('refund_thresholds').select('*'),
  ])
  const errors: string[] = []
  if (p.error) errors.push(`refund policy: ${p.error.message}`)
  if (w.error) errors.push(`refund windows: ${w.error.message}`)
  if (t.error) errors.push(`refund thresholds: ${t.error.message}`)
  return {
    policy: (p.data ?? null) as RefundPolicy | null,
    windows: (w.data ?? []) as RefundWindow[],
    /* PostgREST hands numerics back as strings, and a threshold that is a
       string compares as one — '2000' < 549 is false and so is '2000' > 549. */
    thresholds: ((t.data ?? []) as RefundThreshold[])
      .map(r => ({ ...r, auto_approve_below: Number(r.auto_approve_below) })),
    errors,
  }
}

/** Every refund raised against one seller's products, decided or not. Hiding
    the decided ones would hide what the marketplace decided for them. */
export async function loadSellerRefunds(partnerId: string): Promise<RefundBook> {
  const [res, rules] = await Promise.all([
    readRefunds(src => supabase.from(src).select('*').eq('partner_id', partnerId).order('sort_order')),
    loadRules(),
  ])
  const errors = [...rules.errors]
  if (res.error) errors.push(`refunds: ${res.error.message}`)
  return {
    refunds: (res.data ?? []) as Refund[],
    policy: rules.policy,
    windows: rules.windows,
    thresholds: rules.thresholds,
    ...(errors.length > 0 ? { loadError: `Some of this did not load (${errors.join('; ')}).` } : {}),
  }
}

/** The whole book, for the marketplace. */
export async function loadAllRefunds(): Promise<RefundBook> {
  const [res, rules] = await Promise.all([
    readRefunds(src => supabase.from(src).select('*').order('sort_order')),
    loadRules(),
  ])
  const errors = [...rules.errors]
  if (res.error) errors.push(`refunds: ${res.error.message}`)
  return {
    refunds: (res.data ?? []) as Refund[],
    policy: rules.policy,
    windows: rules.windows,
    thresholds: rules.thresholds,
    ...(errors.length > 0 ? { loadError: `Some of this did not load (${errors.join('; ')}).` } : {}),
  }
}

/** A customer's own. */
export async function loadMyRefunds(): Promise<RefundBook> {
  const { data: session } = await supabase.auth.getSession()
  const uid = session.session?.user.id
  if (!uid) return { refunds: [], policy: null, windows: [], thresholds: [] }
  const [res, rules] = await Promise.all([
    readRefunds(src => supabase.from(src).select('*').eq('user_id', uid).order('requested', { ascending: false })),
    loadRules(),
  ])
  const errors = [...rules.errors]
  if (res.error) errors.push(`refunds: ${res.error.message}`)
  return {
    refunds: (res.data ?? []) as Refund[],
    policy: rules.policy,
    windows: rules.windows,
    thresholds: rules.thresholds,
    ...(errors.length > 0 ? { loadError: `Some of this did not load (${errors.join('; ')}).` } : {}),
  }
}

/**
 * A decision, made once, written the same way from either console.
 *
 * `as` is the persona doing it rather than a claim about who may: the rules
 * module decides that, and it refuses a seller who has already lost the
 * decision to the clock.
 */
/** Everything raised by one enterprise account. Scoped by RLS on `account_id`;
    the filter here only keeps the query small. */
export async function loadAccountRefunds(accountId: string): Promise<RefundBook> {
  const [res, rules] = await Promise.all([
    readRefunds(src => supabase.from(src).select('*').eq('account_id', accountId).order('requested', { ascending: false })),
    loadRules(),
  ])
  const errors = [...rules.errors]
  if (res.error) errors.push(`refunds: ${res.error.message}`)
  return {
    refunds: (res.data ?? []) as Refund[],
    policy: rules.policy,
    windows: rules.windows,
    thresholds: rules.thresholds,
    ...(errors.length > 0 ? { loadError: `Some of this did not load (${errors.join('; ')}).` } : {}),
  }
}

export async function decideRefund(
  { refund, decision, refunded, note, by, as }: {
    refund: Refund
    decision: Decision
    refunded: number
    note: string
    by: string
    as: 'seller' | 'marketplace'
  },
): Promise<Result> {
  const allowed = canDecide(refund, as)
  if (!allowed.ok) return allowed

  const valid = validateDecision({
    decision, amount: Number(refund.amount), refunded,
    note, reason: refund.reason, evidence: refund.evidence,
  })
  if (!valid.ok) return valid

  const outcome = applyDecision({ decision, refunded })
  const { error } = await supabase.from('refunds').update({
    state: outcome.state,
    refunded: outcome.refunded,
    decided_on: new Date().toISOString().slice(0, 10),
    decided_by: by,
    decision_note: note.trim(),
  }).eq('id', refund.id)
  if (error) return { ok: false, reason: `That did not save: ${error.message}` }

  await writeAudit(by, `refund.${decision}d`, refund.id,
    decision === 'decline' ? 'warn' : 'notice',
    /* No buyer's name in the audit (spec 38 part 8, review M9): the log is
       append-only and an erasure cannot reach it. The refund id is the object. */
    `${refund.item} · ${mny(refund.amount, refund.currency)} — ${note.trim()}`)

  if (decision === 'approve') {
    return { ok: true, note: `Agreed. ${mny(refund.amount, refund.currency)} is queued back to the instrument that paid, and it comes off ${as === 'marketplace' && refund.first_party ? 'the marketplace' : 'your'} next settlement.` }
  }
  if (decision === 'partial') {
    return { ok: true, note: `${mny(refunded, refund.currency)} of ${mny(refund.amount, refund.currency)} refunded. The customer sees the difference and your explanation of it.` }
  }
  return { ok: true, note: 'Declined, with your reason sent to the customer. They can escalate it to the marketplace.' }
}

/**
 * The marketplace taking a decision off a seller who did not make it.
 *
 * This is what the clock does, expressed as a call somebody can also make by
 * hand. It is not a punishment and the money still follows the sale — it just
 * stops the customer waiting on a seller who has stopped answering.
 */
export async function escalateRefund(
  { refund, policy, by, why }: {
    refund: Refund; policy: RefundPolicy; by: string; why?: string
  },
): Promise<Result> {
  if (refund.state !== 'requested') {
    return { ok: false, reason: `This is ${STATES[refund.state].label.toLowerCase()}, so there is nothing to take over.` }
  }
  if (ownership(refund).owner === 'marketplace') {
    return { ok: false, reason: 'The marketplace already owns this one.' }
  }
  const due = escalationDue(refund, policy, new Date())
  const reason = why?.trim()
    || (due
      ? `Unresolved more than ${policy.escalate_after_hours} hours after it was raised, past the escalation clock.`
      : '')
  if (!reason) {
    return {
      ok: false,
      reason: `The clock has not run out on this one yet — the seller has until ${refund.sla_due} plus the ${policy.escalate_after_hours}-hour window. Taking it early needs a reason on the record.`,
    }
  }

  const { error } = await supabase.from('refunds').update({
    state: 'escalated',
    decider: 'marketplace',
    escalated_on: new Date().toISOString().slice(0, 10),
    escalated_why: reason,
  }).eq('id', refund.id)
  if (error) return { ok: false, reason: `That did not save: ${error.message}` }

  await writeAudit(by, 'refund.escalated', refund.id, 'warn',
    `${refund.seller} · ${mny(refund.amount, refund.currency)} — ${reason}`)
  return { ok: true, note: `The marketplace decides this now. ${refund.seller} has been told why.` }
}

/** Money actually leaving. Separate from approving it, because saying
    "refunded" before the payment run has is how a customer is told twice that
    they have been paid and is not. */
export async function markRefundPaid(refund: Refund, by: string): Promise<Result> {
  if (refund.state !== 'approved') {
    return { ok: false, reason: 'Only an agreed refund can be paid. This one has not been agreed.' }
  }
  const { error } = await supabase.from('refunds').update({
    state: 'refunded',
    refunded: refund.amount,
    decided_by: refund.decided_by ?? by,
  }).eq('id', refund.id)
  if (error) return { ok: false, reason: `That did not save: ${error.message}` }
  await writeAudit(by, 'refund.paid', refund.id, 'notice',
    `${mny(refund.amount, refund.currency)} returned to the buyer`)
  return { ok: true, note: `${mny(refund.amount, refund.currency)} returned to the instrument that paid.` }
}

/**
 * A customer asking for their money back.
 *
 * Spec 38 part 3 (SEC-05): the database raises it (`request_refund`). The
 * browser names the line and says why; the seller, item, currency, amount
 * cap, state and who decides all come from the server, by the published
 * policy. What `autoApproves` says on screen is the same rule, asked first
 * so the customer reads it before pressing the button.
 */
export async function requestRefund(
  { order, reason, detail, evidence }: {
    order: {
      /* The order line (order_items.id) or, for a business, the invoice line
         (enterprise_invoice_lines.id) being claimed against. */
      line_id: string
      order_ref: string; product_id: string; item: string; category_id: string | null
      partner_id: string | null; seller: string; first_party: boolean
      customer: string; amount: number; currency: string
    }
    policy?: RefundPolicy
    thresholds?: readonly RefundThreshold[]
    reason: RefundReason
    detail: string
    evidence: string
    accountId?: string
  },
): Promise<RaiseResult> {
  if (detail.trim().split(/\s+/).filter(Boolean).length < 6) {
    return { ok: false, reason: `Say what went wrong in a line or two. "${REASONS[reason].label}" on its own gives the seller nothing to check.` }
  }

  const { data, error } = await supabase.rpc('request_refund', {
    p_order_item: order.line_id,
    p_reason: reason,
    p_detail: detail.trim(),
    p_amount: null,
    p_evidence: evidence.trim() || null,
  })
  if (error) {
    const m = (error.message ?? '').replace(/^.*?\bERROR:\s*/i, '').replace(/^P0001:\s*/, '').trim()
    if (/could not find the function|schema cache/i.test(m)) {
      return { ok: false, reason: 'Refunds need migration 20261229300000. Ask an operator to apply it.' }
    }
    return { ok: false, reason: `That was not raised: ${m || 'the request was refused.'}` }
  }

  const out = (data ?? {}) as { id?: string; state?: string; amount?: number; currency?: string; seller?: string; first_party?: boolean; sla_due?: string }
  const amount = Number(out.amount ?? order.amount)
  const currency = out.currency ?? order.currency
  const firstParty = out.first_party ?? order.first_party
  return {
    ok: true,
    refund_id: String(out.id ?? ''),
    note: out.state === 'approved'
      ? `Agreed on the spot. ${mny(amount, currency)} is queued back to the instrument that paid.`
      : `Raised. ${firstParty ? 'The marketplace' : (out.seller ?? order.seller)} owes you an answer by ${out.sla_due ?? ''}, and if none comes the marketplace takes the decision itself.`,
  }
}

async function writeAudit(
  actor: string, action: string, object: string, severity: string, detail: string,
): Promise<void> {
  await supabase.from('operator_audit_log').insert({
    id: `AUD-${Date.now()}-${Math.random().toString(36).slice(2, 8)}`,
    actor, role: 'Refunds', action, object,
    category: 'Commercial', severity, outcome: 'success',
    before_val: null, after_val: detail,
  })
}
