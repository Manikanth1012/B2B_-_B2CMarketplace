/* The only module that reads or writes the enterprise account.
   Rules live in enterprise.ts so they can be tested without a network.

   Every write is checked twice: once here so the screen can explain a refusal
   in the buyer's own words, and again by `guard_requisition()` in the database
   so a refusal cannot be skipped by talking to the API directly. */

import { bundleColumns } from './bundleLines'
import { supabase } from './supabase'
import { piiSource } from './piiRepo'
import { loadPriceBook, loadCopyBook, describeIn, loadMarketReach } from './moneyRepo'
import { businessShelf } from './marketPricing'
import {
  needFor, policyNoteFor, validateDecision, validateRequisition, requisitionTotal, money,
  inPolicyMoney, policyMoneyFor,
} from './enterprise'
import type {
  Account, Member, CostCentre, Policy, Requisition, ReqLine,
  Subscription, Invoice, InvoiceLine, Check,
} from './enterprise'
import { currenciesOf , round2} from './money'
import type { Rate, MarketCurrency, Market } from './money'
import type { EnterpriseRole } from './enterpriseAdmin'
import type { Position as CreditPosition } from './credit'
import {
  DEFAULT_RULES, shelfPrice, inForce, preferenceOf, lineContract, needWithRules, offContractNote,
  offContractReasonProblem,
} from './accountPrices'
import type { AccountPrice, BuyingRules, Preference } from './accountPrices'
import { loadAccountPrices, loadBuyingRules, loadPreferences } from './priceBookRepo'
import { raiseScopeProblem, unitPolicyFor } from './businessUnits'
import type { BusinessUnit, UnitRules } from './businessUnits'
import { loadUnits } from './businessUnitsRepo'
import { joinNote } from './priceBookPayload'
import { csvRows } from './csv'

export type Result = Check

/**
 * What came of a decision.
 *
 * `held` is the third outcome, and it needed to be one. An approval on an
 * account past its credit limit is recorded, is a decision the account was
 * entitled to make, and does not send the order — so it is neither the success
 * that says "gone to the seller" nor the failure that says "nothing happened".
 * Reporting it as a failure left the approver looking at a red toast beside a
 * requisition the database had already approved, with the list not refreshed
 * and no next step named.
 */
export type Decision =
  | { ok: true; note?: string; held?: boolean }
  | { ok: false; reason: string }

export interface AccountBook {
  account: Account | null
  me: Member | null
  members: Member[]
  /* What each of those members may do. Read here rather than looked up per
     screen, because a list of people without the roles behind them can say who
     is on the account but not who may sign anything. */
  roles: EnterpriseRole[]
  centres: CostCentre[]
  policy: Policy | null
  requisitions: Requisition[]
  lines: ReqLine[]
  subscriptions: Subscription[]
  invoices: Invoice[]
  invoiceLines: InvoiceLine[]
  /* What this account may transact in, default first: the currencies its own
     market takes. One entry for an account in India, two for one in Nairobi or
     Dubai — the same list `guard_requisition_currency` enforces, so the screen
     offers exactly what the database will accept. */
  currencies: string[]
  /* The rate table, because a requisition raised in a second currency is judged
     against a threshold set in the account's primary one, at the fix in force
     on the day it was raised. */
  rates: Rate[]
  /* Where the account stands against its credit limit, so an approver is told
     before they approve rather than after. The view returns exactly one row to
     an account — its own — and null here means it did not load, not that there
     is no limit. */
  credit: CreditPosition | null
  /* The account's own prices, its buying rules and its preferred sellers and
     products. Before the price-book migration is applied these read as none,
     'allow' and none, which is how the account behaved before it. */
  prices: AccountPrice[]
  rules: BuyingRules
  preferences: Preference[]
  /* The account's business units and their rules (spec 31). Null before the
     units migration is applied: every screen then behaves as it did. */
  units: BusinessUnit[] | null
  unitRules: UnitRules[]
  loadError?: string
}

const EMPTY: AccountBook = {
  account: null, me: null, members: [], roles: [], centres: [], policy: null,
  requisitions: [], lines: [], subscriptions: [], invoices: [], invoiceLines: [],
  currencies: [], rates: [], credit: null,
  prices: [], rules: DEFAULT_RULES(''), preferences: [],
  units: null, unitRules: [],
}

/* PostgREST sends numerics as strings, and a limit compared as a string is
   compared alphabetically — "990000" is less than "9167000" as text and greater
   as a number, which is the account's position inverted. */
const creditRow = (r: Record<string, unknown>): CreditPosition => ({
  account_id: String(r.account_id),
  company: String(r.company),
  currency: String(r.currency),
  credit_limit: Number(r.credit_limit),
  deposit_held: Number(r.deposit_held),
  owed: Number(r.owed),
  committed: Number(r.committed),
  exposure: Number(r.exposure),
  headroom: Number(r.headroom),
  over_limit: Boolean(r.over_limit),
  band: (r.band ?? null) as CreditPosition['band'],
  next_review: (r.next_review ?? null) as string | null,
  /* Spec 30's columns, only when the view has them: their absence is how the
     requisition panel knows to draw no Paying section. */
  ...('on_account' in r ? {
    overdue_count: Number(r.overdue_count ?? 0),
    oldest_overdue_due: (r.oldest_overdue_due ?? null) as string | null,
    net_days: Number(r.net_days ?? 30),
    on_account: (r.on_account === 'hold' ? 'hold' : 'ok') as 'ok' | 'hold',
    on_account_reason: (r.on_account_reason ?? null) as CreditPosition['on_account_reason'],
  } : {}),
})

/**
 * The whole account in one read.
 *
 * Approvals cannot be drawn without the policy and the members — a screen that
 * fetches requisitions alone can show a queue but cannot say who may act on
 * it, which is the only question the queue exists to answer.
 */
export async function loadAccount(): Promise<AccountBook> {
  const { data: session } = await supabase.auth.getUser()
  const uid = session.user?.id ?? null

  const usersSrc = await piiSource('enterprise_users')
  const [a, u, ro, c, p, r, l, s, i, il, mc, fx, cp, apr, abr, apf, un] = await Promise.all([
    supabase.from('enterprise_accounts').select('*').maybeSingle(),
    supabase.from(usersSrc).select('*').order('sort_order'),
    supabase.from('enterprise_roles').select('*').order('sort_order'),
    supabase.from('enterprise_cost_centres').select('*').order('sort_order'),
    supabase.from('enterprise_approval_policy').select('*').maybeSingle(),
    supabase.from('enterprise_requisitions').select('*').order('sort_order'),
    supabase.from('enterprise_requisition_lines').select('*').order('sort_order'),
    supabase.from('enterprise_subscriptions').select('*').order('sort_order'),
    supabase.from('enterprise_invoices').select('*').order('sort_order'),
    supabase.from('enterprise_invoice_lines').select('*').order('sort_order'),
    supabase.from('market_currencies').select('*').order('sort_order'),
    supabase.from('fx_rates').select('*').order('as_of'),
    supabase.from('account_credit_position').select('*').maybeSingle(),
    loadAccountPrices(),
    loadBuyingRules(),
    loadPreferences(),
    loadUnits(),
  ])

  const errors: string[] = []
  const grab = <T>(res: { data: unknown; error: { message: string } | null }, what: string): T[] => {
    if (res.error) errors.push(`${what}: ${res.error.message}`)
    return (res.data ?? []) as T[]
  }
  const members = grab<Member>(u, 'your colleagues')
  const account = (a.data ?? null) as Account | null
  /* The price-book reads answer as results; a missing table is already "none". */
  const settled = <T>(res: { ok: true; value: T } | { ok: false; error: string }, what: string, empty: T): T => {
    if (!res.ok) { errors.push(`${what}: ${res.error}`); return empty }
    return res.value
  }
  const prices = settled(apr, 'your price book', [] as AccountPrice[])
  const rulesRead = settled(abr, 'your buying rules', DEFAULT_RULES(account?.id ?? ''))
  const rules = rulesRead.account_id ? rulesRead : { ...rulesRead, account_id: account?.id ?? '' }
  const preferences = settled(apf, 'your preferred sellers and products', [] as Preference[])

  return {
    ...EMPTY,
    account,
    me: members.find(m => m.user_id === uid) ?? null,
    members,
    roles: grab<EnterpriseRole>(ro, 'roles'),
    centres: grab<CostCentre>(c, 'cost centres'),
    policy: (p.data ?? null) as Policy | null,
    requisitions: grab<Requisition>(r, 'requisitions'),
    lines: grab<ReqLine>(l, 'requisition lines'),
    subscriptions: grab<Subscription>(s, 'subscriptions'),
    invoices: grab<Invoice>(i, 'invoices'),
    invoiceLines: grab<InvoiceLine>(il, 'invoice lines'),
    /* Empty rather than a guess when the account has not loaded. Falling back to
       its primary currency would be inventing an answer to "what may we pay in",
       and the screen would then offer a choice the guard has not agreed to. */
    currencies: account
      ? currenciesOf(account.market, grab<MarketCurrency>(mc, 'market currencies'))
      : [],
    /* PostgREST hands numerics back as strings, and a rate that is a string
       multiplies to NaN — which converts every figure to nothing at all. */
    rates: grab<Rate>(fx, 'exchange rates').map(x => ({ ...x, rate: Number(x.rate) })),
    /* Every figure through `Number`: PostgREST sends numerics as strings, and a
       limit compared as a string is compared alphabetically. */
    credit: cp.data ? creditRow(cp.data as Record<string, unknown>) : null,
    prices, rules, preferences,
    units: un.units, unitRules: un.rules,
    ...(a.error ? { loadError: `Your account did not load (${a.error.message}).` }
      : errors.length ? { loadError: `Some of this did not load (${errors.join('; ')}).` } : {}),
  }
}

/* ---------------------------------------------------------- requisitions -- */

/**
 * A decision, and the order it places.
 *
 * Approving *is* ordering — a separate "now place it" step is how a
 * requisition sits approved and unordered for a fortnight while everybody
 * assumes somebody else pressed it. So the order reference is written in the
 * same update as the decision.
 */
export async function decideRequisition(
  { req, me, policy, approve, note, currency, rates = [] }: {
    req: Requisition; me: Member; policy: Policy; approve: boolean; note: string
    /* The account's primary currency — what the approver's limit is set in, and
       what the requisition is judged against. */
    currency: string
    rates?: readonly Rate[]
  },
): Promise<Decision> {
  /* An approver's limit is a chosen figure in the account's own money, so a
     requisition raised in another currency is converted at the fix in force
     when it was raised before being compared against it. `null` means there is
     no such rate, and `validateDecision` refuses rather than comparing. */
  const at = inPolicyMoney(req, currency, rates, req.raised_on)
  const check = validateDecision(req, me, policy, approve, note, currency, at)
  if (!check.ok) return check

  const { data, error } = await supabase.from('enterprise_requisitions').update({
    state: approve ? 'approved' : 'declined',
    decision_note: note.trim() || (approve ? 'Approved.' : null),
    /* decided_by and decided_on are stamped by the trigger, which knows who is
       signed in. Sending them from here would be asking the client to assert
       its own identity.

       `order_ref` used to be set here too, from a reference this file minted
       out of the requisition id. Nothing ever created the order, so every
       approval left a requisition pointing at an order that did not exist while
       telling the approver it had gone to the seller. The reference now comes
       back from the database, which writes the order in the same breath.

       `credit_hold` comes back on the same read because `guard_requisition_credit`
       sets it on this very write. Asking for it afterwards would be a second
       round trip to learn what the first one already decided. */
  }).eq('id', req.id).select('id,credit_hold,credit_note')

  if (error) return { ok: false, reason: friendly(error.message) }
  if (!data?.length) return { ok: false, reason: REFUSED }

  if (!approve) {
    return { ok: true, note: `${req.id} declined. Nothing was ordered and the requester has been told why.` }
  }

  /* Held on credit. The decision is recorded and nothing goes to the seller —
     not a failure to be retried, and not a success to be reported as ordered.
     Calling `place_requisition_order` here would only raise, so it is not
     called: the refusal is already known and re-learning it as an exception
     would turn the control into an error message. */
  const decided = data[0] as { credit_hold: boolean | null; credit_note: string | null }
  if (decided.credit_hold) {
    return {
      ok: true, held: true,
      note: `${req.id} is approved and held on credit — nothing has gone to the seller. `
        + (decided.credit_note ?? 'Finance can release it.'),
    }
  }

  const placed = await supabase.rpc('place_requisition_order', { p_req_id: req.id })
  if (placed.error) {
    /* The decision stands — it is recorded and the requester can see it. What
       failed is the order, and saying so is better than a success message
       beside a reference that resolves to nothing. */
    return {
      ok: false,
      reason: `${req.id} is approved, but the order could not be placed: `
        + `${friendly(placed.error.message)} Nothing has gone to the seller yet.`,
    }
  }

  return {
    ok: true,
    /* Named in the money it will actually be paid in, which is the
       requisition's own — the conversion was for the limit test, not for the
       seller. And it names the order, because there is now one to name. */
    note: `${req.id} approved — ${String(placed.data)} has gone to the seller and `
      + `${money(req.amount, req.currency)} is committed.`,
  }
}

export async function withdrawRequisition(req: Requisition, me: Member): Promise<Result> {
  if (req.state !== 'pending') {
    return { ok: false, reason: `${req.id} was already ${req.state}.` }
  }
  if (req.raised_by !== me.id) {
    return { ok: false, reason: `Only the person who raised ${req.id} can withdraw it.` }
  }
  const { data, error } = await supabase.from('enterprise_requisitions')
    .update({ state: 'withdrawn' }).eq('id', req.id).select('id')
  if (error) return { ok: false, reason: friendly(error.message) }
  if (!data?.length) return { ok: false, reason: REFUSED }
  return { ok: true, note: `${req.id} withdrawn. Nothing was ordered.` }
}

export interface Draft {
  title: string
  reason: string
  /* What the lines are priced in. Any currency the account's market takes —
     `AccountBook.currencies` is that list, and it is what the form offers. */
  currency: string
  vertical: string
  cost_centre: string | null
  model: 'oneoff' | 'monthly'
  po_ref: string
  lines: {
    product_id: string | null; name: string; seller: string
    partner_id: string | null; quantity: number; unit_price: number
    /* The accepted quote line this came from, if any. guard_quoted_line holds
       its price and quantity to the quote. */
    quote_line_id?: string | null
    /* The configured bundle this part belongs to, if any. Its unit price is the
       selection's; guard_bundle_requisition_line holds it to that. */
    bundle_selection_id?: string | null
    /* Why this line is bought off the account's price book, when the buying
       rules ask (guard_requisition_line_contract). Sent only when present. */
    off_contract_reason?: string | null
  }[]
}

/**
 * Raising a request to spend.
 *
 * `need` is worked out and stored here rather than recomputed on read, because
 * the policy can change afterwards. What matters at audit is what the policy
 * asked for on the day.
 */
export async function raiseRequisition(
  { draft, me, account, policy, currencies = [], rates = [], prices = [], rules = { off_contract: 'allow' },
    units = null, unitRules = [], centres = [] }: {
    draft: Draft; me: Member; account: Account; policy: Policy
    /* What this account's market takes. Checked here as well as by
       `guard_requisition_currency`, so the refusal is a sentence rather than a
       Postgres error string. */
    currencies?: readonly string[]
    rates?: readonly Rate[]
    /* The account's own prices and its buying rules, as loadAccount read them.
       Without them every line is judged as before price books: no account
       price and rule 'allow', so nothing here changes. */
    prices?: readonly AccountPrice[]
    rules?: Pick<BuyingRules, 'off_contract'>
    /* The account's units, their rules and its cost centres (spec 31). The
       chosen cost centre's unit decides the rules the need is judged by;
       without units it is the account's policy, as before. */
    units?: BusinessUnit[] | null
    unitRules?: UnitRules[]
    centres?: CostCentre[]
  },
): Promise<Result> {
  const check = validateRequisition(draft, me)
  if (!check.ok) return check
  const outside = raiseScopeProblem(draft.cost_centre, me, units, centres)
  if (outside) return { ok: false, reason: outside }
  const scoped = unitPolicyFor(policy, rules.off_contract, units, unitRules, centres, draft.cost_centre)

  const lines = draft.lines.filter(l => l.quantity > 0)
  const amount = requisitionTotal(lines)
  if (amount <= 0) return { ok: false, reason: 'That adds up to nothing — check the quantities' }

  const currency = draft.currency || account.currency
  if (currencies.length && !currencies.includes(currency)) {
    return {
      ok: false,
      reason: `This account contracts in ${account.market}, which does not trade in ${currency}. It takes ${currencies.join(' or ')}.`,
    }
  }

  if (account.po_required && !draft.po_ref.trim()) {
    return {
      ok: false,
      reason: 'This account requires a purchase order on every invoice, so one is needed before the order can be placed.',
    }
  }

  const today = new Date().toISOString().slice(0, 10)

  /* The threshold is set in the account's primary currency, so this is what the
     requisition is worth in that money. Refused rather than raised when there
     is no rate: a requisition whose `need` was decided on the wrong number is
     an approval nobody can rely on, and it would sit in the queue looking
     settled. */
  const at = inPolicyMoney({ amount, currency }, account.currency, rates, today)
  if (!at) {
    return {
      ok: false,
      reason: `There is no exchange rate on file for ${currency} to ${account.currency} on ${today}, so this cannot be checked against the ${money(policy.threshold, account.currency)} approval threshold.`,
    }
  }

  /* What the database will decide about each line, decided here first so a
     refusal is a sentence before anything is written. The database sets
     `off_contract`, `off_contract_rule` and `account_price_id` itself; none of
     them is sent. */
  const rule = scoped.rule
  if (rule !== 'allow') {
    /* lineContract reads a product-less line as not off contract, but the
       price guard refuses it before the contract guard is reached. */
    const loose = lines.find(l => !l.quote_line_id && !l.bundle_selection_id && !l.product_id)
    if (loose) {
      return {
        ok: false,
        reason: `${loose.name.trim() || 'That line'} names no listing, so there is no price to hold it to. Add it from the catalogue and raise the requisition again.`,
      }
    }
  }
  const off = lines.filter(l => lineContract(l, prices, account.id, currency, today).off)
  if (rule === 'reason') {
    for (const l of off) {
      const problem = offContractReasonProblem(l.off_contract_reason, l.name.trim() || l.product_id || 'That line')
      if (problem) return { ok: false, reason: problem }
    }
  }

  const baseNeed = needFor({ amount: at.amount, vertical: draft.vertical }, scoped.policy)
  const need = needWithRules(baseNeed, off.length > 0, rule)
  /* The threshold sentence says what the threshold asked; the off-contract
     sentence says what the buying rules added on top. */
  const policyNote = joinNote(
    policyNoteFor(baseNeed, at.amount, scoped.policy, account.currency, at, money, need !== baseNeed, scoped.setFor),
    offContractNote(rule, off.length),
  )
  const id = `REQ-${Math.floor(Date.now() / 1000).toString().slice(-4)}`

  const { error } = await supabase.from('enterprise_requisitions').insert({
    id, account_id: account.id, raised_by: me.id, raised_on: today, raised_at: 'Just now',
    title: draft.title.trim(), vertical: draft.vertical, cost_centre: draft.cost_centre,
    amount, currency, model: draft.model, reason: draft.reason.trim(),
    need, policy_note: policyNote, state: 'pending',
    po_ref: draft.po_ref.trim() || null,
    sort_order: 0,
  })
  if (error) return { ok: false, reason: friendly(error.message) }

  const { error: lineError } = await supabase.from('enterprise_requisition_lines').insert(
    lines.map((l, n) => ({
      id: `RL-${id.replace('REQ-', '')}-${n + 1}`,
      requisition_id: id, product_id: l.product_id, name: l.name, seller: l.seller,
      partner_id: l.partner_id, quantity: l.quantity, unit_price: l.unit_price,
      /* `ledger_consistency` checks this against quantity x price using
         Postgres rounding, so it has to be written with the rounding that
         agrees with Postgres. */
      line_total: round2(l.quantity * l.unit_price), sort_order: n + 1,
      /* Only sent when there is one, so an ordinary requisition writes exactly
         the columns it always has. */
      ...(l.quote_line_id ? { quote_line_id: l.quote_line_id } : {}),
      ...bundleColumns(l),
      ...(l.off_contract_reason?.trim() ? { off_contract_reason: l.off_contract_reason.trim() } : {}),
    })),
  )
  if (lineError) {
    /* A requisition with no lines is a request for an unnamed amount, which
       nobody can approve. Better to have neither than half of one. */
    await supabase.from('enterprise_requisitions').delete().eq('id', id)
    return { ok: false, reason: `That was not raised: ${friendly(lineError.message)}` }
  }

  return {
    ok: true,
    /* Nothing is ordered here, by either branch. This function writes a
       requisition in `pending`; `decideRequisition` is what stamps an
       `order_ref`, and `canDecide` lets the raiser themselves confirm a
       within-policy one because there is no approver to separate them from.
       The old wording said the order "has been placed", which would have sent
       a buyer to look for it in Orders and find nothing. */
    note: need === 'none'
      ? `${id} raised for ${money(amount, currency)}. It is within policy, so nobody else has to sign it — confirm it on Approvals and the order goes.`
      : `${id} raised for ${money(amount, currency)}. It needs ${need === 'both' ? 'finance approval and IT sign-off' : need === 'finance' ? 'finance approval' : 'IT sign-off'} before anything is ordered.`,
  }
}

/* --------------------------------------------------------------- policy -- */

/** Only the procurement lead can change this, and RLS says so too. */
export async function savePolicy(next: Policy, me: Member): Promise<Result> {
  if (me.role !== 'procurement-lead') {
    return { ok: false, reason: 'Only the procurement lead can change the approval policy.' }
  }
  if (next.threshold < 0) return { ok: false, reason: 'A threshold cannot be negative' }
  const { data, error } = await supabase.from('enterprise_approval_policy').update({
    threshold: next.threshold,
    security_signoff: next.security_signoff,
    duplicate_flag: next.duplicate_flag,
    auto_approve_renewals: next.auto_approve_renewals,
    self_approve: next.self_approve,
    note: next.note.trim(),
    updated_by: me.name,
    updated_on: new Date().toISOString().slice(0, 10),
  }).eq('account_id', next.account_id).select('account_id')
  if (error) return { ok: false, reason: friendly(error.message) }
  if (!data?.length) return { ok: false, reason: REFUSED }
  return { ok: true, note: 'Policy saved. It applies to requisitions raised from now on.' }
}

/* -------------------------------------------------------------- billing -- */

/** Paying is an outward-facing action against a real balance, so it is
    deliberately not a fire-and-forget button — the caller confirms first. */
export async function payInvoice(invoice: Invoice): Promise<Result> {
  if (invoice.status === 'paid') {
    return { ok: false, reason: `${invoice.id} was already paid on ${invoice.paid_on}.` }
  }
  const { data, error } = await supabase.from('enterprise_invoices').update({
    status: 'paid', paid_on: new Date().toISOString().slice(0, 10),
  }).eq('id', invoice.id).select('id')
  if (error) return { ok: false, reason: friendly(error.message) }
  if (!data?.length) return { ok: false, reason: REFUSED }
  return {
    ok: true,
    note: `${money(invoice.total, invoice.currency)} paid against ${invoice.id}. Remittance advice follows to the finance address on file.`,
  }
}

/** A buyer disagreeing with an invoice, which is not the same as refusing to
    pay it — the balance stands until somebody looks. */
export async function disputeInvoice(invoice: Invoice, why: string): Promise<Result> {
  if (!why.trim()) {
    return { ok: false, reason: 'Say what is wrong with it. "Disputed" with no reason cannot be investigated.' }
  }
  if (invoice.status === 'paid') {
    return { ok: false, reason: `${invoice.id} has been paid. Raise a refund against the order instead.` }
  }
  const { data, error } = await supabase.from('enterprise_invoices').update({
    status: 'disputed', note: why.trim(),
  }).eq('id', invoice.id).select('id')
  if (error) return { ok: false, reason: friendly(error.message) }
  if (!data?.length) return { ok: false, reason: REFUSED }
  return {
    ok: true,
    note: `${invoice.id} marked as disputed. The balance stands until it is settled, and nothing is suspended while it is open.`,
  }
}

/**
 * Stopping — or restarting — a subscription's automatic renewal.
 *
 * The only part of a subscription a buyer manages between renewals. Seats,
 * price, term and the contract reference are the record of what was agreed, and
 * the database refuses a write from an account that touches any of them, so
 * this cannot quietly become "edit your own contract" later.
 */
export async function setAutoRenew(sub: { id: string; name: string; renews: string }, on: boolean): Promise<Result> {
  const { data, error } = await supabase.from('enterprise_subscriptions')
    .update({ auto_renew: on }).eq('id', sub.id).select('id')
  if (error) return { ok: false, reason: friendly(error.message) }
  if (!data?.length) return { ok: false, reason: REFUSED }
  return {
    ok: true,
    note: on
      ? `${sub.name} will renew on ${sub.renews} as before.`
      : `${sub.name} will not renew. It runs to ${sub.renews} and then stops — nothing is switched off before then.`,
  }
}

/** The invoice as a document, because finance pays from a document. */
export function invoiceCsv(invoice: Invoice, lines: InvoiceLine[]): string {
  const head = ['Line', 'Kind', 'Description', 'Seller', 'Cost centre', 'Quantity', 'Unit price', 'Amount']
  const rows = lines
    .filter(l => l.invoice_id === invoice.id)
    .map((l, n) => [
      String(n + 1), l.kind, l.description, l.seller, l.cost_centre ?? 'Not allocated',
      l.quantity === null ? '' : String(l.quantity),
      l.unit_price === null ? '' : l.unit_price.toFixed(2),
      l.amount.toFixed(2),
    ])
  const foot = [
    ['', '', '', '', '', '', 'Subtotal', (invoice.recurring + invoice.oneoff).toFixed(2)],
    ['', '', '', '', '', '', `Tax (${invoice.tax_rate}%)`, invoice.tax.toFixed(2)],
    ['', '', '', '', '', '', 'Total', invoice.total.toFixed(2)],
  ]
  /* Neutralised as every export is (spec 38 part 9, SEC-29): a seller writes
     the description, and a buyer the cost centre. */
  return csvRows([head, ...rows, ...foot])
}

/* ------------------------------------------------ what a business may buy -- */

/**
 * The catalogue a business sees, priced in the money it is invoiced in.
 *
 * Both enterprise catalogue screens read a constant in `data.ts` — twelve
 * objects with dollar prices and SKU ids that collide with real products
 * (`SKU-3001` was "6D Connect IoT SIM 100-pack" there and "StreamNova Premium
 * 4K" in `products`), so a requisition raised from that screen would have named
 * a consumer streaming subscription.
 *
 * `audiences` already says who may buy each product and `product_prices` already
 * holds the figure per currency. Nothing had to be invented — the constant was
 * a second catalogue nobody was maintaining.
 */
export interface EnterpriseListing {
  id: string
  name: string
  category_id: string
  sub_category: string | null
  seller: string
  partner_id: string | null
  price: number
  currency: string
  model: string
  unit: string | null
  rating: number
  reviews: number
  stock: string
  description: string
  /* Carried so a buyer comparing two listings sees how each is delivered and
     what each declares. `select('*')` already fetched both; the type simply
     dropped them, so the enterprise comparison would have been thinner than
     the shopper's for no reason anybody chose. */
  fulfil: string | null
  specs: Record<string, string> | null
  price_includes_tax: boolean | null
  /* The account's own price. `price` is what the account is charged —
     least(published, greatest(account price, floor)) — and `published_price`
     is the market's price beside it. Where the account has no price in force
     the two are equal, `on_contract` is false and the listing is as it was. */
  published_price: number
  account_price_id: string | null
  on_contract: boolean
  preferred: 'product' | 'seller' | null
}

/** The account's market, so the shelf is the one that market may buy from.
    RLS gives a buyer their own account only; the operator names one. An
    operator who names none sees every account, so there is no one market:
    null, and that shelf is filtered by currency alone, on purpose. */
async function accountMarket(accountId?: string): Promise<Market | null> {
  const q = supabase.from('enterprise_accounts').select('id, market')
  const { data } = await (accountId ? q.eq('id', accountId) : q).limit(2)
  const rows = (data ?? []) as { market?: string | null }[]
  if (rows.length !== 1) return null
  const code = rows[0].market
  if (!code) return null
  const { data: m } = await supabase.from('markets').select('*').eq('code', code).maybeSingle()
  return (m ?? null) as Market | null
}

export async function loadEnterpriseCatalogue(currency: string, accountId?: string): Promise<EnterpriseListing[]> {
  const [p, book, copy, ap, pf, market, reach] = await Promise.all([
    supabase.from('products').select('*')
      .contains('audiences', ['enterprise']).eq('status', 'live').order('sort_order'),
    loadPriceBook(currency),
    loadCopyBook(),
    /* RLS gives a buyer its own account's rows only. */
    loadAccountPrices(accountId),
    loadPreferences(accountId),
    accountMarket(accountId),
    /* Where each product may be sold. Unread, nothing is offered rather than
       everything: a shelf with another market's listings on it is wrong. */
    loadMarketReach().catch(e => {
      console.warn(`Where products may be sold did not load, so the shelf is empty (${e instanceof Error ? e.message : e}).`)
      return null
    }),
  ])
  if (!reach) return []
  /* A failed read leaves the shelf at published prices and is said in the
     console rather than hidden. A missing table is not a failure: the repo
     already reads it as no rows. */
  if (!ap.ok) console.warn(`Account prices did not load, so the shelf shows published prices (${ap.error}).`)
  if (!pf.ok) console.warn(`Preferred sellers and products did not load (${pf.error}).`)
  const prices = (ap.ok ? ap.value : []).filter(x => x.currency === currency)
  const prefs = pf.ok ? pf.value : []
  const account = accountId ?? prices[0]?.account_id ?? ''
  const today = new Date().toISOString().slice(0, 10)
  type Row = {
    id: string; name: string; category_id: string; sub_category: string | null
    seller: string; partner_id: string | null; price: number; model: string
    unit: string | null; rating: number | null; reviews: number | null
    stock: string; description: string | null
    fulfil: string | null; specs: Record<string, string> | null
    price_includes_tax: boolean | null
  }
  /* Only what the account's market may buy, and only what is priced in the
     shelf's own currency: a business account is never shown dollars for a
     rupee shelf. It used to fall back to the base row in USD. */
  return businessShelf((p.data ?? []) as Row[], market, currency, reach).filter(r => book.has(r.id)).map(r => {
    const priced = book.get(r.id)!
    const published = priced.price
    const row = account
      ? inForce(prices, { account_id: account, product_id: r.id, currency }, today) : null
    const charged = shelfPrice(published, priced.floor_price, row)
    return {
      id: r.id, name: r.name, category_id: r.category_id, sub_category: r.sub_category,
      seller: r.seller, partner_id: r.partner_id,
      /* The book's figure in the shelf's currency; never converted. */
      price: row ? charged.price : published,
      currency,
      model: r.model, unit: r.unit,
      rating: Number(r.rating ?? 0), reviews: Number(r.reviews ?? 0),
      stock: r.stock,
      /* The copy for this account's currency, falling back to the base row —
         a pooled-data overage rate is a price and is set per market. */
      description: describeIn({ id: r.id, description: r.description ?? '' }, copy, currency),
      fulfil: r.fulfil, specs: r.specs,
      price_includes_tax: r.price_includes_tax,
      published_price: row ? charged.published_price : published,
      account_price_id: charged.account_price_id,
      on_contract: charged.on_contract,
      preferred: preferenceOf({ id: r.id, partner_id: r.partner_id }, prefs),
    }
  })
}

/* --------------------------------------------------------------- helpers -- */

/**
 * The message for a write that changed nothing.
 *
 * RLS does not raise on an update it disallows — it narrows the rows the
 * statement can see, so a forbidden update matches nothing and returns
 * success. Trusting `!error` would have the screen announce that an invoice
 * was paid while the row sat untouched, which is worse than an error. Every
 * write here asks for the affected rows back and treats none as a refusal.
 */
const REFUSED = 'Nothing changed — you are not allowed to make that change on this account.'

/** The database refuses in its own words on purpose — `guard_requisition()`'s
    messages are written to be read. This strips the Postgres wrapper. */
function friendly(message: string): string {
  const m = message.replace(/^.*?\bERROR:\s*/i, '').trim()
  if (/row-level security/i.test(m)) {
    return 'You are not allowed to change that on this account.'
  }
  if (/duplicate key/i.test(m)) return 'That already exists.'
  return m
}
