/* Twilio Programmable Messaging. The Account SID is the gateway's auth_user,
   the auth token the Vault key. Status callbacks are signed with
   X-Twilio-Signature: base64 HMAC-SHA1 of the full URL plus the form fields
   sorted by name, with the auth token. */
import { hmac, safeEqual, toBase64 } from '../crypto.ts'
import { failure, timed, readJson, parseForm } from './adapter.ts'
import type { NotifyAdapter, Payload, Gateway, Fetcher, SendResult, MappedReceipt } from './adapter.ts'

/** Twilio error codes that will never succeed on a retry. 21610: the recipient replied STOP. */
const PERMANENT = new Set([21211, 21214, 21408, 21610, 21612, 21614, 21617, 30003, 30004, 30005, 30006, 30007])

const api = 'https://api.twilio.com/2010-04-01'
const auth = (g: Gateway) => 'Basic ' + btoa(`${g.auth_user ?? ''}:${g.secret}`)

export async function twilioSignature(token: string, url: string, params: Record<string, string>): Promise<string> {
  const data = url + Object.keys(params).sort().map(k => k + params[k]).join('')
  return toBase64(await hmac('SHA-1', token, data))
}

export const twilioAdapter: NotifyAdapter = {
  id: 'twilio',

  async send(p: Payload, g: Gateway, fetcher: Fetcher = fetch): Promise<SendResult> {
    if (!p.address) return failure(0, 'No phone number on file', 0, 'no_address', true)
    const to = '+' + p.address.replace(/\D/g, '')
    const from = g.sender ?? p.sender ?? ''
    const form = new URLSearchParams({ To: p.kind === 'whatsapp' ? `whatsapp:${to}` : to, Body: p.body ?? '' })
    if (from.startsWith('MG')) form.set('MessagingServiceSid', from)
    else form.set('From', p.kind === 'whatsapp' ? `whatsapp:${from}` : from)
    if (g.receiptUrl) form.set('StatusCallback', g.receiptUrl)
    const { res, ms, error } = await timed(fetcher, `${api}/Accounts/${encodeURIComponent(g.auth_user ?? '')}/Messages.json`, {
      method: 'POST',
      headers: { authorization: auth(g), 'content-type': 'application/x-www-form-urlencoded', 'i-twilio-idempotency-token': p.idempotency_key },
      body: form.toString(),
    }, g.timeoutMs)
    if (!res) return failure(0, error ?? 'No answer from Twilio', ms)
    const b = await readJson(res)
    if (!res.ok) {
      const code = Number(b.code)
      return failure(res.status, String(b.message ?? `Twilio answered HTTP ${res.status}`), ms,
        Number.isFinite(code) && code ? String(code) : String(res.status), PERMANENT.has(code) || undefined)
    }
    const price = b.price == null ? undefined : Math.abs(Number(b.price))
    return {
      ok: true, httpStatus: res.status, providerMessageId: String(b.sid ?? ''), providerStatus: String(b.status ?? 'queued'),
      permanent: false, ms,
      ...(price !== undefined && Number.isFinite(price) ? { cost: price, costCurrency: String(b.price_unit ?? 'USD').toUpperCase() } : {}),
    }
  },

  async ping(g: Gateway, fetcher: Fetcher = fetch) {
    const { res, ms, error } = await timed(fetcher, `${api}/Accounts/${encodeURIComponent(g.auth_user ?? '')}.json`,
      { method: 'GET', headers: { authorization: auth(g) } }, g.timeoutMs)
    if (!res) return { ok: false, httpStatus: 0, error: error ?? 'No answer', ms }
    return { ok: res.ok, httpStatus: res.status, ms, ...(res.ok ? {} : { error: `Twilio answered HTTP ${res.status}` }) }
  },

  async verify(headers: Headers, raw: string, url: string, secret: string) {
    const sig = headers.get('x-twilio-signature') ?? ''
    if (!secret || !sig) return false
    return safeEqual(await twilioSignature(secret, url, parseForm(raw)), sig)
  },

  mapReceipt(raw: string): MappedReceipt[] {
    const f = parseForm(raw)
    const id = f.MessageSid ?? f.SmsSid
    const status = f.MessageStatus ?? f.SmsStatus
    if (!id || !status) return []
    return [{
      event_id: `${id}:${status}`, provider_message_id: id, status,
      ...(f.ErrorCode ? { error_code: f.ErrorCode, error: `Twilio error ${f.ErrorCode}` } : {}),
      ...(f.Price ? { cost: Math.abs(Number(f.Price)), cost_currency: (f.PriceUnit ?? 'USD').toUpperCase() } : {}),
    }]
  },
}
