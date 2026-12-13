import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
const h = vi.hoisted(() => ({ cfg: vi.fn(), del: vi.fn(), steps: vi.fn() }))
vi.mock('../../lib/notificationRepo', async orig => ({
  ...(await orig<object>()),
  loadConfiguration: () => h.cfg(),
  deleteRule: (...a: unknown[]) => h.del(...a),
}))
vi.mock('../../lib/remindersRepo', () => ({ loadSteps: () => h.steps() }))

import { OperatorNotifications } from './OperatorNotifications'

const book = {
  kinds: [{ id: 'inapp', label: 'In-app', max_chars: null, needs: 'none', note: '', sort_order: 1 }],
  events: [{ id: 'order.placed', label: 'Order placed', description: '', personas: ['consumer'], category: 'Orders', sort_order: 1, anchor: null }],
  rules: [{ id: 'NR-O', persona: 'consumer', event_id: 'order.placed', name: 'Order placed', audience: 'Everyone', kinds: ['inapp'],
    throttle: 'Every time', severity: 'normal', enabled: true, mandatory: false, why: 'y', last_sent: null, sort_order: 1 }],
  templates: [], preferences: [], log: [], gateways: [], recipients: [], integrations: [], rates: [], tests: [],
}
afterEach(() => { cleanup(); vi.clearAllMocks() })

describe('Notification rules delete', () => {
  it('asks first, naming the rule, and Cancel deletes nothing', async () => {
    h.cfg.mockResolvedValue(book)
    h.steps.mockResolvedValue({ ok: true, value: [] })
    const user = userEvent.setup()
    render(<OperatorNotifications />)
    await user.click(await screen.findByRole('button', { name: 'More actions for Order placed' }))
    await user.click(screen.getByRole('menuitem', { name: /Delete/ }))
    const dialog = await screen.findByRole('dialog')
    expect(within(dialog).getByText('Delete notification rule?')).toBeTruthy()
    expect(within(dialog).getByText(/Order placed will be removed/)).toBeTruthy()
    await user.click(within(dialog).getByRole('button', { name: 'Cancel' }))
    expect(h.del).not.toHaveBeenCalled()
  })

  it('deletes only after Confirm', async () => {
    h.cfg.mockResolvedValue(book)
    h.steps.mockResolvedValue({ ok: true, value: [] })
    h.del.mockResolvedValue({ ok: true, note: 'Order placed deleted' })
    const user = userEvent.setup()
    render(<OperatorNotifications />)
    await user.click(await screen.findByRole('button', { name: 'More actions for Order placed' }))
    await user.click(screen.getByRole('menuitem', { name: /Delete/ }))
    const dialog = await screen.findByRole('dialog')
    expect(h.del).not.toHaveBeenCalled()
    await user.click(within(dialog).getByRole('button', { name: 'Delete rule' }))
    await waitFor(() => expect(h.del).toHaveBeenCalledWith(expect.objectContaining({ id: 'NR-O' }), []))
  })
})
