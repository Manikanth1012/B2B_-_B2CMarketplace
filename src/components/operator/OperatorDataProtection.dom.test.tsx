/* Spec 25: Governance › Data protection — the Columns and Access tabs, the
   roles summary, approving a request, and the screen before the migration. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
const repo = vi.hoisted(() => ({
  snap: null as unknown,
  loadDataProtection: vi.fn(),
  approveUnmask: vi.fn(), refuseUnmask: vi.fn(), revokeUnmask: vi.fn(), tagColumn: vi.fn(), untagColumn: vi.fn(),
  openGrant: vi.fn(), setVisibility: vi.fn(),
}))
vi.mock('../../lib/piiRepo', () => repo)

import { OperatorDataProtection } from './OperatorDataProtection'
import { chooseOption } from '../ui/Dropdown.testing'

const SNAP = {
  available: true,
  tables: [
    { table_name: 'orders', area: 'Orders', label: 'Orders', pk_column: 'id', subject_kinds: ['shopper'], sort_order: 10 },
    { table_name: 'partner_bank', area: 'Sellers', label: 'Seller bank and tax', pk_column: 'partner_id', subject_kinds: ['seller'], sort_order: 42 },
  ],
  columns: [
    { table_name: 'orders', column_name: 'buyer_email', class: 'pi', kind: 'email', rule: 'partial_email', note: null, tagged_by: 'Seeded', tagged_at: '2026-12-14T00:00:00Z' },
    { table_name: 'partner_bank', column_name: 'iban', class: 'pii', kind: 'bank', rule: 'last4', note: 'IBAN', tagged_by: 'Seeded', tagged_at: '2026-12-14T00:00:00Z' },
  ],
  grants: [{
    id: 'g1', requested_by: 'u-9', requested_by_name: 'Divya Joshi', subject_kind: 'seller', subject_id: 'P-1', scope: 'field',
    table_name: 'partner_bank', column_name: 'iban', class: 'pii', reason: 'Payout bounced, checking the account', minutes: 60,
    status: 'pending', requested_at: '2026-12-14T09:00:00Z', decided_by_name: null, decided_at: null, decision_note: null,
    starts_at: null, expires_at: null, revoked_by_name: null, revoked_at: null,
  }],
  log: [{ id: 1, viewer: 'u-8', viewer_name: 'Karthik Menon', subject_kind: 'seller', subject_id: 'P-2', table_name: 'partner_bank', column_name: 'iban', grant_id: 'g0', read_at: '2026-12-13T10:00:00Z' }],
  roles: [
    { id: 'role-001', name: 'Operator Admin', pi: true, pii: true },
    { id: 'role-013', name: 'Read-Only Analyst', pi: false, pii: false },
  ],
}

afterEach(() => { cleanup(); vi.clearAllMocks() })

describe('Data protection', () => {
  it('lists the tagged columns by area, with class and a masked example', async () => {
    repo.loadDataProtection.mockResolvedValue(SNAP)
    render(<OperatorDataProtection />)
    const sellers = await screen.findByRole('region', { name: 'Sellers' })
    const row = within(sellers).getByText('iban').closest('tr')!
    expect(within(row).getByText('PII')).toBeTruthy()
    expect(within(row).getByText('•••• 6819')).toBeTruthy()
    const orders = screen.getByRole('region', { name: 'Orders' })
    expect(within(orders).getByText('a•••@gmail.com')).toBeTruthy()
  })

  it('says which roles see PI and PII', async () => {
    repo.loadDataProtection.mockResolvedValue(SNAP)
    render(<OperatorDataProtection />)
    const analyst = (await screen.findByText('Read-Only Analyst')).closest('tr')!
    expect(within(analyst).getAllByText('Masked')).toHaveLength(2)
    const admin = screen.getByText('Operator Admin').closest('tr')!
    expect(within(admin).getAllByText('Sees')).toHaveLength(2)
  })

  it('approves a waiting request on the Access tab, and shows the access log', async () => {
    repo.loadDataProtection.mockResolvedValue({ ...SNAP, me: { id: 'u-1', canPii: true } })
    repo.approveUnmask.mockResolvedValue({ ok: true, value: undefined })
    const user = userEvent.setup()
    render(<OperatorDataProtection />)
    await user.click(await screen.findByRole('tab', { name: /Access/ }))
    const waiting = screen.getByRole('region', { name: 'Waiting for approval' })
    expect(within(waiting).getByText('Divya Joshi')).toBeTruthy()
    expect(within(screen.getByRole('region', { name: 'Access log' })).getByText('Karthik Menon')).toBeTruthy()
    await user.click(within(waiting).getByRole('button', { name: /Approve/ }))
    await user.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Approve' }))
    expect(repo.approveUnmask).toHaveBeenCalledWith('g1', '')
    expect(await screen.findByRole('status')).toBeTruthy()
  })

  it('hides Approve and Refuse until the signed-in operator is known', async () => {
    repo.loadDataProtection.mockResolvedValue(SNAP)
    const user = userEvent.setup()
    render(<OperatorDataProtection />)
    await user.click(await screen.findByRole('tab', { name: /Access/ }))
    expect(within(screen.getByRole('region', { name: 'Waiting for approval' })).queryByRole('button', { name: /Approve/ })).toBeNull()
  })

  it('shows what the database refused', async () => {
    repo.loadDataProtection.mockResolvedValue({ ...SNAP, me: { id: 'u-1', canPii: true } })
    repo.approveUnmask.mockResolvedValue({ ok: false, reason: 'A second operator has to approve your own request.' })
    const user = userEvent.setup()
    render(<OperatorDataProtection />)
    await user.click(await screen.findByRole('tab', { name: /Access/ }))
    await user.click(within(screen.getByRole('region', { name: 'Waiting for approval' })).getByRole('button', { name: /Approve/ }))
    await user.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Approve' }))
    expect((await screen.findByRole('alert')).textContent).toMatch(/second operator/)
  })

  it('before the migration, says masking is not switched on and shows nothing else', async () => {
    repo.loadDataProtection.mockResolvedValue({ available: false, tables: [], columns: [], grants: [], log: [], roles: [] })
    render(<OperatorDataProtection />)
    expect(await screen.findByText('Masking is not switched on yet')).toBeTruthy()
    expect(screen.queryByRole('tab')).toBeNull()
  })

  it('offers no Approve or Refuse on your own request, and none to an operator who cannot see PII', async () => {
    repo.loadDataProtection.mockResolvedValue({ ...SNAP, me: { id: 'u-9', canPii: true } })
    const user = userEvent.setup()
    render(<OperatorDataProtection />)
    await user.click(await screen.findByRole('tab', { name: /Access/ }))
    expect(within(screen.getByRole('region', { name: 'Waiting for approval' })).queryByRole('button', { name: /Approve/ })).toBeNull()
    cleanup()
    repo.loadDataProtection.mockResolvedValue({ ...SNAP, me: { id: 'u-1', canPii: false } })
    render(<OperatorDataProtection />)
    await user.click(await screen.findByRole('tab', { name: /Access/ }))
    expect(within(screen.getByRole('region', { name: 'Waiting for approval' })).queryByRole('button', { name: /Refuse/ })).toBeNull()
    await user.click(screen.getByRole('tab', { name: /Columns/ }))
    expect(screen.queryByRole('button', { name: 'Tag a column' })).toBeNull()
  })

  it('opens your own approved PII grant, so the masked screens show it', async () => {
    const active = { ...SNAP.grants[0], id: 'g9', status: 'active', starts_at: '2026-12-14T09:00:00Z', expires_at: '2099-01-01T00:00:00Z', decided_by_name: 'Karthik Menon' }
    repo.loadDataProtection.mockResolvedValue({ ...SNAP, grants: [active], me: { id: 'u-9', canPii: false } })
    repo.openGrant.mockResolvedValue({ ok: true, value: undefined })
    const user = userEvent.setup()
    render(<OperatorDataProtection />)
    await user.click(await screen.findByRole('tab', { name: /Access/ }))
    await user.click(within(screen.getByRole('region', { name: 'Grants' })).getByRole('button', { name: /^Open/ }))
    expect(repo.openGrant).toHaveBeenCalledWith('g9')
    expect((await screen.findByRole('status')).textContent).toMatch(/Opened/)
  })

  it('sets who sees a field on the grid, with the subject locked at Full', async () => {
    repo.loadDataProtection.mockResolvedValue({
      ...SNAP,
      columns: SNAP.columns.map(c => ({ ...c, visibility: { seller_counterparty: 'masked', business_colleague: 'full' } })),
      me: { id: 'u-1', canPii: true },
    })
    repo.tagColumn.mockResolvedValue({ ok: true, value: undefined })
    repo.setVisibility.mockResolvedValue({ ok: true, value: undefined })
    const user = userEvent.setup()
    render(<OperatorDataProtection />)
    const orders = await screen.findByRole('region', { name: 'Orders' })
    await user.click(within(orders).getByRole('button', { name: /^Edit/ }))
    const drawer = screen.getByRole('dialog')
    expect(within(drawer).getByText('Always: everybody may see their own data.')).toBeTruthy()
    chooseOption(within(drawer).getByRole('combobox', { name: 'Read-Only Analyst sees' }), 'hidden')
    chooseOption(within(drawer).getByRole('combobox', { name: 'A seller serving the buyer sees' }), 'full')
    await user.click(within(drawer).getByRole('button', { name: 'Save' }))
    expect(repo.setVisibility).toHaveBeenCalledWith('orders', 'buyer_email', {
      seller_counterparty: 'full', business_colleague: 'full', 'role:role-013': 'hidden',
    })
  })
})
