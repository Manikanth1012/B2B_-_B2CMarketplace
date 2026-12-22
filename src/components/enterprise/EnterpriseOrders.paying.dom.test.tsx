/* An order bought on account says how it is paid for (spec 30): the estimate
   before it is invoiced, the invoice and its due date after. Nothing reaches
   the network. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

const data = vi.hoisted(() => ({ orders: [] as unknown[], book: null as unknown }))
vi.mock('../../lib/supabase', () => {
  const result = (table: string) => ({ data: table.startsWith('orders') ? data.orders : [], error: null })
  const chain = (table: string) => {
    const q: Record<string, unknown> = {}
    q.select = () => q
    q.order = () => q
    q.then = (ok: (v: unknown) => unknown) => Promise.resolve(result(table)).then(ok)
    return q
  }
  return { supabase: { from: (t: string) => chain(t) } }
})
vi.mock('../../lib/piiRepo', () => ({ piiSource: async (t: string) => t }))
vi.mock('../../lib/bundleBasketRepo', () => ({ loadBundleInfo: async () => ({ ok: true, value: [] }) }))
vi.mock('../../lib/enterpriseRepo', () => ({ loadAccount: async () => data.book }))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({ fmtIn: (n: number, c: string) => `${c} ${Number(n).toFixed(2)}`, book: { currencies: [], rates: [] } }),
}))

import { EnterpriseOrders } from './EnterpriseOrders'

const ORDER = {
  id: 'o-1', order_ref: 'ORD-882101', status: 'delivered', total: 1180, subtotal: 1000, tax: 180,
  placed_date: '01 Dec 2026', seller: 'Nimbus', vertical: 'iot', failed: false, failed_reason: null, currency: 'INR',
  stage: 4, stages: ['Ordered', 'Approved', 'Packed', 'In transit', 'Delivered'], tracking_ref: null, carrier: null,
  shipping_address: null, requisition_id: null, invoice_id: null, ordered_by: null, cost_centre: null, po_ref: null,
  payment_method: 'on_account', created_at: '2026-12-01T00:00:00Z',
}
const INVOICE = {
  id: 'INV-2007-202612-INR', account_id: 'ENT-1', period: 'Dec 2026', currency: 'INR', kind: 'oneoff', issued: '2027-01-01',
  due: '2027-01-31', recurring: 0, oneoff: 1000, tax_rate: 18, tax: 180, total: 1180, status: 'open', paid_on: null,
  po_ref: null, note: null, sort_order: 1, market: 'IN',
}
const book = (credit: unknown) => ({
  account: { id: 'ENT-1', company: 'Acme', currency: 'INR' }, me: null, members: [], roles: [], centres: [],
  policy: null, requisitions: [], lines: [], subscriptions: [], invoices: [INVOICE], invoiceLines: [],
  currencies: ['INR'], rates: [], credit, prices: [], rules: null, preferences: [],
})

afterEach(cleanup)

async function openOrder() {
  render(<EnterpriseOrders />)
  await userEvent.click(await screen.findByText('ORD-882101'))
}

describe('EnterpriseOrders: paying on account', () => {
  it('before invoicing: on account and the estimate', async () => {
    data.orders = [ORDER]
    data.book = book({ net_days: 30, on_account: 'ok' })
    await openOrder()
    expect(screen.getByText('Paying')).toBeTruthy()
    expect(screen.getByText(/^On account · Invoiced on the 1st of the month after delivery, due 30 days later: around .* if it is delivered this month\.$/)).toBeTruthy()
  })

  it('after invoicing: the invoice and its due date', async () => {
    data.orders = [{ ...ORDER, invoice_id: INVOICE.id }]
    data.book = book({ net_days: 30, on_account: 'ok' })
    await openOrder()
    expect(screen.getByText(/^On account · Invoice INV-2007-202612-INR due /)).toBeTruthy()
  })

  it('before the migration (the old free-text method): nothing extra', async () => {
    data.orders = [{ ...ORDER, payment_method: 'On account — Net 30' }]
    data.book = book(null)
    await openOrder()
    expect(screen.queryByText('Paying')).toBeNull()
  })
})
