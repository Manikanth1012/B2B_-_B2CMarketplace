import { afterAll, afterEach, beforeAll, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

/* Spec 38 part 4: the shopper's market moves only through change_my_market,
   after a confirmation that says what changes. */
const hoisted = vi.hoisted(() => ({
  rpcs: [] as { fn: string; args: Record<string, unknown> }[],
  answer: null as null | { data: unknown; error: unknown },
  refreshHome: vi.fn(async () => {}),
}))
vi.mock('../../lib/supabase', () => ({
  supabase: {
    rpc: (fn: string, args: Record<string, unknown>) => {
      hoisted.rpcs.push({ fn, args })
      return Promise.resolve(hoisted.answer ?? { data: null, error: null })
    },
  },
}))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({
    book: { markets: [
      { code: 'IN', name: 'India', currency: 'INR', tax_label: 'GST', tax_rate: 18 },
      { code: 'KE', name: 'Kenya', currency: 'KES', tax_label: 'VAT', tax_rate: 16 },
    ] },
    refreshHome: hoisted.refreshHome,
  }),
}))

import { MarketCard } from './MarketCard'

const realGetClientRects = HTMLElement.prototype.getClientRects
beforeAll(() => { HTMLElement.prototype.getClientRects = function () { return [{ width: 1, height: 1 }] as unknown as DOMRectList } })
afterAll(() => { HTMLElement.prototype.getClientRects = realGetClientRects })
afterEach(() => { cleanup(); hoisted.rpcs.length = 0; hoisted.answer = null; hoisted.refreshHome.mockClear() })

const setup = (onChanged = vi.fn(), showToast = vi.fn()) => {
  render(<MarketCard market="IN" currency="INR" showToast={showToast} onChanged={onChanged} />)
  return { onChanged, showToast, user: userEvent.setup() }
}

describe('MarketCard', () => {
  it('shows where the shopper is and offers no move to the same market', () => {
    setup()
    expect(screen.getByText('Registered in').parentElement!.textContent).toContain('India')
    expect(screen.getByText('Billed in').parentElement!.textContent).toContain('INR')
    expect((screen.getByRole('button', { name: 'Change market' }) as HTMLButtonElement).disabled).toBe(true)
  })

  it('asks first; staying calls nothing', async () => {
    const { user } = setup()
    await user.selectOptions(screen.getByLabelText(/Move to/), 'KE')
    await user.click(screen.getByRole('button', { name: 'Change market' }))
    const dialog = await screen.findByRole('dialog')
    expect(within(dialog).getByText(/Kenya, at its prices and VAT \(16%\)/)).toBeTruthy()
    await user.click(within(dialog).getByRole('button', { name: 'Stay where I am' }))
    expect(hoisted.rpcs).toEqual([])
  })

  it('confirming calls change_my_market and re-reads the market and the profile', async () => {
    hoisted.answer = { data: { market: 'KE', currency: 'KES', changed: true, was: 'IN', tax_rate: 16, tax_label: 'VAT' }, error: null }
    const { user, onChanged, showToast } = setup()
    await user.selectOptions(screen.getByLabelText(/Move to/), 'KE')
    await user.click(screen.getByRole('button', { name: 'Change market' }))
    await user.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Change market' }))
    await waitFor(() => expect(hoisted.rpcs).toEqual([{ fn: 'change_my_market', args: { p_market: 'KE' } }]))
    await waitFor(() => expect(onChanged).toHaveBeenCalled())
    expect(hoisted.refreshHome).toHaveBeenCalled()
    expect(showToast).toHaveBeenCalledWith('You are now registered in Kenya, billed in KES')
  })

  it("a refusal is shown in the server's words, and nothing is re-read", async () => {
    hoisted.answer = { data: null, error: { message: 'You have 3 subscriptions billed in INR. Cancel them, or let them end, before you move to Kenya: one account is billed in one currency.' } }
    const { user, onChanged } = setup()
    await user.selectOptions(screen.getByLabelText(/Move to/), 'KE')
    await user.click(screen.getByRole('button', { name: 'Change market' }))
    await user.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Change market' }))
    expect((await screen.findByRole('alert')).textContent).toContain('one account is billed in one currency')
    expect(onChanged).not.toHaveBeenCalled()
    expect(hoisted.refreshHome).not.toHaveBeenCalled()
  })
})
