/* The order detail names how it was paid in the catalogue's words: a business
   order on account reads "On account", never the stored id (spec 30). */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({ fmtIn: (n: number, c: string) => `${c} ${n.toFixed(2)}`, book: { currencies: [], rates: [] } }),
}))
vi.mock('../../lib/riskRepo', () => ({ orderScores: async () => new Map() }))
const book = vi.hoisted(() => ({ value: null as unknown }))
vi.mock('../../lib/orderOpsRepo', () => ({
  loadOrderBook: async () => book.value,
  advance: vi.fn(), stepBack: vi.fn(), failOrder: vi.fn(), unfail: vi.fn(), setTracking: vi.fn(), removeOrder: vi.fn(),
}))
vi.mock('../../lib/gatewayRepo', () => ({
  loadPaymentCatalogue: async () => ({ methods: [{ id: 'on_account', label: 'On account' }, { id: 'card', label: 'Credit or debit card' }], markets: [] }),
}))
vi.mock('../../lib/bundleBasketRepo', () => ({ loadBundleInfo: async () => ({ ok: true, value: new Map() }) }))

import { OperatorOrders } from './OperatorOrders'

const order = (ref: string, status: string) => ({
  id: `O-${ref}`, order_ref: ref, status, total: 1500, subtotal: 1271.19, tax: 228.81, discount: 0,
  tax_rate: 18, currency: 'INR', market: 'IN', buyer_name: 'Priya Raman', buyer_email: 'priya@example.com',
  seller: 'Aventa Telecom', vertical: null, payment_method: 'card', payment_ref: 'PAY-1', tracking_ref: null,
  carrier: null, placed_date: '2026-11-12', created_at: '2026-11-12T10:00:00Z', failed: false, failed_reason: null,
  stage: 0, stages: ['Placed', 'Shipped', 'Delivered'], user_id: 'U-1', account_id: null, requisition_id: null,
  invoice_id: null, ordered_by: null, cost_centre: null, po_ref: null,
})
const line = (orderId: string) => ({
  id: `L-${orderId}`, order_id: orderId, product_id: 'SKU-1', product_name: 'Router', price: 1500, quantity: 1,
  fulfil: 'shipped', status: 'placed', bundle_selection_id: null,
})

afterEach(cleanup)

async function open(ref: string) {
  const user = userEvent.setup()
  render(<OperatorOrders />)
  await user.click(await screen.findByRole('tab', { name: 'The whole book' }))
  const row = screen.getByText(ref).closest('tr')!
  await user.click(within(row).getByRole('button', { name: 'Open' }))
  return screen.findByRole('dialog')
}

describe('OperatorOrders: how an order was paid', () => {
  it('reads "On account" for a business order, not on_account', async () => {
    book.value = {
      orders: [{ ...order('ORD-A', 'placed'), payment_method: 'on_account', account_id: 'ENT-1', user_id: null }],
      lines: [line('O-ORD-A')], pushes: [],
    }
    const dialog = await open('ORD-A')
    expect(await within(dialog).findByText('INR 1500.00 by On account')).toBeTruthy()
    expect(within(dialog).queryByText(/by on_account/)).toBeNull()
  })

  it("uses the catalogue's words for a shopper's method too", async () => {
    book.value = { orders: [order('ORD-C', 'placed')], lines: [line('O-ORD-C')], pushes: [] }
    const dialog = await open('ORD-C')
    expect(await within(dialog).findByText('INR 1500.00 by Credit or debit card')).toBeTruthy()
  })
})
