/* Spec 38 part 8: a shopper asks to be erased on the Privacy card. The
   request goes in open, as kind 'erasure', and the card then says it is in
   hand instead of offering it again. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

const db = vi.hoisted(() => ({
  rows: [] as Record<string, unknown>[],
  inserts: [] as { table: string; row: Record<string, unknown> }[],
}))
vi.mock('../lib/supabase', () => ({
  supabase: {
    from: (table: string) => ({
      select: () => ({ order: async () => ({ data: table === 'consumer_data_requests' ? db.rows : [], error: null }) }),
      insert: async (row: Record<string, unknown>) => {
        db.inserts.push({ table, row })
        if (table === 'consumer_data_requests') db.rows = [{ ...row, user_id: 'u-1' }, ...db.rows]
        return { error: null }
      },
    }),
    /* Spec 38 part 6: the card's audit entry goes through log_event. */
    rpc: async () => ({ data: 'AUD-CU-TEST', error: null }),
  },
}))
vi.mock('../lib/walletRepo', () => ({ requestWalletReturn: vi.fn(), cancelWalletReturn: vi.fn() }))
vi.mock('../lib/MarketContext', () => ({ useMarket: () => ({ fmtIn: (n: number, c: string) => `${c} ${n}` }) }))

import { PrivacyCard } from './PrivacyCard'
import type { ConsumerProfile } from '../types'

afterEach(() => { cleanup(); db.rows = []; db.inserts = [] })

describe('Privacy: erasing your personal data', () => {
  it('raises an open erasure request, then says it is in hand', async () => {
    const toast = vi.fn()
    const user = userEvent.setup()
    render(<PrivacyCard profile={{ user_id: 'u-1' } as unknown as ConsumerProfile} showToast={toast} />)
    await user.click(await screen.findByRole('button', { name: 'Ask us to erase my personal data' }))
    expect(screen.getByText(/Your login is closed for good/)).toBeTruthy()
    await user.click(screen.getByRole('button', { name: 'Ask us to erase my data' }))
    const asked = db.inserts.find(i => i.table === 'consumer_data_requests')!
    expect(asked.row.kind).toBe('erasure')
    expect(asked.row.status).toBe('open')
    expect(Object.keys(asked.row).sort()).toEqual(['due', 'id', 'kind', 'raised', 'status'])
    expect(toast.mock.calls[0][0]).toMatch(/Erasure asked for/)
    expect(await screen.findByText(/You asked on/)).toBeTruthy()
    expect(screen.queryByRole('button', { name: 'Ask us to erase my personal data' })).toBeNull()
    expect(screen.getByText('Erase my personal data')).toBeTruthy()
  })
})
