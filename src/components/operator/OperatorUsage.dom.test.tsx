/* Operator › Usage (spec 32): each tab, attaching a meter, and the screen
   before the migration. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({ useMarket: () => ({ fmtIn: (n: number, c: string) => `${c} ${Number(n).toFixed(2)}` }) }))
const repo = vi.hoisted(() => ({ book: null as unknown, attached: [] as unknown[] }))
vi.mock('../../lib/usageRepo', async () => {
  const real = await vi.importActual<typeof import('../../lib/usageRepo')>('../../lib/usageRepo')
  return {
    ...real,
    loadUsageBook: async () => repo.book,
    loadNotRated: async () => [{ covers_month: '2026-12-01', subscription_id: 'SUB-9', meter: 'data', account_id: 'ENT-2003', currency: 'KES' }],
    loadUsageSkips: async () => [{ account: 'ENT-2003', currency: 'KES', reason: 'Usage for Dec 2026 is not rated yet.', ran_on: '2027-01-01' }],
    loadSubscriptions: async () => [
      { id: 'SUB-7783', name: 'IoT Connect 2 GB', account_id: 'ENT-2007', product_id: 'SKU-5002', status: 'active', currency: 'INR', seller: 'Aventa Telecom' },
      { id: 'SUB-7790', name: 'IoT Connect 500 MB', account_id: 'ENT-2007', product_id: 'SKU-5001', status: 'active', currency: 'INR', seller: 'Aventa Telecom' },
    ],
    loadProductMeters: async () => [
      { id: 'O1', product_id: 'SKU-5002', meter: 'data', label: 'Data', unit: 'GB', currency: 'INR', included_per_unit: 2, included_fixed: 0, tiers: [{ up_to: null, unit_price: 66 }], partner_id: null },
      { id: 'O2', product_id: 'SKU-5001', meter: 'data', label: 'Data', unit: 'GB', currency: 'INR', included_per_unit: 0.5, included_fixed: 0, tiers: [{ up_to: null, unit_price: 70 }], partner_id: null },
    ],
    loadIngestLog: async () => [{ id: 'G1', called_by: 'Aventa network feed', source: 'integration', partner_id: null, called_at: '2026-12-03T00:00:00Z', received: 31, accepted: 31, duplicate: 0, refused: 0, refusals: [] }],
    attachSubscriptionMeter: async (...a: unknown[]) => { repo.attached.push(a); return { ok: true } },
  }
})

import { OperatorUsage } from './OperatorUsage'

afterEach(() => { cleanup(); repo.attached = [] })

const BOOK = {
  available: true,
  meters: [{ id: 'M1', subscription_id: 'SUB-7783', meter: 'data', label: 'Data', unit: 'GB', included_per_unit: 2, included_fixed: 0, tiers: [{ up_to: 500, unit_price: 66 }, { up_to: null, unit_price: 41 }], effective_from: '2026-12-01' }],
  records: [{ id: 'R1', subscription_id: 'SUB-7783', meter: 'data', occurred_on: '2026-12-01', quantity: 27.3, external_id: 'DEMO-7783-20261201', source: 'integration', recorded_by: 'Aventa network feed', recorded_at: '', corrects: null, reason: null, late: false, partner_id: null }],
  charges: [
    { id: 'C1', subscription_id: 'SUB-7783', meter: 'data', covers_month: '2026-01-01', kind: 'adjustment', state: 'pending', quantity: 700, included: 800, billable: 0, amount: -88, quantity_delta: -40, breakdown: [], currency: 'INR', label: 'Data', unit: 'GB', account_id: 'ENT-2007', subscription_name: 'IoT Connect 2 GB', company: 'SmartBuild' },
  ],
}

describe('the operator\'s Usage screen', () => {
  it('lists what is not rated, the accounts held back and the pending charges, old ones flagged', async () => {
    repo.book = BOOK
    render(<OperatorUsage />)
    expect(await screen.findByText(/held back by usage not rated yet/)).toBeTruthy()
    expect(screen.getByText('SUB-9')).toBeTruthy()
    expect(screen.getByText('INR -88.00')).toBeTruthy()
    expect(screen.getByText('Credit')).toBeTruthy()
    expect(screen.getByText(/older than a month/)).toBeTruthy()
  })

  it('shows subscriptions with meters and attaches one from a month start', async () => {
    repo.book = BOOK
    render(<OperatorUsage />)
    fireEvent.click(await screen.findByRole('tab', { name: /Subscriptions with meters/ }))
    expect(screen.getByText(/Data from Dec 2026: 2 GB per unit included, to 500 GB at 66\.00, beyond 500 GB at 41\.00/)).toBeTruthy()
    expect(screen.getByText('None yet — billed flat')).toBeTruthy()
    fireEvent.click(screen.getByRole('button', { name: 'Attach a meter' }))
    const dialog = await screen.findByRole('dialog')
    fireEvent.change(within(dialog).getByLabelText('From the month'), { target: { value: '2027-01' } })
    fireEvent.click(within(dialog).getByRole('button', { name: 'Attach' }))
    await vi.waitFor(() => expect(repo.attached).toHaveLength(1))
    expect(repo.attached[0]).toEqual(['SUB-7790', 'data', { effective_from: '2027-01-01' }])
  })

  it('lists records with Record usage, and the ingest log', async () => {
    repo.book = BOOK
    render(<OperatorUsage />)
    fireEvent.click(await screen.findByRole('tab', { name: /Records and corrections/ }))
    expect(screen.getByText('DEMO-7783-20261201')).toBeTruthy()
    expect(screen.getByRole('button', { name: 'Record usage' })).toBeTruthy()
    fireEvent.click(screen.getByRole('tab', { name: /Ingest log/ }))
    expect(screen.getByText('Aventa network feed')).toBeTruthy()
  })

  it('says usage billing is not switched on before the migration', async () => {
    repo.book = { available: false, meters: [], records: [], charges: [] }
    render(<OperatorUsage />)
    expect(await screen.findByText('Usage billing is not switched on yet')).toBeTruthy()
  })
})
