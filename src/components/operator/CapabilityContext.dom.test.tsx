/* Spec 38 part 5: a screen says what the role cannot change, and disables
   the actions the server would refuse. The role and the repos are mocked. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, waitFor } from '@testing-library/react'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({
    fmtIn: (n: number, c: string) => `${c} ${Number(n).toFixed(2)}`,
    book: { currencies: [{ code: 'USD', is_reporting: true, minor_units: 2 }], rates: [] },
  }),
}))
const role = vi.hoisted(() => ({ value: null as unknown }))
vi.mock('../../lib/capabilityRepo', () => ({ loadMyRole: async () => role.value }))
vi.mock('../../lib/settlementCycleRepo', () => ({
  loadCycleBook: async () => ({ terms: [], due: [], accruing: [], runs: [] }),
  saveTerms: vi.fn(), runSettlements: vi.fn(), loadWithholdingPositions: vi.fn(),
}))

import { CapabilityProvider, ReadOnlyNotice, useCan } from './CapabilityContext'
import { SettlementRuns } from './OperatorSettlementCycles'

afterEach(() => { cleanup(); role.value = null })

const ANALYST = { id: 'role-013', name: 'Read-Only Analyst', capabilities: { audit: 'read', reports: 'read', dashboard: 'read' } }
const ADMIN = { id: 'role-001', name: 'Operator Admin', capabilities: { settlement: 'full', integrations: 'full' } }

function Probe({ cap }: { cap: string }) {
  return <span data-testid="probe">{useCan(cap) ? 'yes' : 'no'}</span>
}

describe('ReadOnlyNotice', () => {
  it('tells a Read-Only Analyst on Settlement that changes need Settlement in full', async () => {
    role.value = ANALYST
    render(<CapabilityProvider><ReadOnlyNotice view="op-settlement" /></CapabilityProvider>)
    const note = await screen.findByTestId('op-readonly')
    expect(note.textContent).toContain('Your role (Read-Only Analyst) cannot change this.')
    expect(note.textContent).toContain('Changes here need Settlement in full.')
    /* Moving a person to another role is Access, not Roles (fix round 1, M8). */
    expect(note.textContent).toContain('ask an operator who holds Access.')
    expect(note.textContent).not.toContain('holds Roles')
    expect(note.querySelector('.callout.callout--info')).toBeTruthy()
  })

  it('says nothing to a role that holds what the screen needs', async () => {
    role.value = ADMIN
    render(<CapabilityProvider><ReadOnlyNotice view="op-settlement" /><Probe cap="settlement" /></CapabilityProvider>)
    await waitFor(() => expect(screen.getByTestId('probe').textContent).toBe('yes'))
    expect(screen.queryByTestId('op-readonly')).toBeNull()
  })

  it('says nothing on a screen that needs nothing, or before the role is known', async () => {
    role.value = ANALYST
    render(<CapabilityProvider><ReadOnlyNotice view="op-dashboard" /></CapabilityProvider>)
    await waitFor(() => expect(screen.queryByTestId('op-readonly')).toBeNull())
    cleanup()
    role.value = null
    render(<CapabilityProvider><ReadOnlyNotice view="op-settlement" /><Probe cap="settlement" /></CapabilityProvider>)
    /* Unknown: everything is offered and the server answers. */
    await waitFor(() => expect(screen.getByTestId('probe').textContent).toBe('yes'))
    expect(screen.queryByTestId('op-readonly')).toBeNull()
  })

  it('outside the console (no provider) offers everything', () => {
    render(<Probe cap="settlement" />)
    expect(screen.getByTestId('probe').textContent).toBe('yes')
  })
})

describe('Settlement runs', () => {
  it('disables Run now for a role without Settlement in full, with the reason', async () => {
    role.value = ANALYST
    render(<CapabilityProvider><SettlementRuns /></CapabilityProvider>)
    const btn = (await screen.findByText('Run now')).closest('button')!
    await waitFor(() => expect(btn.disabled).toBe(true))
    expect(btn.getAttribute('title')).toBe('Running settlement needs Settlement in full.')
  })

  it('offers Run now to Operator Admin', async () => {
    role.value = ADMIN
    render(<CapabilityProvider><SettlementRuns /><Probe cap="settlement" /></CapabilityProvider>)
    await waitFor(() => expect(screen.getByTestId('probe').textContent).toBe('yes'))
    const btn = (await screen.findByText('Run now')).closest('button')!
    expect(btn.disabled).toBe(false)
  })
})
