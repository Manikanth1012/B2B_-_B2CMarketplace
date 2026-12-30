// The Edge Functions' error reply (spec 38 part 9, SEC-25): generic to the
// caller, the detail to the log under the same request id.
import { describe, it, expect, vi } from 'vitest'
import { serverError, describeError, GENERIC_ERROR } from '../../supabase/functions/_shared/errors'

describe('serverError', () => {
  it('answers a generic message and the request id, and logs the detail', async () => {
    const log = vi.fn()
    const res = serverError('financing-webhook', 'req-1', { code: '42501', message: 'permission denied for table financing_events' }, 500, log)
    expect(res.status).toBe(500)
    const body = await res.json()
    expect(body).toEqual({ error: GENERIC_ERROR, request_id: 'req-1' })
    expect(JSON.stringify(body)).not.toMatch(/permission|financing_events|42501/)
    expect(log).toHaveBeenCalledWith('[financing-webhook req-1] 42501 permission denied for table financing_events')
  })
  it('describes an error by code and message only', () => {
    expect(describeError(new Error('boom'))).toBe('boom')
    expect(describeError(null)).toBe('error')
  })
})
