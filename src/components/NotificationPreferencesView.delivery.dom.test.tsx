import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'

vi.mock('../lib/supabase', () => ({ supabase: {} }))
const h = vi.hoisted(() => ({ mine: vi.fn(), status: vi.fn(), optout: vi.fn(), consent: vi.fn() }))
vi.mock('../lib/notificationRepo', () => ({ loadMine: () => h.mine(), savePreference: vi.fn(), resetPreference: vi.fn() }))
vi.mock('../lib/notifyRepo', () => ({
  loadMyStatus: () => h.status(),
  saveMyOptout: (k: string, s: boolean) => h.optout(k, s),
  saveMyMarketingConsent: (r: string, k: string[]) => h.consent(r, k),
}))

import { NotificationPreferencesView } from './NotificationPreferencesView'

const rule = (id: string, over: Record<string, unknown> = {}) => ({
  id, persona: 'consumer', event_id: 'order.stage', name: `Rule ${id}`, audience: 'You', kinds: ['sms', 'email'], throttle: 'Every time',
  severity: 'normal', enabled: true, mandatory: false, why: 'y', last_sent: null, sort_order: 1, class: 'service', ...over,
})
const book = {
  kinds: [{ id: 'sms', label: 'SMS', max_chars: 160, needs: 'phone', note: '', sort_order: 4 }, { id: 'email', label: 'Email', max_chars: null, needs: 'email', note: '', sort_order: 2 }],
  events: [{ id: 'order.stage', label: 'Order', description: '', personas: ['consumer'], category: 'Orders', sort_order: 1 }],
  rules: [rule('R1'), rule('R2', { name: 'Weekly offers', class: 'marketing', event_id: 'order.stage' })],
  templates: [], preferences: [], log: [], gateways: [], recipients: [], integrations: [], rates: [], tests: [],
}

afterEach(() => { cleanup(); vi.clearAllMocks() })

describe('Preferences: how messages reach you (spec 37)', () => {
  it('states quiet hours, shows a stopped kind with Resume, and asks for consent to marketing', async () => {
    h.mine.mockResolvedValue(book)
    h.status.mockResolvedValue({ available: true, quiet: { market: 'IN', market_name: 'India', starts: '21:00', ends: '09:00', classes: ['service'], time_zone: 'Asia/Kolkata' },
      stopped: [{ kind: 'sms', label: 'SMS', source: 'stop_keyword', at: '2026-12-12T10:00:00Z', scope: 'all_non_mandatory' }] })
    h.optout.mockResolvedValue({ ok: true, note: 'Resumed.' })
    h.consent.mockResolvedValue({ ok: true, note: 'Saved' })
    render(<NotificationPreferencesView persona="consumer" />)
    expect(await screen.findByText("We don't send non-urgent messages between 21:00 and 09:00 India time.")).toBeTruthy()
    expect(screen.getByText(/SMS stopped on 12 Dec because you replied STOP/)).toBeTruthy()
    fireEvent.click(screen.getByRole('button', { name: 'Resume' }))
    await waitFor(() => expect(h.optout).toHaveBeenCalledWith('sms', false))
    expect(screen.getByText(/Marketing is sent only with your consent\. Not given\./)).toBeTruthy()
    fireEvent.click(screen.getAllByRole('button', { name: 'Email' }).find(b => b.getAttribute('aria-pressed') === 'false')!)
    await waitFor(() => expect(h.consent).toHaveBeenCalledWith('R2', ['email']))
  })

  it('shows nothing new before the migration', async () => {
    h.mine.mockResolvedValue(book)
    h.status.mockResolvedValue({ available: false, stopped: [], quiet: null })
    render(<NotificationPreferencesView persona="consumer" />)
    await screen.findByText('What was actually sent to you')
    expect(screen.queryByText('How messages reach you')).toBeNull()
  })
})
