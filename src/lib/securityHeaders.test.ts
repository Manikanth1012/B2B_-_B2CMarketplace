// Spec 38 part 9, C1: the deployed headers carry the real Supabase origin and
// no placeholder.
import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'
import { cspFor, netlifyHeaders, otherHeaders, supabaseSources, VERCEL_SUPABASE, hsts } from './securityHeaders'

describe('dist/_headers', () => {
  const h = netlifyHeaders({ supabaseUrl: 'https://abcd1234.supabase.co' })
  it('allows the project for REST, storage images and realtime', () => {
    expect(h).toContain("connect-src 'self' https://abcd1234.supabase.co wss://abcd1234.supabase.co")
    expect(h).toContain("img-src 'self' data: https://abcd1234.supabase.co")
    expect(h).toContain('frame-src https://www.youtube.com https://player.vimeo.com')
    expect(h).toContain("frame-ancestors 'none'")
  })
  it('has no placeholder, whatever it is given', () => {
    for (const x of [h, netlifyHeaders({}), netlifyHeaders({ supabaseUrl: 'nonsense', reportUrl: 'https://<r>/x' })]) {
      expect(x.split('\n').filter(l => !l.startsWith('#')).join('\n')).not.toContain('<')
    }
  })
  it('reports only to an https endpoint it is given', () => {
    expect(netlifyHeaders({ supabaseUrl: 'https://a.supabase.co', reportUrl: 'https://r.example/csp' }))
      .toMatch(/Reporting-Endpoints: csp="https:\/\/r\.example\/csp"[\s\S]*/)
    expect(netlifyHeaders({ supabaseUrl: 'https://a.supabase.co' })).not.toContain('report-to')
  })
  it('uses ws for a local http stack and leaves preload off unless asked', () => {
    expect(supabaseSources('http://127.0.0.1:54321')).toEqual({ http: 'http://127.0.0.1:54321', ws: 'ws://127.0.0.1:54321' })
    expect(hsts(false)).toBe('max-age=63072000; includeSubDomains')
    expect(hsts(true)).toContain('preload')
  })
})

describe('vercel.json', () => {
  const v = readFileSync(new URL('../../vercel.json', import.meta.url), 'utf8')
  const headers = JSON.parse(v).headers[0].headers as Array<{ key: string; value: string }>
  it('has no placeholder', () => { expect(v).not.toContain('<') })
  it('reports the same CSP for any Supabase project, and enforces the other headers', () => {
    expect(headers[0]).toEqual({ key: 'Content-Security-Policy-Report-Only', value: cspFor(VERCEL_SUPABASE) })
    expect(headers.slice(1).map(h => [h.key, h.value])).toEqual(otherHeaders())
  })
})
