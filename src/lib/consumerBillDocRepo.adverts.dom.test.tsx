// Spec 20: a real customer bill carries the advert pick_bill_advert chooses
// for it, and falls back to the first live banner while the function is
// missing. The business invoice asks the same question for 'enterprise'.
import { beforeEach, describe, expect, it, vi } from 'vitest'

const db = vi.hoisted(() => ({
  tables: {} as Record<string, unknown[]>,
  rpcError: null as { message: string; code: string } | null,
  calls: [] as Record<string, unknown>[],
}))

vi.mock('./supabase', () => {
  const builder = (table: string) => {
    const b: Record<string, unknown> = {}
    for (const m of ['select', 'order', 'eq', 'in', 'limit']) b[m] = () => b
    b.maybeSingle = () => Promise.resolve({ data: (db.tables[table] ?? [])[0] ?? null, error: null })
    b.then = (ok: (v: unknown) => unknown, bad: (e: unknown) => unknown) =>
      Promise.resolve({ data: db.tables[table] ?? [], error: null }).then(ok, bad)
    return b
  }
  const rpc = async (name: string, args: Record<string, unknown>) => {
    db.calls.push({ name, ...args })
    if (db.rpcError) return { data: null, error: db.rpcError }
    const { pickAdvert } = await import('./billTemplate')
    const pick = pickAdvert({
      market: args.p_market as string, audience: args.p_audience as 'consumer', on: args.p_on as string,
      kind: args.p_kind as string, overdue: args.p_overdue as boolean,
    }, (db.tables.bill_adverts ?? []) as never, (db.tables.operator_banners ?? []) as never)
    return { data: pick ? [pick.banner] : [], error: null }
  }
  return { supabase: { from: (t: string) => builder(t), rpc } }
})

import { loadBillBook } from './consumerBillDocRepo'
import { factsFor } from './consumerBillDoc'
import { pickBillAdvert } from './billAdvertRepo'
import { advertQueryFor } from './billTemplate'
import { invoiceFacts } from './documentFacts'
import type { InvoiceRow } from './documentFacts'
import type { ConsumerBill } from '../types'

const bill = (over: Partial<ConsumerBill> = {}): ConsumerBill => ({
  id: 'B-1', period: 'November 2026', issued: '01 Nov 2026', due: '2099-01-01', plan_charge: 100, subscriptions: 0,
  oneoff: 0, tax_rate: 18, tax: 18, total: 118, status: 'open', paid_on: null, pages: 1, market: 'IN', currency: 'INR', ...over,
})

beforeEach(() => {
  db.rpcError = null
  db.calls = []
  db.tables = {
    public_banners: [{ id: 'bn-1', title: 'First live banner', subtitle: null, cta: 'See', accent: null }],
    operator_banners: [{ id: 'bn-2', title: 'Placed banner', subtitle: null, cta: 'See', accent: null,
      image_url: 'https://example.invalid/2.png', alt: 'Placed', status: 'live', starts_at: null, ends_at: null }],
    bill_adverts: [{ id: 'BAD-1', banner_id: 'bn-2', market: 'IN', audience: 'consumer', starts_on: '2026-01-01',
      ends_on: null, priority: 50, enabled: true, note: '' }],
  }
})

describe('a customer bill', () => {
  it('asks pick_bill_advert with its market, issue date and overdue flag, and prints the answer', async () => {
    const b = bill()
    const book = await loadBillBook([b])
    /* `pii_mask` is the one-off probe for the protected views (spec 25). */
    expect(db.calls.filter(c => c.name !== 'pii_mask')).toEqual([{
      name: 'pick_bill_advert', p_market: 'IN', p_audience: 'consumer', p_on: '2026-11-01', p_kind: 'bill', p_overdue: false,
    }])
    expect(factsFor(b, book).advert).toMatchObject({ title: 'Placed banner', image_url: 'https://example.invalid/2.png' })
  })

  it('carries nothing when the placement is paused', async () => {
    db.tables.bill_adverts = [{ ...(db.tables.bill_adverts[0] as object), enabled: false }]
    const b = bill()
    expect(factsFor(b, await loadBillBook([b])).advert).toBeNull()
  })

  it('carries nothing when it is overdue, and says why', async () => {
    const b = bill({ due: '01 Jan 2020' })
    const facts = factsFor(b, await loadBillBook([b]))
    expect(db.calls[0]).toMatchObject({ p_overdue: true })
    expect(facts.advert).toBeNull()
    expect(facts.advertWhy).toMatch(/overdue/)
  })

  it('falls back to the first live banner when the function is missing', async () => {
    db.rpcError = { message: 'Could not find the function public.pick_bill_advert in the schema cache', code: 'PGRST202' }
    const b = bill()
    expect(factsFor(b, await loadBillBook([b])).advert?.title).toBe('First live banner')
  })
})

describe('a business invoice', () => {
  const inv = { id: 'INV-1', account_id: 'ENT-1', period: 'Nov', issued: '2026-11-03', due: '2099-01-01', recurring: 0,
    oneoff: 0, tax_rate: 0, tax: 0, total: 0, status: 'open', po_ref: null, currency: 'INR', market: 'IN' }

  it('asks for an enterprise placement and prints it', async () => {
    db.tables.bill_adverts = [{ ...(db.tables.bill_adverts[0] as object), audience: 'enterprise' }]
    const pick = await pickBillAdvert(advertQueryFor(inv, 'enterprise', 'invoice', '2026-12-01'))
    expect(db.calls[0]).toMatchObject({ p_audience: 'enterprise', p_kind: 'invoice', p_on: '2026-11-03' })
    expect(pick.source === 'placements' && pick.advert?.title).toBe('Placed banner')
    const facts = invoiceFacts(inv as InvoiceRow, [], {
      issuer: null, account: null, template: null, advert: pick.source === 'placements' ? pick.advert : null,
    })
    expect(facts.advert?.title).toBe('Placed banner')
  })

  it('prints none without the function, as before', async () => {
    db.rpcError = { message: 'function public.pick_bill_advert does not exist', code: '42883' }
    expect(await pickBillAdvert(advertQueryFor(inv, 'enterprise', 'invoice', '2026-12-01'))).toEqual({ source: 'legacy' })
    expect(invoiceFacts(inv as InvoiceRow, [], { issuer: null, account: null, template: null }).advert).toBeNull()
  })
})
