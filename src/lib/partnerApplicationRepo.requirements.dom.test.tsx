import { beforeEach, describe, expect, it, vi } from 'vitest'

/* How the form and the desk read an application's documents (spec 21) when
   something goes wrong: only a missing migration falls back quietly. */
type Res = { data: unknown; error: unknown }
const db = vi.hoisted(() => {
  const tables: Record<string, Res> = {}
  const rpcs: Record<string, Res> = {}
  const rpcArgs: Record<string, unknown> = {}
  function builder(table: string) {
    const b: Record<string, unknown> = {}
    for (const op of ['select', 'eq', 'in', 'order']) b[op] = () => b
    b.then = (ok: (v: unknown) => unknown, bad?: (e: unknown) => unknown) =>
      Promise.resolve(tables[table] ?? { data: [], error: null }).then(ok, bad)
    return b
  }
  return {
    tables, rpcs, rpcArgs, from: vi.fn((t: string) => builder(t)),
    rpc: vi.fn((name: string, args: unknown) => { rpcArgs[name] = args; return Promise.resolve(rpcs[name] ?? { data: null, error: null }) }),
  }
})
vi.mock('./supabase', () => ({ supabase: { from: db.from, rpc: db.rpc } }))

import { loadApplicationDocumentKinds, loadDeskDocumentKinds } from './partnerApplicationRepo'

const MISSING = { code: '42703', message: 'column applications.requirement_version_id does not exist' }

beforeEach(() => {
  for (const o of [db.tables, db.rpcs, db.rpcArgs]) for (const k of Object.keys(o)) delete (o as Record<string, unknown>)[k]
})

describe('the desk', () => {
  it('falls back to one list per kind only when the migration is missing', async () => {
    db.tables.applications = { data: null, error: MISSING }
    expect(await loadDeskDocumentKinds()).toEqual({ ok: true, value: null })
  })

  it('says so when anything else fails', async () => {
    db.tables.applications = { data: null, error: { code: '57014', message: 'canceling statement due to statement timeout' } }
    const r = await loadDeskDocumentKinds()
    expect(r.ok).toBe(false)
    expect(!r.ok && r.error).toMatch(/statement timeout/)
  })

  it('reads each application against its stamped version, and an unstamped one against version 1', async () => {
    db.tables.applications = { data: [
      { id: 'APP-1', kind_of: 'seller', requirement_version_id: 'v2' },
      { id: 'APP-2', kind_of: 'seller', requirement_version_id: null },
    ], error: null }
    db.rpcs.legacy_requirement_version = { data: 'v1', error: null }
    db.tables.onboarding_requirement_documents = { data: [
      { version_id: 'v1', key: 'doc-a', label: 'A', required: true, sort_order: 1, step: { key: 'kyc', name: 'KYC', sort_order: 2 } },
      { version_id: 'v2', key: 'doc-a', label: 'A', required: true, sort_order: 1, step: { key: 'kyc', name: 'KYC', sort_order: 2 } },
      { version_id: 'v2', key: 'doc-b', label: 'B', required: true, sort_order: 2, step: { key: 'kyc', name: 'KYC', sort_order: 2 } },
    ], error: null }
    const r = await loadDeskDocumentKinds()
    expect(r.ok && r.value?.['APP-1'].map(k => k.id)).toEqual(['doc-a', 'doc-b'])
    expect(r.ok && r.value?.['APP-2'].map(k => k.id)).toEqual(['doc-a'])
    expect(r.ok && r.value?.['APP-1'][0].gate_name).toBe('KYC')
  })
})

describe('the form', () => {
  const creds = { reference: 'APP-2026-0007', code: 'abcd-efgh-jkmn' }

  it('on a refusal that is not a missing migration, says so and reads the application’s own market, not Default', async () => {
    db.rpcs.application_requirement_documents = { data: null, error: { code: 'P0001', message: 'No open application matches that reference and access code.' } }
    db.rpcs.resolve_requirement_version = { data: 'v-in', error: null }
    db.tables.onboarding_requirement_documents = { data: [
      { version_id: 'v-in', key: 'doc-pan', label: 'PAN', required: true, sort_order: 1, step: { key: 'kyc', name: 'KYC', sort_order: 1 } },
    ], error: null }
    const r = await loadApplicationDocumentKinds('seller', creds, 'IN')
    expect(db.rpcArgs.resolve_requirement_version).toEqual({ p_audience: 'seller', p_market: 'IN' })
    expect(r.kinds.map(k => k.id)).toEqual(['doc-pan'])
    expect(r.problem).toMatch(/No open application matches/)
  })

  it('without a market to read, asks for nothing rather than Default', async () => {
    db.rpcs.application_requirement_documents = { data: null, error: { code: 'P0001', message: 'Refused.' } }
    const r = await loadApplicationDocumentKinds('seller', creds, null)
    expect(r.kinds).toEqual([])
    expect(r.problem).toBeTruthy()
    expect(db.rpcArgs.resolve_requirement_version).toBeUndefined()
  })

  it('maps the step’s name and purpose from the stamped version', async () => {
    db.rpcs.application_requirement_documents = { data: [
      { key: 'bizdoc-esg', label: 'ESG', step_key: 'esg', step_name: 'Sustainability review', step_purpose: 'Policy.', required: true, condition: null,
        accepted_types: ['pdf'], max_mb: 15, sort_order: 1 },
    ], error: null }
    const r = await loadApplicationDocumentKinds('business', creds, 'IN')
    expect(r.kinds[0]).toMatchObject({ id: 'bizdoc-esg', gate_id: 'esg', gate_name: 'Sustainability review', gate_purpose: 'Policy.' })
    expect(r.problem).toBeNull()
  })
})
