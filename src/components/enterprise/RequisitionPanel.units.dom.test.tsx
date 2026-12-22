/* The requisition panel names the unit whose rule set the threshold (spec 31). */
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { useState } from 'react'
import { cleanup, render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import type { Basket } from '../../lib/requisitionBasket'
import { setReason as setLineReason } from '../../lib/requisitionBasket'
import type { AccountBook } from '../../lib/enterpriseRepo'
import { buildTree } from '../../lib/businessUnits'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))

const repo = vi.hoisted(() => ({
  book: null as unknown as AccountBook,
  raise: vi.fn(),
}))
vi.mock('../../lib/enterpriseRepo', () => ({
  loadAccount: () => Promise.resolve(repo.book),
  raiseRequisition: (args: unknown) => repo.raise(args),
}))
/* Raise re-reads the prices and rules; here they read back as the book has them. */
vi.mock('../../lib/priceBookRepo', () => ({
  loadAccountPrices: () => Promise.resolve({ ok: true, value: repo.book.prices }),
  loadBuyingRules: () => Promise.resolve({ ok: true, value: repo.book.rules }),
  loadPublishedPrices: () => Promise.resolve({ ok: true, value: new Map([['SKU-9001', { price: 1000, floor_price: null }]]) }),
}))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({ fmtIn: (n: number, c: string) => `${c} ${n.toFixed(2)}`, book: null }),
}))

/* Stable, as the real context's is: the drawer refocuses itself whenever setOpen changes. */
const ctx = vi.hoisted(() => ({ basket: null as unknown, setBasket: null as unknown, setOpen: () => {} }))
vi.mock('../../lib/RequisitionContext', () => ({
  useRequisition: () => {
    const basket = ctx.basket as Basket
    const setBasket = ctx.setBasket as (b: Basket) => void
    return {
      basket, open: true, setOpen: ctx.setOpen,
      setQuantity: () => ({ ok: true, basket }), remove: () => {}, removeBundle: () => {},
      setReason: (id: string, reason: string) => {
        const r = setLineReason(basket, id, reason)
        if (r.ok) setBasket(r.basket)
        return r
      },
      empty: () => {}, total: basket.lines.reduce((n, l) => n + l.quantity * l.unit_price, 0),
      count: basket.lines.reduce((n, l) => n + l.quantity, 0),
      /* Kept-basket plumbing (spec 11): nothing kept here, nothing flagged. */
      restored: null, dismissRestored: () => {}, keepError: null,
      sync: () => Promise.resolve(ctx.basket as Basket), acceptFlag: () => Promise.resolve({ ok: true }),
      raised: () => Promise.resolve(),
    }
  },
}))

import { RequisitionPanel } from './RequisitionPanel'

const ACCOUNT = {
  id: 'ENT-1', company: 'Acme', legal_name: 'Acme Ltd', segment: 'mid', industry: 'x', sites: 1, staff: 1,
  terms: 'net 30', currency: 'INR', market: 'IN', fy_starts: '2026-04-01', budget_year: 1e7,
  reg_type: 'x', registration: null, place_of_supply: 'x', po_required: false, reverse_charge: false,
  cost_centre_on_invoice: false, tax_exempt: false, exempt_cert: null, status: 'active',
}
const POLICY = {
  account_id: 'ENT-1', threshold: 400000, security_signoff: true, duplicate_flag: false,
  auto_approve_renewals: false, self_approve: false, note: '', updated_by: null, updated_on: null,
}
const ME = {
  id: 'EU-1', account_id: 'ENT-1', user_id: null, name: 'V', email: 'v@x', title: 'Lead', role: 'procurement-lead',
  can_raise: true, approves_finance: true, approves_it: false, approve_limit: null, cost_centre: null,
  phone: null, mfa: false, status: 'active', sort_order: 0,
}

const UNITS = buildTree([
  { id: 'R', account_id: 'ENT-1', parent_id: null, name: 'Acme', code: null, sort_order: 0 },
  { id: 'K', account_id: 'ENT-1', parent_id: 'R', name: 'Karnataka', code: null, sort_order: 0 },
]).units

function book(units: boolean): AccountBook {
  return {
    account: ACCOUNT, me: { ...ME, unit_id: 'R' }, policy: POLICY,
    centres: [{ id: 'CC-1', name: 'Ops', unit_id: 'R' }, { id: 'CC-K', name: 'Hubli', unit_id: 'K' }],
    currencies: ['INR'], rates: [], prices: [],
    rules: { account_id: 'ENT-1', off_contract: 'allow', note: null, updated_by: null, updated_on: null },
    preferences: [],
    units: units ? UNITS : null,
    unitRules: units ? [{ unit_id: 'K', account_id: 'ENT-1', threshold: 1000, security_signoff: null, self_approve: null, off_contract: null, note: null }] : [],
  } as unknown as AccountBook
}

const LINE = {
  product_id: 'SKU-9001', name: 'Gateway', seller: 'Nimbus', partner_id: 'P-1', quantity: 2, unit_price: 1000,
  model: 'oneoff' as const, vertical: 'iot', unit: null, on_contract: false,
}

function Harness() {
  const [basket, setBasket] = useState<Basket>({ currency: 'INR', lines: [LINE] })
  ctx.basket = basket
  ctx.setBasket = setBasket
  return <RequisitionPanel onRaised={() => {}} />
}

beforeEach(() => {
  repo.raise.mockReset()
  repo.raise.mockResolvedValue({ ok: true, note: 'Raised' })
  Element.prototype.scrollIntoView = vi.fn()
})
afterEach(cleanup)

describe('RequisitionPanel and business units', () => {
  it('names the unit whose threshold applies once its cost centre is chosen, and sends the units', async () => {
    repo.book = book(true)
    render(<Harness />)
    expect(await screen.findByText(/Below the INR 400000.00 threshold and not a security purchase/)).toBeTruthy()
    await userEvent.selectOptions(screen.getByLabelText('Cost centre'), 'CC-K')
    expect(await screen.findByText('At or above the INR 1000.00 threshold set for Karnataka — finance approval required')).toBeTruthy()
    await userEvent.type(screen.getByLabelText('What is it for'), 'Depot gateways')
    await userEvent.type(screen.getByLabelText('Why it is needed'), 'Depot 4 opens')
    await userEvent.click(screen.getByRole('button', { name: /Raise/ }))
    await waitFor(() => expect(repo.raise).toHaveBeenCalledTimes(1))
    const args = repo.raise.mock.calls[0][0]
    expect(args.units).toHaveLength(2)
    expect(args.unitRules[0].threshold).toBe(1000)
  })

  it('reads as before without units', async () => {
    repo.book = book(false)
    render(<Harness />)
    await userEvent.selectOptions(await screen.findByLabelText('Cost centre'), 'CC-K')
    expect(await screen.findByText(/Below the INR 400000.00 threshold and not a security purchase/)).toBeTruthy()
    expect(screen.queryByText(/set for/)).toBeNull()
  })
})
