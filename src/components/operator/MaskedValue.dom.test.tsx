/* Spec 25: a masked value shows "Show"; the form refuses a short reason; a PI
   field is shown at once and a PII one waits for approval. A value that is not
   masked (before the migration, or for a role that sees it) is shown as it is. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
const repo = vi.hoisted(() => ({ requestUnmask: vi.fn(), openGrant: vi.fn(), grantStatus: vi.fn() }))
vi.mock('../../lib/piiRepo', () => repo)

import { MaskedValue, subjectOf } from './MaskedValue'
import { chooseOption } from '../ui/Dropdown.testing'

afterEach(() => { cleanup(); repo.requestUnmask.mockReset(); repo.openGrant.mockReset(); repo.grantStatus.mockReset() })

const field = { table: 'orders' as const, column: 'buyer_email', label: 'the email' }

async function askForIban(onRevealed?: () => void) {
  repo.requestUnmask.mockResolvedValue({ ok: true, value: { id: 'g7', status: 'pending', class: 'pii', expires_at: null, existing: false } })
  const user = userEvent.setup()
  render(<MaskedValue value="•••• 6819" cls="pii" subject={{ kind: 'seller', id: 'P-1' }} onRevealed={onRevealed}
    field={{ table: 'partner_bank', column: 'iban', label: 'the IBAN' }} />)
  await user.click(screen.getByRole('button', { name: /show the iban/i }))
  await user.type(screen.getByLabelText('Reason'), 'Payout bounced, checking the account')
  await user.click(screen.getByRole('button', { name: 'Ask for approval' }))
  return user
}

describe('an approved PII request', () => {
  it('is opened from the value itself: still waiting until approved, then shown', async () => {
    repo.grantStatus
      .mockResolvedValueOnce({ ok: true, value: 'pending' })
      .mockResolvedValueOnce({ ok: true, value: 'active' })
    repo.openGrant.mockResolvedValue({ ok: true, value: undefined })
    const onRevealed = vi.fn()
    const user = await askForIban(onRevealed)
    await user.click(await screen.findByRole('button', { name: /open the iban/i }))
    expect(await screen.findByText('Still waiting for approval')).toBeTruthy()
    expect(repo.openGrant).not.toHaveBeenCalled()
    expect(onRevealed).not.toHaveBeenCalled()
    await user.click(screen.getByRole('button', { name: /open the iban/i }))
    expect(repo.openGrant).toHaveBeenLastCalledWith('g7')
    expect(onRevealed).toHaveBeenCalled()
  })

  it('says Refused or Expired, and offers Show again', async () => {
    repo.grantStatus.mockResolvedValueOnce({ ok: true, value: 'refused' })
    const user = await askForIban()
    await user.click(await screen.findByRole('button', { name: /open the iban/i }))
    expect(await screen.findByText('Refused')).toBeTruthy()
    expect(screen.getByRole('button', { name: /show the iban/i })).toBeTruthy()
    cleanup()
    repo.grantStatus.mockResolvedValueOnce({ ok: true, value: 'expired' })
    const again = await askForIban()
    await again.click(await screen.findByRole('button', { name: /open the iban/i }))
    expect(await screen.findByText('Expired')).toBeTruthy()
  })

  it('says what went wrong when the status cannot be read', async () => {
    repo.grantStatus.mockResolvedValueOnce({ ok: false, reason: 'That request is no longer on record.' })
    const user = await askForIban()
    await user.click(await screen.findByRole('button', { name: /open the iban/i }))
    expect(await screen.findByText('That request is no longer on record.')).toBeTruthy()
  })

  it('offers Show on an address cut down to its city, and on a ticket with nobody behind it', () => {
    render(<MaskedValue value={{ city: 'Pune', country: 'IN' }} cityOnly cls="pi" subject={{ kind: 'shopper', id: 'u-1' }}
      field={{ table: 'orders', column: 'shipping_address', label: 'the address' }}>Pune, IN</MaskedValue>)
    expect(screen.getByRole('button', { name: /show the address/i })).toBeTruthy()
    expect(subjectOf({ account_id: null, partner_id: null, user_id: null }, 'T-1', 'T-1')).toEqual({ kind: 'ticket', id: 'T-1', label: 'T-1' })
  })
})

describe('a masked value', () => {
  it('is shown as it is, with no Show, when it is not masked', () => {
    render(<MaskedValue value="asha@gmail.com" subject={{ kind: 'shopper', id: 'u-1' }} field={field} />)
    expect(screen.getByText('asha@gmail.com')).toBeTruthy()
    expect(screen.queryByRole('button', { name: /show/i })).toBeNull()
  })

  it('offers Show, and the form needs a reason of ten characters', async () => {
    const user = userEvent.setup()
    render(<MaskedValue value="a•••@gmail.com" cls="pi" subject={{ kind: 'shopper', id: 'u-1', label: 'Asha' }} field={field} />)
    await user.click(screen.getByRole('button', { name: 'Show the email for Asha' }))
    await user.type(screen.getByLabelText('Reason'), 'too short')
    await user.click(screen.getByRole('button', { name: 'Show' }))
    expect((await screen.findByRole('alert')).textContent).toMatch(/at least 10 characters/)
    expect(repo.requestUnmask).not.toHaveBeenCalled()
  })

  it('asks with the scope and duration chosen, and reads again once a PI field is shown', async () => {
    repo.requestUnmask.mockResolvedValue({ ok: true, value: { id: 'g1', status: 'active', class: 'pi', expires_at: null, existing: false } })
    const onRevealed = vi.fn()
    const user = userEvent.setup()
    render(<MaskedValue value="a•••@gmail.com" cls="pi" subject={{ kind: 'shopper', id: 'u-1' }} field={field} onRevealed={onRevealed} />)
    await user.click(screen.getByRole('button', { name: /show the email/i }))
    await user.type(screen.getByLabelText('Reason'), 'Customer asked us to confirm it')
    chooseOption(screen.getByRole('combobox', { name: 'For' }), '60')
    await user.click(screen.getByRole('button', { name: 'Show' }))
    expect(repo.requestUnmask).toHaveBeenCalledWith({
      subjectKind: 'shopper', subjectId: 'u-1', scope: 'field', reason: 'Customer asked us to confirm it', minutes: 60,
      table: 'orders', column: 'buyer_email',
    })
    expect(onRevealed).toHaveBeenCalled()
  })

  it('says it is waiting for approval when the request is PII or a whole record', async () => {
    repo.requestUnmask.mockResolvedValue({ ok: true, value: { id: 'g2', status: 'pending', class: 'pii', expires_at: null, existing: false } })
    const user = userEvent.setup()
    render(<MaskedValue value="•••• 6819" cls="pii" subject={{ kind: 'seller', id: 'P-1' }}
      field={{ table: 'partner_bank', column: 'iban', label: 'the IBAN' }} />)
    await user.click(screen.getByRole('button', { name: /show the iban/i }))
    chooseOption(screen.getByRole('combobox', { name: 'Scope' }), 'record')
    await user.type(screen.getByLabelText('Reason'), 'Payout bounced, checking the account')
    await user.click(screen.getByRole('button', { name: 'Ask for approval' }))
    expect(await screen.findByText('Waiting for approval')).toBeTruthy()
    expect(repo.requestUnmask.mock.calls[0][0]).toMatchObject({ scope: 'record', minutes: 15 })
  })

  it('shows the database’s refusal', async () => {
    repo.requestUnmask.mockResolvedValue({ ok: false, reason: 'Only an operator can ask to see masked personal data.' })
    const user = userEvent.setup()
    render(<MaskedValue value="A. S." initials cls="pi" subject={{ kind: 'shopper', id: 'u-1' }} field={field} />)
    await user.click(screen.getByRole('button', { name: /show/i }))
    await user.type(screen.getByLabelText('Reason'), 'Checking who placed it')
    await user.click(screen.getByRole('button', { name: 'Show' }))
    expect((await screen.findByRole('alert')).textContent).toMatch(/Only an operator/)
  })
})
