/* Seller › Statement lines (spec 33): sales held under buyer protection are a
   group of their own, counted apart from structural holds, with the date and
   the original amount. Before the migration there is no protection_id and the
   held list reads as before. The repo is mocked. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, within } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
const data = vi.hoisted(() => ({ snap: null as unknown }))
vi.mock('../../lib/ledgerRepo', () => ({ loadSellerStatements: async () => data.snap }))

import { PartnerStatementLines } from './PartnerStatementLines'

afterEach(() => { cleanup() })

const LINE = (over: Record<string, unknown>) => ({
  id: 'SL-O-1', statement_id: null, partner_id: null, held_for: 'PTR-1004', order_ref: 'ORD-1',
  product_id: 'p1', product_name: 'Sensor', category_id: 'iot', quantity: 1,
  gross: 0, tax: 0, commission_rate: 0, commission: 0, fees: 0, refunds: 0, net: 0,
  occurred_on: '2026-12-20', sort_order: 1, orig_currency: 'INR', orig_gross: 1200, held_reason: null, ...over,
})

describe('PartnerStatementLines, buyer protection', () => {
  it('lists protection holds apart from the structural ones', async () => {
    data.snap = { statements: [], lines: [
      LINE({ id: 'SL-P', order_ref: 'ORD-PROT', protection_id: 'PRT-1001', held_reason: 'Held under buyer protection until 27 Dec 2026.' }),
      LINE({ id: 'SL-H', order_ref: 'ORD-RATE', held_reason: 'No USD rate for INR on or before 2026-12-20.' }),
    ] }
    render(<PartnerStatementLines partnerId="PTR-1004" />)
    const prot = (await screen.findByText('Paid, held under buyer protection')).closest('section') ?? document.body
    expect(screen.getByText(/1 sale is paid by the buyer and held/)).toBeTruthy()
    const row = screen.getByText('ORD-PROT').closest('tr')!
    expect(within(row).getByText(/until 27 Dec 2026/)).toBeTruthy()
    expect(within(row).getByText(/1,200.00 INR/)).toBeTruthy()
    expect(prot).toBeTruthy()
    expect(screen.getByText('Sold, not yet payable')).toBeTruthy()
    expect(screen.getByText(/1 sale is recorded but cannot be paid/)).toBeTruthy()
  })

  it('reads as before when nothing is protected', async () => {
    data.snap = { statements: [], lines: [LINE({ held_reason: 'No settlement terms are agreed with this seller.' })] }
    render(<PartnerStatementLines partnerId="PTR-1004" />)
    expect(await screen.findByText('Sold, not yet payable')).toBeTruthy()
    expect(screen.queryByText('Paid, held under buyer protection')).toBeNull()
  })
})
