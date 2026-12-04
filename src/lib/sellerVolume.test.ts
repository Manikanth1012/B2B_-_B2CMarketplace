/* What counts as a sale, and the volume a seller's commission tier is read
   against: the seller's own lines on paid orders, trailing twelve months, in
   the reporting currency. */
import { describe, expect, it } from 'vitest'
import { isSale, ownSales, toFulfil, trailingGross, NOT_A_SALE, type SellerOrder, type SellerLine } from './fulfilment'
import { sellerTierVolume } from './sellerVolume'
import type { Currency, Rate } from './money'

const NOW = Date.parse('2026-12-01T12:00:00Z')
const daysAgo = (n: number) => new Date(NOW - n * 86_400_000).toISOString()
const order = (id: string, over: Partial<SellerOrder> = {}): SellerOrder => ({
  id, order_ref: `ORD-${id}`, status: 'placed', buyer_name: 'B', placed_date: daysAgo(10), created_at: daysAgo(10),
  seller: null, vertical: 'iot', stage: 0, stages: ['Placed', 'Delivered'], failed: false, failed_reason: null,
  tracking_ref: null, carrier: null, total: 0, currency: 'USD', account_id: null, cost_centre: null, ordered_by: null, ...over,
})
const line = (order_id: string, product_id: string, price: number, quantity = 1): SellerLine =>
  ({ order_id, product_id, product_name: product_id, price, quantity, fulfil: null })
const cur = (code: string, is_reporting = false): Currency =>
  ({ code, name: code, symbol: code, minor_units: 2, symbol_first: true, locale: 'en-US', is_reporting, sort_order: 0 })

describe('isSale', () => {
  it('follows the database: held, awaiting payment, cancelled and failed orders sold nothing', () => {
    expect(NOT_A_SALE).toEqual(['held', 'awaiting_payment', 'cancelled', 'failed'])
    for (const status of NOT_A_SALE) expect(isSale(order('x', { status }))).toBe(false)
    expect(isSale(order('x', { failed: true }))).toBe(false)
    for (const status of ['placed', 'processing', 'delivered', 'active']) expect(isSale(order('x', { status }))).toBe(true)
  })

  it('only a paid order is one to fulfil', () => {
    expect(toFulfil(order('a'))).toBe(true)
    expect(toFulfil(order('b', { status: 'awaiting_payment' }))).toBe(false)
    expect(toFulfil(order('c', { status: 'cancelled' }))).toBe(false)
    expect(toFulfil(order('d', { stage: 1 }))).toBe(false)
  })
})

describe('ownSales and trailingGross', () => {
  const book = {
    orders: [
      order('1'), order('2', { status: 'cancelled' }), order('3', { status: 'awaiting_payment' }),
      order('4', { placed_date: daysAgo(400), created_at: daysAgo(400) }), order('5', { currency: 'INR' }),
    ],
    lines: [line('1', 'MINE', 100, 2), line('1', 'THEIRS', 999), line('2', 'MINE', 50), line('3', 'MINE', 70), line('4', 'MINE', 30), line('5', 'MINE', 8300)],
    mine: new Set(['MINE']),
  }

  it('is the seller’s own lines on paid orders only', () => {
    expect(ownSales(book).map(x => x.order.id)).toEqual(['1', '4', '5'])
  })

  it('looks back twelve months and keeps each currency apart', () => {
    expect(trailingGross(book, NOW)).toEqual([{ amount: 200, currency: 'USD' }, { amount: 8300, currency: 'INR' }])
  })

  it('converts into the reporting currency at loaded rates, and names a currency it cannot', () => {
    const rates: Rate[] = [{ base: 'USD', quote: 'INR', rate: 83, as_of: '2026-11-01', pegged: false }]
    expect(sellerTierVolume(book, { currencies: [cur('USD', true), cur('INR')], rates }, NOW))
      .toEqual({ amount: 300, currency: 'USD', missing: [] })
    expect(sellerTierVolume(book, { currencies: [cur('USD', true), cur('INR')], rates: [] }, NOW))
      .toEqual({ amount: 200, currency: 'USD', missing: ['INR'] })
  })
})
