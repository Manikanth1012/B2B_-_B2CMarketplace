/* The TMF error format (decision 8), with no Deno-only imports so Vitest can
   test it. Every failure is {code, reason, message, status, referenceError,
   @type: "Error"}. */

export interface TmfError {
  code: string
  reason: string
  message: string
  status: string
  referenceError?: string
  '@type': 'Error'
}

export interface ErrorResponse {
  status: number
  body: TmfError
  headers: Record<string, string>
}

export const REASONS: Record<number, string> = {
  400: 'Bad Request',
  401: 'Unauthorized',
  403: 'Forbidden',
  404: 'Not Found',
  405: 'Method Not Allowed',
  409: 'Conflict',
  413: 'Payload Too Large',
  415: 'Unsupported Media Type',
  422: 'Unprocessable Entity',
  429: 'Too Many Requests',
  500: 'Internal Server Error',
  503: 'Service Unavailable',
}

export function tmfError(status: number, message: string, extra: { headers?: Record<string, string>; referenceError?: string } = {}): ErrorResponse {
  const body: TmfError = {
    code: String(status),
    reason: REASONS[status] ?? 'Error',
    message,
    status: String(status),
    '@type': 'Error',
  }
  if (extra.referenceError) body.referenceError = extra.referenceError
  return { status, body, headers: { 'Content-Type': 'application/json', ...(extra.headers ?? {}) } }
}

export const unauthorized = (message = 'A valid bearer token is required.') =>
  tmfError(401, message, { headers: { 'WWW-Authenticate': 'Bearer realm="tmf-api"' } })

export const forbiddenScope = (scope: string) => tmfError(403, `This token does not carry the ${scope} scope.`)

export const notFound = (what = 'resource') => tmfError(404, `No such ${what}, or it is not visible to you.`)

export const methodNotAllowed = (allow: string[]) =>
  tmfError(405, `This operation is not offered. Allowed: ${allow.join(', ')}.`, { headers: { Allow: allow.join(', ') } })

export const tooMany = (retryAfter: number, message = 'Rate limit or daily quota reached.') =>
  tmfError(429, message, { headers: { 'Retry-After': String(Math.max(1, Math.ceil(retryAfter))) } })

/* Postgres error codes → HTTP. P0001 is a rule refusing (the database's
   sentence passes through); 42501 the wrong persona; 23505 a duplicate;
   22P02 a bad value. Anything else is a 500 with a reference id and no SQL. */
export function statusForPgCode(code: string | undefined | null): number {
  switch (code) {
    case 'P0001': return 422
    case '42501': return 403
    case '23505': return 409
    case '22P02': return 400
    case '22023': return 400
    case '23514': return 422
    default: return 500
  }
}

export function fromPgError(err: { code?: string; message?: string } | null | undefined, referenceId: string): ErrorResponse {
  const status = statusForPgCode(err?.code)
  if (status === 500) {
    return tmfError(500, `Something went wrong on our side. Quote reference ${referenceId}.`, { referenceError: referenceId })
  }
  return tmfError(status, (err?.message ?? REASONS[status]).trim())
}
