import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({
  supabase: { from: () => ({ select: () => ({ order: async () => ({ data: [], error: null }), is: () => ({ order: async () => ({ data: [], error: null }) }) }) }) },
}))
const repo = vi.hoisted(() => ({
  saveMode: vi.fn(), testConnection: vi.fn(), saveIntegration: vi.fn(), testSend: vi.fn(), loadTestRecipients: vi.fn(), setGatewayEnabled: vi.fn(),
  loadDeliveryBook: vi.fn(),
}))
vi.mock('../../lib/notifyRepo', () => repo)

import { DeliveryChannels } from './DeliveryChannels'
import { OperatorChannels } from './OperatorChannels'
import type { DeliveryBook } from '../../lib/notifyRepo'

const gw = (id: string, kind: string, mode: 'sandbox' | 'live', adapter: string) => ({
  id, name: id, kind, transport: mode === 'sandbox' ? 'Aventa Sandbox' : 'Twilio', protocol: 'REST', sender: 'AVENTA',
  enabled: true, is_primary: false, has_receipt: true, mode, adapter, webhook_token_hint: null, sort_order: 1, note: null,
})
const integ = (channel_id: string, status: string, secret_hint: string | null = null) => ({
  channel_id, endpoint: 'https://x', port: null, auth_mode: 'basic', auth_user: 'AC1', secret_hint, secret_set_on: secret_hint ? '2026-12-12' : null,
  sender_registry: null, sender_ref: null, sender_ok: false, dlr_url: null, timeout_ms: 5000, retry_attempts: 2, retry_backoff: 'exponential',
  retry_after_ms: 2000, failover_id: null, status, last_test_at: null, last_test_ms: null, last_test_note: null, note: null,
})
const book = (): DeliveryBook => ({
  available: true, mode: 'sandbox',
  gateways: [gw('ch-sbx-sms', 'sms', 'sandbox', 'sandbox'), gw('ch-002', 'sms', 'live', 'twilio'), gw('ch-003', 'email', 'live', 'ses')],
  integrations: [integ('ch-sbx-sms', 'verified'), integ('ch-002', 'configured', '4821'), integ('ch-003', 'verified')],
  health: [{ channel_id: 'ch-sbx-sms', sent_24h: 9, delivered_24h: 8, failed_24h: 1, delivery_rate_24h: 80, sent_7d: 9, delivered_7d: 8,
             failed_7d: 1, delivery_rate_7d: 80, median_latency_s_24h: 60, last_receipt_at: null, last_error: null, circuit: 'open',
             webhook_rejected: 0, unmapped_24h: 0 }],
  costs: [{ channel_id: 'ch-sbx-sms', gateway: 'SMS Sandbox', kind_id: 'sms', destination: 'IN', month: '2026-12-01',
            estimate_currency: 'INR', estimate: 1.8, billed_currency: null, billed: null, messages: 10, sandbox_messages: 10 }],
  rates: [{ channel_id: 'ch-002', destination: 'IN', currency: 'USD', unit_rate: 0.0058 }],
  rules: [{ id: 'R1', enabled: true, kinds: ['inapp', 'sms', 'email'] }],
  keys: [{ channel_id: 'ch-002', api: true, webhook: false }, { channel_id: 'ch-003', api: false, webhook: false }],
  today: [{ state: 'delivered', not_before: null, sandbox: true }, { state: 'queued', not_before: '2099-01-01T00:00:00Z', sandbox: true }],
})

afterEach(() => { cleanup(); vi.clearAllMocks() })

describe('Operator › Channels (spec 37)', () => {
  it('shows the mode, the KPIs and a key as its hint only', () => {
    render(<DeliveryChannels book={book()} reload={async () => {}} baseUrl="https://p.supabase.co" />)
    expect(screen.getAllByText('Sandbox').length).toBeGreaterThan(0)
    expect(screen.getByText('Sent today')).toBeTruthy()
    expect(screen.getByText('Held for quiet hours')).toBeTruthy()
    const row = screen.getAllByText('ch-002')[0].closest('tr')!
    expect(within(row).getByText('Set in Vault · ends 4821 · 12 Dec 2026')).toBeTruthy()
    expect(within(row).getByText('https://p.supabase.co/functions/v1/notify-webhook/ch-002/receipt')).toBeTruthy()
    expect(document.querySelector('input[type="password"]')).toBeNull()
    expect(screen.getByText('Circuit open')).toBeTruthy()
    const ses = screen.getAllByText('ch-003')[0].closest('tr')!
    expect(within(ses).getByText('Not set')).toBeTruthy()
    expect(screen.getByText(/includes sandbox estimates/)).toBeTruthy()
  })

  it('asks before disabling a gateway, and goes through the audited call', async () => {
    repo.setGatewayEnabled.mockResolvedValue({ ok: true, note: 'Disabled' })
    render(<DeliveryChannels book={book()} reload={async () => {}} />)
    const row = screen.getAllByText('ch-002')[0].closest('tr')!
    fireEvent.click(within(row).getByRole('button', { name: /More actions for ch-002/ }))
    fireEvent.click(await screen.findByRole('menuitem', { name: /Disable/ }))
    const dialog = await screen.findByRole('dialog')
    expect(within(dialog).getByText(/move to its failover gateway, or wait/)).toBeTruthy()
    fireEvent.click(within(dialog).getByRole('button', { name: 'Disable' }))
    await waitFor(() => expect(repo.setGatewayEnabled).toHaveBeenCalledWith('ch-002', false))
  })

  it('lists what blocks live mode in the confirm dialog, and the server is asked', async () => {
    repo.saveMode.mockResolvedValue({ ok: false, reason: 'Live mode needs a verified live gateway for every kind an enabled rule uses. Missing: sms.' })
    render(<DeliveryChannels book={book()} reload={async () => {}} />)
    fireEvent.click(screen.getByRole('button', { name: 'Switch to live' }))
    const dialog = await screen.findByRole('dialog')
    expect(within(dialog).getByText(/sms is used by an enabled rule and has no verified live gateway/)).toBeTruthy()
    fireEvent.click(within(dialog).getByRole('button', { name: 'Switch to live' }))
    await waitFor(() => expect(repo.saveMode).toHaveBeenCalledWith('live'))
  })

  it('sends a test through one gateway to a chosen recipient', async () => {
    repo.loadTestRecipients.mockResolvedValue([{ user_id: 'u1', label: 'Op One (Admin)', persona: 'operator' }])
    repo.testSend.mockResolvedValue({ ok: true, note: 'Sandbox: sent.' })
    render(<DeliveryChannels book={book()} reload={async () => {}} />)
    const row = screen.getAllByText('ch-sbx-sms')[0].closest('tr')!
    fireEvent.click(within(row).getByRole('button', { name: /More actions for ch-sbx-sms/ }))
    fireEvent.click(await screen.findByRole('menuitem', { name: /Test send/ }))
    const dialog = await screen.findByRole('dialog')
    await waitFor(() => expect((within(dialog).getByLabelText('Recipient') as HTMLSelectElement).value).toBe('u1'))
    fireEvent.click(within(dialog).getByRole('button', { name: 'Send test' }))
    await waitFor(() => expect(repo.testSend).toHaveBeenCalledWith('ch-sbx-sms', 'u1'))
  })

  it('tests a connection', async () => {
    repo.testConnection.mockResolvedValue({ ok: true, note: 'Checks passed. A provider ping is queued.' })
    render(<DeliveryChannels book={book()} reload={async () => {}} />)
    const row = screen.getAllByText('ch-002')[0].closest('tr')!
    fireEvent.click(within(row).getByRole('button', { name: /Test connection/ }))
    await waitFor(() => expect(repo.testConnection).toHaveBeenCalledWith('ch-002', 'Marketplace comms desk'))
  })

  it('falls back to the channel master before the migration', async () => {
    render(<OperatorChannels load={async () => ({ ...book(), available: false })} />)
    expect(await screen.findByText('Channel Master')).toBeTruthy()
    expect(screen.queryByText('Switch to live')).toBeNull()
  })
})
