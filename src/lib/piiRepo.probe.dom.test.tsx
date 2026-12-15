/* Spec 25, graceful degradation: before 20261215100000 there is no pii_mask,
   so every screen reads the base table exactly as before; after it, the
   protected view. The question is asked once per session. */
import { beforeEach, describe, expect, it, vi } from 'vitest'

const db = vi.hoisted(() => ({ rpc: vi.fn() }))
vi.mock('./supabase', () => ({ supabase: { rpc: db.rpc } }))

import { piiSource, resetPiiProbe, loadDataProtection } from './piiRepo'

beforeEach(() => { resetPiiProbe(); db.rpc.mockReset() })

describe('where a tagged table is read from', () => {
  it('is the base table while the database cannot mask', async () => {
    db.rpc.mockResolvedValue({ data: null, error: { code: 'PGRST202', message: 'Could not find the function public.pii_mask' } })
    expect(await piiSource('orders')).toBe('orders')
    expect(await piiSource('consumer_profile')).toBe('consumer_profile')
    expect(db.rpc).toHaveBeenCalledTimes(1)
  })

  it('is the protected view once it can', async () => {
    db.rpc.mockResolvedValue({ data: '[hidden]', error: null })
    expect(await piiSource('orders')).toBe('orders_protected')
    expect(await piiSource('partner_bank')).toBe('partner_bank_protected')
    expect(db.rpc).toHaveBeenCalledTimes(1)
  })

  it('falls back to the base table when the client has no rpc at all (and asks again after a network failure)', async () => {
    db.rpc.mockRejectedValueOnce(new Error('offline'))
    expect(await piiSource('orders')).toBe('orders')
    db.rpc.mockResolvedValueOnce({ data: null, error: { code: '', message: 'Failed to fetch' } })
    expect(await piiSource('orders')).toBe('orders')
    db.rpc.mockResolvedValueOnce({ data: '[hidden]', error: null })
    expect(await piiSource('orders')).toBe('orders_protected')
  })
})

describe('the Data protection screen before the migration', () => {
  it('says it is not available rather than failing', async () => {
    const missing = { data: null, error: { code: 'PGRST205', message: "Could not find the table 'public.pii_tables'" } }
    const builder = () => {
      const b: Record<string, unknown> = {}
      for (const m of ['select', 'order', 'limit']) b[m] = () => b
      b.then = (ok: (v: unknown) => unknown) => Promise.resolve(missing).then(ok)
      return b
    }
    vi.doMock('./supabase', () => ({ supabase: { rpc: db.rpc, from: builder } }))
    vi.resetModules()
    const fresh = await import('./piiRepo')
    expect((await fresh.loadDataProtection()).available).toBe(false)
    expect(loadDataProtection).toBeTypeOf('function')
  })
})
