import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, within, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({ fmtIn: (n: number, c: string) => `${c} ${n.toFixed(2)}` }),
}))
const repo = vi.hoisted(() => ({
  run: vi.fn(), totals: vi.fn(), views: vi.fn(), save: vi.fn(), remove: vi.fn(), options: vi.fn(), blob: vi.fn(),
}))
vi.mock('../../lib/reportsRepo', () => ({
  runReport: (def: unknown, f: unknown) => repo.run(def, f),
  loadReportTotals: (def: unknown, f: unknown) => repo.totals(def, f),
  loadReportViews: (id: string) => repo.views(id),
  saveReportView: (id: string, n: string, f: unknown) => repo.save(id, n, f),
  deleteReportView: (id: string) => repo.remove(id),
  loadReportOptions: () => repo.options(),
}))
vi.mock('../../lib/billPdf', () => ({ saveBlob: (b: Blob, n: string) => repo.blob(b, n) }))

import { chooseOption } from '../ui/Dropdown.testing'
import { ReportPage } from './ReportPage'
import { OperatorReports } from '../operator/OperatorReports'
import { REVENUE_BY_MARKET, SETTLEMENTS } from '../../lib/reports/finance'

const TODAY = '2026-12-15'

/* The report's own table, not the data table each chart carries for a screen reader. */
const rowsTableBy = (header: RegExp) => screen.getAllByRole('table').find(t => within(t).queryByRole('columnheader', { name: header }))!
const rowsTable = () => rowsTableBy(/Net to sellers/)
const readBlob = (b: Blob) => new Promise<string>(ok => { const r = new FileReader(); r.onload = () => ok(String(r.result)); r.readAsText(b) })
const card = (label: string) =>
  within(screen.getByRole('group', { name: /totals$/ })).getByText(label, { selector: '.kpi-card__label' }).closest('.kpi-card') as HTMLElement
const OPTIONS = {
  markets: [{ value: 'IN', label: 'India (IN)' }, { value: 'AE', label: 'United Arab Emirates (AE)' }],
  currencies: [{ value: 'INR', label: 'INR' }, { value: 'AED', label: 'AED' }],
  sellers: [{ value: 'P1', label: 'Nimbus Sensors' }],
  accounts: [], categories: [{ value: 'iot', label: 'IoT' }],
}
const ROWS = [
  { month: '2026-11-01', market: 'IN', currency: 'INR', lines: 4, gross: 1000, tax: 100, net_sales: 900, commission: 150, fees: 10, refunds: 0, net: 840 },
  { month: '2026-11-01', market: 'AE', currency: 'AED', lines: 1, gross: 200, tax: 20, net_sales: 180, commission: 20, fees: 0, refunds: 0, net: 180 },
  { month: '2026-12-01', market: 'IN', currency: 'INR', lines: 2, gross: 500, tax: 50, net_sales: 450, commission: 75, fees: 5, refunds: 0, net: 420 },
]

beforeEach(() => {
  Object.values(repo).forEach(f => f.mockReset())
  repo.views.mockResolvedValue({ ok: true, value: [] })
  repo.options.mockResolvedValue(OPTIONS)
  /* By default the totals call fails, so the page adds up the rows it holds. */
  repo.totals.mockResolvedValue({ ok: false, missing: false, error: 'not in this test' })
})
afterEach(cleanup)

describe('ReportPage', () => {
  it('runs the report for the last twelve months, totals per currency, and shows the rows', async () => {
    repo.run.mockResolvedValue({ ok: true, rows: ROWS, capped: false })
    render(<ReportPage def={REVENUE_BY_MARKET} options={OPTIONS} today={TODAY} />)
    expect(screen.getByRole('heading', { level: 1, name: 'Revenue by market and month' })).toBeTruthy()
    await screen.findByText('3 rows match the filters')
    expect(repo.run).toHaveBeenCalledWith(REVENUE_BY_MARKET, { from: '2025-12-16', to: TODAY })
    expect(screen.getByText(REVENUE_BY_MARKET.note!)).toBeTruthy()

    /* Net of tax: INR leads, AED is listed under it, never added. */
    const net = card('Net of tax')
    expect(within(net).getByText('INR 1350.00')).toBeTruthy()
    expect(within(net).getByText('AED 180.00')).toBeTruthy()

    const table = rowsTable()
    expect(within(table).getAllByRole('row')).toHaveLength(4)
    expect(within(table).getAllByText('Nov 2026')).toHaveLength(2)
    expect(within(table).getByRole('columnheader', { name: /Gross incl\. tax/ })).toBeTruthy()
    expect(within(table).getByRole('columnheader', { name: /^Tax/ })).toBeTruthy()
    expect(screen.getByRole('heading', { name: 'Net of tax by month' })).toBeTruthy()
  })

  it('takes the headline figures from the database totals, over every row', async () => {
    repo.run.mockResolvedValue({ ok: true, rows: ROWS, capped: false })
    repo.totals.mockResolvedValue({ ok: true, value: [
      { id: 'net_sales', currency: 'INR', total: 98765 },
      { id: 'tax', currency: 'INR', total: 1 },
      { id: 'commission', currency: 'INR', total: 2 },
      { id: 'fees', currency: 'INR', total: 3 },
    ] })
    render(<ReportPage def={REVENUE_BY_MARKET} options={OPTIONS} today={TODAY} />)
    await screen.findByText('3 rows match the filters')
    await waitFor(() => expect(within(card('Net of tax')).getByText('INR 98765.00')).toBeTruthy())
    expect(repo.totals).toHaveBeenCalledWith(REVENUE_BY_MARKET, { from: '2025-12-16', to: TODAY })
  })

  it('shows every row of a report over 1,000 rows, paged', async () => {
    const many = Array.from({ length: 1200 }, (_, i) => ({ ...ROWS[0], lines: i }))
    repo.run.mockResolvedValue({ ok: true, rows: many, capped: false })
    render(<ReportPage def={REVENUE_BY_MARKET} options={OPTIONS} today={TODAY} />)
    expect(await screen.findByText('1,200 rows match the filters')).toBeTruthy()
    expect(within(card('Net of tax')).getByText(`INR ${(900 * 1200).toFixed(2)}`)).toBeTruthy()
    expect(screen.getByRole('button', { name: 'Next page' })).toBeTruthy()
  })

  it('says the cap was hit, that the CSV holds those rows only, and what the totals cover', async () => {
    repo.run.mockResolvedValue({ ok: true, rows: ROWS, capped: true })
    render(<ReportPage def={REVENUE_BY_MARKET} options={OPTIONS} today={TODAY} />)
    expect(await screen.findByText(/Capped at 5,000 rows: the table and the CSV hold those rows only\./)).toBeTruthy()
    /* No database totals: the cards say they cover the rows shown. */
    expect(within(card('Net of tax')).getByText('Totals of the 5,000 rows shown only.')).toBeTruthy()
  })

  it('with database totals, a capped report says the totals cover every row', async () => {
    repo.run.mockResolvedValue({ ok: true, rows: ROWS, capped: true })
    repo.totals.mockResolvedValue({ ok: true, value: [{ id: 'net_sales', currency: 'INR', total: 5 }] })
    render(<ReportPage def={REVENUE_BY_MARKET} options={OPTIONS} today={TODAY} />)
    expect(await screen.findByText(/the totals cover every row/)).toBeTruthy()
  })

  it('settlements: paid out in the payout currency, totals leave out open and void and say so', async () => {
    repo.run.mockResolvedValue({ ok: true, capped: false, rows: [
      { period: 'Nov 2026', period_end: '2026-11-30', status: 'paid', currency: 'USD', statements: 2, gross: 0, commission: 0, fees: 0, refunds: 0, withholding: 3, net: 100, payout_currency: 'INR', paid_out: 8300 },
      { period: 'Dec 2026', period_end: '2026-12-31', status: 'open', currency: 'USD', statements: 5, gross: 0, commission: 0, fees: 0, refunds: 0, withholding: 9, net: 50, payout_currency: 'INR', paid_out: 4150 },
      { period: 'Dec 2026', period_end: '2026-12-31', status: 'approved', currency: 'USD', statements: 1, gross: 0, commission: 0, fees: 0, refunds: 0, withholding: 1, net: 10, payout_currency: 'INR', paid_out: 830 },
    ] })
    render(<ReportPage def={SETTLEMENTS} options={OPTIONS} today={TODAY} />)
    await screen.findByText('3 rows match the filters')
    /* Paid out counts paid statements only; payable is pending and approved. */
    expect(within(card('Paid out')).getByText('INR 8300.00')).toBeTruthy()
    expect(within(card('Payable')).getByText('INR 830.00')).toBeTruthy()
    expect(within(card('Statements')).getByText('3')).toBeTruthy()
    expect(within(rowsTableBy(/Payout \(payout currency\)/)).getAllByRole('row')).toHaveLength(4)
    expect(screen.getByRole('heading', { name: 'Paid out and payable by period' })).toBeTruthy()
    expect(within(card('Statements')).getByText('Leaves out 5 open or void statements.')).toBeTruthy()
  })

  it('sends a filter to the report and sorts the table by a column', async () => {
    repo.run.mockResolvedValue({ ok: true, rows: ROWS, capped: false })
    const user = userEvent.setup()
    render(<ReportPage def={REVENUE_BY_MARKET} options={OPTIONS} today={TODAY} />)
    await screen.findByText('3 rows match the filters')
    chooseOption(screen.getByRole('combobox', { name: 'Market' }), 'IN')
    await waitFor(() => expect(repo.run).toHaveBeenLastCalledWith(REVENUE_BY_MARKET, { from: '2025-12-16', to: TODAY, market: 'IN' }))
    /* Filters the report does not offer are not drawn. */
    expect(screen.queryByLabelText('Account')).toBeNull()

    await screen.findByText('3 rows match the filters')
    await user.click(screen.getByRole('button', { name: /Gross incl\. tax/ }))
    const first = within(rowsTable()).getAllByRole('row')[1]
    expect(within(first).getByText('INR 1000.00')).toBeTruthy()
  })

  it('refuses a range over 24 months without running it', async () => {
    repo.run.mockResolvedValue({ ok: true, rows: ROWS, capped: false })
    render(<ReportPage def={REVENUE_BY_MARKET} options={OPTIONS} today={TODAY} />)
    await screen.findByText('3 rows match the filters')
    const calls = repo.run.mock.calls.length
    const from = screen.getByLabelText('From')
    fireEvent.change(from, { target: { value: '2020-01-01' } })
    expect(await screen.findByRole('alert')).toBeTruthy()
    expect(screen.getByRole('alert').textContent).toMatch(/24 months/)
    expect(repo.run.mock.calls.length).toBe(calls)
  })

  it('downloads exactly the rows as CSV', async () => {
    repo.run.mockResolvedValue({ ok: true, rows: ROWS, capped: false })
    const user = userEvent.setup()
    render(<ReportPage def={REVENUE_BY_MARKET} options={OPTIONS} today={TODAY} />)
    await screen.findByText('3 rows match the filters')
    await user.click(screen.getByRole('button', { name: /Download CSV/ }))
    expect(repo.blob).toHaveBeenCalledTimes(1)
    const [blob, name] = repo.blob.mock.calls[0] as [Blob, string]
    expect(name).toBe('report_revenue_by_market_2025-12-16_2026-12-15.csv')
    const text = await readBlob(blob)
    expect(text.split('\n')).toEqual([
      'Month,Market,Currency,Lines,Gross incl. tax,Tax,Net of tax,Commission,Fees,Refunds,Net to sellers',
      '2026-11-01,IN,INR,4,1000,100,900,150,10,0,840',
      '2026-11-01,AE,AED,1,200,20,180,20,0,0,180',
      '2026-12-01,IN,INR,2,500,50,450,75,5,0,420',
    ])
  })

  it('says when nothing matches, and offers no CSV', async () => {
    repo.run.mockResolvedValue({ ok: true, rows: [], capped: false })
    render(<ReportPage def={SETTLEMENTS} options={OPTIONS} today={TODAY} />)
    expect(await screen.findByText('Nothing to report')).toBeTruthy()
    expect(screen.queryByRole('table')).toBeNull()
    expect((screen.getByRole('button', { name: /Download CSV/ }) as HTMLButtonElement).disabled).toBe(true)
    expect(screen.getByLabelText('Status')).toBeTruthy()
  })

  it('shows "Not available yet" before the migration, and no saved views', async () => {
    repo.run.mockResolvedValue({ ok: false, missing: true, error: 'Could not find the function' })
    repo.totals.mockResolvedValue({ ok: false, missing: true, error: 'Could not find the function' })
    repo.views.mockResolvedValue({ ok: false, missing: true, error: 'relation does not exist' })
    render(<ReportPage def={REVENUE_BY_MARKET} options={OPTIONS} today={TODAY} />)
    expect(await screen.findByText('Not available yet')).toBeTruthy()
    expect(screen.queryByRole('table')).toBeNull()
    await waitFor(() => expect(repo.views).toHaveBeenCalled())
    expect(screen.queryByLabelText('Saved views')).toBeNull()
  })

  it('saves the current filters as a view, and applies a saved one', async () => {
    repo.run.mockResolvedValue({ ok: true, rows: ROWS, capped: false })
    repo.views.mockResolvedValue({ ok: true, value: [{ id: 'v1', report_id: 'revenue_by_market', name: 'UAE only', filters: { from: '2026-01-01', to: '2026-06-30', market: 'AE' } }] })
    repo.save.mockResolvedValue({ ok: true, value: { id: 'v2', report_id: 'revenue_by_market', name: 'Default', filters: {} } })
    const user = userEvent.setup()
    render(<ReportPage def={REVENUE_BY_MARKET} options={OPTIONS} today={TODAY} />)
    await screen.findByText('3 rows match the filters')

    chooseOption(await screen.findByRole('combobox', { name: 'Saved views' }), 'v1')
    await waitFor(() => expect(repo.run).toHaveBeenLastCalledWith(REVENUE_BY_MARKET, { from: '2026-01-01', to: '2026-06-30', market: 'AE' }))

    await user.click(screen.getByRole('button', { name: 'Save view' }))
    const dialog = await screen.findByRole('dialog')
    await user.type(within(dialog).getByRole('textbox'), 'Default')
    await user.click(within(dialog).getByRole('button', { name: 'Save view' }))
    expect(repo.save).toHaveBeenCalledWith('revenue_by_market', 'Default', { from: '2026-01-01', to: '2026-06-30', market: 'AE' })
  })
})

describe('OperatorReports', () => {
  it('lists the Finance and Operations reports and opens one', async () => {
    repo.run.mockResolvedValue({ ok: true, rows: [], capped: false })
    const user = userEvent.setup()
    render(<OperatorReports />)
    expect(screen.getByRole('heading', { level: 1, name: 'Reports' })).toBeTruthy()
    expect(screen.getByRole('heading', { name: 'Finance' })).toBeTruthy()
    expect(screen.getByRole('heading', { name: 'Operations' })).toBeTruthy()
    expect(screen.getAllByRole('button', { name: /./ }).filter(b => b.className.includes('op-report__item'))).toHaveLength(11)
    /* No seller or business report on the operator's list. */
    expect(screen.queryByRole('button', { name: /Spend against budget/ })).toBeNull()
    expect(screen.queryByRole('button', { name: /Fulfilment times/ })).toBeNull()
    await user.click(screen.getByRole('button', { name: /Accounts receivable ageing/ }))
    expect(await screen.findByRole('heading', { level: 1, name: 'Accounts receivable ageing' })).toBeTruthy()
    expect(screen.getByLabelText('As of')).toBeTruthy()
    await waitFor(() => expect(repo.run).toHaveBeenCalled())
    expect((repo.run.mock.calls[0] as [unknown, Record<string, string>])[1]).toEqual(expect.objectContaining({ to: expect.any(String) }))
    await user.click(screen.getByRole('button', { name: /All reports/ }))
    expect(screen.getByRole('heading', { level: 1, name: 'Reports' })).toBeTruthy()
  })
})
