/* Amazon SES, API v2, signed with SigV4. The Vault key is "<access key id>:
   <secret>"; the region is read from the endpoint host. Receipts come through
   SNS: the message signature is checked against the signing certificate,
   fetched only from an sns.<region>.amazonaws.com host; the gateway's Vault
   webhook secret is the topic ARN the messages must come from. */
import { hmac, safeEqual, sha256Hex, toHex, fromBase64 } from '../crypto.ts'
import { failure, timed, readJson } from './adapter.ts'
import type { NotifyAdapter, Payload, Gateway, Fetcher, SendResult, MappedReceipt } from './adapter.ts'
import { pemToDer, spkiOfCertificate } from './der.ts'
import { isoOrUndefined } from './segments.ts'

export function regionOf(endpoint: string | undefined): string {
  return /\.([a-z]{2}-[a-z]+-\d)\./.exec(endpoint ?? '')?.[1] ?? 'us-east-1'
}

const amzDate = (d: Date) => d.toISOString().replace(/[-:]/g, '').replace(/\.\d{3}/, '')

export async function signingKey(secret: string, date: string, region: string, service: string): Promise<Uint8Array> {
  const kDate = await hmac('SHA-256', 'AWS4' + secret, date)
  const kRegion = await hmac('SHA-256', kDate, region)
  const kService = await hmac('SHA-256', kRegion, service)
  return hmac('SHA-256', kService, 'aws4_request')
}

/** SigV4 headers for a JSON call. */
export async function sigv4(o: { method: string; host: string; path: string; query?: string; body: string; region: string;
  service: string; accessKey: string; secretKey: string; now?: Date }): Promise<Record<string, string>> {
  const t = amzDate(o.now ?? new Date())
  const date = t.slice(0, 8)
  const payloadHash = await sha256Hex(o.body)
  const canonicalHeaders = `content-type:application/json\nhost:${o.host}\nx-amz-date:${t}\n`
  const signed = 'content-type;host;x-amz-date'
  const canonical = [o.method, o.path, o.query ?? '', canonicalHeaders, signed, payloadHash].join('\n')
  const scope = `${date}/${o.region}/${o.service}/aws4_request`
  const toSign = ['AWS4-HMAC-SHA256', t, scope, await sha256Hex(canonical)].join('\n')
  const sig = toHex(await hmac('SHA-256', await signingKey(o.secretKey, date, o.region, o.service), toSign))
  return {
    'content-type': 'application/json', 'x-amz-date': t,
    authorization: `AWS4-HMAC-SHA256 Credential=${o.accessKey}/${scope}, SignedHeaders=${signed}, Signature=${sig}`,
  }
}

async function call(g: Gateway, method: string, path: string, body: string, fetcher: Fetcher) {
  const region = regionOf(g.endpoint)
  const host = `email.${region}.amazonaws.com`
  const [accessKey, secretKey] = [g.secret.slice(0, g.secret.indexOf(':')), g.secret.slice(g.secret.indexOf(':') + 1)]
  const headers = await sigv4({ method, host, path, body, region, service: 'ses', accessKey, secretKey })
  return timed(fetcher, `https://${host}${path}`, { method, headers, ...(method === 'GET' ? {} : { body }) }, g.timeoutMs)
}

/* ------------------------------------------------------------------ SNS -- */

export interface SnsMessage {
  Type: string; MessageId: string; TopicArn: string; Message: string; Timestamp: string
  Subject?: string; Token?: string; SubscribeURL?: string
  SignatureVersion: string; Signature: string; SigningCertURL: string
}

/** Only a certificate from an SNS host, over https, ending .pem. */
export function snsCertUrlOk(u: string): boolean {
  try {
    const url = new URL(u)
    return url.protocol === 'https:' && /^sns\.[a-z0-9-]+\.amazonaws\.com(\.cn)?$/.test(url.hostname) && url.pathname.endsWith('.pem')
  } catch { return false }
}

export function snsStringToSign(m: SnsMessage): string {
  const keys = m.Type === 'Notification'
    ? ['Message', 'MessageId', ...(m.Subject !== undefined ? ['Subject'] : []), 'Timestamp', 'TopicArn', 'Type']
    : ['Message', 'MessageId', 'SubscribeURL', 'Timestamp', 'Token', 'TopicArn', 'Type']
  return keys.map(k => `${k}\n${(m as unknown as Record<string, string>)[k]}\n`).join('')
}

export async function verifySns(raw: string, topicArn: string, fetcher: Fetcher = fetch): Promise<boolean> {
  let m: SnsMessage
  try { m = JSON.parse(raw) } catch { return false }
  if (!m || !topicArn || typeof m.TopicArn !== 'string' || !safeEqual(m.TopicArn, topicArn)) return false
  if (!snsCertUrlOk(m.SigningCertURL) || !m.Signature) return false
  try {
    const res = await fetcher(m.SigningCertURL)
    if (!res.ok) return false
    const spki = spkiOfCertificate(pemToDer(await res.text()))
    const hash = m.SignatureVersion === '2' ? 'SHA-256' : 'SHA-1'
    const key = await crypto.subtle.importKey('spki', spki as BufferSource, { name: 'RSASSA-PKCS1-v1_5', hash }, false, ['verify'])
    return await crypto.subtle.verify('RSASSA-PKCS1-v1_5', key, fromBase64(m.Signature) as BufferSource,
      new TextEncoder().encode(snsStringToSign(m)) as BufferSource)
  } catch {
    return false
  }
}

export const sesAdapter: NotifyAdapter = {
  id: 'ses',

  async send(p: Payload, g: Gateway, fetcher: Fetcher = fetch): Promise<SendResult> {
    if (!p.address) return failure(0, 'No email address on file', 0, 'no_address', true)
    if (!g.secret.includes(':')) return failure(0, 'The SES key in Vault must be "<access key id>:<secret>".', 0, 'config', true)
    const body = JSON.stringify({
      FromEmailAddress: g.sender ?? p.sender, Destination: { ToAddresses: [p.address] },
      Content: { Simple: { Subject: { Data: p.subject ?? '' }, Body: { Text: { Data: p.body ?? '' } } } },
      EmailTags: [{ Name: 'log_id', Value: p.log_id.replace(/[^A-Za-z0-9_-]/g, '_') }],
    })
    const { res, ms, error } = await call(g, 'POST', '/v2/email/outbound-emails', body, fetcher)
    if (!res) return failure(0, error ?? 'No answer from SES', ms)
    const b = await readJson(res)
    if (!res.ok) return failure(res.status, String(b.message ?? b.Message ?? `SES answered HTTP ${res.status}`), ms, String(res.status))
    return { ok: true, httpStatus: res.status, providerMessageId: String(b.MessageId ?? ''), providerStatus: 'Send', permanent: false, ms }
  },

  async ping(g: Gateway, fetcher: Fetcher = fetch) {
    if (!g.secret.includes(':')) return { ok: false, httpStatus: 0, error: 'The SES key must be "<id>:<secret>".' }
    const { res, ms, error } = await call(g, 'GET', '/v2/email/account', '', fetcher)
    if (!res) return { ok: false, httpStatus: 0, error: error ?? 'No answer', ms }
    return { ok: res.ok, httpStatus: res.status, ms, ...(res.ok ? {} : { error: `SES answered HTTP ${res.status}` }) }
  },

  verify(_h: Headers, raw: string, _url: string, secret: string, fetcher?: Fetcher) {
    return verifySns(raw, secret, fetcher)
  },

  mapReceipt(raw: string): MappedReceipt[] {
    let m: SnsMessage
    try { m = JSON.parse(raw) } catch { return [] }
    if (m?.Type !== 'Notification') return []
    let e: Record<string, unknown>
    try { e = JSON.parse(m.Message) } catch { return [] }
    const mail = (e.mail ?? {}) as { messageId?: string }
    let status = String(e.eventType ?? e.notificationType ?? '')
    const bounce = e.bounce as { bounceType?: string; bouncedRecipients?: { diagnosticCode?: string }[] } | undefined
    if (status === 'Bounce' && bounce?.bounceType && bounce.bounceType !== 'Permanent') status = 'DeliveryDelay'
    if (!mail.messageId || !status) return []
    const at = ((e.delivery ?? e.bounce ?? e.open ?? {}) as { timestamp?: string }).timestamp
    return [{
      event_id: m.MessageId, provider_message_id: mail.messageId, status, at: isoOrUndefined(at),
      ...(status === 'Bounce' ? { error: 'The address bounced (permanent)' } : {}),
    }]
  },
}
