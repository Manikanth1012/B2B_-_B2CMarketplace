// Spec 20: the template preview's specimen bill carries the advert pickAdvert
// would choose, and keeps its old behaviour while bill_adverts is missing.
import { beforeEach, describe, expect, it, vi } from 'vitest'

const db = vi.hoisted(() => ({
  tables: {} as Record<string, unknown[]>,
  errors: {} as Record<string, { message: string; code: string }>,
  rpcCalls: [] as Record<string, unknown>[],
}))

vi.mock('./supabase', () => {
  const builder = (table: string) => {
    const result = () => db.errors[table]
      ? { data: null, error: db.errors[table] }
      : { data: db.tables[table] ?? [], error: null }
    const b: Record<string, unknown> = {}
    for (const m of ['select', 'order', 'eq', 'in', 'limit']) b[m] = () => b
    b.insert = () => Promise.resolve({ data: null, error: null })
    b.maybeSingle = () => Promise.resolve({ data: (db.tables[table] ?? [])[0] ?? null, error: null })
    b.then = (ok: (v: unknown) => unknown, bad: (e: unknown) => unknown) => Promise.resolve(result()).then(ok, bad)
    return b
  }
  /* pick_bill_advert, answered by its TypeScript mirror over the fixture
     tables, so the test proves the preview asks the database the question. */
  const rpc = async (name: string, args: Record<string, unknown>) => {
    db.rpcCalls.push({ name, ...args })
    if (db.errors[name]) return { data: null, error: db.errors[name] }
    if (name === 'save_template') return { data: { id: (args.p_template as { id: string }).id }, error: null }
    const { pickAdvert } = await import('./billTemplate')
    const pick = pickAdvert({
      market: args.p_market as string, audience: args.p_audience as 'consumer', on: args.p_on as string,
      kind: args.p_kind as string, overdue: args.p_overdue as boolean,
    }, (db.tables.bill_adverts ?? []) as never, (db.tables.operator_banners ?? []) as never)
    return { data: pick ? [{ ...pick.banner, advert_id: pick.placement.id }] : [], error: null }
  }
  return { supabase: { from: (t: string) => builder(t), rpc } }
})

import { loadBillTemplates, saveTemplate } from './billTemplateRepo'

const iso = (d: Date) => `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`
const future = iso(new Date(Date.now() + 40 * 86_400_000))

const banner = (id: string, title: string) => ({
  id, name: title, title, subtitle: null, cta: 'See', accent: null, image_url: `https://example.invalid/${id}.png`,
  alt: `${title} picture`, status: 'live', starts_at: null, ends_at: null, audience: 'consumer',
})

beforeEach(() => {
  db.errors = {}
  db.rpcCalls = []
  db.tables = {
    invoice_sections: [{ id: 'advert', label: 'Advert', note: '', locked: false, rule: 'optional', audiences: ['consumer'], sort_order: 1 }],
    invoice_templates: [], invoice_template_sections: [], invoice_template_assignments: [], invoice_issuer: [],
    markets: [{ code: 'IN', sort_order: 1, tax_label: 'GST' }],
    consumer_bills: [{ id: 'B-1', period: 'November 2026', issued: '01 Nov 2026', due: future, total: 100, tax: 18,
      status: 'open', currency: 'INR', market: 'IN' }],
    operator_banners: [banner('bn-1', 'First live banner'), banner('bn-2', 'Placed banner')],
    bill_adverts: [
      { id: 'BAD-1', banner_id: 'bn-2', market: 'IN', audience: 'consumer', starts_on: '2026-01-01', ends_on: null,
        priority: 70, enabled: true, note: '' },
      { id: 'BAD-2', banner_id: 'bn-1', market: null, audience: 'consumer', starts_on: '2026-01-01', ends_on: null,
        priority: 10, enabled: true, note: '' },
    ],
  }
})

describe('the preview advert', () => {
  it('is the placement pick_bill_advert chooses for the specimen bill, with the banner picture', async () => {
    const book = await loadBillTemplates()
    expect(db.rpcCalls).toContainEqual({
      name: 'pick_bill_advert', p_market: 'IN', p_audience: 'consumer', p_on: '2026-11-01', p_kind: 'bill', p_overdue: false,
    })
    expect(book.advertsState).toBe('ready')
    expect(book.rulesReady).toBe(true)
    expect(book.samples.consumer?.advert).toMatchObject({
      title: 'Placed banner', image_url: 'https://example.invalid/bn-2.png', alt: 'Placed banner picture',
    })
  })

  it('is nothing on an overdue bill, and says why', async () => {
    db.tables.consumer_bills = [{ ...(db.tables.consumer_bills[0] as object), due: '01 Jan 2020' }]
    const book = await loadBillTemplates()
    expect(book.samples.consumer?.advert).toBeNull()
    expect(book.samples.consumer?.advertWhy).toMatch(/overdue/)
  })

  it('is nothing when the placement is paused', async () => {
    db.tables.bill_adverts = db.tables.bill_adverts.map(a => ({ ...(a as object), enabled: false }))
    const book = await loadBillTemplates()
    expect(book.samples.consumer?.advert).toBeNull()
  })

  it('answers from the mirror when the table is there and the function is not', async () => {
    db.errors.pick_bill_advert = { message: 'Could not find the function public.pick_bill_advert', code: 'PGRST202' }
    const book = await loadBillTemplates()
    expect(book.samples.consumer?.advert?.title).toBe('Placed banner')
  })

  it('keeps the old behaviour without the migration', async () => {
    db.errors.pick_bill_advert = { message: 'Could not find the function public.pick_bill_advert', code: 'PGRST202' }
    db.errors.bill_adverts = { message: 'relation "public.bill_adverts" does not exist', code: '42P01' }
    db.tables.invoice_sections = [{ id: 'advert', label: 'Advert', note: '', locked: false, audiences: ['consumer'], sort_order: 1 }]
    const book = await loadBillTemplates()
    expect(book.advertsState).toBe('missing')
    expect(book.rulesReady).toBe(false)
    expect(book.loadError).toBeUndefined()
    expect(book.samples.consumer?.advert?.title).toBe('First live banner')
  })
})

describe('saving a template', () => {
  const draft = {
    name: 'Probe', audience: 'consumer' as const, doc_title: 'Bill', accent: '#000000', note: '', numbering: 'P-{SEQ}',
    next_seq: 1, date_format: 'DD MMM YYYY', tax_label: 'Tax', rounding: 'Half up', language: 'English', logo: true,
    show_order_lines: true, remittance: '', footer: '',
  }
  const all = [{ id: 'tax', label: 'Tax', note: '', locked: true, rule: 'statutory' as const, audiences: ['consumer' as const], sort_order: 1 }]

  it('writes the template and its sections in one save_template call', async () => {
    const r = await saveTemplate({ id: 'BT-X', draft, ids: ['tax'], actor: 'A', all })
    expect(r.ok).toBe(true)
    const call = db.rpcCalls.find(c => c.name === 'save_template')!
    expect(call.p_sections).toEqual(['tax'])
    expect(call.p_template).toMatchObject({ id: 'BT-X', name: 'Probe', audience: 'consumer' })
  })

  it('passes the database refusal of a missing mandatory section through as a sentence', async () => {
    db.errors.save_template = { code: '23514', message: 'Probe must carry Support and contact: mandatory on every template offered its audience. Add it, or make it optional on the Sections tab.' }
    const r = await saveTemplate({ id: 'BT-X', draft, ids: ['tax'], actor: 'A', all })
    expect(r).toEqual({ ok: false, reason: db.errors.save_template.message })
  })
})
