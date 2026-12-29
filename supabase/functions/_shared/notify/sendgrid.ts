/* SendGrid. The API key is the Vault key. The signed event webhook sends
   X-Twilio-Email-Event-Webhook-Signature (base64 DER ECDSA P-256 over
   timestamp + body) and -Timestamp; the verification public key (base64
   SPKI) is held in Vault as notify_<id>_webhook. Older than five minutes is
   refused. */
import { fromBase64 } from '../crypto.ts'
import { failure, timed, readJson } from './adapter.ts'
import type { NotifyAdapter, Payload, Gateway, Fetcher, SendResult, MappedReceipt } from './adapter.ts'
import { ecdsaDerToRaw } from './der.ts'
import { isoOrUndefined } from './segments.ts'

const api = 'https://api.sendgrid.com/v3'

export async function verifySendgrid(headers: Headers, raw: string, publicKeyB64: string, now = Date.now()): Promise<boolean> {
  const sig = headers.get('x-twilio-email-event-webhook-signature') ?? ''
  const ts = headers.get('x-twilio-email-event-webhook-timestamp') ?? ''
  if (!sig || !ts || !publicKeyB64 || !/^\d+$/.test(ts)) return false
  if (Math.abs(now / 1000 - Number(ts)) > 300) return false
  try {
    const key = await crypto.subtle.importKey('spki', fromBase64(publicKeyB64) as BufferSource,
      { name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify'])
    return await crypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, key,
      ecdsaDerToRaw(fromBase64(sig)) as BufferSource, new TextEncoder().encode(ts + raw) as BufferSource)
  } catch {
    return false
  }
}

export const sendgridAdapter: NotifyAdapter = {
  id: 'sendgrid',

  async send(p: Payload, g: Gateway, fetcher: Fetcher = fetch): Promise<SendResult> {
    if (!p.address) return failure(0, 'No email address on file', 0, 'no_address', true)
    const body = {
      personalizations: [{ to: [{ email: p.address }], custom_args: { log_id: p.log_id } }],
      from: { email: g.sender ?? p.sender ?? '' }, subject: p.subject ?? '',
      content: [{ type: 'text/plain', value: p.body ?? '' }],
    }
    const { res, ms, error } = await timed(fetcher, `${api}/mail/send`, {
      method: 'POST', headers: { authorization: `Bearer ${g.secret}`, 'content-type': 'application/json' }, body: JSON.stringify(body),
    }, g.timeoutMs)
    if (!res) return failure(0, error ?? 'No answer from SendGrid', ms)
    if (!res.ok) {
      const b = await readJson(res)
      const first = ((b.errors as { message?: string }[] | undefined) ?? [])[0]
      return failure(res.status, String(first?.message ?? `SendGrid answered HTTP ${res.status}`), ms, String(res.status))
    }
    const id = res.headers.get('x-message-id') ?? undefined
    return { ok: true, httpStatus: res.status, providerMessageId: id, providerStatus: 'processed', permanent: false, ms }
  },

  async ping(g: Gateway, fetcher: Fetcher = fetch) {
    const { res, ms, error } = await timed(fetcher, `${api}/scopes`, { method: 'GET', headers: { authorization: `Bearer ${g.secret}` } }, g.timeoutMs)
    if (!res) return { ok: false, httpStatus: 0, error: error ?? 'No answer', ms }
    return { ok: res.ok, httpStatus: res.status, ms, ...(res.ok ? {} : { error: `SendGrid answered HTTP ${res.status}` }) }
  },

  verify(headers: Headers, raw: string, _url: string, secret: string) {
    return verifySendgrid(headers, raw, secret)
  },

  mapReceipt(raw: string): MappedReceipt[] {
    let events: Record<string, unknown>[]
    try { events = JSON.parse(raw) } catch { return [] }
    if (!Array.isArray(events)) return []
    const out: MappedReceipt[] = []
    for (const e of events) {
      const sg = typeof e.sg_message_id === 'string' ? e.sg_message_id.split('.')[0] : null
      const status = typeof e.event === 'string' ? e.event : null
      if (!sg || !status) continue
      out.push({
        event_id: typeof e.sg_event_id === 'string' ? e.sg_event_id : `${sg}:${status}`,
        provider_message_id: sg, status, at: isoOrUndefined(e.timestamp as number, true),
        ...(typeof e.reason === 'string' ? { error: e.reason.slice(0, 300) } : {}),
      })
    }
    return out
  },
}
