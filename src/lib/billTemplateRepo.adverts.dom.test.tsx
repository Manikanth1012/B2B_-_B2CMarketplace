// Spec 20: the template preview's specimen bill carries the advert pickAdvert
// would choose, and keeps its old behaviour while bill_adverts is missing.
import { beforeEach, describe, expect, it, vi } from 'vitest'

const db = vi.hoisted(() => ({
  tables: {} as Record<string, unknown[]>,
  errors: {} as Record<string, { message: string; code: string }>,
}))

vi.mock('./supabase', () => {
  const builder = (table: string) => {
    const result = () => db.errors[table]
      ? { data: null, error: db.errors[table] }
      : { data: db.tables[table] ?? [], error: null }
    const b: Record<string, unknown> = {}
    for (const m of ['select', 'order', 'eq', 'in', 'limit']) b[m] = () => b
    b.maybeSingle = () => Promise.resolve({ data: (db.tables[table] ?? [])[0] ?? null, error: null })
    b.then = (ok: (v: unknown) => unknown, bad: (e: unknown) => unknown) => Promise.resolve(result()).then(ok, bad)
    return b
  }
  return { supabase: { from: (t: string) => builder(t), rpc: vi.fn() } }
})

import { loadBillTemplates } from './billTemplateRepo'

const iso = (d: Date) => `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`
const today = iso(new Date())
const future = iso(new Date(Date.now() + 40 * 86_400_000))

const banner = (id: string, title: string) => ({
  id, name: title, title, subtitle: null, cta: 'See', accent: null, image_url: `https://example.invalid/${id}.png`,
  alt: `${title} picture`, status: 'live', starts_at: null, ends_at: null, audience: 'consumer',
})

beforeEach(() => {
  db.errors = {}
  db.tables = {
    invoice_sections: [{ id: 'advert', label: 'Advert', note: '', locked: false, rule: 'optional', audiences: ['consumer'], sort_order: 1 }],
    invoice_templates: [], invoice_template_sections: [], invoice_template_assignments: [], invoice_issuer: [],
    markets: [{ code: 'IN', sort_order: 1, tax_label: 'GST' }],
    consumer_bills: [{ id: 'B-1', period: 'November 2026', issued: '01 Nov 2026', due: future, total: 100, tax: 18,
      status: 'open', currency: 'INR', market: 'IN' }],
    operator_banners: [banner('bn-1', 'First live banner'), banner('bn-2', 'Placed banner')],
    bill_adverts: [
      { id: 'BAD-1', banner_id: 'bn-2', market: 'IN', audience: 'consumer', starts_on: today, ends_on: null,
        priority: 70, enabled: true, note: '' },
      { id: 'BAD-2', banner_id: 'bn-1', market: null, audience: 'consumer', starts_on: today, ends_on: null,
        priority: 10, enabled: true, note: '' },
    ],
  }
})

describe('the preview advert', () => {
  it('is the placement pickAdvert chooses, with the banner picture', async () => {
    const book = await loadBillTemplates()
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

  it('is nothing when no placement is running', async () => {
    db.tables.bill_adverts = []
    const book = await loadBillTemplates()
    expect(book.samples.consumer?.advert).toBeNull()
  })

  it('keeps the old behaviour without the migration', async () => {
    db.errors.bill_adverts = { message: 'relation "public.bill_adverts" does not exist', code: '42P01' }
    db.tables.invoice_sections = [{ id: 'advert', label: 'Advert', note: '', locked: false, audiences: ['consumer'], sort_order: 1 }]
    const book = await loadBillTemplates()
    expect(book.advertsState).toBe('missing')
    expect(book.rulesReady).toBe(false)
    expect(book.loadError).toBeUndefined()
    expect(book.samples.consumer?.advert?.title).toBe('First live banner')
  })
})
