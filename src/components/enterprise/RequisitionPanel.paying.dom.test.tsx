import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { useState } from 'react'
import { cleanup, render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import type { Basket } from '../../lib/requisitionBasket'
import { setReason as setLineReason } from '../../lib/requisitionBasket'
import type { AccountBook } from '../../lib/enterpriseRepo'
import type { Position } from '../../lib/credit'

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

const POSITION: Position = {
  account_id: 'ENT-1', company: 'Acme', currency: 'INR', credit_limit: 10000, deposit_held: 0,
  owed: 3000, committed: 1000, exposure: 4000, headroom: 6000, over_limit: false, band: 'medium',
  next_review: null, overdue_count: 0, oldest_overdue_due: null, net_days: 45, on_account: 'ok',
  on_account_reason: null,
}

function bookWith(credit: Position | null, invoices: unknown[] = []): AccountBook {
  return {
    account: ACCOUNT, me: ME, policy: POLICY, centres: [{ id: 'CC-1', name: 'Ops' }],
    currencies: ['INR'], rates: [], prices: [], invoices,
    rules: { account_id: 'ENT-1', off_contract: 'allow', note: null, updated_by: null, updated_on: null },
    preferences: [], credit,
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

describe('RequisitionPanel: the Paying section', () => {
  it('clear: on account, the terms, the credit left and the estimate, with no warning', async () => {
    repo.book = bookWith(POSITION)
    render(<Harness />)
    expect(await screen.findByText('Paying')).toBeTruthy()
    expect(screen.getByText('On account · Net 45')).toBeTruthy()
    expect(screen.getByText('Available credit INR 6000.00 of INR 10000.00')).toBeTruthy()
    expect(screen.getByText(/Invoiced on the 1st of the month after delivery, due 45 days later: around/)).toBeTruthy()
    expect(screen.queryByText('This will be held on credit')).toBeNull()
  })

  it('would hold for an overdue invoice, naming it, and Raise stays enabled', async () => {
    repo.book = bookWith({ ...POSITION, overdue_count: 1, on_account: 'hold', on_account_reason: 'overdue' },
      [{ id: 'INV-77', due: '2026-10-01', status: 'overdue' }])
    render(<Harness />)
    expect(await screen.findByText('This will be held on credit')).toBeTruthy()
    expect(screen.getByText(/Your account has an overdue invoice \(INV-77, due .*\)\. This will be held until finance releases it\./)).toBeTruthy()
    expect((screen.getByRole('button', { name: /Raise/ }) as HTMLButtonElement).disabled).toBe(false)
  })

  it('would hold past the limit, saying by how much', async () => {
    repo.book = bookWith({ ...POSITION, headroom: 1000, exposure: 9000 })
    render(<Harness />)
    expect(await screen.findByText('This would take you past your credit limit by INR 1000.00.')).toBeTruthy()
  })

  it('says over by once the account is past its limit', async () => {
    repo.book = bookWith({ ...POSITION, headroom: -500, exposure: 10500, over_limit: true, on_account: 'hold', on_account_reason: 'over_limit' })
    render(<Harness />)
    expect(await screen.findByText('Over by INR 500.00')).toBeTruthy()
  })

  it('would hold for a refused band', async () => {
    repo.book = bookWith({ ...POSITION, band: 'refused', on_account: 'hold', on_account_reason: 'refused_band' })
    render(<Harness />)
    expect(await screen.findByText("Your account's credit is under review.")).toBeTruthy()
  })

  it('says the position is unavailable when it did not load, and raising works as today', async () => {
    repo.book = bookWith(null)
    render(<Harness />)
    expect(await screen.findByText('Credit position unavailable')).toBeTruthy()
    await userEvent.type(screen.getByLabelText('What is it for'), 'Depot gateways')
    await userEvent.type(screen.getByLabelText('Why it is needed'), 'Depot 4 opens')
    await userEvent.selectOptions(screen.getByLabelText('Cost centre'), 'CC-1')
    await userEvent.click(screen.getByRole('button', { name: /Raise/ }))
    await waitFor(() => expect(repo.raise).toHaveBeenCalledTimes(1))
  })

  it('draws nothing before the migration (a position without the spec 30 columns)', async () => {
    const { overdue_count: _a, oldest_overdue_due: _b, net_days: _c, on_account: _d, on_account_reason: _e, ...old } = POSITION
    repo.book = bookWith(old as Position)
    render(<Harness />)
    await screen.findByLabelText('What is it for')
    expect(screen.queryByText('Paying')).toBeNull()
    expect(screen.queryByText('Credit position unavailable')).toBeNull()
  })
})
