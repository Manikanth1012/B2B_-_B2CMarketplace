// The client's rank helper mirrors has_capability (20261229100000), and each
// screen's need is a capability the write map uses (spec 38 part 5).
import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'
import { rankOf, meets, can, needLine, SCREEN_NEEDS } from './capability'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const read = (name: string) => readFileSync(new URL(name, dir), 'utf8').replace(/\r\n/g, '\n').toLowerCase()

describe('capability ranks', () => {
  it('are the ranks has_capability uses: none < read < scoped < full', () => {
    const sql = read('20261229100000_signed_out_runs_nothing_it_should_not.sql')
    const fn = sql.slice(sql.indexOf('create or replace function public.has_capability('), sql.indexOf('comment on function public.has_capability'))
    expect(fn).toContain("when 'full' then 3 when 'scoped' then 2 when 'read' then 1 else 0 end")
    expect(fn).toContain("when 'full' then 3 when 'scoped' then 2 when 'read' then 1 when 'none' then 0 end")
    expect([rankOf('none'), rankOf('read'), rankOf('scoped'), rankOf('full')]).toEqual([0, 1, 2, 3])
    expect(rankOf('admin')).toBeNull()
    expect(rankOf(undefined)).toBeNull()
  })

  it('meet the level asked for or above, as the server does', () => {
    expect(meets('full', 'full')).toBe(true)
    expect(meets('full', 'read')).toBe(true)
    expect(meets('scoped', 'full')).toBe(false)
    expect(meets('scoped', 'scoped')).toBe(true)
    expect(meets('read', 'scoped')).toBe(false)
    expect(meets('read', 'read')).toBe(true)
    /* An absent or unknown held level is none; none is always met. */
    expect(meets(undefined, 'read')).toBe(false)
    expect(meets('readonly', 'read')).toBe(false)
    expect(meets(undefined, 'none')).toBe(true)
    /* An unknown level asked for is never met; a missing one means full. */
    expect(meets('full', 'admin')).toBe(false)
    expect(meets('scoped', undefined)).toBe(false)
    expect(meets('full', undefined)).toBe(true)
  })

  it('a role meets nothing it does not hold, and nobody without a role meets anything', () => {
    const analyst = { audit: 'read', reports: 'read', dashboard: 'read' }
    expect(can(analyst, 'settlement')).toBe(false)
    expect(can(analyst, 'audit', 'read')).toBe(true)
    expect(can(analyst, 'audit')).toBe(false)
    expect(can({ settlement: 'full' }, 'settlement')).toBe(true)
    expect(can(null, 'settlement', 'none')).toBe(false)
  })
})

describe('what each screen needs', () => {
  it('names capabilities the write map uses, at full', () => {
    const mig = read('20261231400000_operator_roles_bind_on_the_server.sql')
    const used = new Set([...mig.matchAll(/^\s*\('[a-z0-9_]+', '([a-z_]+)', 'full', false,/gm)].map(m => m[1]))
    expect(used.size).toBeGreaterThan(15)
    for (const [view, need] of Object.entries(SCREEN_NEEDS)) {
      expect(used.has(need!.capability), `${view}: ${need!.capability}`).toBe(true)
      expect(need!.level).toBe('full')
    }
    expect(SCREEN_NEEDS['op-settlement']?.capability).toBe('settlement')
    expect(SCREEN_NEEDS['op-financing']?.capability).toBe('integrations')
    expect(SCREEN_NEEDS['op-dashboard']).toBeUndefined()
  })

  it('says what is needed in words', () => {
    expect(needLine({ capability: 'settlement', level: 'full', label: 'Settlement' })).toBe('Changes here need Settlement in full.')
    expect(needLine({ capability: 'onboarding', level: 'scoped', label: 'Onboarding' })).toBe('Changes here need Onboarding at scoped.')
  })
})
