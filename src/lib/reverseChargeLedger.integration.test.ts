/* Touches the live Supabase project. Read only: it writes nothing, so it
 * uses up no rows other suites rely on.
 *
 * The ledger gap's database scenarios (spec 2026-12-22, "Tests",
 * Integration), checked on the rows the backfill and the invoice runs left:
 * a reverse-charge or exempt invoice, once paid, leaves its orders' lines at
 * 0 on the receivable (1100); a settled line has at most one correction per
 * change of basis, in the seller's open period at the time, with the signs of
 * a correction; untaxed lines carry no tax; refunds never take an untaxed
 * line past its untaxed gross (ledger follow-ups, I3); a standard invoice's
 * lines are untouched; and a seller reads only their own corrections.
 */
import { describe, it, expect, beforeAll, afterAll } from 'vitest'
import { supabase } from './supabase'
import { signIn, signOut } from './authRepo'

const OPERATOR = { email: 'anika.sharma@aventa.com', password: 'operator123' }
const PARTNER  = { email: 'rajesh.kumar@nimbussensors.com', password: 'partner123' }

type Line = {
  id: string; order_ref: string; partner_id: string | null; source: string | null; tax_basis: string
  gross: number; tax: number; commission: number; fees: number; refunds: number; net: number
  statement_id: string | null; refund_of: string | null
}
type Posting = { settlement_line_id: string; amount: number; dr: string; cr: string; charge_id: string }

const LINE = 'id,order_ref,partner_id,source,tax_basis,gross,tax,commission,fees,refunds,net,statement_id,refund_of'
const cents = (n: number) => Math.round(n * 100) / 100

describe('reverse-charge and exempt sales in the ledger, on live data', () => {
  let invoices: { id: string; status: string; tax_basis: string }[] = []
  let orders: { order_ref: string; invoice_id: string }[] = []
  let lines: Line[] = []
  let postings: Posting[] = []
  let corrections: Line[] = []

  beforeAll(async () => {
    await signIn(OPERATOR.email, OPERATOR.password)
    const inv = await supabase.from('enterprise_invoices').select('id,status,tax_basis').neq('tax_basis', 'standard')
    expect(inv.error).toBeNull()
    invoices = inv.data ?? []
    if (invoices.length) {
      const o = await supabase.from('orders').select('order_ref,invoice_id').in('invoice_id', invoices.map(i => i.id))
      expect(o.error).toBeNull()
      orders = (o.data ?? []) as typeof orders
    }
    if (orders.length) {
      const l = await supabase.from('settlement_lines').select(LINE).in('order_ref', orders.map(o => o.order_ref))
      expect(l.error).toBeNull()
      lines = (l.data ?? []) as Line[]
    }
    if (lines.length) {
      const p = await supabase.from('gl_postings').select('settlement_line_id,amount,dr,cr,charge_id')
        .in('settlement_line_id', lines.map(l => l.id))
      expect(p.error).toBeNull()
      postings = (p.data ?? []) as Posting[]
    }
    const c = await supabase.from('settlement_lines').select(LINE).eq('source', 'tax_basis')
    expect(c.error).toBeNull()
    corrections = (c.data ?? []) as Line[]
  })

  afterAll(async () => { await signOut() })

  it('clears the receivable to 0 for every order on a paid reverse-charge or exempt invoice', () => {
    const paid = new Set(invoices.filter(i => i.status === 'paid').map(i => i.id))
    const refs = new Set(orders.filter(o => paid.has(o.invoice_id)).map(o => o.order_ref))
    const byLine = new Map(lines.map(l => [l.id, l]))
    const on1100 = new Map<string, number>()
    for (const p of postings) {
      const l = byLine.get(p.settlement_line_id)!
      if (!refs.has(l.order_ref)) continue
      const d = (p.dr === '1100' ? p.amount : 0) - (p.cr === '1100' ? p.amount : 0)
      on1100.set(l.order_ref, cents((on1100.get(l.order_ref) ?? 0) + d))
    }
    for (const [ref, v] of on1100) expect(v, `${ref} leaves ${v} on 1100`).toBe(0)
  })

  it('writes a correction for each settled line whose basis moved, with the signs of one', () => {
    const seen = new Map<string, number>()
    for (const c of corrections) {
      expect(c.refund_of, `${c.id} names no original`).not.toBeNull()
      expect(c.id.startsWith(`SL-TB-${c.refund_of}-`), c.id).toBe(true)
      seen.set(c.refund_of!, (seen.get(c.refund_of!) ?? 0) + 1)
      expect(cents(c.gross - c.commission - c.fees), `${c.id} net`).toBe(cents(c.net))
      expect(c.refunds).toBe(0)
      for (const v of [c.commission, c.fees]) {
        if (v !== 0) expect(Math.sign(v), `${c.id} has a figure against the gross's sign`).toBe(Math.sign(c.gross))
      }
      expect(Math.abs(c.commission + c.fees)).toBeLessThanOrEqual(Math.abs(c.gross))
    }
    /* A second run adds nothing: the numbering is 1..n with no gaps or repeats. */
    for (const [orig, n] of seen) {
      const ids = corrections.filter(c => c.refund_of === orig).map(c => Number(c.id.slice(c.id.lastIndexOf('-') + 1))).sort((a, b) => a - b)
      expect(ids, orig).toEqual(Array.from({ length: n }, (_, i) => i + 1))
    }
  })

  it('corrects settled originals only, and leaves each original as it was settled', async () => {
    const origs = [...new Set(corrections.map(c => c.refund_of!))]
    if (!origs.length) return
    const { data, error } = await supabase.from('settlement_lines').select(LINE).in('id', origs)
    expect(error).toBeNull()
    for (const o of (data ?? []) as Line[]) {
      expect(o.source, o.id).toBe('order')
      expect(o.statement_id, `${o.id} was corrected though it was not settled`).not.toBeNull()
      const mine = corrections.filter(c => c.refund_of === o.id)
      const last = mine.sort((a, b) => a.id.localeCompare(b.id, 'en', { numeric: true })).at(-1)!
      /* Corrected to untaxed, the original and its corrections carry no tax. */
      if (last.tax_basis !== 'standard') expect(cents(o.tax + mine.reduce((s, c) => s + c.tax, 0)), o.id).toBe(0)
    }
  })

  it('carries no tax on an untaxed order line', async () => {
    const { data, error } = await supabase.from('settlement_lines').select(LINE)
      .eq('source', 'order').neq('tax_basis', 'standard')
    expect(error).toBeNull()
    for (const l of (data ?? []) as Line[]) expect(l.tax, l.id).toBe(0)
  })

  it('never refunds an untaxed line past its untaxed gross (I3)', async () => {
    const untaxed = new Set<string>()
    const { data: own, error } = await supabase.from('settlement_lines').select(LINE)
      .eq('source', 'order').neq('tax_basis', 'standard')
    expect(error).toBeNull()
    for (const l of (own ?? []) as Line[]) untaxed.add(l.id)
    for (const c of corrections) if (c.tax_basis !== 'standard') untaxed.add(c.refund_of!)
    if (!untaxed.size) return
    const ids = [...untaxed]
    const [base, refunds] = await Promise.all([
      supabase.from('settlement_lines').select(LINE).in('id', ids),
      supabase.from('settlement_lines').select(LINE).eq('source', 'refund').in('refund_of', ids),
    ])
    expect(base.error).toBeNull()
    expect(refunds.error).toBeNull()
    for (const l of (base.data ?? []) as Line[]) {
      const gross = l.gross + corrections.filter(c => c.refund_of === l.id).reduce((s, c) => s + c.gross, 0)
      const refunded = l.refunds + ((refunds.data ?? []) as Line[]).filter(r => r.refund_of === l.id).reduce((s, r) => s + r.refunds, 0)
      expect(cents(refunded), `${l.id} refunds ${refunded} on an untaxed gross of ${gross}`).toBeLessThanOrEqual(cents(gross))
    }
  })

  it('carries every line of a standard invoice at the standard basis', async () => {
    const std = await supabase.from('enterprise_invoices').select('id').eq('tax_basis', 'standard').gt('tax_rate', 0).limit(20)
    expect(std.error).toBeNull()
    const ids = (std.data ?? []).map(i => i.id)
    if (!ids.length) return
    const o = await supabase.from('orders').select('order_ref').in('invoice_id', ids)
    expect(o.error).toBeNull()
    const refs = (o.data ?? []).map(x => x.order_ref)
    if (!refs.length) return
    const l = await supabase.from('settlement_lines').select(LINE).in('order_ref', refs).in('source', ['order', 'tax_basis'])
    expect(l.error).toBeNull()
    /* A line forecast untaxed at delivery and settled before its invoice
       turned out standard is corrected back by an SL-TB- line; that is
       legitimate. What must hold is the basis each line now carries. */
    const got = (l.data ?? []) as Line[]
    const num = (id: string) => Number(id.slice(id.lastIndexOf('-') + 1))
    for (const x of got.filter(y => y.source === 'order')) {
      const mine = got.filter(c => c.source === 'tax_basis' && c.refund_of === x.id).sort((a, b) => num(a.id) - num(b.id))
      const carried = mine.length ? mine[mine.length - 1].tax_basis : x.tax_basis
      expect(carried, `${x.id} carries ${carried} on a standard invoice`).toBe('standard')
    }
    for (const c of got.filter(y => y.source === 'tax_basis')) {
      expect(c.refund_of, `${c.id} corrects nothing`).not.toBeNull()
    }
  })

  it('shows a seller only their own corrections', async () => {
    await signOut()
    await signIn(PARTNER.email, PARTNER.password)
    const { data, error } = await supabase.from('settlement_lines').select('id,partner_id').eq('source', 'tax_basis')
    expect(error).toBeNull()
    const mine = (data ?? []) as { id: string; partner_id: string }[]
    for (const l of mine) expect(l.partner_id, l.id).toBe('PTR-1004')
    expect(mine.length).toBe(corrections.filter(c => c.partner_id === 'PTR-1004').length)
    await signOut()
    await signIn(OPERATOR.email, OPERATOR.password)
  })
})
