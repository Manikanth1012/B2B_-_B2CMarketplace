/* Attribution (spec 35), as order_reseller_for decides it, and the referral
   code the storefront keeps until the visitor signs in. */

export interface Assignment { reseller: string; startsOn: string; endsOn: string; ended: boolean; resellerActive: boolean }
export interface Referral { reseller: string; firstSeen: string; expires: string; state: 'open' | 'converted' | 'expired' | 'conflict' | 'ignored'; resellerActive: boolean }
export interface Attribution { reseller: string; basis: 'assigned' | 'link' }

/** An active assignment to an active reseller; else the first open referral not expired; else direct (null). */
export function attributionFor(on: string, assignments: Assignment[], referrals: Referral[]): Attribution | null {
  const a = assignments
    .filter(x => !x.ended && x.resellerActive && x.startsOn <= on && on <= x.endsOn)
    .sort((x, y) => x.startsOn.localeCompare(y.startsOn))[0]
  if (a) return { reseller: a.reseller, basis: 'assigned' }
  const r = referrals
    .filter(x => x.state === 'open' && x.resellerActive && x.firstSeen.slice(0, 10) <= on && on < x.expires.slice(0, 10))
    .sort((x, y) => x.firstSeen.localeCompare(y.firstSeen))[0]
  return r ? { reseller: r.reseller, basis: 'link' } : null
}

const addDays = (iso: string, n: number) => {
  const d = new Date(`${iso.slice(0, 10)}T00:00:00Z`)
  d.setUTCDate(d.getUTCDate() + n)
  return d.toISOString().slice(0, 10)
}
const addMonths = (iso: string, n: number) => {
  const y = +iso.slice(0, 4); const m = +iso.slice(5, 7) - 1 + n; const dd = +iso.slice(8, 10)
  const last = new Date(Date.UTC(y, m + 1, 0)).getUTCDate()
  return new Date(Date.UTC(y, m, Math.min(dd, last))).toISOString().slice(0, 10)
}

/** A referral lasts 30 days from first sight. */
export const referralExpires = (firstSeen: string) => addDays(firstSeen, 30)
/** Every attributed order moves an assignment to its date plus 12 months. */
export const assignmentEnds = (orderOn: string) => addMonths(orderOn, 12)

/* ------------------------------------------------ the shopper's label -- */

/* md5, for the per-reseller shopper code the database makes with md5(): a
   compact, standard implementation over UTF-8. */
function md5(input: string): string {
  const bytes = Array.from(new TextEncoder().encode(input))
  const len = bytes.length * 8
  bytes.push(0x80)
  while (bytes.length % 64 !== 56) bytes.push(0)
  for (let i = 0; i < 8; i++) bytes.push(i < 4 ? (len >>> (8 * i)) & 0xff : 0)
  const K = Array.from({ length: 64 }, (_, i) => Math.floor(Math.abs(Math.sin(i + 1)) * 2 ** 32) >>> 0)
  const S = [7, 12, 17, 22, 5, 9, 14, 20, 4, 11, 16, 23, 6, 10, 15, 21]
  let a0 = 0x67452301, b0 = 0xefcdab89, c0 = 0x98badcfe, d0 = 0x10325476
  for (let off = 0; off < bytes.length; off += 64) {
    const M = Array.from({ length: 16 }, (_, i) =>
      bytes[off + i * 4] | (bytes[off + i * 4 + 1] << 8) | (bytes[off + i * 4 + 2] << 16) | (bytes[off + i * 4 + 3] << 24))
    let A = a0, B = b0, C = c0, D = d0
    for (let i = 0; i < 64; i++) {
      let F: number, g: number
      if (i < 16) { F = (B & C) | (~B & D); g = i }
      else if (i < 32) { F = (D & B) | (~D & C); g = (5 * i + 1) % 16 }
      else if (i < 48) { F = B ^ C ^ D; g = (3 * i + 5) % 16 }
      else { F = C ^ (B | ~D); g = (7 * i) % 16 }
      const tmp = D
      D = C
      C = B
      const sum = (A + F + K[i] + M[g]) >>> 0
      const s = S[(i >> 4) * 4 + (i % 4)]
      B = (B + ((sum << s) | (sum >>> (32 - s)))) >>> 0
      A = tmp
    }
    a0 = (a0 + A) >>> 0; b0 = (b0 + B) >>> 0; c0 = (c0 + C) >>> 0; d0 = (d0 + D) >>> 0
  }
  return [a0, b0, c0, d0].map(w => [0, 8, 16, 24].map(s => ((w >>> s) & 0xff).toString(16).padStart(2, '0')).join('')).join('')
}

export { md5 as md5ForTest }

/** How a reseller sees a shopper: "Shopper" and a code per reseller, never an id, a name or an email. */
export function shopperLabel(reseller: string, userId: string): string {
  return `Shopper ${md5(`${userId}:${reseller}`).slice(0, 6).toUpperCase()}`
}

/* ---------------------------------------------- the code in the browser -- */

const KEY = 'aventa.ref'
const CODE = /^[A-Z0-9-]{4,20}$/

/** Keeps `?ref=CODE` until sign-in. Storage may be blocked: then only the referral is lost. */
export function keepReferral(search: string): string | null {
  let code: string | null = null
  try {
    code = new URLSearchParams(search).get('ref')
  } catch {
    return null
  }
  code = (code ?? '').trim().toUpperCase()
  if (!CODE.test(code)) return null
  try { window.localStorage.setItem(KEY, code) } catch { /* blocked storage loses the referral only */ }
  return code
}

/** The kept code, removed as it is read. */
export function takeReferral(): string | null {
  try {
    const v = window.localStorage.getItem(KEY)
    window.localStorage.removeItem(KEY)
    return v && CODE.test(v) ? v : null
  } catch {
    return null
  }
}
