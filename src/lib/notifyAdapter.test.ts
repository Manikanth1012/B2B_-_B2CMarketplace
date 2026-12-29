// The notification adapters (supabase/functions/_shared/notify/): pure
// TypeScript, so tested here. Each signature check has a good and a bad
// vector, the good one computed independently with node:crypto.
import { describe, it, expect, vi } from 'vitest'
import { createHmac, generateKeyPairSync, sign as nodeSign, createSign } from 'node:crypto'
import { safeEqual, hmac, toHex, redactAddress } from '../../supabase/functions/_shared/crypto'
import { routeOf, webhookStatus, secretNames, isTransient } from '../../supabase/functions/_shared/notify/adapter'
import { adapterFor } from '../../supabase/functions/_shared/notify/index'
import { twilioAdapter, twilioSignature } from '../../supabase/functions/_shared/notify/twilio'
import { metaWhatsappAdapter, metaSignature } from '../../supabase/functions/_shared/notify/meta_whatsapp'
import { sendgridAdapter, verifySendgrid } from '../../supabase/functions/_shared/notify/sendgrid'
import { sesAdapter, verifySns, snsStringToSign, snsCertUrlOk, signingKey, regionOf } from '../../supabase/functions/_shared/notify/ses'
import { routeMobileAdapter, ucs2Hex } from '../../supabase/functions/_shared/notify/route_mobile'
import { fcmAdapter } from '../../supabase/functions/_shared/notify/fcm'
import { ecdsaDerToRaw, spkiOfCertificate, pemToDer } from '../../supabase/functions/_shared/notify/der'
import { TEST_CERT, TEST_KEY } from './__fixtures__/snsTestCert'
import type { Payload, Gateway } from '../../supabase/functions/_shared/notify/adapter'

const payload = (over: Partial<Payload> = {}): Payload => ({
  log_id: 'NL-1', idempotency_key: 'NL-1', kind: 'sms', channel_id: 'ch-002', adapter: 'twilio',
  address: '+91 98000 00042', subject: 'Hello', body: 'Your order is on its way', ...over,
})
const gw = (over: Partial<Gateway> = {}): Gateway => ({ channel_id: 'ch-002', auth_user: 'AC123', sender: '+15550001', secret: 'tok', ...over })
const answer = (status: number, body: unknown, headers: Record<string, string> = {}) =>
  vi.fn(async () => new Response(JSON.stringify(body), { status, headers }))

describe('shared helpers', () => {
  it('compares in constant time and redacts addresses for logs', async () => {
    expect(safeEqual('abc', 'abc')).toBe(true)
    expect(safeEqual('abc', 'abd')).toBe(false)
    expect(safeEqual('abc', 'ab')).toBe(false)
    expect(toHex(await hmac('SHA-256', 'key', 'msg'))).toBe(createHmac('sha256', 'key').update('msg').digest('hex'))
    expect(redactAddress('+91 98000 00042')).toBe('•••• ••42')
    expect(redactAddress('priya@example.com')).toBe('•••@example.com')
  })
  it('routes, answers and names secrets', () => {
    expect(routeOf('/functions/v1/notify-webhook/ch-002/receipt')).toEqual({ channel: 'ch-002', route: 'receipt' })
    expect(routeOf('/functions/v1/notify-webhook/ch-002/inbound')).toBeNull()
    expect(['applied', 'duplicate', 'stale', 'unmatched'].map(webhookStatus)).toEqual([200, 200, 200, 200])
    expect(webhookStatus('error')).toBe(500)
    expect(secretNames('ch-002')).toEqual({ api: 'notify_ch-002_api', webhook: 'notify_ch-002_webhook', verify: 'notify_ch-002_verify' })
    expect([0, 408, 429, 503].every(isTransient)).toBe(true)
    expect([400, 401, 404].some(isTransient)).toBe(false)
    expect(adapterFor('sandbox')).toBeNull()
    expect(adapterFor('twilio')?.id).toBe('twilio')
  })
})

describe('Twilio', () => {
  const url = 'https://p.supabase.co/functions/v1/notify-webhook/ch-002/receipt'
  const raw = 'MessageSid=SM1&MessageStatus=delivered&To=%2B919800000042'
  it('verifies X-Twilio-Signature (HMAC-SHA1 of URL + sorted fields)', async () => {
    const data = url + 'MessageSidSM1' + 'MessageStatusdelivered' + 'To+919800000042'
    const good = createHmac('sha1', 'tok').update(data).digest('base64')
    expect(await twilioSignature('tok', url, { To: '+919800000042', MessageStatus: 'delivered', MessageSid: 'SM1' })).toBe(good)
    expect(await twilioAdapter.verify(new Headers({ 'x-twilio-signature': good }), raw, url, 'tok')).toBe(true)
    expect(await twilioAdapter.verify(new Headers({ 'x-twilio-signature': good }), raw + '&x=1', url, 'tok')).toBe(false)
    expect(await twilioAdapter.verify(new Headers({ 'x-twilio-signature': good }), raw, url, 'other')).toBe(false)
    expect(await twilioAdapter.verify(new Headers(), raw, url, 'tok')).toBe(false)
  })
  it('sends a form with the status callback and reads the sid and price', async () => {
    const f = answer(201, { sid: 'SM9', status: 'queued', price: '-0.0075', price_unit: 'usd' })
    const r = await twilioAdapter.send(payload(), gw({ receiptUrl: url }), f)
    expect(r).toMatchObject({ ok: true, providerMessageId: 'SM9', cost: 0.0075, costCurrency: 'USD' })
    const [u, init] = f.mock.calls[0] as unknown as [string, RequestInit]
    expect(u).toBe('https://api.twilio.com/2010-04-01/Accounts/AC123/Messages.json')
    const body = new URLSearchParams(String(init.body))
    expect(body.get('To')).toBe('+919800000042')
    expect(body.get('StatusCallback')).toBe(url)
  })
  it('treats 21610 as permanent and a 503 as transient', async () => {
    expect(await twilioAdapter.send(payload(), gw(), answer(400, { code: 21610, message: 'unsubscribed' })))
      .toMatchObject({ ok: false, permanent: true, providerStatus: '21610' })
    expect(await twilioAdapter.send(payload(), gw(), answer(503, {}))).toMatchObject({ ok: false, permanent: false })
  })
  it('maps a status callback, with the error code', () => {
    expect(twilioAdapter.mapReceipt('MessageSid=SM1&MessageStatus=undelivered&ErrorCode=30003', new Headers(), url))
      .toEqual([{ event_id: 'SM1:undelivered', provider_message_id: 'SM1', status: 'undelivered', error_code: '30003', error: 'Twilio error 30003' }])
  })
})

describe('Meta WhatsApp', () => {
  const raw = JSON.stringify({ entry: [{ changes: [{ value: { statuses: [{ id: 'wamid.1', status: 'read', timestamp: '1766563200' }] } }] }] })
  it('verifies X-Hub-Signature-256', async () => {
    const good = 'sha256=' + createHmac('sha256', 'appsecret').update(raw).digest('hex')
    expect(await metaSignature('appsecret', raw)).toBe(good)
    expect(await metaWhatsappAdapter.verify(new Headers({ 'x-hub-signature-256': good }), raw, '', 'appsecret')).toBe(true)
    expect(await metaWhatsappAdapter.verify(new Headers({ 'x-hub-signature-256': good }), raw + ' ', '', 'appsecret')).toBe(false)
  })
  it('sends only an approved template, with its parameters', async () => {
    expect(await metaWhatsappAdapter.send(payload({ kind: 'whatsapp' }), gw(), answer(200, {})))
      .toMatchObject({ ok: false, permanent: true, error: 'No approved WhatsApp template' })
    const f = answer(200, { messages: [{ id: 'wamid.9' }] })
    const r = await metaWhatsappAdapter.send(payload({ kind: 'whatsapp', whatsapp: { template: 'order_update', language: 'en', params: ['ORD-1'] } }),
      gw({ auth_user: '1055' }), f)
    expect(r).toMatchObject({ ok: true, providerMessageId: 'wamid.9' })
    const [u, init] = f.mock.calls[0] as unknown as [string, RequestInit]
    expect(u).toBe('https://graph.facebook.com/v19.0/1055/messages')
    expect(JSON.parse(String(init.body)).template).toEqual({ name: 'order_update', language: { code: 'en' },
      components: [{ type: 'body', parameters: [{ type: 'text', text: 'ORD-1' }] }] })
  })
  it('maps statuses, with Unix timestamps', () => {
    expect(metaWhatsappAdapter.mapReceipt(raw, new Headers(), '')).toEqual([
      { event_id: 'wamid.1:read', provider_message_id: 'wamid.1', status: 'read', at: new Date(1766563200 * 1000).toISOString() }])
  })
})

describe('SendGrid', () => {
  const { publicKey, privateKey } = generateKeyPairSync('ec', { namedCurve: 'prime256v1' })
  const pub = publicKey.export({ format: 'der', type: 'spki' }).toString('base64')
  const raw = JSON.stringify([{ sg_message_id: 'abc.filter0001', event: 'delivered', sg_event_id: 'ev1', timestamp: 1766563200 }])
  const now = 1766563200 * 1000
  const sig = (ts: string, body: string) => nodeSign('sha256', Buffer.from(ts + body), privateKey).toString('base64')
  it('verifies the ECDSA signature over timestamp + body, refusing old or changed ones', async () => {
    const ts = String(now / 1000)
    const h = (s: string, t = ts) => new Headers({ 'x-twilio-email-event-webhook-signature': s, 'x-twilio-email-event-webhook-timestamp': t })
    expect(await verifySendgrid(h(sig(ts, raw)), raw, pub, now)).toBe(true)
    expect(await verifySendgrid(h(sig(ts, raw)), raw + ' ', pub, now)).toBe(false)
    expect(await verifySendgrid(h(sig(ts, raw)), raw, pub, now + 10 * 60_000)).toBe(false)
    expect(await verifySendgrid(h('AAAA'), raw, pub, now)).toBe(false)
  })
  it('maps events to the message id prefix', () => {
    expect(sendgridAdapter.mapReceipt(raw, new Headers(), '')).toEqual([
      { event_id: 'ev1', provider_message_id: 'abc', status: 'delivered', at: new Date(now).toISOString() }])
  })
  it('sends and reads X-Message-Id', async () => {
    const f = vi.fn(async () => new Response('', { status: 202, headers: { 'x-message-id': 'abc' } }))
    expect(await sendgridAdapter.send(payload({ kind: 'email', address: 'p@example.com' }), gw({ sender: 'noreply@aventa.com' }), f))
      .toMatchObject({ ok: true, providerMessageId: 'abc' })
  })
  it('turns a DER signature into r||s', () => {
    const der = Uint8Array.from([0x30, 0x08, 0x02, 0x02, 0x00, 0x81, 0x02, 0x02, 0x12, 0x34])
    const raw2 = ecdsaDerToRaw(der, 4)
    expect([...raw2]).toEqual([0, 0, 0, 0x81, 0, 0, 0x12, 0x34])
  })
})

describe('SES through SNS', () => {
  const certUrl = 'https://sns.ap-south-1.amazonaws.com/SimpleNotificationService-x.pem'
  const topic = 'arn:aws:sns:ap-south-1:123:ses-events'
  const msg = (over: Record<string, string> = {}) => {
    const m: Record<string, string> = {
      Type: 'Notification', MessageId: 'sns-1', TopicArn: topic, Timestamp: '2026-12-24T10:00:00.000Z',
      Message: JSON.stringify({ eventType: 'Delivery', mail: { messageId: 'ses-1' }, delivery: { timestamp: '2026-12-24T10:00:00.000Z' } }),
      SignatureVersion: '2', SigningCertURL: certUrl, ...over,
    }
    const s = createSign('RSA-SHA256'); s.update(snsStringToSign(m as never)); m.Signature = s.sign(TEST_KEY, 'base64')
    return m
  }
  const fetcher = vi.fn(async () => new Response(TEST_CERT, { status: 200 }))
  it('reads the public key out of a certificate', () => {
    expect(spkiOfCertificate(pemToDer(TEST_CERT)).length).toBeGreaterThan(250)
  })
  it('verifies the SNS signature, the topic and the certificate host', async () => {
    const good = msg()
    expect(await verifySns(JSON.stringify(good), topic, fetcher)).toBe(true)
    expect(await verifySns(JSON.stringify({ ...good, Message: 'changed' }), topic, fetcher)).toBe(false)
    expect(await verifySns(JSON.stringify(good), 'arn:aws:sns:ap-south-1:123:other', fetcher)).toBe(false)
    expect(await verifySns(JSON.stringify({ ...good, SigningCertURL: 'https://evil.example/x.pem' }), topic, fetcher)).toBe(false)
    expect(snsCertUrlOk('http://sns.us-east-1.amazonaws.com/x.pem')).toBe(false)
    expect(snsCertUrlOk('https://sns.us-east-1.amazonaws.com.evil.com/x.pem')).toBe(false)
  })
  it('maps a delivery and a permanent bounce, and treats a transient bounce as a delay', () => {
    expect(sesAdapter.mapReceipt(JSON.stringify(msg()), new Headers(), '')).toMatchObject([{ provider_message_id: 'ses-1', status: 'Delivery' }])
    const bounce = (t: string) => JSON.stringify(msg({ Message: JSON.stringify({ notificationType: 'Bounce', mail: { messageId: 'ses-2' }, bounce: { bounceType: t } }) }))
    expect(sesAdapter.mapReceipt(bounce('Permanent'), new Headers(), '')[0].status).toBe('Bounce')
    expect(sesAdapter.mapReceipt(bounce('Transient'), new Headers(), '')[0].status).toBe('DeliveryDelay')
  })
  it('derives the SigV4 signing key (AWS documentation example) and the region', async () => {
    expect(toHex(await signingKey('wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY', '20120215', 'us-east-1', 'iam')))
      .toBe('f4780e2d9f65fa895f9c67b32ce1baf0b0d8a43505a000a1a9e090d414db404d')
    expect(regionOf('email-smtp.ap-south-1.amazonaws.com')).toBe('ap-south-1')
  })
  it('signs a send with SigV4', async () => {
    const f = answer(200, { MessageId: 'ses-9' })
    const r = await sesAdapter.send(payload({ kind: 'email', address: 'p@example.com' }), gw({ endpoint: 'email.ap-south-1.amazonaws.com', secret: 'AKIA1:sec' }), f)
    expect(r).toMatchObject({ ok: true, providerMessageId: 'ses-9' })
    const [u, init] = f.mock.calls[0] as unknown as [string, RequestInit]
    expect(u).toBe('https://email.ap-south-1.amazonaws.com/v2/email/outbound-emails')
    expect(String((init.headers as Record<string, string>).authorization)).toMatch(/^AWS4-HMAC-SHA256 Credential=AKIA1\/\d{8}\/ap-south-1\/ses\/aws4_request/)
  })
})

describe('Route Mobile', () => {
  const url = 'https://p.supabase.co/functions/v1/notify-webhook/ch-001/receipt?t=tok123&sMessageId=rm-1&sStatus=DELIVRD&dtDone=2026-12-24%2010:00:00'
  it('checks the path token in constant time, without the body', async () => {
    expect(await routeMobileAdapter.verify(new Headers(), '', url, 'tok123')).toBe(true)
    expect(await routeMobileAdapter.verify(new Headers(), '', url, 'tok124')).toBe(false)
    expect(await routeMobileAdapter.verify(new Headers(), '', url.replace('t=tok123&', ''), 'tok123')).toBe(false)
  })
  it('maps a DLR and sends Arabic as UCS-2', async () => {
    expect(routeMobileAdapter.mapReceipt('', new Headers(), url)).toEqual([
      { event_id: 'rm-1:DELIVRD', provider_message_id: 'rm-1', status: 'DELIVRD', at: '2026-12-24T10:00:00.000Z' }])
    expect(ucs2Hex('بA')).toBe('06280041')
    const f = vi.fn(async () => new Response('1701|919800000042|rm-9', { status: 200 }))
    const r = await routeMobileAdapter.send(payload({ body: 'مرحبا' }), gw({ endpoint: 'https://api.rmlconnect.net' }), f)
    expect(r).toMatchObject({ ok: true, providerMessageId: 'rm-9' })
    expect(new URLSearchParams(String((f.mock.calls[0] as unknown as [string, RequestInit])[1].body)).get('type')).toBe('2')
    expect(await routeMobileAdapter.send(payload(), gw({ endpoint: 'smpp.routemobile.com' }), f)).toMatchObject({ ok: false, permanent: false })
    const g = vi.fn(async () => new Response('1706', { status: 200 }))
    expect(await routeMobileAdapter.send(payload(), gw({ endpoint: 'https://api.rmlconnect.net' }), g)).toMatchObject({ ok: false, permanent: true })
  })
})

describe('FCM', () => {
  it('has no callback and refuses a key that is not a service account', async () => {
    expect(await fcmAdapter.verify(new Headers(), '', '', 'x')).toBe(false)
    expect(fcmAdapter.mapReceipt('', new Headers(), '')).toEqual([])
    expect(await fcmAdapter.send(payload({ kind: 'push', address: 'fcm:user_abc' }), gw({ secret: 'not json' }))).toMatchObject({ ok: false, permanent: true })
  })
  it('signs a JWT, takes a token and sends to the account topic', async () => {
    const { privateKey } = generateKeyPairSync('rsa', { modulusLength: 2048 })
    const sa = JSON.stringify({ client_email: 'x@p.iam', project_id: 'aventa', private_key: privateKey.export({ format: 'pem', type: 'pkcs8' }) })
    const f = vi.fn(async (u: string) => u.includes('oauth2')
      ? new Response(JSON.stringify({ access_token: 'at' }), { status: 200 })
      : new Response(JSON.stringify({ name: 'projects/aventa/messages/1' }), { status: 200 }))
    const r = await fcmAdapter.send(payload({ kind: 'push', address: 'fcm:user_abc123' }), gw({ secret: sa }), f as unknown as typeof fetch)
    expect(r).toMatchObject({ ok: true, providerMessageId: 'projects/aventa/messages/1' })
    const body = JSON.parse(String((f.mock.calls[1] as unknown as [string, RequestInit])[1].body))
    expect(body.message.topic).toBe('user_abc123')
  })
})
