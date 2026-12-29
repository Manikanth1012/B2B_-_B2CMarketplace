/* POST /oauth2/token: client credentials, by HTTP Basic or in the form
   (RFC 6749 §2.3.1), with an optional space-separated scope. */

export interface TokenRequest {
  clientId: string
  clientSecret: string
  scopes: string[] | null
}

export interface OAuthError {
  status: number
  body: { error: string; error_description: string }
  headers: Record<string, string>
}

export const MAX_BODY_BYTES = 64 * 1024

const oauth = (status: number, error: string, description: string, headers: Record<string, string> = {}): OAuthError => ({
  status,
  body: { error, error_description: description },
  headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...headers },
})

function decodeBasic(header: string): { id: string; secret: string } | null {
  const m = header.match(/^Basic\s+([A-Za-z0-9+/=]+)\s*$/i)
  if (!m) return null
  let raw: string
  try { raw = atob(m[1]) } catch { return null }
  const i = raw.indexOf(':')
  if (i <= 0) return null
  try {
    return { id: decodeURIComponent(raw.slice(0, i).replace(/\+/g, ' ')), secret: decodeURIComponent(raw.slice(i + 1).replace(/\+/g, ' ')) }
  } catch {
    return { id: raw.slice(0, i), secret: raw.slice(i + 1) }
  }
}

export function parseTokenRequest(authorization: string | null, contentType: string | null, body: string):
  { ok: true; value: TokenRequest } | { ok: false; error: OAuthError } {
  const ct = (contentType ?? '').split(';')[0].trim().toLowerCase()
  if (ct !== 'application/x-www-form-urlencoded') {
    return { ok: false, error: oauth(400, 'invalid_request', 'Send the token request as application/x-www-form-urlencoded.') }
  }
  const form = new URLSearchParams(body)
  if (form.get('grant_type') !== 'client_credentials') {
    return { ok: false, error: oauth(400, 'unsupported_grant_type', 'Only grant_type=client_credentials is supported.') }
  }
  const basic = authorization ? decodeBasic(authorization) : null
  if (authorization && !basic) {
    return { ok: false, error: oauth(401, 'invalid_client', 'The Authorization header is not HTTP Basic.', { 'WWW-Authenticate': 'Basic realm="tmf-api"' }) }
  }
  const formId = form.get('client_id')
  const formSecret = form.get('client_secret')
  if (basic && (formSecret !== null || (formId !== null && formId !== basic.id))) {
    return { ok: false, error: oauth(400, 'invalid_request', 'Send the client credentials one way, Basic or form, not both.') }
  }
  const clientId = basic?.id ?? formId ?? ''
  const clientSecret = basic?.secret ?? formSecret ?? ''
  if (!clientId || !clientSecret) {
    return { ok: false, error: oauth(401, 'invalid_client', 'client_id and client_secret are required.', { 'WWW-Authenticate': 'Basic realm="tmf-api"' }) }
  }
  const scope = form.get('scope')
  const scopes = scope ? [...new Set(scope.split(/\s+/).filter(Boolean))] : null
  if (scopes && scopes.some(s => !/^[a-z]+:(read|write)$/.test(s))) {
    return { ok: false, error: oauth(400, 'invalid_scope', 'A scope looks like catalogue:read.') }
  }
  return { ok: true, value: { clientId, clientSecret, scopes } }
}

/* tmf_issue_token's answer → the HTTP response. */
export function tokenResponse(result: Record<string, unknown>): { status: number; body: Record<string, unknown>; headers: Record<string, string> } {
  const headers = { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', Pragma: 'no-cache' }
  if (typeof result.access_token === 'string') {
    return {
      status: 200,
      headers,
      body: { access_token: result.access_token, token_type: 'Bearer', expires_in: result.expires_in, scope: result.scope },
    }
  }
  const error = String(result.error ?? 'invalid_request')
  const extra: Record<string, string> = {}
  let status = error === 'invalid_client' ? 401 : 400
  if (result.locked) {
    status = 429
    extra['Retry-After'] = String(result.retry_after ?? 600)
  }
  if (status === 401) extra['WWW-Authenticate'] = 'Basic realm="tmf-api"'
  return { status, headers: { ...headers, ...extra }, body: { error, error_description: String(result.error_description ?? error) } }
}
