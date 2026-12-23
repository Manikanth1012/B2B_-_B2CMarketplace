/* Seller › Usage (spec 32): the meters editor checks the ladder, records show
   their state, "Correct…" needs a reason, the ingest log lists refusals, and
   before the migration the screen says so. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
const repo = vi.hoisted(() => ({
  book: null as unknown, offers: [] as unknown[], listings: [] as unknown[], log: [] as unknown[],
  saved: [] as unknown[], sent: [] as unknown[],
}))
vi.mock('../../lib/usageRepo', async () => {
  const real = await vi.importActual<typeof import('../../lib/usageRepo')>('../../lib/usageRepo')
  return {
    ...real,
    loadUsageBook: async () => repo.book,
    loadProductMeters: async () => repo.offers,
    loadListings: async () => repo.listings,
    loadIngestLog: async () => repo.log,
    saveProductMeter: async (...a: unknown[]) => { repo.saved.push(a); return { ok: true } },
    recordUsage: async (r: unknown[]) => { repo.sent.push(r); return { ok: true, results: [{ index: 1, external_id: 'x', status: 'accepted', billed_next_month: false }] } },
  }
})

import { PartnerUsage } from './PartnerUsage'

afterEach(() => { cleanup(); repo.saved = []; repo.sent = [] })

const BOOK = {
  available: true,
  meters: [{ id: 'M1', subscription_id: 'SUB-7784', meter: 'archive', label: 'Archive storage', unit: 'GB', included_per_unit: 10, included_fixed: 0, tiers: [], effective_from: '2026-12-01' }],
  records: [
    { id: 'R1', subscription_id: 'SUB-7784', meter: 'archive', occurred_on: '2026-12-03', quantity: 104.5, external_id: 'DEMO-7784-20261203', source: 'seller', recorded_by: 'ClearVault', recorded_at: '2026-12-03T00:00:00Z', corrects: null, reason: null, late: false, partner_id: 'PTR-1010' },
    { id: 'R2', subscription_id: 'SUB-7784', meter: 'archive', occurred_on: '2026-11-28', quantity: 99, external_id: 'LATE-1', source: 'seller', recorded_by: 'ClearVault', recorded_at: '2026-12-03T00:00:00Z', corrects: null, reason: null, late: true, partner_id: 'PTR-1010' },
  ],
  charges: [{ subscription_id: 'SUB-7784', subscription_name: 'ClearVault Mail Defence' }],
}
const OFFER = { id: 'O1', product_id: 'SKU-6005', meter: 'archive', label: 'Archive storage', unit: 'GB', currency: 'USD', included_per_unit: 10, included_fixed: 0, tiers: [{ up_to: null, unit_price: 0.05 }], partner_id: 'PTR-1010', set_by: null, set_at: '' }
const LISTINGS = [{ id: 'SKU-6005', name: 'ClearVault Mail Defence', currency: 'USD', partner_id: 'PTR-1010' }, { id: 'SKU-6001', name: 'Firewall', currency: 'USD', partner_id: 'PTR-1010' }]
const LOG = [{ id: 'G1', called_by: 'ClearVault', source: 'seller', partner_id: 'PTR-1010', called_at: '2026-12-03T00:00:00Z', received: 3, accepted: 2, duplicate: 0, refused: 1, refusals: [{ index: 3, external_id: 'X-9', subscription_id: 'SUB-7784', reason: '2026-12-30 is in the future.' }] }]

const setup = () => {
  repo.book = BOOK; repo.offers = [OFFER]; repo.listings = LISTINGS; repo.log = LOG
  render(<PartnerUsage partnerId="PTR-1010" />)
}

describe('the seller\'s Usage screen', () => {
  it('lists the offers on each listing and checks a new ladder before it can be saved', async () => {
    setup()
    expect(await screen.findByText('beyond 0 GB at 0.05')).toBeTruthy()
    expect(screen.getByText('No usage offer — billed flat')).toBeTruthy()
    fireEvent.click(screen.getAllByRole('button', { name: 'Add a meter' })[1])
    const dialog = await screen.findByRole('dialog')
    fireEvent.change(within(dialog).getByLabelText('Meter'), { target: { value: 'data' } })
    fireEvent.change(within(dialog).getByLabelText('Name buyers read'), { target: { value: 'Data' } })
    fireEvent.change(within(dialog).getByLabelText('Unit'), { target: { value: 'GB' } })
    fireEvent.change(within(dialog).getByLabelText('Tier 1 up to'), { target: { value: '500' } })
    expect(within(dialog).getByText(/The last tier must be open/)).toBeTruthy()
    expect((within(dialog).getByRole('button', { name: 'Save meter' }) as HTMLButtonElement).disabled).toBe(true)
    fireEvent.change(within(dialog).getByLabelText('Tier 1 price'), { target: { value: '0.8' } })
    fireEvent.click(within(dialog).getByRole('button', { name: 'Add a tier' }))
    fireEvent.change(within(dialog).getByLabelText('Tier 2 price'), { target: { value: '0.5' } })
    expect(within(dialog).queryByText(/The ladder is not ready/)).toBeNull()
    fireEvent.change(within(dialog).getByLabelText('Sample quantity'), { target: { value: '600' } })
    expect(within(dialog).getByText(/500 GB at 0\.80, 100 GB at 0\.50 · USD 450\.00/)).toBeTruthy()
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save meter' }))
    await screen.findByText('Meters on your listings')
    expect(repo.saved).toHaveLength(1)
    expect(repo.saved[0]).toEqual(['SKU-6001', 'data', expect.objectContaining({ tiers: [{ up_to: 500, unit_price: 0.8 }, { up_to: null, unit_price: 0.5 }] })])
  })

  it('shows records, late ones as billed next month, and a correction needs a reason', async () => {
    setup()
    fireEvent.click(await screen.findByRole('tab', { name: /Records/ }))
    expect(screen.getByText('Billed next month')).toBeTruthy()
    expect(screen.getAllByText('ClearVault Mail Defence').length).toBeGreaterThan(0)
    fireEvent.click(screen.getAllByRole('button', { name: 'Correct…' })[0])
    const dialog = await screen.findByRole('dialog')
    const send = within(dialog).getByRole('button', { name: 'Send the correction' }) as HTMLButtonElement
    expect(send.disabled).toBe(true)
    fireEvent.change(within(dialog).getByLabelText('The true quantity'), { target: { value: '100' } })
    fireEvent.change(within(dialog).getByLabelText('Reason'), { target: { value: 'Meter reset' } })
    expect(send.disabled).toBe(false)
    fireEvent.click(send)
    await vi.waitFor(() => expect(repo.sent).toHaveLength(1))
    expect(repo.sent[0]).toEqual([expect.objectContaining({ corrects: 'R1', quantity: 100, reason: 'Meter reset' })])
  })

  it('lists the ingest log with its refusals', async () => {
    setup()
    fireEvent.click(await screen.findByRole('tab', { name: /Ingest log/ }))
    expect(screen.getByText(/X-9: 2026-12-30 is in the future\./)).toBeTruthy()
  })

  it('says usage billing is not switched on before the migration', async () => {
    repo.book = { available: false, meters: [], records: [], charges: [] }; repo.offers = []; repo.listings = []; repo.log = []
    render(<PartnerUsage partnerId="PTR-1010" />)
    expect(await screen.findByText('Usage billing is not switched on yet')).toBeTruthy()
    expect(screen.queryByRole('tab')).toBeNull()
  })
})
