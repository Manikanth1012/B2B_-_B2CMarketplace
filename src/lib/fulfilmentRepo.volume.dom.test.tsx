/* The commission-tier read is bounded: this year's orders, filtered on the
   server; their lines only; no order parts. And it never throws.
   A .dom.test file because it mocks ./supabase: the plain lib unit suite may
   not reach the client at all (pureModules.test.ts). */
import { describe, expect, it, vi } from 'vitest'

const calls = vi.hoisted(() => ({ log: [] as string[], fail: null as string | null }))
vi.mock('./supabase', () => {
  const from = (table: string) => {
    const b: Record<string, unknown> = {}
    const result = () => {
      if (calls.fail === table) return { data: null, error: { message: `${table} refused` } }
      if (table === 'orders') return { data: [{ id: 'O1', status: 'placed', currency: 'USD', created_at: '2026-11-01', stages: [] }], error: null }
      if (table === 'products') return { data: [{ id: 'P' }], error: null }
      return { data: [{ order_id: 'O1', product_id: 'P', product_name: 'P', price: 5, quantity: 2 }], error: null }
    }
    for (const m of ['select', 'eq', 'gte', 'in']) {
      b[m] = (...a: unknown[]) => { calls.log.push(`${table}.${m}(${a.map(x => JSON.stringify(x)).join(',')})`); return b }
    }
    b.then = (ok: (r: unknown) => unknown) => Promise.resolve(result()).then(ok)
    return b
  }
  return { supabase: { from } }
})

import { loadSellerVolume } from './fulfilmentRepo'

describe('loadSellerVolume', () => {
  it('reads only the trailing year of orders, filtered on the server, and no parts', async () => {
    calls.log = []; calls.fail = null
    const b = await loadSellerVolume('PTR-1', new Date('2026-12-01T00:00:00Z'))
    expect(calls.log).toContain('orders.gte("created_at","2025-12-01T00:00:00.000Z")')
    expect(calls.log.some(c => c.startsWith('order_part'))).toBe(false)
    expect(calls.log).toContain('order_items.in("order_id",["O1"])')
    expect(b.loadError).toBeUndefined()
    expect(b.lines).toEqual([{ order_id: 'O1', product_id: 'P', product_name: 'P', price: 5, quantity: 2, fulfil: null }])
  })

  it('reports a failed lines read as an error, never as no sales', async () => {
    calls.log = []; calls.fail = 'order_items'
    const b = await loadSellerVolume('PTR-1')
    expect(b.loadError).toMatch(/order lines did not load \(order_items refused\)/)
  })

  it('reports a failed orders read as an error', async () => {
    calls.log = []; calls.fail = 'orders'
    expect((await loadSellerVolume('PTR-1')).loadError).toMatch(/orders did not load/)
  })
})
