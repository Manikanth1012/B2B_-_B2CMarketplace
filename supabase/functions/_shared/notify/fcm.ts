/* Firebase Cloud Messaging, HTTP v1. The Vault key is the service-account
   JSON; an OAuth token is obtained with a JWT it signs (RS256). The message
   goes to the account's own topic (the app subscribes to user_<id> at
   sign-in), so no device token is stored. FCM has no delivery receipt:
   acceptance is all there is, and nothing is received. */
import { base64Url } from '../crypto.ts'
import { pemToDer } from './der.ts'
import { hostAllowed } from './hosts.ts'
import { failure, timed, readJson } from './adapter.ts'
import type { NotifyAdapter, Payload, Gateway, Fetcher, SendResult } from './adapter.ts'

interface ServiceAccount { client_email: string; private_key: string; project_id: string; token_uri?: string }

export function parseServiceAccount(secret: string): ServiceAccount | null {
  try {
    const sa = JSON.parse(secret) as ServiceAccount
    if (sa.token_uri && !hostAllowed('fcm', sa.token_uri)) return null
    return sa.client_email && sa.private_key && sa.project_id ? sa : null
  } catch { return null }
}

export async function serviceAccountJwt(sa: ServiceAccount, now = Date.now()): Promise<string> {
  const iat = Math.floor(now / 1000)
  const head = base64Url(JSON.stringify({ alg: 'RS256', typ: 'JWT' }))
  const claims = base64Url(JSON.stringify({
    iss: sa.client_email, scope: 'https://www.googleapis.com/auth/firebase.messaging',
    aud: sa.token_uri ?? 'https://oauth2.googleapis.com/token', iat, exp: iat + 3600,
  }))
  const key = await crypto.subtle.importKey('pkcs8', pemToDer(sa.private_key) as BufferSource,
    { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-256' }, false, ['sign'])
  const sig = await crypto.subtle.sign('RSASSA-PKCS1-v1_5', key, new TextEncoder().encode(`${head}.${claims}`) as BufferSource)
  return `${head}.${claims}.${base64Url(new Uint8Array(sig))}`
}

async function token(sa: ServiceAccount, fetcher: Fetcher, timeoutMs?: number) {
  const assertion = await serviceAccountJwt(sa)
  const { res, ms, error } = await timed(fetcher, sa.token_uri ?? 'https://oauth2.googleapis.com/token', {
    method: 'POST', headers: { 'content-type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({ grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer', assertion }).toString(),
  }, timeoutMs)
  if (!res) return { ok: false as const, httpStatus: 0, error: error ?? 'No answer from Google', ms }
  const b = await readJson(res)
  if (!res.ok || typeof b.access_token !== 'string') return { ok: false as const, httpStatus: res.status, error: 'Google refused the service account', ms }
  return { ok: true as const, httpStatus: res.status, accessToken: b.access_token, ms }
}

export const fcmAdapter: NotifyAdapter = {
  id: 'fcm',

  async send(p: Payload, g: Gateway, fetcher: Fetcher = fetch): Promise<SendResult> {
    const sa = parseServiceAccount(g.secret)
    if (!sa) return failure(0, 'The FCM key in Vault must be the service-account JSON.', 0, 'config', true)
    const topic = /^fcm:(user_[0-9a-f]+)$/.exec(p.address ?? '')?.[1]
    if (!topic) return failure(0, 'No device on file', 0, 'no_address', true)
    const t = await token(sa, fetcher, g.timeoutMs)
    if (!t.ok) return failure(t.httpStatus, t.error, t.ms)
    const { res, ms, error } = await timed(fetcher, `https://fcm.googleapis.com/v1/projects/${encodeURIComponent(sa.project_id)}/messages:send`, {
      method: 'POST', headers: { authorization: `Bearer ${t.accessToken}`, 'content-type': 'application/json' },
      body: JSON.stringify({ message: { topic, notification: { title: p.subject ?? '', body: p.body ?? '' }, data: { log_id: p.log_id } } }),
    }, g.timeoutMs)
    if (!res) return failure(0, error ?? 'No answer from FCM', ms)
    const b = await readJson(res)
    if (!res.ok) {
      const e = (b.error ?? {}) as { status?: string; message?: string }
      return failure(res.status, String(e.message ?? `FCM answered HTTP ${res.status}`), ms, e.status ?? String(res.status))
    }
    return { ok: true, httpStatus: res.status, providerMessageId: String(b.name ?? ''), providerStatus: 'accepted', permanent: false, ms }
  },

  /* The token exchange proves the key and sends nothing. */
  async ping(g: Gateway, fetcher: Fetcher = fetch) {
    const sa = parseServiceAccount(g.secret)
    if (!sa) return { ok: false, httpStatus: 0, error: 'The key is not a service-account JSON.' }
    const t = await token(sa, fetcher, g.timeoutMs)
    return { ok: t.ok, httpStatus: t.httpStatus, ms: t.ms, ...(t.ok ? {} : { error: t.error }) }
  },

  async verify() { return false },
  mapReceipt() { return [] },
}
