import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

type Answer = { data: unknown; error: unknown }
let answers: Record<string, Answer> = {}
const asked: unknown[] = []

vi.mock('../../lib/supabase', () => ({
  supabase: {
    rpc: async (name: string, args: { p_table: string }) => {
      asked.push({ name, args })
      return answers[args.p_table] ?? { data: null, error: { code: 'PGRST202', message: 'Could not find the function public.verify_audit_chain' } }
    },
  },
}))
import { AuditChainCard, chainLine } from './AuditChainCard'

const intact = (table: string, checked: number): Answer => ({
  data: { table, intact: true, checked, since: '2026-12-31T09:30:00Z', first_seq: 1, last_seq: checked, last_at: '2026-12-31T09:30:00Z', broken: null },
  error: null,
})

beforeEach(() => { answers = {}; asked.length = 0 })
afterEach(cleanup)

describe('Verify chain', () => {
  it('shows nothing as verified until it has been checked', () => {
    render(<AuditChainCard />)
    expect(screen.getByRole('button', { name: 'Verify chain' })).toBeTruthy()
    expect(screen.getByText(/Not verified yet/)).toBeTruthy()
    expect(screen.queryByText('Intact')).toBeNull()
    expect(asked).toEqual([])
  })

  it('says "Intact since <date>" for both logs', async () => {
    answers = { operator_audit_log: intact('operator_audit_log', 4579), consumer_audit_log: intact('consumer_audit_log', 25) }
    render(<AuditChainCard />)
    await userEvent.setup().click(screen.getByRole('button', { name: 'Verify chain' }))
    expect(await screen.findAllByText('Intact')).toHaveLength(2)
    expect(screen.getAllByText(/^Intact since /)).toHaveLength(2)
    expect(screen.getByText('4579 entries checked')).toBeTruthy()
    expect(screen.getByText('25 entries checked')).toBeTruthy()
    expect(asked.map(a => (a as { args: { p_table: string } }).args.p_table)).toEqual(['operator_audit_log', 'consumer_audit_log'])
  })

  it('names the first broken link and why', async () => {
    answers = {
      operator_audit_log: {
        data: { table: 'operator_audit_log', intact: false, checked: 12, since: '2026-12-31T09:30:00Z', first_seq: 1, last_seq: 12,
          broken: { id: 'AUD-ZZ999-2', seq: 13, when_ts: '2026-12-31T10:00:00Z', reason: 'Its link does not match the row before it.' } },
        error: null,
      },
      consumer_audit_log: intact('consumer_audit_log', 25),
    }
    render(<AuditChainCard />)
    await userEvent.setup().click(screen.getByRole('button', { name: 'Verify chain' }))
    expect(await screen.findByText('Broken')).toBeTruthy()
    expect(screen.getByText('First broken link: AUD-ZZ999-2 (link 13)')).toBeTruthy()
    expect(screen.getByRole('alert').textContent).toContain('Its link does not match the row before it.')
  })

  it('degrades before the migration, in words', async () => {
    render(<AuditChainCard />)
    await userEvent.setup().click(screen.getByRole('button', { name: 'Verify chain' }))
    expect((await screen.findByRole('alert')).textContent).toMatch(/arrives with migration 20261231200000/)
    expect(screen.queryByText('Intact')).toBeNull()
  })

  it('says why a role without audit is refused', async () => {
    answers = { operator_audit_log: { data: null, error: { code: '42501', message: 'Your role does not allow this (needs audit at read)' } } }
    render(<AuditChainCard />)
    await userEvent.setup().click(screen.getByRole('button', { name: 'Verify chain' }))
    expect((await screen.findByRole('alert')).textContent).toMatch(/Audit at read/)
  })
})

describe('chainLine', () => {
  it('reads a break with no row id as its link', () => {
    expect(chainLine({ table: 'operator_audit_log', intact: false, checked: 3, since: null, firstSeq: 1, lastSeq: 3, lastAt: null,
      broken: { id: null, seq: 3, when_ts: null, reason: 'rows are missing at the end' } })).toBe('First broken link: link 3')
    expect(chainLine({ table: 'operator_audit_log', intact: true, checked: 0, since: null, firstSeq: null, lastSeq: null, lastAt: null, broken: null }))
      .toBe('Intact')
  })
})
