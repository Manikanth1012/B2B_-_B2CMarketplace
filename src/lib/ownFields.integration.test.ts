/* Touches the live Supabase project, read and refuse only: every write here
   is one the database must refuse, so nothing is changed (spec 38 part 4,
   review M11). Before 20261231100000 is applied it warns and passes. */
import { describe, it, expect, beforeAll, afterAll } from 'vitest'
import { supabase } from './supabase'
import { signIn, signOut } from './authRepo'

const CONSUMER = { email: 'priya.raman@example.com', password: 'demo1234' }
const PARTNER = { email: 'rajesh.kumar@nimbussensors.com', password: 'partner123' }
const NONE = '00000000-0000-0000-0000-000000000000'

let applied = true
const refused = (e: { code?: string; message?: string } | null) =>
  !!e && (e.code === '42501' || /permission denied|row-level security|not yours|order it was bought in/i.test(e.message ?? ''))

beforeAll(async () => {
  await signIn(CONSUMER.email, CONSUMER.password)
  const probe = await supabase.rpc('cancel_my_subscription', { p_id: NONE })
  applied = !/could not find the function|schema cache/i.test(probe.error?.message ?? '')
  if (!applied) console.warn('ownFields.integration: 20261231100000 is not applied; the cases are skipped.')
})
afterAll(async () => { await signOut() })

describe('a shopper writes only their own fields', () => {
  it('a subscription price or status, and the profile market, are refused', async () => {
    if (!applied) return
    const { data: subs } = await supabase.from('subscriptions').select('id').eq('status', 'active').limit(1)
    const s = (subs ?? [])[0] as { id: string } | undefined
    if (s) {
      expect(refused((await supabase.from('subscriptions').update({ price: 1 }).eq('id', s.id)).error)).toBe(true)
      expect(refused((await supabase.from('subscriptions').update({ status: 'cancelled' }).eq('id', s.id)).error)).toBe(true)
    }
    expect(refused((await supabase.from('consumer_profile').update({ market: 'KE' }).eq('market', 'ZZ')).error)).toBe(true)
  })

  it('a subscription with no order of theirs is refused', async () => {
    if (!applied) return
    const { error } = await supabase.from('subscriptions').insert({
      product_id: 'SKU-3001', product_name: 'x', status: 'active', auto_renew: true, price: 1, currency: 'INR', ref: 'ORD-ZZ-NO-ORDER',
    })
    expect(refused(error)).toBe(true)
  })
})

describe('a seller writes only its own fields', () => {
  beforeAll(async () => { await signOut(); await signIn(PARTNER.email, PARTNER.password) })

  it('its status and plan are refused, and so is set_partner_status', async () => {
    if (!applied) return
    expect(refused((await supabase.from('partners').update({ status: 'live' }).eq('id', 'PTR-ZZ')).error)).toBe(true)
    expect(refused((await supabase.from('partners').update({ plan_id: 'X' }).eq('id', 'PTR-ZZ')).error)).toBe(true)
    expect(refused((await supabase.rpc('set_partner_status', { p_partner: 'PTR-ZZ', p_status: 'live', p_reason: 'probe' })).error)).toBe(true)
  })
})
