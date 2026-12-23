/* Buyer protection on the buyer's order (spec 33): the badge, Received as
   described with its confirm dialog, Report a problem, the on-account words,
   read-only members, and nothing at all with no protection. Repo mocked. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'

vi.mock('../lib/supabase', () => ({ supabase: {} }))
const repo = vi.hoisted(() => ({
  confirm: vi.fn(async () => ({ ok: true, value: { already: false } })),
  raise: vi.fn(async () => ({ ok: true, value: { dispute_id: 'DSP-2301', due_on: '2027-01-08' } })),
  withdraw: vi.fn(async () => ({ ok: true, value: {} })),
}))
vi.mock('../lib/protectionRepo', () => ({
  confirmProtection: repo.confirm, raiseProtectionDispute: repo.raise, withdrawProtectionDispute: repo.withdraw,
}))

import { ProtectionPanel } from './ProtectionPanel'
import type { Protection } from '../lib/protection'

afterEach(() => { cleanup(); vi.clearAllMocks() })

const P = (over: Partial<Protection> = {}): Protection => ({
  id: 'PRT-1001', order_id: 'o1', order_ref: 'ORD-1', part_id: 'ORD-1-1', partner_id: 'PTR-1004',
  partner_name: 'Nimbus Sensors', account_id: null, market: 'IN', currency: 'INR', kind: 'shipped',
  funding: 'prepaid', amount: 1200, fulfilled_on: '2026-12-29', protected_until: '2027-01-05', state: 'protected',
  dispute_id: null, dispute_due: null, dispute_status: null, dispute_outcome: null, reason: null,
  released_on: null, released_how: null, ...over,
})

describe('ProtectionPanel', () => {
  it('shows the badge and confirms through a dialog that names the seller', async () => {
    const changed = vi.fn()
    render(<ProtectionPanel protections={[P()]} today="2027-01-02" onChanged={changed} />)
    expect(screen.getByText('Protected until 5 Jan')).toBeTruthy()
    expect(screen.getByText('Your payment is held by the marketplace until 5 Jan')).toBeTruthy()
    fireEvent.click(screen.getByRole('button', { name: 'Received as described' }))
    expect(screen.getByText(/Nimbus Sensors will then be paid/)).toBeTruthy()
    fireEvent.click(screen.getByRole('button', { name: 'Yes, pay the seller' }))
    await waitFor(() => expect(repo.confirm).toHaveBeenCalledWith('PRT-1001'))
    await waitFor(() => expect(changed).toHaveBeenCalled())
  })

  it('reports a problem with an as-described reason and six words', async () => {
    render(<ProtectionPanel protections={[P()]} today="2027-01-02" />)
    fireEvent.click(screen.getByRole('button', { name: 'Report a problem' }))
    expect(screen.getByLabelText('It did not arrive')).toBeTruthy()
    expect(screen.queryByLabelText('It was never activated')).toBeNull()
    fireEvent.change(screen.getByLabelText('Say what happened'), { target: { value: 'Broken' } })
    fireEvent.click(screen.getByRole('button', { name: 'Report it' }))
    expect(await screen.findByText(/at least six words/)).toBeTruthy()
    expect(repo.raise).not.toHaveBeenCalled()
    fireEvent.click(screen.getByLabelText('It is faulty or not as described'))
    fireEvent.change(screen.getByLabelText('Say what happened'), { target: { value: 'The screen arrived cracked and dark' } })
    fireEvent.click(screen.getByRole('button', { name: 'Report it' }))
    await waitFor(() => expect(repo.raise).toHaveBeenCalledWith('PRT-1001', 'faulty', 'The screen arrived cracked and dark'))
    expect(await screen.findByText(/Reported as DSP-2301/)).toBeTruthy()
    // It does not promise photos the buyer cannot add.
    expect(screen.queryByText(/add photos/)).toBeNull()
  })

  it('uses Working as described for an activated scope', () => {
    render(<ProtectionPanel protections={[P({ kind: 'activated' })]} today="2027-01-02" />)
    expect(screen.getByRole('button', { name: 'Working as described' })).toBeTruthy()
  })

  it('words an order on account for the business, and hides the buttons for read-only members', () => {
    render(<ProtectionPanel protections={[P({ funding: 'on_account', account_id: 'ENT-2007' })]} today="2027-01-02" canWrite={false} />)
    expect(screen.getByText('The seller is paid once you confirm, or on 5 Jan')).toBeTruthy()
    expect(screen.queryByRole('button', { name: 'Received as described' })).toBeNull()
    expect(screen.queryByRole('button', { name: 'Report a problem' })).toBeNull()
  })

  it('shows the dispute and its date, with no confirm, a confirmed withdraw, and the release afterwards', async () => {
    const { rerender } = render(<ProtectionPanel protections={[P({ state: 'disputed', dispute_id: 'DSP-2301', dispute_due: '2027-01-08', dispute_status: 'awaiting_marketplace' })]} today="2027-01-02" />)
    expect(screen.getByText('Disputed – the marketplace decides by 8 Jan')).toBeTruthy()
    expect(screen.queryByRole('button', { name: 'Received as described' })).toBeNull()
    expect(screen.getByRole('button', { name: 'Withdraw the problem' })).toBeTruthy()
    // Withdrawing pays the seller, so it asks first.
    fireEvent.click(screen.getByRole('button', { name: 'Withdraw the problem' }))
    expect(repo.withdraw).not.toHaveBeenCalled()
    expect(screen.getByText(/pay Nimbus Sensors\? This accepts the delivery/)).toBeTruthy()
    fireEvent.click(screen.getByRole('button', { name: 'Withdraw and pay Nimbus Sensors' }))
    await waitFor(() => expect(repo.withdraw).toHaveBeenCalledWith('PRT-1001'))
    rerender(<ProtectionPanel protections={[P({ state: 'released', released_on: '2027-01-03', released_how: 'confirmed' })]} today="2027-01-04" />)
    expect(screen.getByText('Released to the seller')).toBeTruthy()
  })

  it('renders nothing without a protection (or before the migration)', () => {
    const { container } = render(<ProtectionPanel protections={[]} />)
    expect(container.innerHTML).toBe('')
  })
})
