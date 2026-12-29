/* Spec 34: the operator's TM Forum tab (Retry on a failed delivery, lockouts,
   the screen before the migration) and the seller's Listeners (Delete asks
   first). Reads mocked. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))

const h = vi.hoisted(() => ({ ops: vi.fn(), retry: vi.fn(), listeners: vi.fn(), del: vi.fn() }))
vi.mock('../../lib/tmfRepo', () => ({
  loadTmfOps: () => h.ops(),
  retryDelivery: (...a: unknown[]) => h.retry(...a),
  loadListeners: () => h.listeners(),
  deleteListener: (...a: unknown[]) => h.del(...a),
}))

import { OperatorTmfTab } from './OperatorTmfTab'
import { OwnListeners } from '../tmf/OwnListeners'

const hub = {
  id: 'HUB-1', application_id: 'APP-1', api_id: 'AP-CAT', environment: 'production', callback: 'https://seller.example.com/hook',
  query: 'eventType=ProductOfferingStateChangeEvent', owner_kind: 'partner', partner_id: 'PTR-1004', account_id: null, state: 'active',
  disabled_reason: null, created_at: '2026-12-22T09:00:00Z', last_success_at: '2026-12-22T09:30:00Z', last_failure_at: null, failing_since: null, last_error: null,
}
const failed = { id: 7, hub_id: 'HUB-1', event_type: 'ProductOfferingStateChangeEvent', resource_kind: 'productOffering', resource_id: 'SKU-3003',
  state: 'failed', attempts: 6, next_attempt_at: '2026-12-22T10:00:00Z', last_http_status: 503, last_error: 'The listener answered 503.', created_at: '', sent_at: null }
const now = Date.now()
const attempts = [1, 2, 3, 4, 5].map(i => ({ id: i, client_id: 'cid_live_x', ok: false, outcome: 'invalid_client', attempted_at: new Date(now - i * 60_000).toISOString() }))

afterEach(() => { cleanup(); vi.clearAllMocks() })

describe('OperatorTmfTab', () => {
  it('retries a failed delivery', async () => {
    h.ops.mockResolvedValue({ available: true, listeners: [hub], outbox: [failed], attempts, leftovers: [] })
    h.retry.mockResolvedValue({ ok: true, data: 'pending' })
    const user = userEvent.setup()
    render(<OperatorTmfTab appNames={new Map([['APP-1', 'Nimbus catalogue sync']])} />)
    const row = (await screen.findByText('SKU-3003')).closest('tr')!
    await user.click(within(row).getByRole('button', { name: /Retry/ }))
    await waitFor(() => expect(h.retry).toHaveBeenCalledWith(7))
    expect(h.ops).toHaveBeenCalledTimes(2)
  })

  it('names a locked-out client', async () => {
    h.ops.mockResolvedValue({ available: true, listeners: [], outbox: [], attempts, leftovers: [] })
    render(<OperatorTmfTab appNames={new Map()} />)
    expect(await screen.findByText(/1 client is locked out/)).toBeTruthy()
  })

  it('names a signing secret left in Vault', async () => {
    h.ops.mockResolvedValue({ available: true, listeners: [], outbox: [], attempts: [],
      leftovers: [{ secret_id: 's1', secret_name: 'tmf_hub_HUB-9', hub_id: 'HUB-9', last_error: '42501 permission denied', attempts: 3, last_tried_at: '' }] })
    render(<OperatorTmfTab appNames={new Map()} />)
    expect(await screen.findByText(/1 signing secret is still in Vault/)).toBeTruthy()
    expect(screen.getByText(/tmf_hub_HUB-9 \(3 tries/)).toBeTruthy()
  })

  it('says not set up yet before the migration', async () => {
    h.ops.mockResolvedValue({ available: false, listeners: [], outbox: [], attempts: [], leftovers: [] })
    render(<OperatorTmfTab appNames={new Map()} />)
    expect(await screen.findByText('Not set up yet')).toBeTruthy()
  })
})

describe('the seller\'s Listeners', () => {
  it('deletes a listener after confirming', async () => {
    h.listeners.mockResolvedValue({ available: true, listeners: [hub], outbox: [] })
    h.del.mockResolvedValue({ ok: true, data: true })
    const user = userEvent.setup()
    render(<OwnListeners appNames={new Map([['APP-1', 'Nimbus catalogue sync']])} />)
    const row = (await screen.findByText('https://seller.example.com/hook')).closest('tr')!
    expect(within(row).getByText('Nimbus catalogue sync')).toBeTruthy()
    await user.click(within(row).getByRole('button', { name: /Delete/ }))
    expect(h.del).not.toHaveBeenCalled()
    await user.click(await screen.findByRole('button', { name: /Delete listener/ }))
    await waitFor(() => expect(h.del).toHaveBeenCalledWith('HUB-1'))
  })

  it('says not set up yet before the migration', async () => {
    h.listeners.mockResolvedValue({ available: false, listeners: [], outbox: [] })
    render(<OwnListeners />)
    expect(await screen.findByText('Not set up yet')).toBeTruthy()
  })
})
