/* Spec 34: the business Integrations screen: register (secret shown once),
   production request, the Can raise switch, listeners, read-only members,
   and the screen before the migration and before deployment. Reads mocked. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))

const h = vi.hoisted(() => ({
  account: vi.fn(), load: vi.fn(), register: vi.fn(), raise: vi.fn(), deployed: vi.fn(), subscribe: vi.fn(),
  listeners: vi.fn(), del: vi.fn(), rotate: vi.fn(), revoke: vi.fn(),
}))
vi.mock('../../lib/enterpriseRepo', () => ({ loadAccount: () => h.account() }))
vi.mock('../../lib/devPortalRepo', () => ({
  subscribeApplication: (...a: unknown[]) => h.subscribe(...a),
  rotateCredential: (...a: unknown[]) => h.rotate(...a),
  revokeCredential: (...a: unknown[]) => h.revoke(...a),
}))
vi.mock('../../lib/tmfRepo', () => ({
  loadAccountIntegrations: () => h.load(),
  registerAccountApplication: (...a: unknown[]) => h.register(...a),
  setIntegrationCanRaise: (...a: unknown[]) => h.raise(...a),
  tokenEndpointAnswers: () => h.deployed(),
  loadListeners: () => h.listeners(),
  deleteListener: (...a: unknown[]) => h.del(...a),
}))

import { EnterpriseIntegrations } from './EnterpriseIntegrations'

const lead = { account: { id: 'ENT-1' }, me: { id: 'U1', role: 'lead' }, roles: [{ id: 'lead', can_manage_users: true, can_set_policy: true }] }
const buyer = { account: { id: 'ENT-1' }, me: { id: 'U2', role: 'buyer' }, roles: [{ id: 'buyer', can_raise: true }] }
const app = {
  id: 'APP-1', name: 'SAP Ariba', description: 'Raises quotes from purchase requests', contact_name: 'Ravi', contact_email: 'r@x.in',
  status: 'active', created_at: '2026-12-22T09:00:00Z', suspended_why: null, partner_id: null, account_id: 'ENT-1',
  owner_kind: 'account', integration_user_id: 'u-1', integration_can_raise: true,
}
const hub = {
  id: 'HUB-1', application_id: 'APP-1', api_id: 'AP-QUO', environment: 'sandbox', callback: 'https://erp.example.com/tmf', query: null,
  owner_kind: 'account', partner_id: null, account_id: 'ENT-1', state: 'active', disabled_reason: null, created_at: '2026-12-22T09:00:00Z',
  last_success_at: null, last_failure_at: '2026-12-22T10:00:00Z', failing_since: '2026-12-22T10:00:00Z', last_error: 'The listener answered 500.',
}
const integrations = (over: Record<string, unknown> = {}) => ({
  available: true, applications: [app],
  credentials: [{ id: 'CRD-1', application_id: 'APP-1', environment: 'sandbox', client_id: 'cid_sandbox_1', state: 'active' }],
  subscriptions: [{ id: 'S1', application_id: 'APP-1', version_id: 'AP-QUO@4.0.0', environment: 'sandbox', state: 'active' }],
  versions: [], listeners: { available: true, listeners: [hub], outbox: [] }, ...over,
})

function seed(book: object = lead, data: unknown = integrations(), answers = true) {
  h.account.mockResolvedValue(book)
  h.load.mockResolvedValue(data)
  h.deployed.mockResolvedValue({ base: answers ? 'https://ref.supabase.co/functions/v1/tmf-api' : null, answers })
  h.listeners.mockResolvedValue({ available: true, listeners: [hub], outbox: [] })
}

afterEach(() => { cleanup(); vi.clearAllMocks() })

describe('EnterpriseIntegrations', () => {
  it('registers an application and shows the secret once', async () => {
    seed()
    h.register.mockResolvedValue({ ok: true, data: { application_id: 'APP-2', credential_id: 'CRD-2', client_id: 'cid_sandbox_2', client_secret: 'ak_sandbox_abc', note: 'Copy the secret now.' } })
    const user = userEvent.setup()
    render(<EnterpriseIntegrations />)
    await user.click(await screen.findByRole('button', { name: /Register an application/ }))
    await user.type(screen.getByLabelText(/^Name/), 'Coupa')
    await user.type(screen.getByLabelText(/What it does/), 'Reads the catalogue')
    await user.type(screen.getByLabelText(/Contact email/), 'it@x.in')
    await user.click(screen.getByRole('button', { name: /Register and issue sandbox keys/ }))
    await waitFor(() => expect(h.register).toHaveBeenCalledWith('Coupa', 'Reads the catalogue', '', 'it@x.in', true))
    expect(await screen.findByText('ak_sandbox_abc')).toBeTruthy()
    await user.click(screen.getByRole('button', { name: /I have copied it/ }))
    expect(screen.queryByText('ak_sandbox_abc')).toBeNull()
  })

  it('sends a production request with its sentence', async () => {
    seed()
    h.subscribe.mockResolvedValue({ ok: true, data: { note: 'Sent to the marketplace.' } })
    const user = userEvent.setup()
    render(<EnterpriseIntegrations />)
    const row = (await screen.findByText('SAP Ariba')).closest('tr')!
    await user.click(within(row).getByRole('button', { name: /actions|more/i }))
    await user.click(await screen.findByRole('menuitem', { name: /Request production: Quotes/ }))
    await user.type(screen.getByLabelText(/used for in production/), 'Live purchase requests from SAP')
    await user.click(screen.getByRole('button', { name: /Send the request/ }))
    await waitFor(() => expect(h.subscribe).toHaveBeenCalledWith('APP-1', 'AP-QUO@4.0.0', 'production', ['quote:read', 'quote:write'], 'Live purchase requests from SAP'))
  })

  it('rotates a key and shows the new secret once (how a lead gets its production secret)', async () => {
    seed()
    h.rotate.mockResolvedValue({ ok: true, data: { client_id: 'cid_sandbox_9', client_secret: 'ak_sandbox_rotated', note: 'The previous key keeps working for 7 more days.' } })
    const user = userEvent.setup()
    render(<EnterpriseIntegrations />)
    const row = (await screen.findByText('SAP Ariba')).closest('tr')!
    await user.click(within(row).getByRole('button', { name: /Rotate sandbox key cid_sandbox_1/ }))
    await waitFor(() => expect(h.rotate).toHaveBeenCalledWith('CRD-1', 7))
    expect(await screen.findByText('ak_sandbox_rotated')).toBeTruthy()
  })

  it('revokes a key with a reason', async () => {
    seed()
    h.revoke.mockResolvedValue({ ok: true, data: { note: 'Calls with that key now fail with 401.' } })
    const user = userEvent.setup()
    render(<EnterpriseIntegrations />)
    const row = (await screen.findByText('SAP Ariba')).closest('tr')!
    await user.click(within(row).getByRole('button', { name: /actions|more/i }))
    await user.click(await screen.findByRole('menuitem', { name: /Revoke sandbox key cid_sandbox_1/ }))
    await user.type(screen.getByLabelText(/^Why/), 'Leaked in a ticket')
    await user.click(screen.getByRole('button', { name: /Revoke the key/ }))
    await waitFor(() => expect(h.revoke).toHaveBeenCalledWith('CRD-1', 'Leaked in a ticket'))
  })

  it('switches Can raise quotes', async () => {
    seed()
    h.raise.mockResolvedValue({ ok: true, data: { can_raise: false } })
    const user = userEvent.setup()
    render(<EnterpriseIntegrations />)
    const toggle = await screen.findByRole('switch', { name: /Can raise quotes for SAP Ariba/ })
    await user.click(toggle)
    await waitFor(() => expect(h.raise).toHaveBeenCalledWith('APP-1', false))
  })

  it('lists listeners with their failures', async () => {
    seed()
    render(<EnterpriseIntegrations />)
    expect(await screen.findByText('https://erp.example.com/tmf')).toBeTruthy()
    expect(screen.getByText('The listener answered 500.')).toBeTruthy()
  })

  it('is read-only for a member who is not the lead', async () => {
    seed(buyer)
    render(<EnterpriseIntegrations />)
    await screen.findByText('SAP Ariba')
    expect(screen.queryByRole('button', { name: /Register an application/ })).toBeNull()
    expect((screen.getByRole('switch', { name: /Can raise quotes for SAP Ariba/ }) as HTMLButtonElement).disabled).toBe(true)
  })

  it('says not set up yet before the migration', async () => {
    seed(lead, integrations({ available: false, applications: [] }))
    render(<EnterpriseIntegrations />)
    expect(await screen.findByText('Not set up yet')).toBeTruthy()
  })

  it('says not deployed yet when the token endpoint does not answer', async () => {
    seed(lead, integrations(), false)
    render(<EnterpriseIntegrations />)
    expect(await screen.findByText('Not deployed yet')).toBeTruthy()
  })
})
