import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
const h = vi.hoisted(() => ({ cfg: vi.fn(), delivery: vi.fn(), timeline: vi.fn(), retry: vi.fn() }))
vi.mock('../../lib/notificationRepo', async orig => ({
  ...(await orig<object>()),
  loadConfiguration: () => h.cfg(),
  loadPlaceholders: async () => ({ placeholders: [], missing: true, error: null }),
}))
vi.mock('../../lib/remindersRepo', () => ({ loadSteps: async () => ({ ok: true, value: [] }) }))
vi.mock('../../lib/notifyRepo', () => ({
  loadDeliveryBook: () => h.delivery(),
  loadTimeline: (id: string) => h.timeline(id),
  retryNotification: (id: string) => h.retry(id),
}))
vi.mock('../../lib/MarketContext', () => ({ useMarket: () => ({ book: { currencies: [], rates: [] } }) }))

import { OperatorNotifications } from './OperatorNotifications'
import { chooseOption } from '../ui/Dropdown.testing'

const entry = (over: Record<string, unknown>) => ({
  id: 'NL-1', rule_id: null, kind_id: 'sms', channel_id: 'ch-sbx-sms', persona: 'consumer', recipient: '[hidden]', user_id: null,
  partner_id: null, subject: 'Your order', body: 'On its way', sent_at: '2026-12-24T10:00:00Z', state: 'delivered', detail: null,
  cost: 0.18, cost_currency: 'INR', destination: 'IN', segments: 1, ref: 'ORD-1', class: 'service', attempts: 1,
  address_hint: '•••• ••42', sandbox: true, not_before: null, requeued_at: null, provider_message_id: 'sbx-NL-1', ...over,
})
const book = (log: unknown[]) => ({
  kinds: [{ id: 'sms', label: 'SMS', max_chars: 160, needs: 'phone', note: '', sort_order: 4 }],
  events: [], rules: [], templates: [], preferences: [], log,
  gateways: [{ id: 'ch-sbx-sms', name: 'SMS Sandbox', kind: 'sms', enabled: true }, { id: 'ch-002', name: 'SMS Failover', kind: 'sms', enabled: true }],
  recipients: [], integrations: [], rates: [], tests: [],
})

afterEach(() => { cleanup(); vi.clearAllMocks() })

describe('Notifications › Delivery log (spec 37)', () => {
  it('shows the hint, the gateway with the Sandbox badge, the class and attempts; filters by gateway', async () => {
    h.cfg.mockResolvedValue(book([entry({}), entry({ id: 'NL-2', channel_id: 'ch-002', sandbox: false, address_hint: '•••• ••77', state: 'failed', detail: 'Refused' })]))
    h.delivery.mockResolvedValue({ available: false })
    render(<OperatorNotifications />)
    fireEvent.click(await screen.findByRole('tab', { name: 'Delivery log' }))
    expect(screen.getByText('•••• ••42')).toBeTruthy()
    expect(screen.getByText('Sandbox: simulated')).toBeTruthy()
    expect(screen.getByText('estimate (sandbox)')).toBeTruthy()
    chooseOption(screen.getByRole('combobox', { name: 'Gateway' }), 'ch-002')
    expect(screen.queryByText('•••• ••42')).toBeNull()
    expect(screen.getByText('•••• ••77')).toBeTruthy()
  })

  it('opens a drawer with the timeline and retries a failed message once', async () => {
    h.cfg.mockResolvedValue(book([entry({ state: 'failed', channel_id: 'ch-002', sandbox: false, detail: 'Not sent after 5 attempts' })]))
    h.delivery.mockResolvedValue({ available: false })
    h.timeline.mockResolvedValue({
      attempts: [{ attempt_no: 1, channel_id: 'ch-002', at: '2026-12-24T10:00:00Z', ms: 3000, http_status: 503, provider_code: '503', error: 'Unavailable', permanent: false, ok: false, sandbox: false }],
      receipts: [],
    })
    h.retry.mockResolvedValue({ ok: true, note: 'Re-queued once.' })
    render(<OperatorNotifications />)
    fireEvent.click(await screen.findByRole('tab', { name: 'Delivery log' }))
    fireEvent.click(screen.getByText('•••• ••42'))
    const dialog = await screen.findByRole('dialog')
    expect(await within(dialog).findByText(/HTTP 503 · 3000 ms · Unavailable/)).toBeTruthy()
    fireEvent.click(within(dialog).getByRole('button', { name: 'Retry now' }))
    await waitFor(() => expect(h.retry).toHaveBeenCalledWith('NL-1'))
  })

  it('links the Channels tab to Operator › Channels once delivery is set up, and shows health', async () => {
    h.cfg.mockResolvedValue(book([]))
    h.delivery.mockResolvedValue({ available: true, mode: 'sandbox', gateways: [], integrations: [], rates: [], rules: [], today: [],
      costs: [], health: [{ channel_id: 'ch-sbx-sms', sent_24h: 3, delivered_24h: 3, failed_24h: 0, delivery_rate_24h: 100, circuit: 'closed' }] })
    const nav = vi.fn()
    render(<OperatorNotifications onNavigate={nav} />)
    fireEvent.click(await screen.findByRole('tab', { name: 'Channels' }))
    fireEvent.click(await screen.findByRole('button', { name: 'Open Channels' }))
    expect(nav).toHaveBeenCalledWith('op-channels')
    expect(screen.getByText('Delivery health')).toBeTruthy()
  })
})
