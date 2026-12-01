import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, within } from '@testing-library/react'

/* What an approved seller or business has been asked for since approval
   (spec 21), read from onboarding_followups through its row level security. */
const db = vi.hoisted(() => {
  const state = { result: { data: [] as unknown, error: null as unknown } }
  const ops: [string, unknown[]][] = []
  function builder(table: string) {
    ops.push(['from', [table]])
    const b: Record<string, unknown> = {}
    for (const op of ['select', 'eq', 'in', 'order']) b[op] = (...args: unknown[]) => { ops.push([op, args]); return b }
    b.then = (ok: (v: unknown) => unknown, bad?: (e: unknown) => unknown) => Promise.resolve(state.result).then(ok, bad)
    return b
  }
  return { state, ops, from: vi.fn((t: string) => builder(t)) }
})
vi.mock('../lib/supabase', () => ({ supabase: { from: db.from, rpc: vi.fn() } }))

import { OnboardingFollowups, dueDay } from './OnboardingFollowups'

const row = (over: Record<string, unknown> = {}) => ({
  id: 'f1', audience: 'seller', partner_id: 'PTR-7', account_id: null, market: 'IN', version_id: 'v2',
  document_key: 'doc-kyc-pan', document_label: 'PAN card', reason: 'Document needed', due_on: '2026-12-31',
  state: 'open', note: null, created_at: null, created_by: null, done_at: null, done_by: null, ...over,
})

beforeEach(() => { db.ops.length = 0; db.state.result = { data: [], error: null } })
afterEach(cleanup)

describe('follow-ups on the seller’s and the business’s own screens', () => {
  it('lists each open or overdue one with its due date, for this seller only', async () => {
    db.state.result = { data: [
      row(),
      row({ id: 'f2', document_key: 'doc-kyc-licence', document_label: 'Trade licence', reason: 'Expired', due_on: '2026-11-20', state: 'overdue' }),
    ], error: null }
    render(<OnboardingFollowups partnerId="PTR-7" />)
    const list = await screen.findByRole('list', { name: 'Documents the marketplace has asked for' })
    const items = within(list).getAllByRole('listitem').map(li => li.textContent)
    expect(items).toEqual(['Document needed: PAN card, due Dec 31, 2026', 'Expired: Trade licence, due Nov 20, 2026 (overdue)'])
    expect(screen.getByText('The marketplace needs 2 documents from you')).toBeTruthy()
    expect(db.ops).toContainEqual(['from', ['onboarding_followups']])
    expect(db.ops).toContainEqual(['in', ['state', ['open', 'overdue']]])
    expect(db.ops).toContainEqual(['eq', ['partner_id', 'PTR-7']])
  })

  it('reads a business account’s own', async () => {
    db.state.result = { data: [row({ audience: 'business', partner_id: null, account_id: 'ACC-1' })], error: null }
    render(<OnboardingFollowups accountId="ACC-1" />)
    expect(await screen.findByText('Document needed: PAN card, due Dec 31, 2026')).toBeTruthy()
    expect(db.ops).toContainEqual(['eq', ['account_id', 'ACC-1']])
  })

  it('shows nothing when nothing is owed, or before the migration', async () => {
    const { container } = render(<OnboardingFollowups partnerId="PTR-7" />)
    await new Promise(r => setTimeout(r, 0))
    expect(container.textContent).toBe('')
    cleanup()
    db.state.result = { data: null, error: { code: '42P01', message: 'relation "public.onboarding_followups" does not exist' } }
    const again = render(<OnboardingFollowups partnerId="PTR-7" />)
    await new Promise(r => setTimeout(r, 0))
    expect(again.container.textContent).toBe('')
  })

  it('reads a due date as the calendar day, whatever the time zone', () => {
    expect(dueDay('2026-01-01')).toBe('Jan 1, 2026')
  })
})
