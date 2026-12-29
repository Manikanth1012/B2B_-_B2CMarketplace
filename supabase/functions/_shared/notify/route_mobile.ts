/* Route Mobile, through its HTTP API (an Edge Function cannot hold an SMPP
   bind). The username is the gateway's auth_user, the password the Vault key.
   Receipts (DLRs) carry no signature, so the DLR URL carries a per-gateway
   path token (?t=<token>, Vault: notify_<id>_webhook), compared in constant
   time before the body is read. */
import { safeEqual } from '../crypto.ts'
import { failure, timed, parseForm } from './adapter.ts'
import type { NotifyAdapter, Payload, Gateway, Fetcher, SendResult, MappedReceipt } from './adapter.ts'
import { isGsm7, isoOrUndefined } from './segments.ts'
import { hostAllowed } from './hosts.ts'

/** Route Mobile's answer codes: 1701 is success; the rest name what is wrong. */
const PERMANENT = new Set(['1702', '1703', '1704', '1705', '1706', '1707', '1708', '1709', '1025', '1032', '1028'])

/** UCS-2 (UTF-16BE) as hex, which type=2 messages are sent in. */
export function ucs2Hex(text: string): string {
  let out = ''
  for (let i = 0; i < text.length; i++) out += text.charCodeAt(i).toString(16).padStart(4, '0').toUpperCase()
  return out
}

const base = (g: Gateway) => (g.endpoint ?? '').replace(/\/$/, '')

export const routeMobileAdapter: NotifyAdapter = {
  id: 'route_mobile',

  async send(p: Payload, g: Gateway, fetcher: Fetcher = fetch): Promise<SendResult> {
    if (!hostAllowed('route_mobile', base(g))) return failure(0, 'Route Mobile needs its https API URL on its own host as the endpoint.', 0, 'config', false)
    if (!p.address) return failure(0, 'No phone number on file', 0, 'no_address', true)
    const unicode = !isGsm7(p.body ?? '')
    const q = new URLSearchParams({
      username: g.auth_user ?? '', password: g.secret, type: unicode ? '2' : '0', dlr: '1',
      destination: p.address.replace(/\D/g, ''), source: g.sender ?? p.sender ?? '',
      message: unicode ? ucs2Hex(p.body ?? '') : (p.body ?? ''),
    })
    const { res, ms, error } = await timed(fetcher, `${base(g)}/bulksms/bulksms`, {
      method: 'POST', headers: { 'content-type': 'application/x-www-form-urlencoded' }, body: q.toString(),
    }, g.timeoutMs)
    if (!res) return failure(0, error ?? 'No answer from Route Mobile', ms)
    const text = (await res.text()).trim()
    if (!res.ok) return failure(res.status, `Route Mobile answered HTTP ${res.status}`, ms)
    const [code, , id] = text.split(',')[0].split('|')
    if (code === '1701' && id) return { ok: true, httpStatus: res.status, providerMessageId: id.trim(), providerStatus: code, permanent: false, ms }
    return failure(res.status, `Route Mobile refused it (${code || text.slice(0, 40)})`, ms, code, PERMANENT.has(code))
  },

  async ping(g: Gateway, fetcher: Fetcher = fetch) {
    if (!hostAllowed('route_mobile', base(g))) return { ok: false, httpStatus: 0, error: 'The endpoint is not the https API URL on Route Mobile hosts.' }
    const q = new URLSearchParams({ username: g.auth_user ?? '', password: g.secret })
    const { res, ms, error } = await timed(fetcher, `${base(g)}/CreditCheck/checkcredits?${q}`, { method: 'GET' }, g.timeoutMs)
    if (!res) return { ok: false, httpStatus: 0, error: error ?? 'No answer', ms }
    const text = (await res.text()).trim()
    const ok = res.ok && !/^17\d\d/.test(text)
    return { ok, httpStatus: res.status, ms, ...(ok ? {} : { error: `Route Mobile answered ${text.slice(0, 40) || res.status}` }) }
  },

  /* The path token; the body is not needed to check it. */
  async verify(_h: Headers, _raw: string, url: string, secret: string) {
    const t = new URL(url).searchParams.get('t') ?? ''
    return !!secret && !!t && safeEqual(t, secret)
  },

  mapReceipt(raw: string, _h: Headers, url: string): MappedReceipt[] {
    const f = { ...Object.fromEntries(new URL(url).searchParams), ...parseForm(raw) }
    const id = f.sMessageId ?? f.messageid
    const status = (f.sStatus ?? f.status ?? '').toUpperCase()
    if (!id || !status) return []
    return [{ event_id: `${id}:${status}`, provider_message_id: id, status, at: f.dtDone ? isoOrUndefined(f.dtDone.replace(' ', 'T') + 'Z') : undefined }]
  },
}
