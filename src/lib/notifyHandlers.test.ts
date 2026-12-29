// The Edge Functions' order of checks (spec 37, fix round 1): hosts, scrubbing,
// the webhook verifying before anything is used, the dispatch's operator
// check, claim limit, time budget, and never resending an accepted message.
import { describe, it, expect, vi } from 'vitest'
import { createHmac } from 'node:crypto'
import { hostAllowed } from '../../supabase/functions/_shared/notify/hosts'
import { scrub } from '../../supabase/functions/_shared/notify/adapter'
import { handleWebhook, authorizeDispatch, runDispatch } from '../../supabase/functions/_shared/notify/handlers'
import type { WebhookDeps, DispatchDeps, DueMessage } from '../../supabase/functions/_shared/notify/handlers'
import { metaWhatsappAdapter } from '../../supabase/functions/_shared/notify/meta_whatsapp'

describe('hosts and scrubbing', () => {
  it('allows only https on the provider host, refusing look-alikes', () => {
    expect(hostAllowed('meta_whatsapp', 'https://graph.facebook.com/v19.0')).toBe(true)
    expect(hostAllowed('meta_whatsapp', 'https://graph.facebook.com.attacker.net/v19.0')).toBe(false)
    expect(hostAllowed('meta_whatsapp', 'http://graph.facebook.com')).toBe(false)
    expect(hostAllowed('twilio', 'https://api.twilio.com@evil.example')).toBe(false)
    expect(hostAllowed('route_mobile', 'https://api.rmlconnect.net')).toBe(true)
    expect(hostAllowed('route_mobile', 'https://rmlconnect.net.evil.io')).toBe(false)
    expect(hostAllowed('ses', 'https://email.ap-south-1.amazonaws.com')).toBe(true)
    expect(hostAllowed('ses', 'https://email-smtp.ap-south-1.amazonaws.com')).toBe(false)
  })
  it('sends a Meta token only to graph.facebook.com', async () => {
    const f = vi.fn(async () => new Response(JSON.stringify({ messages: [{ id: 'w' }] }), { status: 200 }))
    await metaWhatsappAdapter.send({ log_id: 'L', idempotency_key: 'L', kind: 'whatsapp', channel_id: 'c', adapter: 'meta_whatsapp',
      address: '+91 98000 00042', whatsapp: { template: 't', language: 'en', params: [] } },
      { channel_id: 'c', endpoint: 'https://graph.facebook.com.attacker.net', auth_user: '1', secret: 'tok' }, f)
    expect((f.mock.calls[0] as unknown as [string])[0]).toMatch(/^https:\/\/graph\.facebook\.com\/v19\.0\//)
  })
  it('scrubs numbers and emails, and keeps short codes', () => {
    expect(scrub("The 'To' number +91 98000 00042 is not valid; write to priya@example.com"))
      .toBe("The 'To' number [number] is not valid; write to [email]")
    expect(scrub('Error 21610: unsubscribed')).toBe('Error 21610: unsubscribed')
  })
})

const deps = (over: Partial<WebhookDeps> = {}): WebhookDeps & { ingested: unknown[]; rejectedN: number } => {
  const d = {
    ingested: [] as unknown[], rejectedN: 0,
    gateway: async () => ({ adapter: 'meta_whatsapp', mode: 'live' }),
    secret: async (n: string) => (n.endsWith('_webhook') ? 'appsecret' : n.endsWith('_verify') ? 'vt' : null),
    rejected: async () => { d.rejectedN++ },
    ingest: async (_c: string, r: unknown) => { d.ingested.push(r); return { state: 'applied', error: false } },
    publicUrl: (c: string, s: string) => `https://p.supabase.co/functions/v1/notify-webhook/${c}/receipt${s}`,
    ...over,
  }
  return d as never
}
const metaBody = JSON.stringify({ entry: [{ changes: [{ value: { statuses: [{ id: 'wamid.1', status: 'delivered', timestamp: '1766563200' }] } }] }] })

describe('notify-webhook', () => {
  it('ingests nothing when the signature is wrong, and counts the refusal', async () => {
    const d = deps()
    const r = await handleWebhook(new Request('https://x/functions/v1/notify-webhook/ch-006/receipt', {
      method: 'POST', headers: { 'x-hub-signature-256': 'sha256=00' }, body: metaBody }), d)
    expect(r.status).toBe(401)
    expect(d.ingested).toEqual([])
    expect(d.rejectedN).toBe(1)
  })
  it('ingests a correctly signed receipt', async () => {
    const d = deps()
    const sig = 'sha256=' + createHmac('sha256', 'appsecret').update(metaBody).digest('hex')
    const r = await handleWebhook(new Request('https://x/functions/v1/notify-webhook/ch-006/receipt', {
      method: 'POST', headers: { 'x-hub-signature-256': sig }, body: metaBody }), d)
    expect(r.status).toBe(200)
    expect(d.ingested).toHaveLength(1)
  })
  it('refuses a wrong path token before reading the body', async () => {
    const d = deps({ gateway: async () => ({ adapter: 'route_mobile', mode: 'live' }), secret: async () => 'tok' })
    const req = new Request('https://x/functions/v1/notify-webhook/ch-001/receipt?t=bad', { method: 'POST', body: 'sMessageId=1&sStatus=DELIVRD' })
    const text = vi.spyOn(req, 'text')
    const r = await handleWebhook(req, d)
    expect(r.status).toBe(401)
    expect(text).not.toHaveBeenCalled()
  })
  it('answers Meta\'s challenge only for the right verify token, and ignores sandbox gateways', async () => {
    const ok = await handleWebhook(new Request('https://x/functions/v1/notify-webhook/ch-006/receipt?hub.mode=subscribe&hub.verify_token=vt&hub.challenge=42'), deps())
    expect(await ok.text()).toBe('42')
    const bad = await handleWebhook(new Request('https://x/functions/v1/notify-webhook/ch-006/receipt?hub.mode=subscribe&hub.verify_token=no&hub.challenge=42'), deps())
    expect(bad.status).toBe(401)
    const sbx = await handleWebhook(new Request('https://x/functions/v1/notify-webhook/ch-sbx-sms/receipt', { method: 'POST', body: '' }),
      deps({ gateway: async () => ({ adapter: 'sandbox', mode: 'sandbox' }) }))
    expect(sbx.status).toBe(404)
  })
})

describe('notify-dispatch', () => {
  it('takes the cron secret in constant time, and refuses a non-operator on demand', async () => {
    expect(await authorizeDispatch(new Request('https://x', { method: 'POST', headers: { 'x-dispatch-secret': 's3cret' } }), 's3cret', async () => false))
      .toEqual({ ok: true, only: null })
    expect(await authorizeDispatch(new Request('https://x', { method: 'POST', headers: { 'x-dispatch-secret': 'nope' } }), 's3cret', async () => true))
      .toMatchObject({ ok: false, status: 403 })
    const op = vi.fn(async () => false)
    expect(await authorizeDispatch(new Request('https://x', { method: 'POST', headers: { authorization: 'Bearer jwt' }, body: '{"log_id":"NL-1"}' }), 's', op))
      .toMatchObject({ ok: false, status: 403 })
    expect(op).toHaveBeenCalledWith('jwt')
    expect(await authorizeDispatch(new Request('https://x', { method: 'POST', headers: { authorization: 'Bearer jwt' }, body: '{"log_id":"NL-1"}' }), 's', async () => true))
      .toEqual({ ok: true, only: 'NL-1' })
  })

  const msg = (id: string): DueMessage => ({ id, channel_id: 'ch-002', kind: 'sms', adapter: 'twilio', attempts: 0 })
  const dd = (over: Partial<DispatchDeps> = {}) => {
    let t = 0
    return {
      payload: async (id: string) => ({ log_id: id, idempotency_key: id, kind: 'sms' as const, channel_id: 'ch-002', adapter: 'twilio', address: '+15550001', body: 'x' }),
      gateway: vi.fn(async () => ({ channel_id: 'ch-002', endpoint: 'https://api.twilio.com', auth_user: 'AC1', secret: 'tok' })),
      markSent: vi.fn(async () => 'sent'),
      markPing: vi.fn(async () => {}),
      release: vi.fn(async () => {}),
      now: () => (t += 20_000),
      ...over,
    }
  }
  it('stops at its time budget and hands the rest back, reading each gateway once', async () => {
    const d = dd()
    const send = vi.spyOn((await import('../../supabase/functions/_shared/notify/twilio')).twilioAdapter, 'send')
      .mockResolvedValue({ ok: true, httpStatus: 201, permanent: false, providerMessageId: 'SM' })
    const out = await runDispatch(['a', 'b', 'c', 'd'].map(msg), [], d, 50_000)
    expect(out.sent).toBe(2)
    expect(d.release).toHaveBeenCalledWith(['c', 'd'])
    expect(d.gateway).toHaveBeenCalledTimes(1)
    send.mockRestore()
  })
  it('sends a retried message again, and marks nothing sent without a send', async () => {
    const send = vi.spyOn((await import('../../supabase/functions/_shared/notify/twilio')).twilioAdapter, 'send')
      .mockResolvedValue({ ok: false, httpStatus: 0, permanent: false, error: 'timeout' })
    const d = dd({ payload: async id => ({ log_id: id, idempotency_key: `${id}:2`, attempt: 2, kind: 'sms', channel_id: 'ch-002', adapter: 'twilio',
                                           address: '+15550001', body: 'x' }) })
    await runDispatch([msg('a')], [], d, 1e9)
    expect(send).toHaveBeenCalledTimes(1)
    expect((send.mock.calls[0] as unknown as [{ idempotency_key: string }])[0].idempotency_key).toBe('a:2')
    expect(d.markSent).toHaveBeenCalledWith('a', expect.objectContaining({ ok: false }))
    send.mockRestore()
  })
  it('checks the host only for adapters that call the saved endpoint', async () => {
    const tw = vi.spyOn((await import('../../supabase/functions/_shared/notify/twilio')).twilioAdapter, 'send')
      .mockResolvedValue({ ok: true, httpStatus: 201, permanent: false, providerMessageId: 'SM' })
    const fixed = dd({ gateway: vi.fn(async () => ({ channel_id: 'ch-002', endpoint: 'smpp.anything', secret: 'tok' })) })
    await runDispatch([msg('a')], [], fixed, 1e9)
    expect(tw).toHaveBeenCalledTimes(1)
    tw.mockRestore()
    const sg = vi.spyOn((await import('../../supabase/functions/_shared/notify/sendgrid')).sendgridAdapter, 'send')
      .mockResolvedValue({ ok: true, httpStatus: 202, permanent: false, providerMessageId: 'x' })
    const sgd = dd({ gateway: vi.fn(async () => ({ channel_id: 'ch-004', endpoint: 'https://api.sendgrid.com/v3/mail/send', secret: 'k' })) })
    await runDispatch([{ ...msg('b'), adapter: 'sendgrid' }], [], sgd, 1e9)
    expect(sg).toHaveBeenCalledTimes(1)
    sg.mockRestore()
    const rm = vi.spyOn((await import('../../supabase/functions/_shared/notify/route_mobile')).routeMobileAdapter, 'send')
    const rmd = dd({ gateway: vi.fn(async () => ({ channel_id: 'ch-001', endpoint: 'https://evil.example', secret: 'pw' })) })
    await runDispatch([{ ...msg('c'), adapter: 'route_mobile' }], [], rmd, 1e9)
    expect(rm).not.toHaveBeenCalled()
    expect(rmd.markSent).toHaveBeenCalledWith('c', expect.objectContaining({ ok: false, permanent: false }))
    rm.mockRestore()
  })
  it('never sends to a configurable-host gateway whose endpoint left the provider host', async () => {
    const d = dd({ gateway: vi.fn(async () => ({ channel_id: 'ch-006', endpoint: 'https://graph.facebook.com.evil.example', secret: 'tok' })) })
    const send = vi.spyOn((await import('../../supabase/functions/_shared/notify/meta_whatsapp')).metaWhatsappAdapter, 'send')
    await runDispatch([{ ...msg('a'), adapter: 'meta_whatsapp' }], [], d, 1e9)
    expect(send).not.toHaveBeenCalled()
    expect(d.markSent).toHaveBeenCalledWith('a', expect.objectContaining({ ok: false, permanent: false }))
    send.mockRestore()
  })
})
