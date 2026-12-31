import { describe, it, expect } from 'vitest'
import { safeExternalUrl, hostOf, safeAppPath, storageUrlFor } from './url'
import { financierHosts, financierLink } from './financing'
import urlCases from './urlCases.json'

/* The case table for section 10's URL rule (spec 38 part 9), shared with the
   Edge Functions' copy and with the database's `is_safe_external_url` (part 8:
   the 20261231300000 self-check runs the same rows, and
   linksAndPersonalData.migration.test.ts keeps it in step with this file). */
const ALLOWED: string[] = urlCases.allowed
const CASES = urlCases.cases as Array<[string, string | null, boolean]>

describe('safeExternalUrl', () => {
  it.each(CASES)('%s', (_why, url, kept) => {
    const out = safeExternalUrl(url, ALLOWED)
    if (kept) expect(out).not.toBeNull()
    else expect(out).toBeNull()
  })

  it('returns the normalised URL', () => {
    expect(safeExternalUrl(' https://WWW.finance.example/a b ', ALLOWED)).toBe('https://www.finance.example/a%20b')
  })

  it('allows nothing with an empty list', () => {
    expect(safeExternalUrl('https://finance.example/', [])).toBeNull()
  })

  it('in public mode keeps any public https host and still refuses the rest', () => {
    expect(safeExternalUrl('https://anything.test/x', 'public')).not.toBeNull()
    expect(safeExternalUrl('https://8.8.8.8/', 'public')).not.toBeNull()
    expect(safeExternalUrl('https://169.254.169.254/', 'public')).toBeNull()
    expect(safeExternalUrl('javascript:alert(1)', 'public')).toBeNull()
    expect(safeExternalUrl('https://localhost/', 'public')).toBeNull()
  })

  it('in public mode refuses IPv4-compatible and NAT64 forms of a private address (part 8)', () => {
    expect(safeExternalUrl('https://[::127.0.0.1]/', 'public')).toBeNull()
    expect(safeExternalUrl('https://[::a9fe:a9fe]/', 'public')).toBeNull()
    expect(safeExternalUrl('https://[64:ff9b::a9fe:a9fe]/', 'public')).toBeNull()
    expect(safeExternalUrl('https://[100::1]/', 'public')).toBeNull()
    expect(safeExternalUrl('https://[2002:7f00:1::1]/', 'public')).toBeNull()
    expect(safeExternalUrl('https://[2001:0:4136:e378::1]/', 'public')).toBeNull()
    expect(safeExternalUrl('https://[fec0::1]/', 'public')).toBeNull()
    expect(safeExternalUrl('https://[64:ff9b:1::a9fe:a9fe]/', 'public')).toBeNull()
    expect(safeExternalUrl('https://[2001:4860:4860::8888]/', 'public')).not.toBeNull()
  })

  it('matches an IP literal entry only exactly', () => {
    expect(safeExternalUrl('https://8.8.8.8/', ['8.8.8.8'])).not.toBeNull()
    expect(safeExternalUrl('https://8.8.8.8/', ['8.8'])).toBeNull()
  })
})

describe('hostOf', () => {
  it('gives the host of an https URL, with a port when it has one', () => {
    expect(hostOf('https://Abc.supabase.co/rest')).toBe('abc.supabase.co')
    expect(hostOf('https://x.test:8443/')).toBe('x.test:8443')
  })
  it('gives nothing for http, nonsense or nothing', () => {
    expect(hostOf('http://x.test/')).toBeNull()
    expect(hostOf('nonsense')).toBeNull()
    expect(hostOf(null)).toBeNull()
  })
})

describe("a financier's links", () => {
  it('are allowed on the hosts of its configured pages, without www', () => {
    expect(financierHosts({ manage_url: 'https://www.lender.example/plans', complaints_url: 'https://help.lender.example/c' }))
      .toEqual(['lender.example', 'help.lender.example'])
    expect(financierLink('https://apply.lender.example/x', { complaints_url: 'https://www.lender.example/c' })).not.toBeNull()
  })
  it('prefer the allowed_hosts column when it is there', () => {
    expect(financierHosts({ allowed_hosts: ['api.fin.test'], manage_url: 'https://other.test/' })).toEqual(['api.fin.test'])
  })
  it('are refused with no provider or no configured page', () => {
    expect(financierLink('https://apply.lender.example/x', null)).toBeNull()
    expect(financierLink('https://apply.lender.example/x', { manage_url: null, complaints_url: null })).toBeNull()
  })
})

describe('safeAppPath', () => {
  it.each([
    ['/specs/tmf620.yaml', true],
    ['/specs/../.env', false],
    ['//evil.test/specs/x', false],
    ['https://evil.test/specs/x', false],
    ['/other/x', false],
    ['/specs\\..\\x', false],
    ['/specs/%2e%2e/x', false],
    ['/specs/%2E%2E/x', false],
    ['/specs/a%5cb', false],
  ])('%s', (p, kept) => { expect(safeAppPath(p, '/specs/') !== null).toBe(kept) })
})

/* The Edge Functions' copy is the same rule: the same table (spec 38 part 9). */
describe('the Edge Functions copy of safeExternalUrl', () => {
  it.each(CASES)('%s', async (_why, url, kept) => {
    const edge = await import('../../supabase/functions/_shared/url')
    expect(edge.safeExternalUrl(url, ALLOWED) !== null).toBe(kept)
    expect(edge.safeExternalUrl(url, ALLOWED)).toBe(safeExternalUrl(url, ALLOWED))
  })
})

/* I1: the project's own storage, on its exact origin, http included. */
describe('storageUrlFor', () => {
  it.each([
    ['https://abc.supabase.co/storage/v1/object/sign/evidence/a.pdf?token=t', 'https://abc.supabase.co', true],
    ['http://127.0.0.1:54321/storage/v1/object/public/kb-assets/m.pdf', 'http://127.0.0.1:54321', true],
    ['http://127.0.0.1:4180/sb/storage/v1/object/sign/x?token=t', 'http://127.0.0.1:4180/sb', true],
    ['http://127.0.0.1:4180/storage/v1/object/sign/x', 'http://127.0.0.1:4180/sb', false],
    ['https://abc.supabase.co/rest/v1/orders', 'https://abc.supabase.co', false],
    ['http://abc.supabase.co/storage/v1/object/x', 'https://abc.supabase.co', false],
    ['https://evil.test/storage/v1/object/x', 'https://abc.supabase.co', false],
    ['https://u:p@abc.supabase.co/storage/v1/object/x', 'https://abc.supabase.co', false],
    ['https://abc.supabase.co/storage/v1/%2e%2e/rest/v1/x', 'https://abc.supabase.co', false],
    ['javascript:alert(1)', 'https://abc.supabase.co', false],
    ['https://abc.supabase.co/storage/v1/object/x', undefined, false],
  ])('%s on %s', (url, base, kept) => {
    expect(storageUrlFor(url, base) !== null).toBe(kept)
  })
})
