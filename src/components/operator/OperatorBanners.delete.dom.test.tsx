import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
const h = vi.hoisted(() => ({ load: vi.fn(), del: vi.fn() }))
vi.mock('../../lib/bannerRepo', async orig => ({
  ...(await orig<object>()),
  loadBanners: () => h.load(),
  deleteBanner: (...a: unknown[]) => h.del(...a),
}))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({ book: { currencies: [{ code: 'INR', is_reporting: true }] }, fmtIn: (n: number, c: string) => `${c} ${n}` }),
}))

import { OperatorBanners } from './OperatorBanners'

const snap = {
  slots: [{ id: 'home', label: 'Home hero', surface: 'Home', width: 1200, height: 300, max_banners: 3, personal_targeting: true, note: '', sort_order: 1 }],
  banners: [{
    id: 'b1', slot: 'home', name: 'Festive sale', title: 'Festive sale', subtitle: null, cta: 'Shop', audience: 'all', region: 'IN', device: 'all',
    weight: 1, impressions: 0, clicks: 0, orders: 0, revenue: 0, status: 'draft', starts_at: null, ends_at: null,
    destination: null, destination_ref: null, accent: null, image_url: null, alt: null, sort_order: 1,
  }],
  products: [],
}
afterEach(() => { cleanup(); vi.clearAllMocks() })

describe('OperatorBanners delete', () => {
  it('asks first, naming the banner, and Cancel deletes nothing', async () => {
    h.load.mockResolvedValue(snap)
    const user = userEvent.setup()
    render(<OperatorBanners />)
    await user.click(await screen.findByRole('button', { name: 'More actions for Festive sale' }))
    await user.click(screen.getByRole('menuitem', { name: /Delete/ }))
    const dialog = await screen.findByRole('dialog')
    expect(within(dialog).getByText('Delete banner?')).toBeTruthy()
    expect(within(dialog).getByText(/Festive sale will be removed/)).toBeTruthy()
    await user.click(within(dialog).getByRole('button', { name: 'Cancel' }))
    expect(h.del).not.toHaveBeenCalled()
  })

  it('deletes only after Confirm', async () => {
    h.load.mockResolvedValue(snap)
    h.del.mockResolvedValue({ ok: true })
    const user = userEvent.setup()
    render(<OperatorBanners />)
    await user.click(await screen.findByRole('button', { name: 'More actions for Festive sale' }))
    await user.click(screen.getByRole('menuitem', { name: /Delete/ }))
    const dialog = await screen.findByRole('dialog')
    expect(h.del).not.toHaveBeenCalled()
    await user.click(within(dialog).getByRole('button', { name: 'Delete banner' }))
    await waitFor(() => expect(h.del).toHaveBeenCalledWith(expect.objectContaining({ id: 'b1' })))
  })
})
