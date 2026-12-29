/* WhatsApp through Meta's Cloud API (Graph). The phone number id is the
   gateway's auth_user, the system-user token the Vault key. A business-
   initiated message is sent only as an approved template; free-form text
   needs the 24-hour window an inbound message opens (phase 3). Webhooks are
   signed with X-Hub-Signature-256: sha256=<hex HMAC of the raw body with the
   app secret> (Vault: notify_<id>_webhook). */
import { hmac, safeEqual, toHex } from '../crypto.ts'
import { failure, timed, readJson } from './adapter.ts'
import type { NotifyAdapter, Payload, Gateway, Fetcher, SendResult, MappedReceipt } from './adapter.ts'
import { isoOrUndefined } from './segments.ts'
import { hostAllowed } from './hosts.ts'

const graph = (g: Gateway) => (hostAllowed('meta_whatsapp', g.endpoint) ? g.endpoint! : 'https://graph.facebook.com/v19.0').replace(/\/$/, '')

/** Meta's codes worth retrying: rate limits and a service that is unavailable. */
const TRANSIENT = new Set([4, 80007, 130429, 131016, 131048, 133004])

export function whatsappTemplateBody(p: Payload) {
  const wa = p.whatsapp!
  return {
    messaging_product: 'whatsapp', recipient_type: 'individual', to: (p.address ?? '').replace(/\D/g, ''), type: 'template',
    biz_opaque_callback_data: p.log_id,
    template: {
      name: wa.template, language: { code: wa.language },
      ...(wa.params.length ? { components: [{ type: 'body', parameters: wa.params.map(text => ({ type: 'text', text })) }] } : {}),
    },
  }
}

export async function metaSignature(appSecret: string, raw: string): Promise<string> {
  return 'sha256=' + toHex(await hmac('SHA-256', appSecret, raw))
}

export const metaWhatsappAdapter: NotifyAdapter = {
  id: 'meta_whatsapp',

  async send(p: Payload, g: Gateway, fetcher: Fetcher = fetch): Promise<SendResult> {
    if (!p.address) return failure(0, 'No phone number on file', 0, 'no_address', true)
    if (!p.whatsapp?.template) return failure(0, 'No approved WhatsApp template', 0, 'no_template', true)
    const { res, ms, error } = await timed(fetcher, `${graph(g)}/${encodeURIComponent(g.auth_user ?? '')}/messages`, {
      method: 'POST', headers: { authorization: `Bearer ${g.secret}`, 'content-type': 'application/json' },
      body: JSON.stringify(whatsappTemplateBody(p)),
    }, g.timeoutMs)
    if (!res) return failure(0, error ?? 'No answer from Meta', ms)
    const b = await readJson(res)
    if (!res.ok) {
      const e = (b.error ?? {}) as { code?: number; message?: string }
      const code = Number(e.code)
      return failure(res.status, String(e.message ?? `Meta answered HTTP ${res.status}`), ms, String(e.code ?? res.status),
        TRANSIENT.has(code) ? false : undefined)
    }
    const id = ((b.messages as { id?: string }[] | undefined) ?? [])[0]?.id
    return { ok: !!id, httpStatus: res.status, providerMessageId: id, providerStatus: 'accepted', permanent: !id, ms,
             ...(id ? {} : { error: 'Meta accepted the call but returned no message id' }) }
  },

  async ping(g: Gateway, fetcher: Fetcher = fetch) {
    const { res, ms, error } = await timed(fetcher, `${graph(g)}/${encodeURIComponent(g.auth_user ?? '')}?fields=id`,
      { method: 'GET', headers: { authorization: `Bearer ${g.secret}` } }, g.timeoutMs)
    if (!res) return { ok: false, httpStatus: 0, error: error ?? 'No answer', ms }
    return { ok: res.ok, httpStatus: res.status, ms, ...(res.ok ? {} : { error: `Meta answered HTTP ${res.status}` }) }
  },

  async verify(headers: Headers, raw: string, _url: string, secret: string) {
    const sig = headers.get('x-hub-signature-256') ?? ''
    if (!secret || !sig) return false
    return safeEqual(await metaSignature(secret, raw), sig)
  },

  mapReceipt(raw: string): MappedReceipt[] {
    let b: { entry?: { changes?: { value?: { statuses?: Record<string, unknown>[] } }[] }[] }
    try { b = JSON.parse(raw) } catch { return [] }
    const out: MappedReceipt[] = []
    for (const e of b.entry ?? []) for (const c of e.changes ?? []) for (const s of c.value?.statuses ?? []) {
      const id = typeof s.id === 'string' ? s.id : null
      const status = typeof s.status === 'string' ? s.status : null
      if (!id || !status) continue
      const err = ((s.errors as { code?: number; title?: string }[] | undefined) ?? [])[0]
      out.push({
        event_id: `${id}:${status}`, provider_message_id: id, status, at: isoOrUndefined(s.timestamp as string, true),
        ...(err ? { error: String(err.title ?? 'Meta reported a failure'), error_code: String(err.code ?? '') } : {}),
      })
    }
    return out
  },
}
