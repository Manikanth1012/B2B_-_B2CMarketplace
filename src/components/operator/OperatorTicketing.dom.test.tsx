import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen } from '@testing-library/react'
import type { TicketingConnection } from '../../lib/ticketSla'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
const repo = vi.hoisted(() => ({
  loadConnection: vi.fn(),
  saveConnection: vi.fn(),
  testConnection: vi.fn(),
  loadMatrix: vi.fn((): Promise<unknown[]> => Promise.resolve([])),
}))
vi.mock('../../lib/ticketSlaRepo', () => repo)

import { OperatorTicketing } from './OperatorTicketing'
import type { EscalationStep } from '../../lib/ticketSla'

const ladder = (source: 'local_default' | 'central'): EscalationStep[] => ['P1', 'P2'].flatMap(priority => [
  { priority, level: 1, share_pct: 50, escalate_to: 'Team lead', source },
  { priority, level: 2, share_pct: 100, escalate_to: 'Service manager', source },
  { priority, level: 3, share_pct: 150, escalate_to: 'Head of support', source },
])

const conn = (over: Partial<TicketingConnection> = {}): TicketingConnection => ({
  id: 1, system_name: 'ServiceNow', base_url: 'https://acme.service-now.com', auth_method: 'api_key',
  secret_hint: '…k3y9', mode: 'sandbox', status: 'untested', last_test_at: null, last_test_ok: null,
  last_test_note: null, last_sync_at: null, last_error: null, last_error_at: null,
  updated_at: '2026-12-05T00:00:00Z', updated_by: null, ...over,
})

afterEach(() => { cleanup(); vi.clearAllMocks(); repo.loadMatrix.mockImplementation(() => Promise.resolve([])) })

describe('OperatorTicketing', () => {
  it('shows the escalation matrix read-only, labelled as the local default', async () => {
    repo.loadMatrix.mockResolvedValueOnce(ladder('local_default'))
    repo.loadConnection.mockResolvedValueOnce({ available: true, connection: conn() })
    render(<OperatorTicketing />)
    expect(await screen.findByText('Escalation matrix')).toBeTruthy()
    expect(screen.getByText('Local default')).toBeTruthy()
    expect(screen.getByText('The local default, until the central system sends its own.')).toBeTruthy()
    expect(screen.getAllByText('Head of support')).toHaveLength(2)
    expect(screen.getAllByText('150%')).toHaveLength(2)
    expect(screen.queryByRole('textbox', { name: /share|level/i })).toBeNull()
  })

  it('labels a matrix pulled from the central system, edited there', async () => {
    repo.loadMatrix.mockResolvedValueOnce(ladder('central'))
    repo.loadConnection.mockResolvedValueOnce({ available: true, connection: conn({ mode: 'live', status: 'connected', last_test_ok: true }) })
    render(<OperatorTicketing />)
    expect(await screen.findByText('From ServiceNow')).toBeTruthy()
    expect(screen.getByText('Edited in ServiceNow; shown here read-only.')).toBeTruthy()
  })

  it('goes live only after a passing test', async () => {
    repo.loadConnection.mockResolvedValueOnce({ available: true, connection: conn() })
    render(<OperatorTicketing />)
    const goLive = await screen.findByRole('button', { name: 'Go live' }) as HTMLButtonElement
    expect(goLive.disabled).toBe(true)
    expect(screen.getByText('Run a passing test before going live.')).toBeTruthy()
    expect(screen.getByText('Not tested')).toBeTruthy()

    const passed = conn({ status: 'test_passed', last_test_ok: true, last_test_at: '2026-12-05T01:00:00Z', last_test_note: 'ServiceNow is configured and ready.' })
    repo.testConnection.mockResolvedValueOnce({ ok: true, detail: 'ok', checks: [] })
    repo.loadConnection.mockResolvedValueOnce({ available: true, connection: passed })
    fireEvent.click(screen.getByRole('button', { name: 'Test connection' }))
    expect(await screen.findByText('Test passed')).toBeTruthy()
    expect((screen.getByRole('button', { name: 'Go live' }) as HTMLButtonElement).disabled).toBe(false)

    repo.saveConnection.mockResolvedValueOnce({ ok: true, connection: { ...passed, mode: 'live', status: 'connected' } })
    fireEvent.click(screen.getByRole('button', { name: 'Go live' }))
    expect(await screen.findByRole('button', { name: 'Back to sandbox' })).toBeTruthy()
    expect(repo.saveConnection).toHaveBeenCalledWith(
      { system_name: 'ServiceNow', base_url: 'https://acme.service-now.com', auth_method: 'api_key' }, '', 'live')
  })

  it('an unsaved change blocks the test and going live', async () => {
    repo.loadConnection.mockResolvedValueOnce({ available: true, connection: conn({ status: 'test_passed', last_test_ok: true }) })
    render(<OperatorTicketing />)
    const url = await screen.findByPlaceholderText('https://example.service-now.com')
    fireEvent.change(url, { target: { value: 'https://other.service-now.com' } })
    expect((screen.getByRole('button', { name: 'Go live' }) as HTMLButtonElement).disabled).toBe(true)
    expect((screen.getByRole('button', { name: 'Test connection' }) as HTMLButtonElement).disabled).toBe(true)
    expect(screen.getByText(/A change puts the connection back to untested/)).toBeTruthy()
  })

  it('shows only the credential hint, never the credential', async () => {
    repo.loadConnection.mockResolvedValueOnce({ available: true, connection: conn() })
    render(<OperatorTicketing />)
    expect(await screen.findByText(/One is loaded, ending …k3y9/)).toBeTruthy()
    expect((screen.getByLabelText('Credential') as HTMLInputElement).value).toBe('')
  })

  it('says so before the migration', async () => {
    repo.loadConnection.mockResolvedValueOnce({ available: false, connection: null })
    render(<OperatorTicketing />)
    expect(await screen.findByText('Not set up yet')).toBeTruthy()
    expect(screen.queryByRole('button', { name: 'Go live' })).toBeNull()
  })
})
