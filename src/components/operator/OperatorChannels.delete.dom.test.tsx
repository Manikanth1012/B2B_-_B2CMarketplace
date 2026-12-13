import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

const h = vi.hoisted(() => ({ del: vi.fn() }))
const channel = {
  id: 'c1', name: 'WhatsApp Business', type: 'Messaging', transport: 'HTTPS', protocol: 'REST', sender: 'Aventa',
  throughput: 100, success_rate: 98, region: 'IN', has_receipt: true, is_primary: false, enabled: true, note: null, sort_order: 0,
}
vi.mock('../../lib/supabase', () => ({
  supabase: {
    from: (table: string) => ({
      select: () => table === 'channel_rate'
        ? { is: () => ({ order: () => Promise.resolve({ data: [] }) }) }
        : { order: () => Promise.resolve({ data: [channel] }) },
      delete: () => ({ eq: (...a: unknown[]) => { h.del(...a); return Promise.resolve({ error: null }) } }),
    }),
  },
}))

import { OperatorChannels } from './OperatorChannels'

afterEach(() => { cleanup(); vi.clearAllMocks() })

describe('OperatorChannels delete', () => {
  it('asks first, naming the channel, and Cancel deletes nothing', async () => {
    const user = userEvent.setup()
    render(<OperatorChannels />)
    await user.click(await screen.findByRole('button', { name: 'More actions for WhatsApp Business' }))
    await user.click(screen.getByRole('menuitem', { name: /Delete/ }))
    const dialog = await screen.findByRole('dialog')
    expect(within(dialog).getByText('Delete channel?')).toBeTruthy()
    expect(within(dialog).getByText(/WhatsApp Business will be removed/)).toBeTruthy()
    await user.click(within(dialog).getByRole('button', { name: 'Cancel' }))
    expect(h.del).not.toHaveBeenCalled()
  })

  it('deletes only after Confirm', async () => {
    const user = userEvent.setup()
    render(<OperatorChannels />)
    await user.click(await screen.findByRole('button', { name: 'More actions for WhatsApp Business' }))
    await user.click(screen.getByRole('menuitem', { name: /Delete/ }))
    const dialog = await screen.findByRole('dialog')
    expect(h.del).not.toHaveBeenCalled()
    await user.click(within(dialog).getByRole('button', { name: 'Delete channel' }))
    await waitFor(() => expect(h.del).toHaveBeenCalledWith('id', 'c1'))
  })
})
