/* Signing helpers shared by the notification Edge Functions (spec 37).
 *
 * Web Crypto only (crypto.subtle, TextEncoder, atob/btoa), which Deno and
 * Node 20+ both have, so Vitest tests these directly. The financing adapter
 * keeps its own copies (pointing it here is a follow-up).
 */

export type HmacHash = 'SHA-1' | 'SHA-256' | 'SHA-512'

const enc = new TextEncoder()

export function toHex(buf: ArrayBuffer | Uint8Array): string {
  const b = buf instanceof Uint8Array ? buf : new Uint8Array(buf)
  return [...b].map(x => x.toString(16).padStart(2, '0')).join('')
}

export function toBase64(buf: ArrayBuffer | Uint8Array): string {
  const b = buf instanceof Uint8Array ? buf : new Uint8Array(buf)
  let s = ''
  for (let i = 0; i < b.length; i++) s += String.fromCharCode(b[i])
  return btoa(s)
}

export function fromBase64(s: string): Uint8Array {
  const bin = atob(s.replace(/\s+/g, ''))
  const out = new Uint8Array(bin.length)
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i)
  return out
}

export function base64Url(buf: ArrayBuffer | Uint8Array | string): string {
  const b = typeof buf === 'string' ? enc.encode(buf) : buf
  return toBase64(b).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')
}

/** HMAC of a message with a text key (or raw key bytes). */
export async function hmac(hash: HmacHash, key: string | Uint8Array, message: string | Uint8Array): Promise<Uint8Array> {
  const k = await crypto.subtle.importKey('raw', (typeof key === 'string' ? enc.encode(key) : key) as BufferSource,
    { name: 'HMAC', hash }, false, ['sign'])
  return new Uint8Array(await crypto.subtle.sign('HMAC', k, (typeof message === 'string' ? enc.encode(message) : message) as BufferSource))
}

export async function sha256(message: string | Uint8Array): Promise<Uint8Array> {
  return new Uint8Array(await crypto.subtle.digest('SHA-256', (typeof message === 'string' ? enc.encode(message) : message) as BufferSource))
}

export async function sha256Hex(message: string | Uint8Array): Promise<string> {
  return toHex(await sha256(message))
}

/** Constant-time comparison: the time taken does not depend on where the strings differ. */
export function safeEqual(a: string, b: string): boolean {
  const x = enc.encode(a)
  const y = enc.encode(b)
  let d = x.length ^ y.length
  const n = Math.max(x.length, y.length)
  for (let i = 0; i < n; i++) d |= (x[i] ?? 0) ^ (y[i] ?? 0)
  return d === 0
}

/** "Bearer abc" or "abc", never logged. */
export function bearer(header: string | null): string {
  return (header ?? '').replace(/^Bearer\s+/i, '').trim()
}

/** For logs: the last two characters of a number or the domain of an email, never the whole. */
export function redactAddress(address: string | null | undefined): string {
  if (!address) return '(none)'
  const at = address.indexOf('@')
  if (at > 0) return `•••@${address.slice(at + 1)}`
  const digits = address.replace(/\D/g, '')
  return `•••• ••${digits.slice(-2)}`
}
