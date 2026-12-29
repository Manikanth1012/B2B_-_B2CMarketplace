/* Business › Company (spec 35): "Your reseller", and nothing before the migration. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
const repo = vi.hoisted(() => ({ r: null as unknown }))
vi.mock('../../lib/resellerRepo', () => ({ loadAccountReseller: async () => repo.r }))
vi.mock('../../lib/supportRepo', () => ({ loadSupport: async () => ({ categories: [] }), raiseTicket: async () => ({ ok: true, ticket_id: 'SUP-1' }) }))

import { YourReseller } from './YourReseller'

afterEach(cleanup)

describe('your reseller', () => {
  it('reads the reseller and since when, with a way to ask to end', async () => {
    repo.r = { reseller: 'Beacon Reseller Co', since: '2026-12-01', ends_on: '2027-12-01' }
    render(<YourReseller accountId="ENT-1001" org="Nairobi Logistics" raisedBy="Amina" memberId="EU-1" />)
    expect(await screen.findByText(/Beacon Reseller Co, since/)).toBeTruthy()
    expect(screen.getByRole('button', { name: 'Ask to end' })).toBeTruthy()
  })

  it('shows nothing without a reseller, or before the migration', async () => {
    repo.r = null
    const { container } = render(<YourReseller accountId="ENT-1001" org="X" raisedBy="Y" memberId={null} />)
    await new Promise(r => setTimeout(r, 0))
    expect(container.textContent).toBe('')
  })
})
