// Spec 20, fix round 1: a banner placed on bills is not deleted; the operator
// is told to pause or end it instead, whether the placement is seen first or
// the database's foreign key refuses the delete.
import { beforeEach, describe, expect, it, vi } from 'vitest'

const db = vi.hoisted(() => ({
  tables: {} as Record<string, unknown[]>,
  errors: {} as Record<string, { message: string; code?: string } | undefined>,
  deleteError: null as { message: string; code?: string } | null,
  deleted: [] as string[],
  audited: 0,
}))

vi.mock('./supabase', () => {
  const builder = (table: string) => {
    const b: Record<string, unknown> = {}
    let deleting = false
    for (const m of ['select', 'order', 'limit']) b[m] = () => b
    b.eq = (_c: string, v: string) => {
      if (deleting) {
        if (!db.deleteError) db.deleted.push(v)
        return Promise.resolve({ data: null, error: db.deleteError })
      }
      return b
    }
    b.delete = () => { deleting = true; return b }
    b.insert = () => { db.audited++; return Promise.resolve({ data: null, error: null }) }
    b.then = (ok: (v: unknown) => unknown, bad: (e: unknown) => unknown) =>
      Promise.resolve(db.errors[table] ? { data: null, error: db.errors[table] } : { data: db.tables[table] ?? [], error: null })
        .then(ok, bad)
    return b
  }
  /* The audit entry is log_event since spec 38 part 6. */
  return { supabase: { from: (t: string) => builder(t), rpc: async () => { db.audited++; return { data: 'AUD-1', error: null } } } }
})

import { deleteBanner, PLACED_ON_BILLS } from './bannerRepo'

beforeEach(() => {
  db.errors = {}
  db.deleteError = null
  db.deleted = []
  db.audited = 0
  db.tables = {
    operator_banners: [{ id: 'bn-9', title: 'Never ran', name: null, impressions: 0, status: 'draft' }],
    banner_slots: [],
    bill_adverts: [],
  }
})

describe('deleting a banner', () => {
  it('deletes one that never ran and is placed on no bill', async () => {
    expect((await deleteBanner({ id: 'bn-9', actor: 'A' })).ok).toBe(true)
    expect(db.deleted).toEqual(['bn-9'])
  })

  it('refuses one placed on bills, without trying the delete', async () => {
    db.tables.bill_adverts = [{ id: 'BAD-1' }]
    expect(await deleteBanner({ id: 'bn-9', actor: 'A' })).toEqual({ ok: false, reason: PLACED_ON_BILLS })
    expect(PLACED_ON_BILLS).toBe('This banner is placed on bills — pause or end it instead.')
    expect(db.deleted).toEqual([])
    expect(db.audited).toBe(0)
  })

  it('says the same when the foreign key refuses it', async () => {
    db.deleteError = { code: '23503', message: 'update or delete on table "operator_banners" violates foreign key constraint "bill_adverts_banner_id_fkey" on table "bill_adverts"' }
    expect(await deleteBanner({ id: 'bn-9', actor: 'A' })).toEqual({ ok: false, reason: PLACED_ON_BILLS })
  })

  it('carries on as before when bill_adverts does not exist yet', async () => {
    db.errors.bill_adverts = { message: 'relation "public.bill_adverts" does not exist', code: '42P01' }
    expect((await deleteBanner({ id: 'bn-9', actor: 'A' })).ok).toBe(true)
  })
})
