/**
 * Links the app did not write itself (spec 38 part 9, section 10's URL rule).
 *
 * Every dynamic `href` and `window.open` goes through `safeExternalUrl`: a
 * financier's application page, a knowledge-base download, a tax authority's
 * verification page, a signed storage link. It is the browser's half of the
 * database's `is_safe_external_url`, and both are tested against the same
 * case table (`url.test.ts`).
 *
 * A URL is kept only when all of these hold:
 *   - the scheme is https (so never `javascript:`, `data:` or `http:`);
 *   - it carries no user name or password;
 *   - the host is not localhost, `*.localhost`, `*.local` or `*.internal`, and
 *     is not an IP literal in a private, loopback, link-local, CGNAT,
 *     unspecified or multicast range (the WHATWG parser has already turned
 *     `0x7f.1`, `2130706433` and the like into dotted form);
 *   - the host equals an allowed host or is a subdomain of one. An allowed
 *     entry may be `host`, `host:port` or `https://host[:port]`; with no port
 *     the URL must use the default one. An IP literal matches only exactly.
 *
 * `'public'` in place of the list accepts any host that passes the other
 * rules. It is for an author's plain outbound link (a video the marketplace
 * will not frame), never for something the app fetches or frames.
 *
 * Returns the normalised URL, or null. Pure: no React, no Supabase.
 */
export type AllowedHosts = readonly string[] | 'public'

export function safeExternalUrl(url: string | null | undefined, allowedHosts: AllowedHosts): string | null {
  if (typeof url !== 'string') return null
  const raw = url.trim()
  if (!raw) return null
  let u: URL
  try { u = new URL(raw) } catch { return null }
  if (u.protocol !== 'https:') return null
  if (u.username || u.password) return null

  const host = normaliseHost(u.hostname)
  if (!host || blockedHost(host)) return null

  if (allowedHosts !== 'public') {
    const port = u.port // '' when default
    const ip = isIpLiteral(host)
    const ok = allowedHosts.some((entry) => {
      const e = parseEntry(entry)
      if (!e) return false
      if (e.port !== port) return false
      if (host === e.host) return true
      return !ip && !isIpLiteral(e.host) && host.endsWith(`.${e.host}`)
    })
    if (!ok) return null
  }
  return u.href
}

/** The host of a URL the app trusts (its own Supabase project, a provider's
    configured page), for use as an allowed host. Null if it is not https. */
export function hostOf(url: string | null | undefined): string | null {
  if (!url) return null
  try {
    const u = new URL(url)
    if (u.protocol !== 'https:') return null
    return u.port ? `${normaliseHost(u.hostname)}:${u.port}` : normaliseHost(u.hostname)
  } catch { return null }
}

/** A path on this site under `prefix` (e.g. `/specs/`), or null: no scheme,
    no host, no `..`, no backslash. For a link to a file the app publishes. */
export function safeAppPath(path: string | null | undefined, prefix: string): string | null {
  if (typeof path !== 'string' || !path.startsWith(prefix)) return null
  if (path.startsWith('//') || path.includes('\\') || path.split(/[/?#]/).includes('..')) return null
  /* Encoded dot segments, slashes and backslashes, which the URL parser decodes (M1). */
  if (/%2e|%5c|%2f/i.test(path)) return null
  return path
}

/**
 * A link into the app's own Supabase storage, or null (spec 38 part 9, I1).
 *
 * Exactly the origin of `base` (VITE_SUPABASE_URL), whatever its scheme, so
 * an http base works too: the run-app proxy (`http://127.0.0.1:4180/sb`) and a
 * local `supabase start` (`http://127.0.0.1:54321`). The path must be under
 * `<base path>/storage/v1/`, and the link must carry no credentials. Anything
 * else is refused.
 */
export function storageUrlFor(url: string | null | undefined, base: string | null | undefined): string | null {
  if (typeof url !== 'string' || !url.trim() || !base) return null
  let u: URL
  let b: URL
  try { u = new URL(url.trim()); b = new URL(base) } catch { return null }
  if (b.protocol !== 'https:' && b.protocol !== 'http:') return null
  if (u.username || u.password || u.origin !== b.origin) return null
  const prefix = `${b.pathname.replace(/\/+$/, '')}/storage/v1/`
  if (!u.pathname.startsWith(prefix)) return null
  if (u.pathname.split('/').includes('..') || /%2e|%5c/i.test(u.pathname)) return null
  return u.href
}

/** A link into this build's own Supabase storage, or null. */
export const safeStorageUrl = (url: string | null | undefined): string | null =>
  storageUrlFor(url, import.meta.env.VITE_SUPABASE_URL as string | undefined)

function normaliseHost(h: string): string {
  let host = h.toLowerCase()
  while (host.endsWith('.')) host = host.slice(0, -1)
  return host
}

function parseEntry(entry: string): { host: string; port: string } | null {
  if (typeof entry !== 'string' || !entry.trim()) return null
  const withScheme = /^[a-z][a-z0-9+.-]*:\/\//i.test(entry.trim()) ? entry.trim() : `https://${entry.trim()}`
  try {
    const u = new URL(withScheme)
    if (u.protocol !== 'https:') return null
    const host = normaliseHost(u.hostname)
    return host ? { host, port: u.port } : null
  } catch { return null }
}

function isIpLiteral(host: string): boolean {
  return host.startsWith('[') || /^\d{1,3}(\.\d{1,3}){3}$/.test(host)
}

function blockedHost(host: string): boolean {
  if (host === 'localhost' || host.endsWith('.localhost')) return true
  if (host.endsWith('.local') || host.endsWith('.internal')) return true
  if (/^\d{1,3}(\.\d{1,3}){3}$/.test(host)) return blockedIpv4(host.split('.').map(Number))
  if (host.startsWith('[')) return blockedIpv6(host.slice(1, -1))
  return false
}

function blockedIpv4([a, b]: number[]): boolean {
  return a === 0 // "this network"
    || a === 10
    || a === 127
    || (a === 100 && b >= 64 && b <= 127) // CGNAT
    || (a === 169 && b === 254) // link-local
    || (a === 172 && b >= 16 && b <= 31)
    || (a === 192 && b === 168)
    || a >= 224 // multicast and reserved
}

function blockedIpv6(h: string): boolean {
  const s = h.toLowerCase()
  if (s === '::' || s === '::1') return true
  // IPv4-mapped, which the parser writes as hex: ::ffff:7f00:1
  const mapped = /^::ffff:([0-9a-f]{1,4}):([0-9a-f]{1,4})$/.exec(s)
  if (mapped) {
    const hi = parseInt(mapped[1], 16)
    const lo = parseInt(mapped[2], 16)
    return blockedIpv4([hi >> 8, hi & 255, lo >> 8, lo & 255])
  }
  /* IPv4-compatible (::/96, e.g. ::7f00:1), NAT64 (64:ff9b::/96 and the
     local-use 64:ff9b:1::/48) and the discard prefix (100::/64) all reach an
     IPv4 address or nothing (spec 38 part 8, the same ranges the database
     refuses). */
  if (s.startsWith('::') || s.startsWith('64:ff9b:') || s.startsWith('100::')) return true
  const [h0, h1] = s.split(':')
  const first = parseInt(h0 || '0', 16)
  const second = parseInt(h1 || '0', 16)
  /* 6to4 (2002::/16), Teredo (2001::/32), documentation (2001:db8::/32) and
     the old site-local fec0::/10: the database refuses the same (review M6). */
  if (first === 0x2002 || (first === 0x2001 && (second === 0 || second === 0x0db8))) return true
  if ((first & 0xffc0) === 0xfec0) return true
  return (first & 0xfe00) === 0xfc00 // fc00::/7 unique local
    || (first & 0xffc0) === 0xfe80 // fe80::/10 link-local
    || (first & 0xff00) === 0xff00 // multicast
}
