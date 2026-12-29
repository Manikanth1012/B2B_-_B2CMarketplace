// Spec 28 task 2: the seller's and the business buyer's Reports screens, and
// one report of each, through the shared page.
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, within, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({ fmtIn: (n: number, c: string) => `${c} ${n.toFixed(2)}` }),
}))
const repo = vi.hoisted(() => ({
  run: vi.fn(), totals: vi.fn(), views: vi.fn(), options: vi.fn(),
}))
vi.mock('../../lib/reportsRepo', () => ({
  runReport: (def: unknown, f: unknown) => repo.run(def, f),
  loadReportTotals: (def: unknown, f: unknown) => repo.totals(def, f),
  loadReportViews: (id: string) => repo.views(id),
  saveReportView: vi.fn(),
  deleteReportView: vi.fn(),
  loadReportOptions: () => repo.options(),
}))
vi.mock('../../lib/billPdf', () => ({ saveBlob: vi.fn() }))

import { PartnerReports } from '../partner/PartnerReports'
import { EnterpriseReports } from '../enterprise/EnterpriseReports'

const items = () => screen.getAllByRole('button').filter(b => b.className.includes('op-report__item'))
const card = (label: string) =>
  within(screen.getByRole('group', { name: /totals$/ })).getByText(label, { selector: '.kpi-card__label' }).closest('.kpi-card') as HTMLElement

beforeEach(() => {
  Object.values(repo).forEach(f => f.mockReset())
  repo.views.mockResolvedValue({ ok: true, value: [] })
  repo.options.mockResolvedValue({ markets: [], currencies: [], sellers: [], accounts: [], categories: [] })
  repo.totals.mockResolvedValue({ ok: false, missing: false, error: 'not in this test' })
})
afterEach(cleanup)

describe('Seller › Reports', () => {
  it('lists only the seller\'s four reports, with no operator report among them', () => {
    render(<PartnerReports />)
    expect(screen.getByRole('heading', { level: 1, name: 'Reports' })).toBeTruthy()
    expect(items().map(b => b.querySelector('.op-report__item-title')!.textContent)).toEqual([
      'Sales and commission by category', 'Settlements and payouts', 'Refunds and disputes', 'Fulfilment times', 'Usage billing', 'Channel sales',
    ])
    expect(screen.queryByRole('button', { name: /Revenue by market/ })).toBeNull()
  })

  it('runs settlements through the shared function, offering no seller or market filter', async () => {
    repo.run.mockResolvedValue({ ok: true, capped: false, rows: [
      { period: 'Nov 2026', period_end: '2026-11-30', status: 'paid', currency: 'USD', statements: 1, gross: 0, commission: 0, fees: 0, refunds: 0, withholding: 2, net: 100, payout_currency: 'INR', paid_out: 8300 },
    ] })
    const user = userEvent.setup()
    render(<PartnerReports />)
    await user.click(screen.getByRole('button', { name: /Settlements and payouts/ }))
    await screen.findByText('1 row matches the filters')
    const [def] = repo.run.mock.calls[0] as [{ id: string; rpc: string }]
    expect(def.id).toBe('seller_settlements')
    expect(def.rpc).toBe('report_settlements')
    expect(screen.queryByRole('combobox', { name: 'Seller' })).toBeNull()
    expect(screen.queryByRole('combobox', { name: 'Market' })).toBeNull()
    expect(within(card('Paid out')).getByText('INR 8300.00')).toBeTruthy()
  })

  it('shows fulfilment times, and "Not available yet" before the migration', async () => {
    repo.run.mockResolvedValueOnce({ ok: false, missing: true, error: 'Could not find the function' })
    const user = userEvent.setup()
    render(<PartnerReports />)
    await user.click(screen.getByRole('button', { name: /Fulfilment times/ }))
    expect(await screen.findByText('Not available yet')).toBeTruthy()
  })
})

describe('Business › Reports', () => {
  it('lists only the account\'s three reports', () => {
    render(<EnterpriseReports />)
    expect(items().map(b => b.querySelector('.op-report__item-title')!.textContent)).toEqual([
      'Spend against budget', 'Invoices and ageing', 'Requisition approval times', 'Usage billing',
    ])
  })

  it('shows spend per currency, never mixed, with the budget beside spend in the account\'s currency only', async () => {
    repo.run.mockResolvedValue({ ok: true, capped: false, rows: [
      { cost_centre_id: 'CC-1', cost_centre: 'IT', category: 'IoT', seller: 'Nimbus', currency: 'INR', lines: 2, spend: 1000, budget_currency: 'INR', budget: 30000, share_of_budget: 3.3 },
      { cost_centre_id: 'CC-1', cost_centre: 'IT', category: 'IoT', seller: 'Nimbus', currency: 'AED', lines: 1, spend: 50, budget_currency: 'INR', budget: null, share_of_budget: null },
    ] })
    const user = userEvent.setup()
    render(<EnterpriseReports />)
    await user.click(screen.getByRole('button', { name: /Spend against budget/ }))
    await screen.findByText('2 rows match the filters')
    const spend = card('Spend')
    expect(within(spend).getByText('INR 1000.00')).toBeTruthy()
    expect(within(spend).getByText('AED 50.00')).toBeTruthy()
    expect(screen.getByText(/never added to it/)).toBeTruthy()
    const table = screen.getAllByRole('table').find(t => within(t).queryByRole('columnheader', { name: /Cost centre budget/ }))!
    const rows = within(table).getAllByRole('row')
    expect(within(rows[1]).getByText('INR 30000.00')).toBeTruthy()
    expect(within(rows[2]).getAllByText('—').length).toBeGreaterThan(0)
    await waitFor(() => expect(repo.run).toHaveBeenCalled())
    expect(screen.queryByRole('combobox', { name: 'Account' })).toBeNull()
  })
})
