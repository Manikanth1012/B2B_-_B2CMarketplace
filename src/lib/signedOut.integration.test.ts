/* Spec 38 part 1 against the live project, signed out (the anon key and no
   session). Run after 20261229100000 is applied: before it, the closed
   functions still answer anon. Every call here is chosen to change nothing
   even where it is allowed: a reference, id or product that does not exist. */
import { describe, it, expect, beforeAll } from 'vitest'
import { supabase } from './supabase'
import { signOut } from './authRepo'

const ZERO = '00000000-0000-0000-0000-000000000000'
/* 42501 is PostgreSQL's refusal; PGRST202 is PostgREST not offering the function at all. */
const refused = (code: string | undefined) => code === '42501' || code === 'PGRST202'

describe('signed out, after spec 38 part 1', () => {
  beforeAll(async () => { await signOut() }, 30000)

  it('is refused every operator function SEC-03 named', async () => {
    const calls: [string, Record<string, unknown>][] = [
      ['set_channel_secret', { p_channel: 'ZZ999', p_secret: 'zz' }],
      ['com_send', { p_id: 'ZZ999' }],
      ['com_poll', { p_id: 'ZZ999' }],
      ['push_to_com', { p_order_ref: 'ORD-ZZ999' }],
      ['com_context', { p_item: ZERO }],
      ['com_payload', { p_item: ZERO }],
      ['release_number', { p_id: 'ZZ999', p_why: 'signed-out test' }],
      ['receive_units', { p_product: 'ZZ999', p_warehouse: 'ZZ999', p_qty: 1 }],
      ['despatch_units', { p_order_item: ZERO }],
      ['has_capability', { p_capability: 'integrations', p_level: 'read' }],
      ['contract_in_force', { p_account: 'ENT-2007' }],
    ]
    for (const [fn, args] of calls) {
      const { error } = await supabase.rpc(fn, args)
      expect(refused(error?.code), `${fn} answered anon (${error?.code ?? 'no error'})`).toBe(true)
    }
  }, 60000)

  it('can still run what the signed-out pages call', async () => {
    const reg = await supabase.rpc('email_is_registered', { p_email: 'nobody@zz999.invalid' })
    expect(reg.error, reg.error?.message).toBeNull()
    /* Refused for not matching, never for permission. */
    const resume = await supabase.rpc('resume_application', { p_ref: 'ZZ999', p_code: 'ZZ999' })
    expect(refused(resume.error?.code), resume.error?.message).toBe(false)
    const docs = await supabase.rpc('application_requirement_documents', { p_ref: 'ZZ999', p_code: 'ZZ999' })
    expect(refused(docs.error?.code), docs.error?.message).toBe(false)
  }, 30000)

  it('still reads the storefront', async () => {
    const { error } = await supabase.from('products').select('id').limit(1)
    expect(error, error?.message).toBeNull()
  }, 30000)
})
