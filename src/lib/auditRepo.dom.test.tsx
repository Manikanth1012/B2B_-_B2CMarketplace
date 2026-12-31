// Spec 38 part 6: the browser never writes an audit row. It asks log_event,
// which names the actor on the server, and it never sends an actor, a time,
// an id or a hash. Every former direct insert in src/ now goes through it.
import { describe, it, expect, vi, beforeEach } from 'vitest'
import { readFileSync, readdirSync, statSync } from 'node:fs'
import { join } from 'node:path'

const calls: { kind: 'rpc' | 'from'; name: string; args?: unknown }[] = []
let rpcAnswer: { data: unknown; error: unknown } = { data: 'AUD-1', error: null }

/* A stand-in for supabase-js that records what is asked of it. Table writes
   answer ok, so a repo function reaches its audit call. */
function chain(): Record<string, unknown> {
  const c: Record<string, unknown> = {}
  for (const m of ['insert', 'update', 'delete', 'upsert', 'select', 'eq', 'in', 'is', 'order', 'limit']) {
    c[m] = () => c
  }
  c.maybeSingle = async () => ({ data: null, error: null })
  c.single = async () => ({ data: null, error: null })
  c.then = (res: (v: unknown) => unknown) => Promise.resolve({ data: [{ id: 'x' }], error: null }).then(res)
  return c
}
vi.mock('./supabase', () => ({
  supabase: {
    rpc: async (name: string, args: unknown) => { calls.push({ kind: 'rpc', name, args }); return rpcAnswer },
    from: (name: string) => { calls.push({ kind: 'from', name }); return chain() },
  },
}))

import { logEvent, logEventArgs, toChainReport, verifyAuditChain } from './auditRepo'
import { openNextPeriod } from './ledgerRepo'
import { pauseRule } from './rewardsRepo'

beforeEach(() => { calls.length = 0; rpcAnswer = { data: 'AUD-1', error: null } })

describe('logEventArgs', () => {
  it('sends what happened and nothing about who, when or the chain', () => {
    const a = logEventArgs({ category: 'Commercial', action: 'gl.open', target: '2027-01', severity: 'notice', after: 'Opened.' })
    expect(a).toEqual({
      p_category: 'Commercial', p_action: 'gl.open', p_target: '2027-01', p_outcome: 'success',
      p_detail: { severity: 'notice', after: 'Opened.' },
    })
    const all = JSON.stringify(a)
    for (const k of ['actor', 'role', 'when_ts', 'when_date', 'hash', 'prev_hash', 'seq', '"id"', 'user_id']) {
      expect(all, k).not.toContain(k)
    }
  })

  it('carries a customer entry\'s label and detail, and before even when it is empty text', () => {
    expect(logEventArgs({ category: 'Security', action: 'password.changed', label: 'Password changed', detail: 'By the holder' }).p_detail)
      .toEqual({ label: 'Password changed', detail: 'By the holder' })
    expect(logEventArgs({ category: 'Partners', action: 'x', before: '', after: null }).p_detail).toEqual({ before: '' })
    expect(logEventArgs({ category: 'Partners', action: 'x' }).p_target).toBeNull()
  })
})

describe('logEvent', () => {
  it('calls log_event and returns its id', async () => {
    const r = await logEvent({ category: 'Support', action: 'kb.article.created', target: 'Welcome' })
    expect(r).toEqual({ ok: true, id: 'AUD-1' })
    expect(calls).toEqual([{ kind: 'rpc', name: 'log_event', args: expect.objectContaining({ p_action: 'kb.article.created' }) }])
  })

  it('says so in words before the migration, and passes a refusal on', async () => {
    rpcAnswer = { data: null, error: { code: 'PGRST202', message: 'Could not find the function public.log_event' } }
    const before = await logEvent({ category: 'Support', action: 'x' })
    expect(before.ok).toBe(false)
    if (!before.ok) expect(before.reason).toMatch(/20261231200000/)
    rpcAnswer = { data: null, error: { code: '42501', message: 'A customer does not write Orders entries.' } }
    const refused = await logEvent({ category: 'Orders', action: 'x' })
    expect(refused).toEqual({ ok: false, reason: 'A customer does not write Orders entries.' })
  })
})

describe('the call sites go through log_event', () => {
  it('a ledger period opened is logged by the server, never inserted', async () => {
    await openNextPeriod({ after: { id: '2026-12', label: 'December 2026', starts: '2026-12-01', ends: '2026-12-31', status: 'closed' } as never, by: 'Forged Name' })
    expect(calls.some(c => c.kind === 'from' && /_audit_log$/.test(c.name))).toBe(false)
    const rpc = calls.find(c => c.kind === 'rpc')!
    expect(rpc.name).toBe('log_event')
    expect(JSON.stringify(rpc.args)).not.toContain('Forged Name')
    expect(rpc.args).toMatchObject({ p_category: 'Commercial', p_action: 'gl.open', p_target: '2027-01' })
  })

  it('a rewards rule paused is logged by the server, with no actor', async () => {
    await pauseRule({ id: 'R-1', name: 'Double points', status: 'active' } as never, 'Forged Name')
    const rpc = calls.find(c => c.kind === 'rpc')!
    expect(rpc.name).toBe('log_event')
    expect(JSON.stringify(rpc.args)).not.toContain('Forged Name')
    expect(rpc.args).toMatchObject({ p_category: 'Commercial', p_detail: { severity: 'warn' } })
  })

  it('no file in src/ inserts into either audit log any more', () => {
    const root = join(__dirname, '..')
    const hits: string[] = []
    const walk = (d: string) => {
      for (const f of readdirSync(d)) {
        const p = join(d, f)
        if (statSync(p).isDirectory()) { walk(p); continue }
        if (!/\.(ts|tsx)$/.test(f) || /\.test\.tsx?$/.test(f)) continue
        const text = readFileSync(p, 'utf8')
        if (/from\(\s*['"`](operator|consumer)_audit_log['"`]\s*\)\s*\.(insert|upsert|update|delete)\(/.test(text)) hits.push(p)
      }
    }
    walk(root)
    expect(hits).toEqual([])
  })

  it('every former writer goes through logEvent, counted from the source rather than a fixed number', () => {
    const files = ['lib/bannerRepo.ts', 'lib/billTemplateRepo.ts', 'lib/catalogueRepo.ts', 'lib/dunningRepo.ts',
      'lib/kbAdminRepo.ts', 'lib/ledgerRepo.ts', 'lib/onboardingRepo.ts', 'lib/partnerDetailsRepo.ts',
      'lib/partnerRepo.ts', 'lib/refundRepo.ts', 'lib/rewardsRepo.ts', 'components/AccountView.tsx',
      'components/PrivacyCard.tsx']
    for (const f of files) {
      const text = readFileSync(join(__dirname, '..', f), 'utf8')
      expect(text, f).toContain("import { logEvent } from '")
      expect((text.match(/logEvent\(\{/g) ?? []).length, f).toBeGreaterThan(0)
    }
    /* Every logEvent call in src/ is in one of these files: a new audit
       writer joins the list rather than slipping past it. */
    const root = join(__dirname, '..')
    const elsewhere: string[] = []
    const walk = (d: string) => {
      for (const f of readdirSync(d)) {
        const p = join(d, f)
        if (statSync(p).isDirectory()) { walk(p); continue }
        if (!/\.(ts|tsx)$/.test(f) || /\.test\.tsx?$/.test(f)) continue
        const rel = p.slice(root.length + 1).replace(/\\/g, '/')
        if (/logEvent\(\{/.test(readFileSync(p, 'utf8')) && !files.includes(rel)) elsewhere.push(rel)
      }
    }
    walk(root)
    expect(elsewhere).toEqual([])
  })

  it('files a partner status change under Partners, the category that exists', () => {
    const text = readFileSync(join(__dirname, 'partnerRepo.ts'), 'utf8')
    expect(text).not.toMatch(/category: 'Partner',/)
    expect(text).toContain("category: 'Partners', action: 'partner.status.changed'")
  })
})

describe('verifyAuditChain', () => {
  it('reads the server\'s report', async () => {
    rpcAnswer = { data: { table: 'operator_audit_log', intact: true, checked: 4579, since: '2026-12-31T10:00:00Z',
      first_seq: 1, last_seq: 4579, last_at: '2026-12-31T10:00:00Z', broken: null }, error: null }
    const r = await verifyAuditChain('operator_audit_log')
    expect(calls[0]).toEqual({ kind: 'rpc', name: 'verify_audit_chain', args: { p_table: 'operator_audit_log', p_from: null } })
    expect(r).toEqual({ ok: true, report: expect.objectContaining({ intact: true, checked: 4579, firstSeq: 1, lastSeq: 4579, broken: null }) })
  })

  it('degrades before the migration and says why a role is refused', async () => {
    rpcAnswer = { data: null, error: { code: 'PGRST202', message: 'Could not find the function public.verify_audit_chain' } }
    expect(await verifyAuditChain('consumer_audit_log')).toEqual({ ok: false, missing: true, reason: expect.stringMatching(/20261231200000/) })
    rpcAnswer = { data: null, error: { code: '42501', message: 'Your role does not allow this (needs audit at read)' } }
    expect(await verifyAuditChain('consumer_audit_log')).toEqual({ ok: false, missing: false, reason: expect.stringMatching(/Audit at read/) })
  })

  it('maps a broken link', () => {
    const r = toChainReport({ table: 'consumer_audit_log', intact: false, checked: 3, since: null,
      broken: { id: 'AUD-CU-9', seq: 4, when_ts: null, reason: 'Its link does not match the row before it.' } })
    expect(r.broken).toEqual({ id: 'AUD-CU-9', seq: 4, when_ts: null, reason: 'Its link does not match the row before it.' })
    expect(r.intact).toBe(false)
  })
})
