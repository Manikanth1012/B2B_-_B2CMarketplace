/* Spec 38 part 8: Governance › Data protection › Requests (approve, refuse,
   Erase on an approved erasure) and Retention (policies, last night's
   counts, statutory records), each before its migration too. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
const repo = vi.hoisted(() => ({
  ERASURE_KIND: 'erasure',
  loadRequests: vi.fn(), decideRequest: vi.fn(), eraseCustomer: vi.fn(),
  loadRetention: vi.fn(), saveRetentionPolicy: vi.fn(),
  intervalDays: (a: string) => (/(\d+) year/.test(a) ? Number(/(\d+) year/.exec(a)![1]) * 365 : Number(/(\d+)/.exec(a)?.[1] ?? 0)),
  keptFor: (a: string) => a,
}))
vi.mock('../../lib/dataRightsRepo', () => repo)

import { RequestsTab, RetentionTab } from './OperatorDataRights'

const REQUESTS = [
  { id: 'DSR-100001', kind: 'erasure', raised: '2026-12-20', due: '2027-01-19', status: 'approved', user_id: '11111111-1111-1111-1111-111111111111', who: 'P. R.' },
  { id: 'DSR-100002', kind: 'erasure', raised: '2026-12-28', due: '2027-01-27', status: 'open', user_id: '22222222-2222-2222-2222-222222222222', who: 'D. O.' },
  { id: 'DSR-100003', kind: 'Everything held about me', raised: '2026-12-01', due: '2026-12-31', status: 'completed', user_id: '33333333-3333-3333-3333-333333333333', who: 'S. K.' },
]

const POLICIES = [
  { id: 'api_call_log', table_name: 'api_call_log', column_name: null, action: 'delete_row', after: '90 days', why: 'Who called which API and when.', enabled: true, sort_order: 10, updated_at: '2026-12-31T00:00:00Z', updated_by: 'Seeded' },
  { id: 'notification_log.body', table_name: 'notification_log', column_name: 'body', action: 'null_column', after: '180 days', why: 'What a message said.', enabled: true, sort_order: 20, updated_at: '2026-12-31T00:00:00Z', updated_by: 'Seeded' },
  { id: 'statutory.orders', table_name: 'orders', column_name: null, action: 'keep', after: '8 years', why: 'Orders: statutory records.', enabled: true, sort_order: 100, updated_at: '2026-12-31T00:00:00Z', updated_by: 'Seeded' },
]
const LAST = {
  ranOn: '2026-12-31', ok: true, error: null, deleted: 1545, cleared: 3, skipped: null,
  runs: [{ policy: 'api_call_log', count: 1545 }, { policy: 'notification_log.body', count: 3 }],
}

afterEach(() => { cleanup(); vi.clearAllMocks() })

describe('Requests', () => {
  it('lists the requests, and offers Approve and Refuse on an open one and Erase on an approved erasure', async () => {
    repo.loadRequests.mockResolvedValue({ available: true, requests: REQUESTS, canCompliance: true })
    render(<RequestsTab onSaid={() => {}} />)
    const table = await screen.findByRole('region', { name: 'Data requests' })
    const approved = within(table).getByText('DSR-100001', { selector: '.c-mono' }).closest('tr')!
    expect(within(approved).getByRole('button', { name: /Erase/ })).toBeTruthy()
    expect(within(approved).queryByRole('button', { name: /Approve/ })).toBeNull()
    const open = within(table).getByText('DSR-100002', { selector: '.c-mono' }).closest('tr')!
    expect(within(open).getByRole('button', { name: /Approve/ })).toBeTruthy()
    expect(within(open).queryByRole('button', { name: /Erase/ })).toBeNull()
    const done = within(table).getByText('DSR-100003', { selector: '.c-mono' }).closest('tr')!
    expect(within(done).queryByRole('button')).toBeNull()
    expect(within(approved).getByText('Erase my personal data')).toBeTruthy()
  })

  it('offers nothing to an operator without compliance in full', async () => {
    repo.loadRequests.mockResolvedValue({ available: true, requests: REQUESTS, canCompliance: false })
    render(<RequestsTab onSaid={() => {}} />)
    const table = await screen.findByRole('region', { name: 'Data requests' })
    expect(within(table).queryByRole('button')).toBeNull()
  })

  it('approves an open request', async () => {
    repo.loadRequests.mockResolvedValue({ available: true, requests: REQUESTS, canCompliance: true })
    repo.decideRequest.mockResolvedValue({ ok: true, value: undefined })
    const said = vi.fn()
    const user = userEvent.setup()
    render(<RequestsTab onSaid={said} />)
    const open = (await screen.findByText('DSR-100002', { selector: '.c-mono' })).closest('tr')!
    await user.click(within(open).getByRole('button', { name: /Approve/ }))
    await user.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Approve' }))
    expect(repo.decideRequest).toHaveBeenCalledWith('DSR-100002', 'approve', '')
    expect(said).toHaveBeenCalledWith({ ok: true, text: 'DSR-100002 is approved.' })
  })

  it('erases only once the request is typed, and says what the server refused', async () => {
    repo.loadRequests.mockResolvedValue({ available: true, requests: REQUESTS, canCompliance: true })
    repo.eraseCustomer.mockResolvedValue({ ok: false, reason: 'Erasure needs compliance in full and an approved erasure request for this customer.' })
    const user = userEvent.setup()
    render(<RequestsTab onSaid={() => {}} />)
    const row = (await screen.findByText('DSR-100001', { selector: '.c-mono' })).closest('tr')!
    await user.click(within(row).getByRole('button', { name: /Erase/ }))
    const dialog = screen.getByRole('dialog')
    const go = within(dialog).getByRole('button', { name: 'Erase' }) as HTMLButtonElement
    expect(go.disabled).toBe(true)
    await user.type(within(dialog).getByRole('textbox', { name: 'Type the request to confirm' }), 'DSR-100001')
    expect(go.disabled).toBe(false)
    await user.click(go)
    expect(repo.eraseCustomer).toHaveBeenCalledWith('11111111-1111-1111-1111-111111111111', 'DSR-100001')
    expect((await within(dialog).findByRole('alert')).textContent).toMatch(/approved erasure request/)
  })

  it('reports an erasure and its closed login', async () => {
    repo.loadRequests.mockResolvedValue({ available: true, requests: REQUESTS, canCompliance: true })
    repo.eraseCustomer.mockResolvedValue({ ok: true, value: { erasedAs: 'Erased customer 1A2B3C', loginClosed: true } })
    const said = vi.fn()
    const user = userEvent.setup()
    render(<RequestsTab onSaid={said} />)
    const row = (await screen.findByText('DSR-100001', { selector: '.c-mono' })).closest('tr')!
    await user.click(within(row).getByRole('button', { name: /Erase/ }))
    const dialog = screen.getByRole('dialog')
    await user.type(within(dialog).getByRole('textbox', { name: 'Type the request to confirm' }), 'DSR-100001')
    await user.click(within(dialog).getByRole('button', { name: 'Erase' }))
    expect(said.mock.calls[0][0].text).toMatch(/Erased customer 1A2B3C.*login is closed/)
  })

  it('before the migration, says erasure is not switched on', async () => {
    repo.loadRequests.mockResolvedValue({ available: false, requests: [], canCompliance: false })
    render(<RequestsTab onSaid={() => {}} />)
    expect(await screen.findByText('Erasure is not switched on yet')).toBeTruthy()
  })
})

describe('Retention', () => {
  it('shows the policies with last night\'s counts, and the statutory records apart, never changeable', async () => {
    repo.loadRetention.mockResolvedValue({ available: true, policies: POLICIES, last: LAST, canCompliance: true })
    render(<RetentionTab onSaid={() => {}} />)
    const policies = await screen.findByRole('region', { name: 'Policies' })
    const api = within(policies).getByText('api_call_log', { selector: '.c-mono' }).closest('tr')!
    expect(within(api).getByText('1545')).toBeTruthy()
    expect(within(api).getByText('Delete the rows')).toBeTruthy()
    expect(within(policies).queryByText('orders', { selector: '.c-mono' })).toBeNull()
    const statutory = screen.getByRole('region', { name: 'Statutory records' })
    expect(within(statutory).getByText('orders', { selector: '.c-mono' })).toBeTruthy()
    expect(within(statutory).queryByRole('button')).toBeNull()
    expect(within(screen.getByRole('region', { name: 'Last night' })).getByText(/1545 rows deleted, 3 values cleared/)).toBeTruthy()
  })

  it('changes a policy for compliance in full, and refuses fewer than 7 days on the screen', async () => {
    repo.loadRetention.mockResolvedValue({ available: true, policies: POLICIES, last: LAST, canCompliance: true })
    repo.saveRetentionPolicy.mockResolvedValue({ ok: true, value: undefined })
    const user = userEvent.setup()
    render(<RetentionTab onSaid={() => {}} />)
    const api = (await screen.findByText('api_call_log', { selector: '.c-mono' })).closest('tr')!
    await user.click(within(api).getByRole('button', { name: /Change/ }))
    const dialog = screen.getByRole('dialog')
    const days = within(dialog).getByRole('textbox', { name: 'After (days)' })
    await user.clear(days)
    await user.type(days, '3')
    await user.click(within(dialog).getByRole('button', { name: 'Save' }))
    expect(repo.saveRetentionPolicy).not.toHaveBeenCalled()
    expect(within(dialog).getByRole('alert').textContent).toMatch(/7 and 3650/)
    await user.clear(days)
    await user.type(days, '120')
    await user.click(within(dialog).getByRole('button', { name: 'Save' }))
    expect(repo.saveRetentionPolicy).toHaveBeenCalledWith('api_call_log', 120, true)
  })

  it('offers no Change without compliance, and says when the job failed', async () => {
    repo.loadRetention.mockResolvedValue({
      available: true, policies: POLICIES, canCompliance: false,
      last: { ...LAST, ok: false, error: 'permission denied (42501)' },
    })
    render(<RetentionTab onSaid={() => {}} />)
    const policies = await screen.findByRole('region', { name: 'Policies' })
    expect(within(policies).queryByRole('button')).toBeNull()
    expect(screen.getByRole('alert').textContent).toMatch(/failed/)
  })

  it('before the migration, says retention is not switched on', async () => {
    repo.loadRetention.mockResolvedValue({ available: false, policies: [], last: null, canCompliance: false })
    render(<RetentionTab onSaid={() => {}} />)
    expect(await screen.findByText('Retention is not switched on yet')).toBeTruthy()
  })
})
