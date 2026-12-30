/* Business › Billing (spec 32): "Usage this month" and its drawer, usage and
   credit lines on the invoice detail, "Dispute this usage" filling the note,
   and nothing new before the migration. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({ fmtIn: (n: number, c: string) => `${c} ${Number(n).toFixed(2)}`, book: { rates: [], markets: [] } }),
}))
vi.mock('./money', () => ({ useAccountMoney: () => ({ money: (n: number) => Number(n).toFixed(2), money0: (n: number) => String(Math.round(n)) }) }))
vi.mock('../../lib/documentRepo', () => ({ loadDocumentSetup: async () => ({ issuer: null, template: null, ids: [], sections: [] }) }))
vi.mock('../../lib/einvoiceRepo', () => ({ loadClearanceFor: async () => null }))
vi.mock('../../lib/billAdvertRepo', () => ({ pickBillAdvert: async () => ({ source: 'none' }) }))

const repo = vi.hoisted(() => ({ book: null as unknown, usage: null as unknown, running: [] as unknown[] }))
vi.mock('../../lib/enterpriseRepo', () => ({
  loadAccount: async () => repo.book, startInvoicePayment: async () => ({ ok: false, reason: 'x' }), disputeInvoice: async () => ({ ok: true }), invoiceCsv: () => '',
}))
vi.mock('../../lib/usageRepo', () => ({
  loadUsageBook: async () => repo.usage,
  loadUsageToDate: async () => repo.running,
}))

import { EnterpriseBilling } from './EnterpriseBilling'

afterEach(cleanup)

const ACCOUNT = {
  id: 'ENT-2007', company: 'SmartBuild', legal_name: 'SmartBuild Ltd', currency: 'INR', market: 'IN', terms: 'Net 30',
  budget: 100000, fy_start: '2026-04-01', reg_type: 'Regular', registration: null, place_of_supply: 'KA',
  po_required: false, reverse_charge: false, cost_centre_on_invoice: true,
}
const SUB = { id: 'SUB-7783', name: 'IoT Connect 2 GB', seller: 'Aventa Telecom', status: 'active', quantity: 400, seats_used: 349, unit_price: 3.1, unit: 'per SIM/mo', monthly: 1240, renews: '2027-12-31', auto_renew: true, currency: 'INR', cost_centre: 'CC-4100', contract_ref: 'CTR-1' }
const INV = { id: 'INV-2007-202612-INR-S', account_id: 'ENT-2007', period: 'Dec 2026', kind: 'recurring', issued: '2027-01-01', due: '2027-01-31', recurring: 1240, oneoff: 79.92, tax_rate: 0, tax: 0, total: 1319.92, status: 'open', paid_on: null, po_ref: null, note: null, currency: 'INR' }
const LINE = (l: Record<string, unknown>) => ({ invoice_id: INV.id, seller: 'Aventa Telecom', partner_id: null, cost_centre: 'CC-4100', subscription_id: 'SUB-7783', requisition_id: null, sort_order: 1, ...l })
const LINES = [
  LINE({ id: 'L1', kind: 'subscription', description: 'IoT Connect 2 GB', quantity: 400, unit_price: 3.1, amount: 1240 }),
  LINE({ id: 'U1', kind: 'usage', description: 'IoT Connect 2 GB — Data, Dec 2026: 912.4 GB used, 800 GB included, 112.4 GB at 0.80', quantity: null, unit_price: null, amount: 89.92, usage_charge_id: 'C1', covers_month: '2026-12-01' }),
  LINE({ id: 'C1', kind: 'credit', description: 'IoT Connect 2 GB — Correction to Nov 2026 data usage: −12.5 GB', quantity: null, unit_price: null, amount: -10, usage_charge_id: 'C2', covers_month: '2026-11-01' }),
]
const BOOK = { account: ACCOUNT, invoices: [INV], invoiceLines: LINES, subscriptions: [SUB], centres: [{ id: 'CC-4100', name: 'IoT' }], loadError: null }
const METER = { id: 'M1', subscription_id: 'SUB-7783', meter: 'data', label: 'Data', unit: 'GB', included_per_unit: 2, included_fixed: 0, tiers: [], effective_from: '2026-12-01' }
const RECORDS = [
  { id: 'R1', subscription_id: 'SUB-7783', meter: 'data', occurred_on: '2026-12-01', quantity: 30, corrects: null, reason: null, late: false, recorded_by: 'Aventa network feed' },
  { id: 'R2', subscription_id: 'SUB-7783', meter: 'data', occurred_on: '2026-12-01', quantity: 26, corrects: 'R1', reason: 'Feed double-counted', late: false, recorded_by: 'Marketplace operator' },
  { id: 'R3', subscription_id: 'SUB-7783', meter: 'data', occurred_on: '2026-12-02', quantity: 28, corrects: null, reason: null, late: false, recorded_by: 'Aventa network feed' },
]
const CHARGES = [{ id: 'C1', unit: 'GB', breakdown: [{ quantity: 112.4, unit_price: 0.8 }] }]

describe('Billing with usage', () => {
  it('shows usage this month, and its records by day and corrections in a drawer', async () => {
    repo.book = BOOK
    repo.usage = { available: true, meters: [METER], records: RECORDS, charges: CHARGES }
    repo.running = [{ meter: 'data', label: 'Data', unit: 'GB', currency: 'INR', used: 54, included: 800, billable: 0, estimate: 0, breakdown: [], last_received: '2026-12-02T10:00:00Z', records: 3 }]
    render(<EnterpriseBilling />)
    expect(await screen.findByText('Usage this month')).toBeTruthy()
    expect(await screen.findByText('54 GB')).toBeTruthy()
    expect(screen.getByText('7% of the allowance')).toBeTruthy()
    fireEvent.click(screen.getByRole('button', { name: /Records/ }))
    const drawer = await screen.findByRole('dialog')
    expect(within(drawer).getByText('Feed double-counted')).toBeTruthy()
    expect(within(drawer).getAllByRole('table').length).toBeGreaterThan(0)
  })

  it('lists usage lines with their tiers, credits apart, and fills the note when usage is disputed', async () => {
    repo.book = BOOK
    repo.usage = { available: true, meters: [METER], records: RECORDS, charges: CHARGES }
    render(<EnterpriseBilling />)
    fireEvent.click((await screen.findAllByText('INV-2007-202612-INR-S'))[0])
    expect(await screen.findByText('112.4 GB at 0.80')).toBeTruthy()
    expect(screen.getByText('Credits and adjustments')).toBeTruthy()
    expect(screen.getByText(/Correction to Nov 2026 data usage/)).toBeTruthy()
    fireEvent.click(screen.getByRole('button', { name: 'Dispute this usage' }))
    const box = await screen.findByRole('textbox') as HTMLTextAreaElement
    expect(box.value).toMatch(/^Disputing usage for Dec 2026: IoT Connect 2 GB — Data, Dec 2026: 912\.4 GB used/)
  })

  it('shows no usage section before the migration', async () => {
    repo.book = { ...BOOK, invoiceLines: LINES.slice(0, 1) }
    repo.usage = { available: false, meters: [], records: [], charges: [] }
    render(<EnterpriseBilling />)
    expect(await screen.findByText('Invoices')).toBeTruthy()
    expect(screen.queryByText('Usage this month')).toBeNull()
  })
})
