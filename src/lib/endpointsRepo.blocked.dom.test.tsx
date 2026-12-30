// Spec 38 part 9, I2: a test call the browser refuses records nothing.
// A DOM test, like the screens: it mocks ./supabase, which the unit suite
// may not import (pureModules.test.ts).
import { describe, it, expect, vi, afterEach } from 'vitest'

const h = vi.hoisted(() => ({ insert: vi.fn(async () => ({ error: null })) }))
vi.mock('./supabase', () => ({
  supabase: {
    auth: { getUser: async () => ({ data: { user: null } }) },
    from: () => ({ insert: h.insert }),
  },
}))
vi.mock('./piiRepo', () => ({ piiSource: async (t: string) => t }))

import { sendTestCall } from './endpointsRepo'
import { BROWSER_TEST_BLOCKED } from './endpoints'
import type { Endpoint } from './endpoints'

const ep = { id: 'EP-1', url: 'https://hooks.seller.test/x', method: 'POST', events: ['order.created'], timeout_ms: 1000 } as unknown as Endpoint

afterEach(() => { vi.unstubAllGlobals(); h.insert.mockClear() })

describe('sendTestCall when the browser refuses', () => {
  it('records nothing and says why', async () => {
    vi.stubGlobal('fetch', vi.fn(async () => { throw new TypeError('Failed to fetch') }))
    const r = await sendTestCall(ep, [])
    expect(r).toMatchObject({ ok: false, blocked: true, reason: BROWSER_TEST_BLOCKED })
    expect(h.insert).not.toHaveBeenCalled()
  })
  it('still records a call the host answered', async () => {
    vi.stubGlobal('fetch', vi.fn(async () => new Response(null)))
    const r = await sendTestCall(ep, [])
    expect(r.ok).toBe(true)
    expect(h.insert).toHaveBeenCalledTimes(1)
  })
})
