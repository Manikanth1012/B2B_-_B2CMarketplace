import { afterEach, beforeAll, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen } from '@testing-library/react'

/* Spec 38 part 9 (review M9): with VITE_DEMO_LOGINS on, the tour works. */
vi.mock('../demo/flag', () => ({ DEMO_LOGINS: true }))
vi.mock('../lib/MarketContext', () => ({ useMarket: () => ({ market: { code: 'IN' } }) }))
vi.mock('../lib/authRepo', () => ({
  signIn: vi.fn(), requestPasswordReset: vi.fn(),
  SignInError: class SignInError extends Error {},
}))

import { LoginScreen } from './LoginScreen'
import { loadDemo } from '../demo/registry'

beforeAll(async () => { expect(await loadDemo()).not.toBeNull() })
afterEach(cleanup)

describe('the demo logins with the flag on', () => {
  it('shows the four persona cards', () => {
    const { container } = render(<LoginScreen demo onLogin={() => {}} />)
    expect(container.querySelectorAll('.lg__card')).toHaveLength(4)
    expect(screen.getByText('Operator Admin')).toBeTruthy()
  })

  it('fills in the operator card and offers the shoppers of the consumer card', () => {
    render(<LoginScreen demo onLogin={() => {}} />)
    fireEvent.click(screen.getByText('Operator Admin'))
    expect((screen.getByLabelText('Email address') as HTMLInputElement).value).toBe('anika.sharma@aventa.com')
    expect((screen.getByLabelText('Password') as HTMLInputElement).value).not.toBe('')
    fireEvent.click(screen.getByText('← Back to persona selection'))
    fireEvent.click(screen.getByText('Consumer'))
    expect(screen.getByText('Nairobi, Kenya')).toBeTruthy()
  })
})
