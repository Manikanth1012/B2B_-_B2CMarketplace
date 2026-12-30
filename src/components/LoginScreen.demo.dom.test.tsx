import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen } from '@testing-library/react'

/* Spec 38 part 9 (SEC-12): without VITE_DEMO_LOGINS the demo module is never
   loaded, so "Demo sign-in" is the real form, with no persona cards and no
   password typed in. The unit suite runs without the flag. */
vi.mock('../lib/MarketContext', () => ({ useMarket: () => ({ market: { code: 'IN' } }) }))
vi.mock('../lib/authRepo', () => ({
  signIn: vi.fn(), requestPasswordReset: vi.fn(),
  SignInError: class SignInError extends Error {},
}))

import { LoginScreen } from './LoginScreen'
import { DEMO_LOGINS } from '../demo/flag'
import { loadDemo, demoModule } from '../demo/registry'

afterEach(cleanup)

describe('the demo logins without the flag', () => {
  it('the flag is off unless set', async () => {
    expect(DEMO_LOGINS).toBe(false)
    expect(await loadDemo()).toBeNull()
    expect(demoModule()).toBeNull()
  })

  it('shows no persona cards and fills in nothing, even when the demo is asked for', () => {
    const { container } = render(<LoginScreen demo prefill="operator" onLogin={() => {}} />)
    expect(container.querySelector('.lg__card')).toBeNull()
    expect(screen.queryByText(/Choose how you'd like to sign in/)).toBeNull()
    expect((screen.getByLabelText('Email address') as HTMLInputElement).value).toBe('')
    expect((screen.getByLabelText('Password') as HTMLInputElement).value).toBe('')
    expect(container.textContent).not.toMatch(/Demo credentials|persona selection/)
  })
})
