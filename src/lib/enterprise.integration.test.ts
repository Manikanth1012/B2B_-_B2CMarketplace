/* Touches the live Supabase project.
 *
 * Two claims are being tested here, and neither can be tested against a mock.
 * The first is isolation: an enterprise buyer sees their own account and no
 * other, which is RLS. The second is separation of duties: the procurement
 * lead sits at the top of the hierarchy and still cannot approve their own
 * requisition, which is a trigger. Both live in the database precisely so that
 * a client cannot go round them, so both have to be checked from a client.
 */
import { describe, it, expect, beforeAll, afterAll } from 'vitest'
import { supabase } from './supabase'
import { signIn, signOut } from './authRepo'
import { loadAccount, decideRequisition, savePolicy, startInvoicePayment, invoiceCsv } from './enterpriseRepo'
import type { AccountBook } from './enterpriseRepo'
import { loadAccountRefunds } from './refundRepo'
import {
  needFor, waiting, canDecide, whoCanDecide, reconcileInvoice, outstanding,
  committed, budgetPosition, centreUse, bySeller, spentThisYear, duplicatesOf,
} from './enterprise'
import type { Requisition } from './enterprise'
import { isOver, hasPaying, wouldBreach } from './credit'

const ENTERPRISE = { email: 'vikram.shah@smartbuild.in', password: 'enterprise123' }
const OPERATOR   = { email: 'anika.sharma@aventa.com',   password: 'operator123' }
const PARTNER    = { email: 'rajesh.kumar@nimbussensors.com', password: 'partner123' }
const ACCOUNT = 'ENT-2007'

describe('the account, as the procurement lead sees it', () => {
  let book: AccountBook

  beforeAll(async () => {
    await signIn(ENTERPRISE.email, ENTERPRISE.password)
    book = await loadAccount()
    expect(book.loadError).toBeUndefined()
  })

  afterAll(async () => { await signOut() })

  it('knows which account, and which person on it', () => {
    expect(book.account?.id).toBe(ACCOUNT)
    expect(book.me?.role).toBe('procurement-lead')
    expect(book.me?.name).toBe('Vikram Shah')
  })

  it('sees only its own account, whatever it asks for', async () => {
    const { data } = await supabase.from('enterprise_accounts').select('id')
    expect(data!.map(a => a.id)).toEqual([ACCOUNT])
  })

  it('sees only its own colleagues, requisitions, invoices and subscriptions', () => {
    expect(book.members.every(m => m.account_id === ACCOUNT)).toBe(true)
    expect(book.requisitions.every(r => r.account_id === ACCOUNT)).toBe(true)
    expect(book.invoices.every(i => i.account_id === ACCOUNT)).toBe(true)
    expect(book.subscriptions.every(s => s.account_id === ACCOUNT)).toBe(true)
    expect(book.members.length).toBeGreaterThan(3)
  })

  it('has both an approver who can and colleagues who cannot', () => {
    expect(book.members.filter(m => m.approves_finance).length).toBeGreaterThan(0)
    expect(book.members.filter(m => !m.approves_finance && !m.approves_it).length).toBeGreaterThan(0)
  })

  it('marks every requisition with what the policy in force asked for', () => {
    for (const r of book.requisitions) {
      expect(needFor(r, book.policy!), `${r.id}`).toBe(r.need)
    }
  })

  it('has requisitions equal to the sum of their lines', () => {
    for (const r of book.requisitions) {
      const sum = book.lines.filter(l => l.requisition_id === r.id)
        .reduce((a, l) => a + Number(l.line_total), 0)
      expect(Math.round(sum * 100) / 100, `${r.id}`).toBe(Number(r.amount))
    }
  })

  it('has a queue with something the lead can act on', () => {
    const queue = waiting(book.requisitions)
    expect(queue.length).toBeGreaterThan(0)
    expect(queue.some(r => canDecide(r, book.me!, book.policy!).ok)).toBe(true)
  })

  it('refuses the lead their own requisition, and names who can take it', () => {
    const mine = waiting(book.requisitions).find(r => r.raised_by === book.me!.id)
    expect(mine, 'the demo account has no requisition raised by the lead').toBeTruthy()
    const c = canDecide(mine!, book.me!, book.policy!)
    expect(c.ok).toBe(false)
    if (!c.ok) expect(c.reason).toMatch(/separation of duties/)
    /* And somebody else genuinely can, or the policy is unworkable rather than
       strict. */
    expect(whoCanDecide(mine!, book.members, book.policy!).length).toBeGreaterThan(0)
  })

  it('never recorded a decision by the person who asked', () => {
    for (const r of book.requisitions) {
      if (r.decided_by) expect(r.decided_by, `${r.id}`).not.toBe(r.raised_by)
    }
  })

  it('has every approval sitting behind a real order', () => {
    for (const r of book.requisitions.filter(r => r.state === 'approved')) {
      expect(r.order_ref, `${r.id} was approved but never ordered`).toBeTruthy()
    }
  })

  it('gives every decline a written reason', () => {
    for (const r of book.requisitions.filter(r => r.state === 'declined')) {
      expect(r.decision_note, `${r.id}`).toBeTruthy()
    }
  })

  it('flags a request for something the account already holds', () => {
    const dup = book.requisitions.find(r => r.id === 'REQ-5514')
    expect(dup).toBeTruthy()
    const lines = book.lines.filter(l => l.requisition_id === dup!.id)
    expect(duplicatesOf(lines, book.subscriptions).length).toBeGreaterThan(0)
  })
})

/* --------------------------------------------------------------- billing -- */

describe('what the account is billed', () => {
  let book: AccountBook

  beforeAll(async () => {
    await signIn(ENTERPRISE.email, ENTERPRISE.password)
    book = await loadAccount()
  })

  afterAll(async () => { await signOut() })

  it('reconciles every invoice to the lines behind it', () => {
    expect(book.invoices.length).toBeGreaterThan(3)
    for (const i of book.invoices) {
      const c = reconcileInvoice(i, book.invoiceLines)
      expect(c.ok, c.ok ? '' : c.reason).toBe(true)
    }
  })

  it('bills exactly what the account holds on the current recurring invoice', () => {
    /* This used to be scoped to the account's own currency, and the comment
       explaining why described a Kenyan invoice sitting among the Indian ones
       as though it were a fact about the business. It was not — it was
       SmartBuild's ordinary July bill for its own Indian subscriptions, raised
       in shillings by mistake, and the scoping was working around a bad row
       rather than fixing it. `20260802470000` restated it.

       The filter on currency stays, because it is now a true statement rather
       than a workaround: an account may be invoiced in any currency its market
       takes, and `committed` sums subscriptions in the account's primary one. */
    const home = book.account!.currency
    const current = book.invoices
      .filter(i => i.kind === 'recurring' && i.currency === home)
      .sort((a, b) => b.issued.localeCompare(a.issued))[0]
    expect(current, `no recurring invoice in ${home}, so this compares nothing`).toBeTruthy()

    const billed = book.invoiceLines
      .filter(l => l.invoice_id === current.id && l.kind === 'subscription')
      .reduce((a, l) => a + Number(l.amount), 0)
    expect(billed, 'the invoice has no subscription lines to compare').toBeGreaterThan(0)
    expect(Math.round(billed * 100) / 100).toBe(committed(book.subscriptions).billed)
  })

  it('raises every invoice where the account contracts, in money that market takes', () => {
    /* This replaces a test asserting the account WAS invoiced in more than one
       currency — which was true, and was the defect. Its own comment said that
       if the second currency ever went away the test should be simplified
       rather than quietly kept, so this is that, done deliberately.

       The rule now: an invoice is raised in the account's own market, in any
       currency that market trades in. SmartBuild contracts in India, which
       takes rupees alone, so all of its are rupee invoices — and a Kenyan
       account's could be shillings or dollars. */
    const home = book.account!
    for (const i of book.invoices) {
      expect(i.market, `${i.id} was raised in ${i.market}`).toBe(home.market)
    }
    expect(book.invoices.length, 'no invoices, so this checked nothing').toBeGreaterThan(0)
    /* And the primary currency is one of them, since that is what the budget,
       the credit limit and the cost-centre caps are set in. */
    expect(new Set(book.invoices.map(i => i.currency)).has(home.currency)).toBe(true)
  })

  it('has an outstanding balance with something overdue behind it', () => {
    const due = outstanding(book.invoices)
    expect(due.total).toBeGreaterThan(0)
    expect(due.overdue).toBeGreaterThan(0)
  })

  it('agrees with itself about budget: spend equals the invoices issued this year', () => {
    const p = budgetPosition(book.invoices, book.account!, '2026-08-01')
    expect(p.spent).toBe(spentThisYear(book.invoices, book.account!))
    expect(p.pct).toBeGreaterThan(0)
    expect(p.left).toBe(Math.round((p.budget - p.spent) * 100) / 100)
  })

  it('spreads the invoice across more than one seller, which is the whole point', () => {
    const current = book.invoices.filter(i => i.kind === 'recurring')
      .sort((a, b) => b.issued.localeCompare(a.issued))[0]
    const sellers = bySeller(book.invoiceLines.filter(l => l.invoice_id === current.id))
    expect(sellers.length).toBeGreaterThan(1)
    expect(Math.round(sellers.reduce((a, r) => a + r.share, 0))).toBe(100)
  })

  it('exports a bill whose lines add to the total it prints', () => {
    const i = book.invoices[0]
    const csv = invoiceCsv(i, book.invoiceLines)
    expect(csv.split('\n')[0]).toMatch(/^Line,Kind,Description/)
    expect(csv).toContain(i.total.toFixed(2))
  })

  it('keeps every cost centre inside a cap somebody set', () => {
    expect(book.centres.length).toBeGreaterThan(0)
    for (const c of book.centres) {
      expect(centreUse(c).pct, `${c.id}`).toBeLessThanOrEqual(100)
    }
  })

  it('has one cost centre close enough to its cap to be worth an alert', () => {
    expect(book.centres.some(c => centreUse(c).pct >= 90)).toBe(true)
  })
})

/* --------------------------------------------------------------- refunds -- */

describe('what the account got back', () => {
  beforeAll(async () => { await signIn(ENTERPRISE.email, ENTERPRISE.password) })
  afterAll(async () => { await signOut() })

  it('sees its own refunds and nobody else\'s', async () => {
    /* The buyer's name is tagged (spec 38 part 8): read through the protected view. */
    const { data } = await supabase.from('refunds_protected').select('id,account_id,customer')
    expect(data!.length).toBeGreaterThan(0)
    expect(data!.every(r => r.account_id === ACCOUNT)).toBe(true)
  })

  it('has something waiting and something the clock ran out on', async () => {
    const book = await loadAccountRefunds(ACCOUNT)
    expect(book.loadError).toBeUndefined()
    expect(book.policy).toBeTruthy()
    expect(book.refunds.some(r => r.state === 'requested')).toBe(true)
    expect(book.refunds.some(r => r.state === 'escalated')).toBe(true)
  })

  it('records why anything escalated did', async () => {
    const book = await loadAccountRefunds(ACCOUNT)
    for (const r of book.refunds.filter(r => r.state === 'escalated')) {
      expect(r.escalated_why, `${r.id}`).toBeTruthy()
    }
  })

  it('cannot decide its own refund — that belongs to the seller', async () => {
    const book = await loadAccountRefunds(ACCOUNT)
    const open = book.refunds.find(r => r.state === 'requested')!
    await supabase.from('refunds')
      .update({ state: 'refunded', refunded: open.amount }).eq('id', open.id)
    const { data } = await supabase.from('refunds').select('state').eq('id', open.id).single()
    expect(data!.state, 'a buyer approved their own refund').toBe('requested')
  })
})

/* -------------------------------------------------- what nobody else sees -- */

describe('isolation from the other consoles', () => {
  afterAll(async () => { await signOut() })

  it('shows a seller nothing of the buyer\'s account', async () => {
    await signIn(PARTNER.email, PARTNER.password)
    const [acct, reqs, inv] = await Promise.all([
      supabase.from('enterprise_accounts').select('id'),
      supabase.from('enterprise_requisitions').select('id'),
      supabase.from('enterprise_invoices').select('id'),
    ])
    expect(acct.data ?? []).toEqual([])
    expect(reqs.data ?? []).toEqual([])
    expect(inv.data ?? []).toEqual([])
    await signOut()
  })

  it('shows the marketplace every account, because somebody has to support them', async () => {
    await signIn(OPERATOR.email, OPERATOR.password)
    const { data } = await supabase.from('enterprise_accounts').select('id')
    expect(data!.length).toBeGreaterThan(1)
    await signOut()
  })
})

/* ---------------------------------------------- deciding, for real, twice -- */

describe('a decision, made and put back', () => {
  let book: AccountBook
  let target: Requisition

  beforeAll(async () => {
    await signIn(ENTERPRISE.email, ENTERPRISE.password)
    book = await loadAccount()
    /* Something the lead may genuinely decide: not theirs, still pending. */
    target = waiting(book.requisitions).find(r => canDecide(r, book.me!, book.policy!).ok)!
    expect(target, 'nothing on the account is decidable by the lead').toBeTruthy()
  })

  afterAll(async () => {
    /* Put the demo account back — as the operator, because `guard_requisition`
       refuses to re-open a decision for the account that made it, which is
       exactly the behaviour the test above relies on. A buyer cannot undo their
       own approval and should not be able to. */
    await signOut()
    await signIn(OPERATOR.email, OPERATOR.password)
    await supabase.from('enterprise_requisitions').update({
      state: 'pending', decided_by: null, decided_on: null, decision_note: null, order_ref: null,
      /* And the hold, which the approval may have set. Leaving it on a pending
         requisition would carry into the next run as a requisition held before
         anybody decided anything. */
      credit_hold: false, credit_note: null, credit_hold_reason: null,
    }).eq('id', target.id)

    /* And the order the approval placed. Clearing `order_ref` without removing
       it is what put twenty copies of this requisition's order in the book —
       every run of this file left one behind, and the old idempotency check
       read the pointer this cleanup had just nulled, so the next run made
       another rather than finding the one already there.
     *
     * The function now asks the orders table instead, and a unique index makes
     * a second one impossible. This still has to go: a pending requisition with
     * an order against it is a purchase nobody approved. */
    const placed = await supabase.from('orders').select('id').eq('requisition_id', target.id)
    for (const o of (placed.data ?? []) as { id: string }[]) {
      await supabase.from('order_items').delete().eq('order_id', o.id)
      await supabase.from('orders').delete().eq('id', o.id)
    }
    await signOut()
  })

  /* Approving *is* ordering — unless the account is past its credit limit, in
     which case approving is approving and the order waits for finance. Both are
     asserted here rather than one, because which happens is a fact about the
     demo account's balance today and not about the code. The demo account is
     currently over its limit, so it is the hold branch that runs; asserting the
     order unconditionally is what this test did, and it started failing the day
     the limits went in — correctly. */
  it('approves it, stamps who decided, and either orders or holds', async () => {
    /* Held when the position says the next approval would be (spec 30: a
       refused band, an overdue invoice, a missing rate, the limit) or this
       one would take it past the limit; before spec 30, over the limit. */
    const c = book.credit
    const over = c
      ? (hasPaying(c) ? c.on_account === 'hold' || wouldBreach(c, Number(target.amount)).breach : isOver(c))
      : false
    const res = await decideRequisition({
      req: target, me: book.me!, policy: book.policy!, approve: true, note: 'Approved for the integration test.',
      currency: book.account!.currency,
    })
    expect(res.ok, res.ok ? '' : res.reason).toBe(true)

    const after = await loadAccount()
    const saved = after.requisitions.find(r => r.id === target.id)!
    expect(saved.state).toBe('approved')
    expect(saved.decided_by).toBe(book.me!.id)
    expect(saved.decided_on).toBeTruthy()

    if (over) {
      expect(res.ok && res.held, 'the account would be held and this was not').toBe(true)
      expect(saved.credit_hold).toBe(true)
      expect(saved.order_ref, 'a held requisition went to the seller').toBeFalsy()
      const { data } = await supabase.from('orders').select('id').eq('requisition_id', target.id)
      expect((data ?? []).length, 'an order exists against a held requisition').toBe(0)
    } else {
      expect(res.ok && res.held, 'this was held on an account with nothing to hold it for').toBeFalsy()
      expect(saved.order_ref, 'approving did not place the order').toBeTruthy()
    }
  })

  it('refuses to re-open what it just decided', async () => {
    const after = await loadAccount()
    const saved = after.requisitions.find(r => r.id === target.id)!
    const res = await decideRequisition({
      req: saved, me: after.me!, policy: after.policy!, approve: false, note: 'changed my mind',
      currency: after.account!.currency,
    })
    expect(res.ok).toBe(false)
    if (!res.ok) expect(res.reason).toMatch(/already approved|not re-openable/i)
  })
})

describe('what the database refuses whatever the screen says', () => {
  let book: AccountBook

  beforeAll(async () => {
    await signIn(ENTERPRISE.email, ENTERPRISE.password)
    book = await loadAccount()
  })

  afterAll(async () => { await signOut() })

  it('will not let the lead approve their own, straight through the API', async () => {
    const mine = waiting(book.requisitions).find(r => r.raised_by === book.me!.id)!
    const { error } = await supabase.from('enterprise_requisitions')
      .update({ state: 'approved' }).eq('id', mine.id)
    expect(error, 'the database allowed a self-approval').toBeTruthy()
    expect(error!.message).toMatch(/separation of duties/i)

    const { data } = await supabase.from('enterprise_requisitions').select('state').eq('id', mine.id).single()
    expect(data!.state).toBe('pending')
  })

  it('will not let a requisition be raised already approved', async () => {
    const { error } = await supabase.from('enterprise_requisitions').insert({
      id: `REQ-TEST-${Date.now()}`, account_id: ACCOUNT, raised_by: book.me!.id,
      raised_on: '2026-08-01', raised_at: 'now', title: 'x', vertical: 'iot',
      cost_centre: 'CC-1000', amount: 10, model: 'oneoff', reason: 'x',
      need: 'none', policy_note: 'x', state: 'approved',
    })
    expect(error).toBeTruthy()
  })

  it('will not let the account write itself a requisition on somebody else\'s', async () => {
    const { error } = await supabase.from('enterprise_requisitions').insert({
      id: `REQ-TEST-${Date.now()}`, account_id: 'ENT-2011', raised_by: book.me!.id,
      raised_on: '2026-08-01', raised_at: 'now', title: 'x', vertical: 'iot',
      cost_centre: null, amount: 10, model: 'oneoff', reason: 'x',
      need: 'none', policy_note: 'x', state: 'pending',
    })
    expect(error, 'a buyer raised a requisition on another company').toBeTruthy()
  })

  it('will not let a colleague who is not the lead change the policy', async () => {
    const notLead = { ...book.me!, role: 'buyer' as const }
    const res = await savePolicy(book.policy!, notLead)
    expect(res.ok).toBe(false)
    if (!res.ok) expect(res.reason).toMatch(/Only the procurement lead/)
  })

  it('lets the lead change the policy and put it back', async () => {
    const original = book.policy!
    const res = await savePolicy({ ...original, threshold: 2500 }, book.me!)
    expect(res.ok, res.ok ? '' : res.reason).toBe(true)

    const after = await loadAccount()
    expect(Number(after.policy!.threshold)).toBe(2500)

    const back = await savePolicy(original, book.me!)
    expect(back.ok).toBe(true)
    const restored = await loadAccount()
    expect(Number(restored.policy!.threshold)).toBe(Number(original.threshold))
  })
})

describe('paying an invoice', () => {
  let attempt: string | null = null

  beforeAll(async () => { await signIn(ENTERPRISE.email, ENTERPRISE.password) })

  /* Spec 38 part 3: a buyer never sets `paid`; a payment does. The attempt
     started here is cancelled afterwards, so the demo keeps its invoice open. */
  afterAll(async () => {
    if (attempt) await supabase.rpc('settle_payment_attempt', { p_attempt: attempt, p_outcome: 'cancelled' })
    await signOut()
  })

  it('cannot be marked paid by the account, and a payment starts at its open amount, once', async () => {
    const book = await loadAccount()
    const open = book.invoices.find(i => i.status === 'open')!
    expect(open, 'the demo account has no unpaid invoice').toBeTruthy()

    await supabase.from('enterprise_invoices').update({ status: 'paid', paid_on: '2026-12-30' }).eq('id', open.id)
    const still = (await loadAccount()).invoices.find(i => i.id === open.id)!
    expect(still.status).toBe('open')

    const { data: links } = await supabase.from('payment_method_markets').select('method_id').eq('market_code', open.market)
    const { data: methods } = await supabase.from('payment_methods').select('id, kind, financed')
    const card = (methods ?? []).find(m => m.kind === 'card' && !m.financed && (links ?? []).some(l => l.method_id === m.id))
    expect(card, 'no card method in the invoice market').toBeTruthy()

    const res = await startInvoicePayment(open, card!.id)
    expect(res.ok, res.ok ? '' : res.reason).toBe(true)
    if (res.ok) {
      attempt = res.value.id
      expect(Number(res.value.amount)).toBe(Number(open.total))
    }
    const again = await startInvoicePayment(open, card!.id)
    expect(again.ok).toBe(false)
  })

  it('refuses to let a buyer rewrite what an invoice says it costs', async () => {
    const book = await loadAccount()
    const any = book.invoices[0]
    await supabase.from('enterprise_invoices')
      .update({ total: 1, recurring: 1, oneoff: 0, tax: 0 }).eq('id', any.id)
    const after = await loadAccount()
    expect(Number(after.invoices.find(i => i.id === any.id)!.total)).toBe(Number(any.total))
  })
})

/* ---------------------------------------------------------------- orders -- */

describe('the orders the account placed', () => {
  let book: AccountBook

  beforeAll(async () => {
    await signIn(ENTERPRISE.email, ENTERPRISE.password)
    book = await loadAccount()
  })

  afterAll(async () => { await signOut() })

  it('sees its own orders and nobody else\'s', async () => {
    const { data } = await supabase.from('orders').select('order_ref,account_id')
    expect(data!.length).toBeGreaterThan(4)
    expect(data!.every(o => o.account_id === ACCOUNT)).toBe(true)
  })

  it('resolves every order reference the approvals screen wrote', async () => {
    const { data } = await supabase.from('orders').select('order_ref')
    const refs = new Set(data!.map(o => o.order_ref))
    const approved = book.requisitions.filter(r => r.state === 'approved' && r.order_ref)
    expect(approved.length).toBeGreaterThan(2)
    for (const r of approved) {
      expect(refs.has(r.order_ref!), `${r.id} points at ${r.order_ref}`).toBe(true)
    }
  })

  it('resolves every order a refund on this account names', async () => {
    const [o, f] = await Promise.all([
      supabase.from('orders').select('order_ref'),
      supabase.from('refunds').select('id,order_ref'),
    ])
    const refs = new Set(o.data!.map(x => x.order_ref))
    for (const r of f.data!) {
      expect(refs.has(r.order_ref), `${r.id} names ${r.order_ref}`).toBe(true)
    }
  })

  it('agrees with the requisition about what it cost', async () => {
    const { data } = await supabase.from('orders').select('order_ref,total,requisition_id')
    for (const o of data!.filter(x => x.requisition_id)) {
      const req = book.requisitions.find(r => r.id === o.requisition_id)!
      expect(Number(o.total), `${o.order_ref}`).toBe(Number(req.amount))
    }
  })

  it('equals the sum of its own items', async () => {
    const [o, i] = await Promise.all([
      supabase.from('orders').select('id,order_ref,total'),
      supabase.from('order_items').select('order_id,price,quantity'),
    ])
    for (const order of o.data!) {
      const sum = i.data!.filter(x => x.order_id === order.id)
        .reduce((a, x) => a + Number(x.price) * x.quantity, 0)
      expect(Math.round(sum * 100) / 100, `${order.order_ref}`).toBe(Number(order.total))
    }
  })

  it('says what went wrong on anything that failed', async () => {
    const { data } = await supabase.from('orders').select('order_ref,failed,failed_reason')
    const failed = data!.filter(o => o.failed)
    expect(failed.length).toBeGreaterThan(0)
    for (const o of failed) expect(o.failed_reason, `${o.order_ref}`).toBeTruthy()
  })

  it('keeps every order somewhere on its own journey', async () => {
    const { data } = await supabase.from('orders').select('order_ref,stage,stages')
    for (const o of data!) {
      expect(o.stage, `${o.order_ref}`).toBeGreaterThanOrEqual(0)
      expect(o.stage, `${o.order_ref}`).toBeLessThan((o.stages as string[]).length)
    }
  })

  /* Found by what the order actually is rather than by `carrier = 'Digital'`.
     That was a sentinel meaning "nothing here ships", written into a column
     that is otherwise the name of a courier — and carriage now lives on the
     part that ships, so the sentinel is gone along with it. `order_part.kind`
     says the same thing as a fact rather than as a spare value. */
  it('puts a provisioned part on a different journey from a shipped one', async () => {
    const { data } = await supabase.from('order_part').select('order_id,kind,state')
    const parts = (data ?? []) as { order_id: string; kind: string; state: string }[]
    const digital = parts.filter(p => p.kind !== 'shipped')
    const shipped = parts.filter(p => p.kind === 'shipped')
    expect(digital.length, 'nothing on this account provisions').toBeGreaterThan(0)
    expect(shipped.length, 'nothing on this account ships').toBeGreaterThan(0)

    /* The two rails share only the states that happen to any part. Nothing
       that provisions is ever in transit, which is the claim the old test was
       making through the carrier column. */
    expect(digital.some(p => p.state === 'in transit' || p.state === 'packed')).toBe(false)
    expect(shipped.some(p => p.state === 'activating' || p.state === 'active')).toBe(false)
  })

  it('cannot be edited by the account that placed it', async () => {
    const { data: before } = await supabase.from('orders').select('id,total').limit(1).single()
    await supabase.from('orders').update({ total: 1 }).eq('id', before!.id)
    const { data: after } = await supabase.from('orders').select('total').eq('id', before!.id).single()
    expect(Number(after!.total)).toBe(Number(before!.total))
  })
})
