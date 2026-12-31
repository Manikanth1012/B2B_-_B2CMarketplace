import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

/* Spec 38 part 4: a shopper writes auto_renew and nothing else on a
   subscription. Cancel and resume go through their functions, and the row
   shows what the server answered. */
const hoisted = vi.hoisted(() => ({
  rows: [] as Record<string, unknown>[],
  updates: [] as Record<string, unknown>[],
  rpcs: [] as { fn: string; args: Record<string, unknown> }[],
  answer: null as null | { data: unknown; error: unknown },
}))
vi.mock('../lib/supabase', () => ({
  supabase: {
    from: () => ({
      select: () => ({ order: () => Promise.resolve({ data: hoisted.rows }) }),
      update: (change: Record<string, unknown>) => {
        hoisted.updates.push(change)
        return { eq: () => Promise.resolve({ error: null }) }
      },
    }),
    rpc: (fn: string, args: Record<string, unknown>) => {
      hoisted.rpcs.push({ fn, args })
      return Promise.resolve(hoisted.answer ?? { data: null, error: null })
    },
  },
}))
vi.mock('../lib/MarketContext', () => ({
  useMarket: () => ({ fmtIn: (n: number, c: string) => `${c} ${n}` }),
}))

import { SubscriptionsView } from './SubscriptionsView'

const row = (over: Record<string, unknown>) => ({
  id: 'S1', product_name: 'Cloud Backup', seller: 'ClearVault', status: 'active', auto_renew: true,
  started_at: '2026-11-01T00:00:00Z', next_renewal: '2027-01-15', ends_at: null, resumes_at: null,
  price: 549, currency: 'INR', cycle: 'Monthly', ...over,
})

afterEach(() => { cleanup(); hoisted.updates.length = 0; hoisted.rpcs.length = 0; hoisted.answer = null })

describe('SubscriptionsView, spec 38 part 4', () => {
  it('auto-renew sends only auto_renew', async () => {
    hoisted.rows = [row({})]
    render(<SubscriptionsView />)
    await userEvent.click(await screen.findByRole('button', { name: /Pause auto-renew/ }))
    await waitFor(() => expect(hoisted.updates).toEqual([{ auto_renew: false }]))
    expect(hoisted.rpcs).toEqual([])
  })

  it("cancel calls cancel_my_subscription, writes no column, and shows the server's end date", async () => {
    hoisted.rows = [row({})]
    hoisted.answer = { data: { id: 'S1', status: 'cancelled', auto_renew: false, ends_at: '2027-01-15', next_renewal: null, resumes_at: null }, error: null }
    render(<SubscriptionsView />)
    await userEvent.click(await screen.findByRole('button', { name: /Cancel/ }))
    await waitFor(() => expect(hoisted.rpcs).toEqual([{ fn: 'cancel_my_subscription', args: { p_id: 'S1' } }]))
    expect(hoisted.updates).toEqual([])
    expect(await screen.findByText(/Cancelled · access until 15 Jan 2027/)).toBeTruthy()
  })

  it('resume calls resume_my_subscription', async () => {
    hoisted.rows = [row({ status: 'paused', auto_renew: false, next_renewal: null, resumes_at: '2027-02-01' })]
    hoisted.answer = { data: { id: 'S1', status: 'active', auto_renew: true, next_renewal: '2027-02-01', resumes_at: null }, error: null }
    render(<SubscriptionsView />)
    await userEvent.click(await screen.findByRole('button', { name: /Resume now/ }))
    await waitFor(() => expect(hoisted.rpcs[0]).toEqual({ fn: 'resume_my_subscription', args: { p_id: 'S1' } }))
    expect(await screen.findByText(/Renews 1 Feb 2027/)).toBeTruthy()
  })

  it("a refusal is shown in the server's words and the row is left as it was", async () => {
    hoisted.rows = [row({})]
    hoisted.answer = { data: null, error: { message: 'That subscription is not yours.' } }
    render(<SubscriptionsView />)
    await userEvent.click(await screen.findByRole('button', { name: /Cancel/ }))
    expect((await screen.findByRole('alert')).textContent).toContain('That subscription is not yours.')
    expect(screen.getByText(/Renews 15 Jan 2027/)).toBeTruthy()
  })

  it('before the migration it says which one to apply', async () => {
    hoisted.rows = [row({})]
    hoisted.answer = { data: null, error: { message: 'Could not find the function public.cancel_my_subscription(p_id) in the schema cache' } }
    render(<SubscriptionsView />)
    await userEvent.click(await screen.findByRole('button', { name: /Cancel/ }))
    expect((await screen.findByRole('alert')).textContent).toContain('20261231100000')
  })
})
