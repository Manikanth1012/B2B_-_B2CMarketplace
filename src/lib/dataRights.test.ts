// Spec 38 part 8: the retention and erasure helpers, and the erase-customer
// Edge Function's logic (refused without the database's yes, generic errors,
// the login closed only after the data is erased).
import { describe, it, expect, vi } from 'vitest'

vi.mock('./supabase', () => ({ supabase: {} }))
import { intervalDays, keptFor, retentionNight } from './dataRightsRepo'
import { REFUSED, corsHeaders, handleErase } from '../../supabase/functions/_shared/erase/handler'
import { GENERIC_ERROR } from '../../supabase/functions/_shared/errors'
import { ERASURE_KIND, requestLabel } from './privacy'

describe('retention helpers', () => {
  it('reads intervals as Postgres writes them', () => {
    expect(intervalDays('90 days')).toBe(90)
    expect(intervalDays('2 years')).toBe(730)
    expect(intervalDays('1 year')).toBe(365)
    expect(intervalDays('1 year 6 mons')).toBe(545)
    expect(intervalDays('nonsense')).toBeNull()
    expect(keptFor('2 years')).toBe('2 years')
    expect(keptFor('1 year')).toBe('1 year')
    expect(keptFor('180 days')).toBe('180 days')
  })

  it('reads last night\'s retention row defensively', () => {
    const night = retentionNight({
      ran_on: '2026-12-31', ok: true, error: null,
      result: { deleted: 12, cleared: 2, policies: [
        { policy: 'api_call_log', table: 'api_call_log', action: 'delete_row', count: 12 },
        { policy: 'sso_attempts', table: 'sso_attempts', skipped: 'The table is not there yet.' },
        'junk',
      ] },
    })!
    expect(night.deleted).toBe(12)
    expect(night.runs).toHaveLength(2)
    expect(night.runs[1].skipped).toMatch(/not there/)
    expect(retentionNight(null)).toBeNull()
    expect(retentionNight({ ran_on: 'x', ok: false, error: 'boom', result: null })!.runs).toEqual([])
  })

  it('names an erasure request in words', () => {
    expect(requestLabel(ERASURE_KIND)).toBe('Erase my personal data')
    expect(requestLabel('Orders and billing only')).toBe('Orders and billing only')
  })
})

const USER = '11111111-1111-1111-1111-111111111111'
const deps = () => ({
  eraseAsCaller: vi.fn(), closeLogin: vi.fn(), requestId: () => 'req-1', log: vi.fn(),
})

describe('erase-customer', () => {
  it('refuses a malformed call before it asks anything', async () => {
    const d = deps()
    expect((await handleErase({ user_id: 'x', request_id: 'DSR-1' }, d)).status).toBe(400)
    expect((await handleErase({ user_id: USER, request_id: "DSR-1'; drop" }, d)).status).toBe(400)
    expect((await handleErase(null, d)).status).toBe(400)
    expect(d.eraseAsCaller).not.toHaveBeenCalled()
  })

  it('never closes a login the database did not agree to erase, and says so in a fixed sentence', async () => {
    const d = deps()
    d.eraseAsCaller.mockResolvedValue({ data: null, error: { code: '42501', message: 'Request DSR-1 is open. Erasure needs an approved request.' } })
    const out = await handleErase({ user_id: USER, request_id: 'DSR-1' }, d)
    expect(out).toEqual({ status: 403, body: { error: REFUSED } })
    expect(d.closeLogin).not.toHaveBeenCalled()
  })

  it('answers a database fault generically, with the detail only in the log', async () => {
    const d = deps()
    d.eraseAsCaller.mockResolvedValue({ data: null, error: { code: '42703', message: 'column "x" of relation "orders" does not exist' } })
    const out = await handleErase({ user_id: USER, request_id: 'DSR-1' }, d)
    expect(out.status).toBe(500)
    expect(out.body).toEqual({ error: GENERIC_ERROR, request_id: 'req-1' })
    expect(JSON.stringify(out.body)).not.toMatch(/orders|42703/)
    expect(d.log).toHaveBeenCalledWith(expect.stringContaining('42703'))
  })

  it('closes the login with the service role after the erasure, and reports a half-done one', async () => {
    const d = deps()
    d.eraseAsCaller.mockResolvedValue({ data: { request: 'DSR-1', summary: { erased_as: 'Erased customer ABC123' } }, error: null })
    d.closeLogin.mockResolvedValue({ data: { sessions: 2 }, error: null })
    const ok = await handleErase({ user_id: USER, request_id: 'DSR-1' }, d)
    expect(ok.status).toBe(200)
    expect(ok.body.login_closed).toBe(true)
    expect(d.closeLogin).toHaveBeenCalledWith(USER, 'DSR-1')
    d.closeLogin.mockResolvedValue({ data: null, error: { code: '42501', message: 'permission denied for table sessions' } })
    const half = await handleErase({ user_id: USER, request_id: 'DSR-1' }, d)
    expect(half.status).toBe(502)
    expect(half.body.login_closed).toBe(false)
    expect(JSON.stringify(half.body)).not.toMatch(/permission|sessions/)
    for (const [line] of d.log.mock.calls) expect(line).not.toMatch(/Erased customer|@/)
  })

  it('allows only the app\'s own origin', () => {
    expect(corsHeaders('https://app.example', 'https://app.example')['access-control-allow-origin']).toBe('https://app.example')
    expect(corsHeaders('https://evil.test', 'https://app.example')).toEqual({})
    expect(corsHeaders('https://app.example', undefined)).toEqual({})
  })
})
