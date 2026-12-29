/* Operator › Payments (spec 38 part 2): the mode badge, the switch refused
   with its reason, and the providers. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))

import { OperatorPayments } from './OperatorPayments'
import type { PaymentSettings } from '../../lib/payments/paymentsRepo'

const book: PaymentSettings = {
  mode: 'sandbox', live_since: null, sandboxAttempts: 42,
  providers: [{ psp: 'sandbox', label: 'Sandbox PSP (tests only, no money moves)', hosted_origin: null, allowed_hosts: [],
    signature_scheme: 'hmac-sha256', verified_at: null }],
}

afterEach(cleanup)

describe('Operator › Payments', () => {
  it('shows the sandbox badge, the count and the providers', async () => {
    render(<OperatorPayments load={vi.fn().mockResolvedValue({ ok: true, value: book })} save={vi.fn()} />)
    expect(await screen.findByText('Sandbox')).toBeTruthy()
    expect(screen.getByText('42 sandbox payments on this project')).toBeTruthy()
    expect(screen.getByText('Sandbox PSP (tests only, no money moves)')).toBeTruthy()
    expect(screen.getByText('Not verified')).toBeTruthy()
  })

  it('asks the server to go live and shows its refusal, with the reason', async () => {
    const WHY = 'This project has 42 sandbox payments, so it cannot go live. A production project is created in live mode and never plays in the sandbox.'
    const save = vi.fn().mockResolvedValue({ ok: false, reason: WHY })
    const user = userEvent.setup()
    render(<OperatorPayments load={vi.fn().mockResolvedValue({ ok: true, value: book })} save={save} />)
    await user.click(await screen.findByRole('button', { name: 'Switch to live' }))
    await waitFor(() => expect(save).toHaveBeenCalledWith('live'))
    expect(screen.getByRole('alert').textContent).toContain(WHY)
  })

  it('offers no way back from live', async () => {
    render(<OperatorPayments load={vi.fn().mockResolvedValue({ ok: true, value: { ...book, mode: 'live', live_since: '2027-01-01T00:00:00Z' } })} save={vi.fn()} />)
    expect(await screen.findByText('Live')).toBeTruthy()
    expect(screen.queryByRole('button', { name: /sandbox/i })).toBeNull()
    expect(screen.queryByRole('button', { name: 'Switch to live' })).toBeNull()
  })

  it('says what to apply before the migration', async () => {
    render(<OperatorPayments load={vi.fn().mockResolvedValue({ ok: false, reason: 'Apply migration 20261229200000 to see the payment settings.' })} save={vi.fn()} />)
    expect((await screen.findByRole('alert')).textContent).toContain('20261229200000')
  })
})
