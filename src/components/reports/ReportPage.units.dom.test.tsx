/* The business reports' unit filter and Unit column (spec 31). */
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, within, waitFor } from '@testing-library/react'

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
import { SPEND_AGAINST_BUDGET, REQUISITION_APPROVALS } from '../../lib/reports/consoles'

const TODAY = '2026-12-15'

/* The report's own table, not the data table each chart carries for a screen reader. */
const rowsTableBy = (header: RegExp) => screen.getAllByRole('table').find(t => within(t).queryByRole('columnheader', { name: header }))!
const OPTIONS = {
  markets: [{ value: 'IN', label: 'India (IN)' }, { value: 'AE', label: 'United Arab Emirates (AE)' }],
  currencies: [{ value: 'INR', label: 'INR' }, { value: 'AED', label: 'AED' }],
  sellers: [{ value: 'P1', label: 'Nimbus Sensors' }],
  accounts: [], categories: [{ value: 'iot', label: 'IoT' }],
}
const SPEND = [
  { cost_centre_id: 'CC-H', cost_centre: 'Hubli', unit_id: 'H', unit: 'Hubli depot', category: 'IoT', seller: 'Nimbus', currency: 'INR',
    lines: 2, spend: 500, budget_currency: 'INR', quarter: '2026-Q4', budget: 1000, quarter_spend: 500, share_of_budget: 50 },
]

beforeEach(() => {
  Object.values(repo).forEach(f => f.mockReset())
  repo.views.mockResolvedValue({ ok: true, value: [] })
  repo.totals.mockResolvedValue({ ok: false, missing: false, error: 'not in this test' })
})
afterEach(cleanup)

describe('business reports and units', () => {
  it('sends the unit filter and shows the Unit column', async () => {
    repo.run.mockResolvedValue({ ok: true, rows: SPEND, capped: false })
    render(<ReportPage def={SPEND_AGAINST_BUDGET} options={{ ...OPTIONS, units: [{ value: 'H', label: 'Hubli depot' }] }} today={TODAY} />)
    await screen.findByText('1 row matches the filters')
    chooseOption(screen.getByRole('combobox', { name: 'Unit' }), 'H')
    await waitFor(() => expect(repo.run).toHaveBeenLastCalledWith(SPEND_AGAINST_BUDGET, { from: '2025-12-16', to: TODAY, unit: 'H' }))
    const table = rowsTableBy(/^Category/)
    expect(within(table).getByRole('columnheader', { name: /^Unit/ })).toBeTruthy()
    expect(within(table).getByText('Hubli depot')).toBeTruthy()
  })

  it('draws no unit filter and no Unit column before the migration', async () => {
    const rows = [{ month: '2026-11-01', cost_centre: 'Hubli', approval: 'finance', state: 'pending', currency: 'INR',
      requisitions: 1, value: 10, decided: 0, median_days_to_decide: null, most_days_to_decide: null }]
    repo.run.mockResolvedValue({ ok: true, rows, capped: false })
    render(<ReportPage def={REQUISITION_APPROVALS} options={OPTIONS} today={TODAY} />)
    await screen.findByText('1 row matches the filters')
    expect(screen.queryByRole('combobox', { name: 'Unit' })).toBeNull()
    expect(within(rowsTableBy(/^Approval needed/)).queryByRole('columnheader', { name: /^Unit/ })).toBeNull()
  })
})
