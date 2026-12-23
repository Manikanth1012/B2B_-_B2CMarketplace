/* Seller › Statement lines (20261220100000): a sale on a reverse-charge or
   exempt invoice says so and shows no tax; a correcting line reads as a tax
   correction and takes the seller to the sale it corrects; the footnote and
   the export say the same. The repo is mocked. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
const data = vi.hoisted(() => ({ snap: null as unknown }))
vi.mock('../../lib/ledgerRepo', () => ({ loadSellerStatements: async () => data.snap }))

import { PartnerStatementLines } from './PartnerStatementLines'

afterEach(() => { cleanup(); vi.restoreAllMocks() })

const base = {
  partner_id: 'PTR-1003', category_id: 'security', quantity: 1, commission_rate: 12.5,
  sort_order: 1, fee_flat: 0, refunds: 0, held_reason: null,
}
const stmt = (id: string, period: string, gross: number, commission: number, fees: number, net: number) => ({
  id, partner_id: 'PTR-1003', partner_name: 'Sentinel Cyber', period, gross, commission, commission_rate: 12.5,
  fees, withholding: 0, refunds: 0, net, status: 'paid', order_count: 1, currency: 'USD', payout_currency: 'USD',
  payout_net: Math.max(net, 0), fx_rate: 1, fx_as_of: '2026-12-01',
})
const RC = { ...base, id: 'SL-O-1', statement_id: 'ss-1003-202611', order_ref: 'ORD-882101', product_id: 'SKU-6002',
  product_name: 'Sentinel MDR', gross: 290.8, tax: 0, commission: 36.35, fees: 5.73, net: 248.72,
  occurred_on: '2026-11-10', source: 'order', tax_basis: 'reverse_charge' }
const EX = { ...base, id: 'SL-O-2', statement_id: 'ss-1003-202611', order_ref: 'ORD-882102', product_id: 'SKU-6005',
  product_name: 'ClearVault Mail', gross: 100, tax: 0, commission: 12.5, fees: 0, net: 87.5,
  occurred_on: '2026-11-11', source: 'order', tax_basis: 'exempt' }
const STD = { ...base, id: 'SL-O-3', statement_id: 'ss-1003-202610', order_ref: 'ORD-882001', product_id: 'SKU-6002',
  product_name: 'Sentinel MDR', gross: 343.15, tax: 52.34, commission: 42.89, fees: 6.72, net: 293.54,
  occurred_on: '2026-10-10', source: 'order', tax_basis: 'standard' }
const TB = { ...base, id: 'SL-TB-SL-O-3-1', statement_id: 'ss-1003-202611', order_ref: 'ORD-882001', product_id: 'SKU-6002',
  product_name: 'Tax not collected: reverse charge · Sentinel MDR', gross: -52.35, tax: -52.34, commission: -6.54,
  fees: -0.99, net: -44.82, occurred_on: '2026-11-01', source: 'tax_basis', tax_basis: 'reverse_charge', refund_of: 'SL-O-3' }

const NOV = stmt('ss-1003-202611', 'Nov 2026', 338.45, 42.31, 4.74, 291.4)
const OCT = stmt('ss-1003-202610', 'Oct 2026', 343.15, 42.89, 6.72, 293.54)

describe('PartnerStatementLines, reverse charge and exemption', () => {
  it('labels an untaxed sale and shows its tax as a dash', async () => {
    data.snap = { statements: [NOV, OCT], lines: [RC, EX, TB, STD] }
    render(<PartnerStatementLines partnerId="PTR-1003" />)
    const rc = (await screen.findByText('ORD-882101')).closest('tr')!
    expect(within(rc).getByText('Reverse charge — the buyer accounts for the tax')).toBeTruthy()
    // Tax and refunds both read as a dash; the standard sale below shows its tax.
    expect(within(rc).getAllByText('—')).toHaveLength(2)
    const ex = screen.getByText('ORD-882102').closest('tr')!
    expect(within(ex).getByText('Exempt — no tax due')).toBeTruthy()
  })

  it('reads a positive correction as tax collected after all, with positive figures', async () => {
    const UNTAXED = { ...RC, id: 'SL-O-9', statement_id: 'ss-1003-202610', order_ref: 'ORD-882009' }
    const BACK = { ...TB, id: 'SL-TB-SL-O-9-1', order_ref: 'ORD-882009', refund_of: 'SL-O-9', tax_basis: 'standard',
      product_name: 'Tax collected after all: standard rate · Sentinel MDR',
      gross: 52.35, tax: 52.34, commission: 6.54, fees: 0.99, net: 44.82 }
    data.snap = { statements: [NOV, OCT], lines: [BACK, UNTAXED] }
    render(<PartnerStatementLines partnerId="PTR-1003" />)
    const row = (await screen.findByText(/Tax correction for ORD-882009 \(standard rate\)/)).closest('tr')!
    expect(within(row).getByText(/Tax collected after all: standard rate/)).toBeTruthy()
    expect(within(row).queryByText(/Tax not collected/)).toBeNull()
    expect(within(row).getByText('$52.35')).toBeTruthy()
    expect(within(row).getByRole('button', { name: /See the sale on ss-1003-202610/ })).toBeTruthy()
  })

  it('reads a correcting line as a tax correction, negative, linked to the sale it corrects', async () => {
    data.snap = { statements: [NOV, OCT], lines: [RC, EX, TB, STD] }
    render(<PartnerStatementLines partnerId="PTR-1003" />)
    const row = (await screen.findByText(/Tax correction for ORD-882001 \(reverse charge\)/)).closest('tr')!
    expect(within(row).getByText(/Tax not collected: reverse charge/)).toBeTruthy()
    expect(within(row).getByText('−$52.35')).toBeTruthy()
    expect(within(row).getByText('−$52.34')).toBeTruthy()
    expect(within(row).queryByText(/\$-/)).toBeNull()
    expect(within(row).queryByText(/Tax collected after all/)).toBeNull()
    fireEvent.click(within(row).getByRole('button', { name: /See the sale on ss-1003-202610/ }))
    const std = (await screen.findByText('ORD-882001')).closest('tr')!
    expect(within(std).getByText('$52.34')).toBeTruthy()
    expect(within(std).queryByText(/Reverse charge —/)).toBeNull()
  })

  it('says in the footnote that there is no tax to remit on these sales', async () => {
    data.snap = { statements: [NOV, OCT], lines: [RC, EX, TB, STD] }
    render(<PartnerStatementLines partnerId="PTR-1003" />)
    expect(await screen.findByText(/On reverse-charge and exempt sales no tax was\s+collected, so none is in the gross and there is none for you to remit\./)).toBeTruthy()
  })

  it('exports the tax basis of every line', async () => {
    data.snap = { statements: [NOV, OCT], lines: [RC, EX, TB, STD] }
    let csv = ''
    const OrigBlob = globalThis.Blob
    vi.stubGlobal('Blob', class extends OrigBlob {
      constructor(parts: BlobPart[], opts?: BlobPropertyBag) { super(parts, opts); csv = String(parts[0]) }
    })
    const url = globalThis.URL as unknown as { createObjectURL?: unknown; revokeObjectURL?: unknown }
    url.createObjectURL = () => 'blob:x'
    url.revokeObjectURL = () => undefined
    vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(() => undefined)
    render(<PartnerStatementLines partnerId="PTR-1003" />)
    fireEvent.click(await screen.findByRole('button', { name: /Export lines/ }))
    const [head, ...rows] = csv.trim().split(/\r?\n/)
    expect(head.split(',').at(-1)).toBe('tax_basis')
    expect(rows.find(r => r.includes('ORD-882101'))?.endsWith('reverse_charge')).toBe(true)
    expect(rows.find(r => r.includes('ORD-882102'))?.endsWith('exempt')).toBe(true)
    expect(rows.filter(r => r.includes('ORD-882001')).map(r => r.split(',').at(-1)).sort()).toEqual(['reverse_charge', 'standard'])
    vi.unstubAllGlobals()
  })
})
