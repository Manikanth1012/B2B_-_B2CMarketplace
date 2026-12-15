/* Spec 25: an operator row is linked to its login by id; Link login takes the
   login's email, which may differ from the row's, and shows the database's
   refusal (not a confirmed operator login, ambiguous, or one's own row). */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

const db = vi.hoisted(() => ({ rpc: vi.fn(), tables: {} as Record<string, unknown[]> }))
vi.mock('../../lib/supabase', () => {
  const builder = (table: string) => {
    const b: Record<string, unknown> = {}
    for (const m of ['select', 'order', 'eq']) b[m] = () => b
    b.then = (ok: (v: unknown) => unknown) => Promise.resolve({ data: db.tables[table] ?? [], error: null }).then(ok)
    return b
  }
  return { supabase: { from: (t: string) => builder(t), rpc: db.rpc } }
})

import { OperatorRoles } from './OperatorRoles'

afterEach(() => { cleanup(); db.rpc.mockReset() })

const rowOf = (name: string) => screen.getAllByText(name)[0].closest('tr') as HTMLElement

const USERS = [
  { id: 'ou-001', name: 'Anika Sharma', email: 'anika.sharma@aventa.com', role_id: 'role-001', role_name: 'Operator Admin',
    status: 'active', last_active: null, mfa_enabled: true, joined_at: '2026-01-15', sort_order: 1, user_id: 'u-1' },
  { id: 'ou-006', name: 'Karthik Menon', email: 'karthik.menon@aventa.com', role_id: 'role-005', role_name: 'Compliance Officer',
    status: 'active', last_active: null, mfa_enabled: true, joined_at: '2026-02-10', sort_order: 6, user_id: null },
]

describe('Link login', () => {
  it('offers Link login only on a row with no login, and sends the email typed', async () => {
    db.tables = { operator_roles: [], operator_users: USERS, operator_capabilities: [], operator_audit_categories: [] }
    db.rpc.mockResolvedValue({ data: { id: 'ou-006' }, error: null })
    const user = userEvent.setup()
    render(<OperatorRoles />)
    await user.click(await screen.findByRole('tab', { name: 'Users' }))
    expect(within(rowOf('Anika Sharma')).queryByRole('button', { name: /Link login/ })).toBeNull()
    const karthik = rowOf('Karthik Menon')
    expect(within(karthik).getByText('No login linked')).toBeTruthy()
    await user.click(within(karthik).getByRole('button', { name: /Link login/ }))
    const email = screen.getByLabelText('Login email')
    expect((email as HTMLInputElement).value).toBe('karthik.menon@aventa.com')
    await user.clear(email)
    await user.type(email, 'k.menon@aventa.com')
    await user.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Link login' }))
    expect(db.rpc).toHaveBeenCalledWith('link_operator_login', { p_operator_user: 'ou-006', p_email: 'k.menon@aventa.com' })
  })

  it('shows the database refusal in the form', async () => {
    db.tables = { operator_roles: [], operator_users: USERS, operator_capabilities: [], operator_audit_categories: [] }
    db.rpc.mockResolvedValue({ data: null, error: { message: 'The login for x@y.z is not a confirmed operator login, so it cannot be linked.' } })
    const user = userEvent.setup()
    render(<OperatorRoles />)
    await user.click(await screen.findByRole('tab', { name: 'Users' }))
    await user.click(within(rowOf('Karthik Menon')).getByRole('button', { name: /Link login/ }))
    await user.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Link login' }))
    expect((await screen.findByRole('alert')).textContent).toMatch(/not a confirmed operator login/)
  })
})
