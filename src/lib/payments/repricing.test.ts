// The repricing port (spec 38 part 2, section 4): the database totals a basket
// order by `basketMoney`'s own rule. Both sides are pinned to one table of
// figures: basketMoney here, and basket_line_figures in the migration's
// self-check (which raises, so the apply fails, if the SQL disagrees).
import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'
import { basketMoney } from '../basket'

const migration = readFileSync(new URL('../../../supabase/migrations/20261229200000_payments_are_decided_by_the_server.sql', import.meta.url), 'utf8')
const checkout = readFileSync(new URL('../../components/Checkout.tsx', import.meta.url), 'utf8')

/* price, quantity, rate (%), price includes tax, net, tax, total */
const TABLE: [number, number, number, boolean, number, number, number][] = [
  [549, 1, 18, true, 465.25, 83.75, 549.00],
  [64999, 2, 18, true, 110167.80, 19830.20, 129998.00],
  [1299, 3, 16, true, 3359.48, 537.52, 3897.00],
  [49.99, 1, 5, true, 47.61, 2.38, 49.99],
  [0.25, 1, 18, false, 0.25, 0.05, 0.30],
  [100, 1, 0, true, 100.00, 0.00, 100.00],
  [12.5, 3, 16, false, 37.50, 6.00, 43.50],
  [799, 1, 18, true, 677.12, 121.88, 799.00],
]

const line = (price: number, quantity: number, inclusive: boolean) => ({
  id: 'L', product_id: 'P', quantity, saved: false, product: { price, price_includes_tax: inclusive },
})

const sqlNum = (n: number) => (Number.isInteger(n) ? String(n) : String(n))
const sqlMoney = (n: number) => n.toFixed(2)

describe('the repricing port', () => {
  it.each(TABLE)('%s x %s at %s%% (inclusive %s) is %s / %s / %s, as basketMoney says', (price, qty, rate, inclusive, net, tax, total) => {
    expect(basketMoney([line(price, qty, inclusive)], rate)).toEqual({ net, tax, total, inclusive })
  })

  it('the self-check holds the server to the same table', () => {
    const at = migration.indexOf('the repricing figures, pinned')
    expect(at).toBeGreaterThan(0)
    const block = migration.slice(at, migration.indexOf('as t(price, qty, rate, inclusive, net, tax, total)', at))
    for (const [price, qty, rate, inclusive, net, tax, total] of TABLE) {
      const row = new RegExp(`\\(${sqlNum(price).replace('.', '\\.')}::numeric,\\s+${qty},\\s+${rate}::numeric,\\s+${inclusive},\\s+${sqlMoney(net).replace('.', '\\.')}::numeric,\\s+${sqlMoney(tax).replace('.', '\\.')}::numeric,\\s+${sqlMoney(total).replace('.', '\\.')}::numeric\\)`)
      expect(block, `${price} x ${qty}`).toMatch(row)
    }
  })

  it('sums an order line by line, as an order of mixed lines', () => {
    const m = basketMoney([line(549, 1, true), line(0.25, 1, false)], 18)
    expect(m).toEqual({ net: 465.50, tax: 83.80, total: 549.30, inclusive: false })
  })

  it('ports the rule line for line: inclusive works the tax back out, exclusive adds it, each to two places', () => {
    const f = migration.slice(migration.indexOf('create or replace function public.basket_line_figures('))
    const body = f.slice(0, f.indexOf('end blf $$;'))
    expect(body).toContain('v_shelf  numeric := round(coalesce(p_price, 0) * coalesce(p_quantity, 0), 2);')
    expect(body).toContain('v_before := round(v_shelf / (1 + v_r), 2);')
    expect(body).toContain('o_tax := round(v_shelf - v_before, 2);')
    expect(body).toContain('v_added := round(v_shelf * v_r, 2);')
    expect(body).toContain('o_total := round(v_shelf + v_added, 2);')
    /* An order's figures are the sum of its lines' at its market's rate; a
       product with no flag is inclusive, as basketMoney assumes. */
    expect(migration).toContain('coalesce(p.price_includes_tax, true) as inclusive')
    expect(migration).toContain('select m.tax_rate into o_rate from public.markets m where m.code = v_market;')
  })

  it('applies no promotion, because checkout applies none: discount 0 on both sides', () => {
    expect(checkout).toContain('discount: 0,')
    expect(checkout).not.toMatch(/promotion|promo_code|operator_promotions/)
    expect(migration).toContain('new.discount := 0;')
    expect(migration).toContain('set subtotal = v_f.o_net, tax = v_f.o_tax, total = v_f.o_total, discount = 0, tax_rate = v_f.o_rate')
  })

  it('checkout charges the total it showed, which is the server total of the same lines', () => {
    expect(checkout).toContain('const { net: subtotal, tax, total, inclusive } = basketMoney(cartItems, taxRate)')
    expect(checkout).toContain('const started = await startPayment({ reference, amount: total, method })')
  })
})
