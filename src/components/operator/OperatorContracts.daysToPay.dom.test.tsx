/* Contracts: Days to pay on the agreement's facts and on a terms amendment
   (spec 30), saved with the wording; and as before without the column. */
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({ fmtIn: (n: number, c: string) => `${c} ${n.toFixed(2)}`, book: { currencies: [], rates: [] } }),
}))
const repo = vi.hoisted(() => ({ book: null as unknown, amend: vi.fn() }))
vi.mock('../../lib/contractsRepo', () => ({
  loadContractBook: async () => repo.book,
  renewContract: vi.fn(), terminateContract: vi.fn(),
  addAmendment: (a: unknown) => repo.amend(a),
  signedCopyUrl: vi.fn(),
}))

import { OperatorContracts } from './OperatorContracts'

const CONTRACT = {
  id: 'CTR-1', account_id: 'ENT-1', company: 'Acme', market: 'IN', title: 'Master agreement',
  signed_on: '2026-01-01', starts_on: '2026-01-01', ends_on: '2028-12-31', terms: 'Net 30', currency: 'INR',
  auto_renew: false, notice_days: 30, term_value: null, signed_by: 'Vera', signed_title: 'CFO', countersigned_by: 'Anika',
  document_name: null, document_path: null, state: 'active', superseded_by: null, terminated_on: null,
  terminated_why: null, note: null, days_left: 700, in_force: true, standing: 'in force', sort_order: 0,
}
const bookWith = (c: Record<string, unknown>) => ({
  contracts: [c], amendments: [], accounts: [{ id: 'ENT-1', company: 'Acme', status: 'active', terms: 'Net 30', currency: 'INR' }],
  spentByContract: {},
})

beforeEach(() => { repo.amend.mockReset(); repo.amend.mockResolvedValue({ ok: true, id: 'CTR-1-A1' }) })
afterEach(cleanup)

async function openAmend() {
  render(<OperatorContracts />)
  await userEvent.click((await screen.findAllByRole('button', { name: /Open/ }))[0])
  await userEvent.click(screen.getByRole('button', { name: 'Amend' }))
}

describe('Days to pay', () => {
  it('shows Net N on the facts and asks for the days with the terms, saving both', async () => {
    repo.book = bookWith({ ...CONTRACT, net_days: 30 })
    render(<OperatorContracts />)
    await userEvent.click((await screen.findAllByRole('button', { name: /Open/ }))[0])
    expect(screen.getByText('Days to pay').nextElementSibling?.textContent).toBe('Net 30')
    await userEvent.click(screen.getByRole('button', { name: 'Amend' }))

    const days = screen.getByLabelText(/Days to pay/) as HTMLInputElement
    expect(days.value).toBe('30')
    await userEvent.type(screen.getByLabelText(/What it said/), 'Payment terms: Net 30')
    await userEvent.type(screen.getByLabelText(/What it says now/), 'Payment terms: Net 45')
    await userEvent.type(screen.getByLabelText(/^Why/), 'The account asked for longer terms at its review.')
    const terms = screen.getByLabelText(/The payment terms become/)
    await userEvent.clear(terms)
    await userEvent.type(terms, 'Net 45')

    await userEvent.clear(days)
    await userEvent.type(days, '150')
    expect(screen.getByText(/at most 120/)).toBeTruthy()
    expect((screen.getByRole('button', { name: 'Record the amendment' }) as HTMLButtonElement).disabled).toBe(true)

    await userEvent.clear(days)
    await userEvent.type(days, '45')
    await userEvent.click(screen.getByRole('button', { name: 'Record the amendment' }))
    await waitFor(() => expect(repo.amend).toHaveBeenCalledTimes(1))
    expect(repo.amend.mock.calls[0][0]).toMatchObject({ kind: 'terms', terms: 'Net 45', net_days: 45, contract_id: 'CTR-1' })
  })

  it('before the migration: no days field, and the amendment is saved as before', async () => {
    repo.book = bookWith(CONTRACT)
    await openAmend()
    expect(screen.queryByLabelText(/Days to pay/)).toBeNull()
    await userEvent.type(screen.getByLabelText(/What it said/), 'Payment terms: Net 30')
    await userEvent.type(screen.getByLabelText(/What it says now/), 'Payment terms: Net 45')
    await userEvent.type(screen.getByLabelText(/^Why/), 'The account asked for longer terms at its review.')
    await userEvent.click(screen.getByRole('button', { name: 'Record the amendment' }))
    await waitFor(() => expect(repo.amend).toHaveBeenCalledTimes(1))
    expect(repo.amend.mock.calls[0][0].net_days).toBeUndefined()
  })
})
