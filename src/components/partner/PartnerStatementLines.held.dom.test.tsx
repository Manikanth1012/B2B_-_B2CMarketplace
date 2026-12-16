/* Seller › Statement lines (spec 15): a sale written but held (no rate,
   terms or plan) is shown to its seller with the reason, with or without a
   statement on file. The repo is mocked. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, within } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
const data = vi.hoisted(() => ({ snap: null as unknown }))
vi.mock('../../lib/ledgerRepo', () => ({ loadSellerStatements: async () => data.snap }))

import { PartnerStatementLines } from './PartnerStatementLines'

afterEach(() => { cleanup() })

const HELD = {
  id: 'SL-O-1', statement_id: null, partner_id: null, held_for: 'PTR-1001', order_ref: 'ORD-D2612-01',
  product_id: 'p1', product_name: 'Kestrel K7', category_id: 'devices', quantity: 1,
  gross: 0, tax: 0, commission_rate: 0, commission: 0, fees: 0, refunds: 0, net: 0,
  occurred_on: '2026-12-10', sort_order: 1, orig_currency: 'INR', orig_gross: 14999,
  held_reason: 'No USD rate for INR on or before 2026-12-10. Settling would invent a conversion.',
}

describe('PartnerStatementLines, held lines', () => {
  it('shows a held sale with its reason before any statement exists', async () => {
    data.snap = { statements: [], lines: [HELD] }
    render(<PartnerStatementLines partnerId="PTR-1001" />)
    const row = (await screen.findByText('ORD-D2612-01')).closest('tr')!
    expect(within(row).getByText(/Settling would invent a conversion/)).toBeTruthy()
    expect(within(row).getByText(/14,999.00 INR/)).toBeTruthy()
    expect(within(row).getByText('waiting')).toBeTruthy()
    expect(screen.getByText('Sold, not yet payable')).toBeTruthy()
    expect(screen.getByText(/No statement has been raised/)).toBeTruthy()
  })

  it('shows nothing extra when no sale is held', async () => {
    data.snap = { statements: [], lines: [] }
    render(<PartnerStatementLines partnerId="PTR-1001" />)
    expect(await screen.findByText(/No statement has been raised/)).toBeTruthy()
    expect(screen.queryByText('Sold, not yet payable')).toBeNull()
  })
})
