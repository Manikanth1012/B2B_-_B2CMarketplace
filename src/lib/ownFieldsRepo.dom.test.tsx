import { afterEach, describe, expect, it, vi } from 'vitest'

/* Spec 38 part 4 from the browser: each call names its function and passes
   only ids and the shopper's or operator's choice, never a price, a date or
   a status the server works out. */
const hoisted = vi.hoisted(() => ({
  rpcs: [] as { fn: string; args: Record<string, unknown> }[],
  answers: [] as { data: unknown; error: unknown }[],
  tables: [] as { table: string; op: string; value?: unknown }[],
  rows: {} as Record<string, unknown>,
}))
vi.mock('./supabase', () => {
  const chain = (table: string) => {
    const q: Record<string, unknown> = {}
    const done = () => Promise.resolve({ data: hoisted.rows[table] ?? null, error: null })
    for (const k of ['eq', 'in', 'is', 'neq', 'order']) q[k] = () => q
    q.select = () => q
    q.maybeSingle = done
    q.single = done
    q.then = (ok: (v: unknown) => unknown) => done().then(ok)
    q.update = (value: unknown) => { hoisted.tables.push({ table, op: 'update', value }); return q }
    q.insert = (value: unknown) => { hoisted.tables.push({ table, op: 'insert', value }); return Promise.resolve({ error: null }) }
    return q
  }
  return {
    supabase: {
      from: (table: string) => chain(table),
      rpc: (fn: string, args: Record<string, unknown>) => {
        hoisted.rpcs.push({ fn, args })
        return Promise.resolve(hoisted.answers.shift() ?? { data: null, error: null })
      },
    },
  }
})

import {
  cancelMySubscription, pauseMySubscription, resumeMySubscription, discardUnpaidSubscriptions,
  changeMyMarket, requestAccountClosure, cancelAccountClosure, setPartnerStatus, BEFORE_PART_4,
} from './ownFieldsRepo'
import { setApplicationStatus } from './devPortalRepo'
import { movePartner } from './partnerRepo'

afterEach(() => { hoisted.rpcs.length = 0; hoisted.answers.length = 0; hoisted.tables.length = 0; hoisted.rows = {} })

describe('ownFieldsRepo', () => {
  it('names each function and passes only ids and choices', async () => {
    await cancelMySubscription('S1')
    await pauseMySubscription('S1', '2027-02-01')
    await resumeMySubscription('S1')
    await discardUnpaidSubscriptions(['ORD-1', 'ORD-2'])
    await changeMyMarket('KE')
    await requestAccountClosure('Too expensive')
    await cancelAccountClosure()
    await setPartnerStatus('PTR-1', 'suspended', 'SLA breaches')
    expect(hoisted.rpcs).toEqual([
      { fn: 'cancel_my_subscription', args: { p_id: 'S1' } },
      { fn: 'pause_my_subscription', args: { p_id: 'S1', p_resumes: '2027-02-01' } },
      { fn: 'resume_my_subscription', args: { p_id: 'S1' } },
      { fn: 'discard_unpaid_subscriptions', args: { p_refs: ['ORD-1', 'ORD-2'] } },
      { fn: 'change_my_market', args: { p_market: 'KE' } },
      { fn: 'request_account_closure', args: { p_reason: 'Too expensive' } },
      { fn: 'cancel_account_closure', args: {} },
      { fn: 'set_partner_status', args: { p_partner: 'PTR-1', p_status: 'suspended', p_reason: 'SLA breaches' } },
    ])
  })

  it("answers the server's value, its refusal in words, or the migration to apply", async () => {
    hoisted.answers.push({ data: { requested: '2026-12-31', effective: '2027-01-30', already: false }, error: null })
    expect(await requestAccountClosure('Not using it')).toEqual({ ok: true, value: { requested: '2026-12-31', effective: '2027-01-30', already: false } })
    hoisted.answers.push({ data: null, error: { message: 'Pay your open bill first: it was raised in the market you are in now.' } })
    expect(await changeMyMarket('AE')).toEqual({ ok: false, reason: 'Pay your open bill first: it was raised in the market you are in now.' })
    hoisted.answers.push({ data: null, error: { message: 'Could not find the function public.change_my_market(p_market) in the schema cache' } })
    expect(await changeMyMarket('AE')).toEqual({ ok: false, reason: BEFORE_PART_4 })
  })
})

describe('the operator call sites', () => {
  it('setApplicationStatus calls set_application_status and sends no timestamp', async () => {
    expect(await setApplicationStatus('APP-1', 'suspended', 'Leaking keys')).toEqual({ ok: true, data: null })
    expect(hoisted.rpcs).toEqual([{ fn: 'set_application_status', args: { p_id: 'APP-1', p_status: 'suspended', p_why: 'Leaking keys' } }])
    expect(hoisted.tables.filter(t => t.table === 'api_applications')).toEqual([])
  })

  it('movePartner moves the status through set_partner_status, never a table update', async () => {
    hoisted.rows.partners = { id: 'PTR-1', name: 'Halo Audio', status: 'live' }
    hoisted.rows.onboarding_gates = []
    hoisted.answers.push({ data: { partner: 'PTR-1', from: 'live', to: 'suspended', changed: true }, error: null })
    const res = await movePartner({ partnerId: 'PTR-1', to: 'suspended', reason: 'SLA breaches', actor: 'Desk' })
    expect(res.ok).toBe(true)
    /* The audit entry is log_event since spec 38 part 6. */
    expect(hoisted.rpcs.filter(r => r.fn !== 'log_event')).toEqual([{ fn: 'set_partner_status', args: { p_partner: 'PTR-1', p_status: 'suspended', p_reason: 'SLA breaches' } }])
    expect(hoisted.rpcs.filter(r => r.fn === 'log_event').length).toBe(1)
    expect(hoisted.tables.filter(t => t.table === 'partners')).toEqual([])
  })

  it("movePartner reports the server's refusal", async () => {
    hoisted.rows.partners = { id: 'PTR-1', name: 'Halo Audio', status: 'live' }
    hoisted.rows.onboarding_gates = []
    hoisted.answers.push({ data: null, error: { message: 'Your role does not allow this (needs onboarding at full)' } })
    const res = await movePartner({ partnerId: 'PTR-1', to: 'suspended', reason: 'SLA breaches', actor: 'Desk' })
    expect(res).toEqual({ ok: false, reason: 'Could not change the status: Your role does not allow this (needs onboarding at full)' })
    expect(hoisted.tables).toEqual([])
  })
})
