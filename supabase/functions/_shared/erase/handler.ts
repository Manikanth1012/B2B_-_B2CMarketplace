/* The erase-customer Edge Function's logic (spec 38 part 8), with its
 * database calls injected so Vitest can drive it. Pure: Web APIs only.
 *
 * 1. The operator's own session asks the database to erase (erase_customer):
 *    the database checks compliance at full and an approved erasure request,
 *    so this function decides nothing itself.
 * 2. Only then, with the service role, the login is closed
 *    (erase_customer_auth): sessions, refresh tokens and factors deleted,
 *    e-mail replaced, banned. A repeat of a finished erasure changes nothing.
 *
 * The caller is told in words it can show, never a database message: a
 * refusal (42501) is a fixed sentence, anything else is the generic error
 * with a request id, and the detail goes to the log only. No personal data
 * is logged: ids and counts only.
 */
import { GENERIC_ERROR, describeError } from '../errors.ts'

export interface DbError { code?: string; message?: string }
export interface DbAnswer<T> { data: T | null; error: DbError | null }

export interface EraseDeps {
  /** erase_customer, as the operator who called (their JWT). */
  eraseAsCaller: (user: string, request: string) => Promise<DbAnswer<Record<string, unknown>>>
  /** erase_customer_auth, with the service role. */
  closeLogin: (user: string, request: string) => Promise<DbAnswer<Record<string, unknown>>>
  requestId: () => string
  log: (line: string) => void
}

export const REFUSED = 'Erasure needs compliance in full and an approved erasure request for this customer.'
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
const REQUEST = /^[A-Za-z0-9_-]{1,64}$/

export interface EraseOutcome { status: number; body: Record<string, unknown> }

export async function handleErase(input: unknown, deps: EraseDeps): Promise<EraseOutcome> {
  const b = (input && typeof input === 'object' ? input : {}) as Record<string, unknown>
  const user = typeof b.user_id === 'string' ? b.user_id : ''
  const request = typeof b.request_id === 'string' ? b.request_id : ''
  if (!UUID.test(user) || !REQUEST.test(request)) {
    return { status: 400, body: { error: 'Name the customer (user_id) and the approved request (request_id).' } }
  }

  const erased = await deps.eraseAsCaller(user, request)
  if (erased.error) {
    if (erased.error.code === '42501') return { status: 403, body: { error: REFUSED } }
    const id = deps.requestId()
    deps.log(`[erase-customer ${id}] erase_customer: ${describeError(erased.error)}`)
    return { status: 500, body: { error: GENERIC_ERROR, request_id: id } }
  }

  const closed = await deps.closeLogin(user, request)
  if (closed.error) {
    /* The data is erased; the login is not closed yet. Pressing Erase again
       repeats only this half. */
    const id = deps.requestId()
    deps.log(`[erase-customer ${id}] erase_customer_auth: ${describeError(closed.error)}`)
    return { status: 502, body: { error: GENERIC_ERROR, request_id: id, erased: erased.data, login_closed: false } }
  }
  deps.log(`[erase-customer] request ${request} erased; login closed`)
  return { status: 200, body: { erased: erased.data, login: closed.data, login_closed: true } }
}

/** CORS for the app's own origin only (APP_ORIGIN); none when it is unset. */
export function corsHeaders(origin: string | null, allowed: string | undefined): Record<string, string> {
  if (!allowed || !origin || origin !== allowed) return {}
  return {
    'access-control-allow-origin': allowed,
    'access-control-allow-headers': 'authorization, x-client-info, apikey, content-type',
    'access-control-allow-methods': 'POST, OPTIONS',
    vary: 'origin',
  }
}
