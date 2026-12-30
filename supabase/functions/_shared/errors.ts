/* What an Edge Function tells its caller when something fails on our side
 * (spec 38 part 9, SEC-25).
 *
 * The caller gets a generic message and a request id; the detail (a database
 * error, a stack) goes to console.error under the same id, where the operator
 * can find it in the function's logs. Database error text never leaves the
 * function. Pure: Web APIs only, so Vitest tests it.
 */

export const GENERIC_ERROR = 'Something went wrong on our side. Quote the request id if you report it.'

export const newRequestId = (): string => crypto.randomUUID()

/** A short description of an error for the log: code and message, never a payload. */
export function describeError(detail: unknown): string {
  if (detail && typeof detail === 'object') {
    const d = detail as { code?: unknown; message?: unknown }
    return [d.code, d.message].filter(x => x !== undefined && x !== null).map(String).join(' ') || 'error'
  }
  return String(detail ?? 'error')
}

export function serverError(
  fn: string, requestId: string, detail: unknown, status = 500,
  log: (line: string) => void = console.error,
): Response {
  log(`[${fn} ${requestId}] ${describeError(detail)}`)
  return new Response(JSON.stringify({ error: GENERIC_ERROR, request_id: requestId }), {
    status, headers: { 'content-type': 'application/json' },
  })
}
