/* The Risk book reads spec 22's rule columns and signal catalogue when
   20261205100000 is applied, and the columns that were there before it when it
   is not, so the Rules tab keeps working without Add or Retire. */
import { beforeEach, describe, expect, it, vi } from 'vitest'

type Result = { data: unknown; error: { code: string; message: string } | null }
const db = vi.hoisted(() => ({
  applied: true,
  reads: [] as { table: string; cols: string }[],
  rpc: vi.fn(),
}))

const missingColumn = (c: string): Result => ({ data: null, error: { code: '42703', message: `column risk_rules.${c} does not exist` } })

function respond(table: string, cols: string): Result {
  if (table === 'risk_rules') {
    if (cols.includes('kind') && !db.applied) return missingColumn('kind')
    const base = { id: 'o-guest', applies: 'order', label: 'Guest checkout', points: 15, enabled: true, threshold: null, unit: null, sort_order: 8 }
    return {
      data: db.applied
        ? [
          { ...base, kind: 'built_in', signal: null, comparator: null, value: null, per_each: false, retired_at: null, retired_by: null },
          {
            ...base, id: 'o-c-big', label: 'Big', kind: 'custom', signal: 'order_total_usd', comparator: '>=', value: 500,
            per_each: false, retired_at: null, retired_by: null,
          },
          {
            ...base, id: 'o-c-methods', label: 'Methods', kind: 'custom', signal: 'payment_method', comparator: 'in',
            value: ['card', 'emi'], per_each: false, retired_at: '2026-12-05T10:00:00Z', retired_by: 'Anika',
          },
        ]
        : [base],
      error: null,
    }
  }
  if (table === 'risk_signals') {
    if (!db.applied) return { data: null, error: { code: 'PGRST205', message: "Could not find the table 'public.risk_signals' in the schema cache" } }
    return { data: [{ id: 'order_total_usd', applies: 'order', type: 'number', counts: false, label: 'the order total in USD', meaning: 'm', hint: null, sort_order: 1 }], error: null }
  }
  if (table === 'risk_rule_changes') {
    if (cols.includes('note') && !db.applied) return missingColumn('note')
    return { data: [{ id: 1, rule_id: 'o-guest', field: 'retired', was: 'false', now: 'true', by_name: 'Anika', at: '2026-12-05T10:00:00Z', note: db.applied ? 'Noisy' : undefined }], error: null }
  }
  return { data: [], error: null }
}

vi.mock('./supabase', () => {
  const chain = (result: Result) => {
    const c: Record<string, unknown> = {}
    for (const m of ['order', 'or', 'eq', 'in', 'gte', 'limit']) c[m] = () => c
    c.then = (ok: (r: Result) => unknown, bad: (e: unknown) => unknown) => Promise.resolve(result).then(ok, bad)
    return c
  }
  return {
    supabase: {
      from: (table: string) => ({
        select: (cols: string) => { db.reads.push({ table, cols }); return chain(respond(table, cols)) },
      }),
      rpc: (name: string, args: unknown) => db.rpc(name, args),
    },
  }
})

import { loadRiskBook, restoreRiskRule, retireRiskRule, saveRiskRule } from './riskRepo'

beforeEach(() => { db.reads = []; db.rpc.mockReset() })

describe('the Risk book and spec 22', () => {
  it('reads the rule kinds, signals and notes once 20261205100000 is applied', async () => {
    db.applied = true
    const r = await loadRiskBook(new Date('2026-12-05T12:00:00Z'))
    expect(r.ok).toBe(true)
    if (!r.ok) return
    expect(r.value.editor).toBe(true)
    expect(r.value.signals?.map(s => s.id)).toEqual(['order_total_usd'])
    const [guest, big, methods] = r.value.rules
    expect(guest.kind).toBe('built_in')
    expect([big.kind, big.signal, big.comparator, big.value]).toEqual(['custom', 'order_total_usd', '>=', 500])
    expect([methods.value, methods.retired_at, methods.retired_by]).toEqual([['card', 'emi'], '2026-12-05T10:00:00Z', 'Anika'])
    expect(r.value.changes[0].note).toBe('Noisy')
  })

  it('before it, reads the old columns and offers no editor, and the rest of the screen still loads', async () => {
    db.applied = false
    const r = await loadRiskBook(new Date('2026-12-05T12:00:00Z'))
    expect(r.ok).toBe(true)
    if (!r.ok) return
    expect(r.value.editor).toBe(false)
    expect(r.value.signals).toEqual([])
    expect(r.value.rules).toHaveLength(1)
    expect(r.value.rules[0].kind).toBeUndefined()
    expect(r.value.changes[0].note).toBeNull()
    expect(db.reads.filter(x => x.table === 'risk_rules').map(x => x.cols.includes('kind'))).toEqual([true, false])
  })

  it('saves, retires and restores through the three functions', async () => {
    db.rpc.mockResolvedValue({ data: { id: 'o-c-big', created: true }, error: null })
    const draft = {
      applies: 'order' as const, label: 'Big', signal: 'order_total_usd', comparator: '>=' as const, value: 500,
      points: 20, per_each: false, threshold: null, enabled: true,
    }
    expect(await saveRiskRule(draft)).toEqual({ ok: true, value: { id: 'o-c-big', created: true } })
    expect(db.rpc).toHaveBeenCalledWith('save_risk_rule', { p: draft })
    await retireRiskRule('o-c-big', null)
    expect(db.rpc).toHaveBeenCalledWith('retire_risk_rule', { p_id: 'o-c-big', p_note: null })
    await restoreRiskRule('o-c-big')
    expect(db.rpc).toHaveBeenCalledWith('restore_risk_rule', { p_id: 'o-c-big' })
  })

  it('says a refusal in the database\'s words, and a missing function as missing', async () => {
    db.rpc.mockResolvedValue({ data: null, error: { code: '42501', message: 'Only the marketplace retires risk rules.' } })
    expect(await retireRiskRule('o-guest', null)).toEqual({ ok: false, missing: false, error: 'Only the marketplace retires risk rules.' })
    db.rpc.mockResolvedValue({ data: null, error: { code: 'PGRST202', message: 'Could not find the function public.restore_risk_rule' } })
    const r = await restoreRiskRule('o-guest')
    expect(r.ok === false && r.missing).toBe(true)
  })
})
