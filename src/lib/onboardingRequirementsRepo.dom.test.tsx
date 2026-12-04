import { describe, it, expect, vi, beforeEach } from 'vitest'

/* A chainable stand-in for the query builder and rpc: every call is recorded,
   and awaiting it (or .single()) gives the next queued result. */
const db = vi.hoisted(() => {
  const calls: { table: string; ops: [string, unknown[]][] }[] = []
  const results: { data: unknown; error: unknown }[] = []
  const next = () => results.shift() ?? { data: null, error: null }
  function builder(table: string) {
    const entry = { table, ops: [] as [string, unknown[]][] }
    calls.push(entry)
    const b: Record<string, unknown> = {}
    for (const op of ['select', 'insert', 'update', 'upsert', 'delete', 'eq', 'order', 'limit', 'in']) {
      b[op] = (...args: unknown[]) => { entry.ops.push([op, args]); return b }
    }
    b.single = () => { entry.ops.push(['single', []]); return Promise.resolve(next()) }
    b.then = (ok: (v: unknown) => unknown, bad?: (e: unknown) => unknown) => Promise.resolve(next()).then(ok, bad)
    return b
  }
  const rpc = vi.fn((name: string, args: unknown) => {
    calls.push({ table: `rpc:${name}`, ops: [['args', [args]]] })
    return Promise.resolve(next())
  })
  return { calls, results, from: vi.fn((t: string) => builder(t)), rpc }
})

vi.mock('./supabase', () => ({ supabase: { from: db.from, rpc: db.rpc } }))

import {
  listSets, listVersions, loadVersion, createDraft, discardDraft, addStep, updateStep, removeStep,
  addDocument, updateDocument, removeDocument, saveOrder, publishVersion, retireVersion, listTemplates,
  listFollowups, closeFollowup,
} from './onboardingRequirementsRepo'

const op = (i: number, name: string) => db.calls[i].ops.find(o => o[0] === name)?.[1]

beforeEach(() => { db.calls.length = 0; db.results.length = 0; db.rpc.mockClear() })

describe('sets and versions', () => {
  it('lists sets with their published version: default first, then seller, business, shopper', async () => {
    db.results.push(
      { data: [
        { id: 's5', audience: 'shopper', market: 'default' },
        { id: 's2', audience: 'seller', market: 'IN' },
        { id: 's4', audience: 'business', market: 'AE' },
        { id: 's3', audience: 'business', market: 'default' },
        { id: 's1', audience: 'seller', market: 'default' },
        { id: 's6', audience: 'seller', market: 'AE' },
      ], error: null },
      { data: [{ id: 'v1', set_id: 's1' }], error: null },
    )
    const r = await listSets()
    expect(db.calls.map(c => c.table)).toEqual(['onboarding_requirement_sets', 'onboarding_requirement_versions'])
    expect(op(1, 'eq')).toEqual(['state', 'published'])
    expect(r.ok && r.value.map(s => s.id)).toEqual(['s1', 's3', 's5', 's6', 's2', 's4'])
    expect(r.ok && r.value[0]).toEqual({ id: 's1', audience: 'seller', market: 'default', published: 'v1' })
    expect(r.ok && r.value[4].published).toBeNull()
  })

  it('lists a set’s versions newest first', async () => {
    db.results.push({ data: [{ id: 'v2', set_id: 's1', version: 2, state: 'draft' }], error: null })
    const r = await listVersions('s1')
    expect(op(0, 'eq')).toEqual(['set_id', 's1'])
    expect(op(0, 'order')).toEqual(['version', { ascending: false }])
    expect(r.ok && r.value[0]).toMatchObject({ id: 'v2', version: 2, state: 'draft', published_at: null })
  })

  it('loads a version with its steps and documents in order', async () => {
    db.results.push(
      { data: { id: 'v1', set_id: 's1', version: 1, state: 'published', set: { id: 's1', audience: 'seller', market: 'default' } }, error: null },
      { data: [
        { id: 'st2', key: 'finance', name: 'Bank & tax', owner: 'applicant', is_gate: true, target_days: 1, sort_order: 4, tasks: [] },
        { id: 'st1', key: 'kyc', name: 'KYC', owner: 'applicant', is_gate: true, target_days: 2, sort_order: 2,
          tasks: [{ key: 'kyc-screen', title: 'Screening', detail: 'Lists', owner: 'Marketplace', days: 2 }] },
      ], error: null },
      { data: [
        { id: 'd2', step_id: 'st1', key: 'doc-kyc-ubo', label: 'UBO', required: true, accepted_types: ['pdf'], max_mb: '15', sort_order: 30 },
        { id: 'd1', step_id: 'st1', key: 'doc-kyc-inc', label: 'Inc', required: true, accepted_types: ['pdf'], max_mb: 15, sort_order: 20, validity_months: 12 },
        { id: 'd3', step_id: 'st2', key: 'doc-finance-bank', label: 'Bank', required: true, accepted_types: ['pdf'], max_mb: 15, sort_order: 90, sensitive: true },
      ], error: null },
    )
    const r = await loadVersion('v1')
    expect(r.ok).toBe(true)
    if (!r.ok) return
    expect(r.value.set).toEqual({ id: 's1', audience: 'seller', market: 'default' })
    expect(r.value.content.map(s => s.key)).toEqual(['kyc', 'finance'])
    expect(r.value.content[0].documents.map(d => d.key)).toEqual(['doc-kyc-inc', 'doc-kyc-ubo'])
    expect(r.value.content[0].documents[0].validity_months).toBe(12)
    expect(r.value.content[0].documents[1].max_mb).toBe(15)
    expect(r.value.content[0].tasks[0]).toEqual({ key: 'kyc-screen', title: 'Screening', detail: 'Lists', owner: 'Marketplace', days: 2 })
    expect(r.value.content[1].documents[0].sensitive).toBe(true)
  })

  it('says when the migration is missing', async () => {
    db.results.push({ data: null, error: { message: 'relation "public.onboarding_requirement_sets" does not exist', code: '42P01' } }, { data: [], error: null })
    const r = await listSets()
    expect(r.ok === false && r.missing).toBe(true)
  })
})

describe('drafts', () => {
  it('creates a draft through the function, from a version or a template', async () => {
    db.results.push({ data: 'v9', error: null })
    expect(await createDraft({ audience: 'seller', market: 'KE', template: 'seller-KE' })).toEqual({ ok: true, value: 'v9' })
    expect(db.calls[0].table).toBe('rpc:create_requirement_draft')
    expect(op(0, 'args')).toEqual([{ p_audience: 'seller', p_market: 'KE', p_from: null, p_template: 'seller-KE', p_note: null }])
  })

  it('discards only a draft', async () => {
    db.results.push({ data: [{ id: 'v9' }], error: null })
    expect(await discardDraft('v9')).toEqual({ ok: true, value: 1 })
    expect(db.calls[0].ops.filter(o => o[0] === 'eq').map(o => o[1])).toEqual([['id', 'v9'], ['state', 'draft']])
  })

  it('adds, changes and removes a step', async () => {
    const s = { key: 'kyc', name: 'KYC', purpose: null, owner: 'applicant' as const, decided_by: null, is_gate: true,
      target_days: 2, dual_control: true, waivable: false, sort_order: 1, tasks: [] }
    db.results.push({ data: { id: 'st1', ...s }, error: null })
    const added = await addStep('v9', s)
    expect(op(0, 'insert')).toEqual([{ version_id: 'v9', ...s }])
    expect(added.ok && added.value.id).toBe('st1')

    db.results.push({ data: { id: 'st1', ...s, name: 'Know your customer' }, error: null })
    await updateStep('st1', { name: 'Know your customer' })
    expect(op(1, 'update')).toEqual([{ name: 'Know your customer' }])
    expect(op(1, 'eq')).toEqual(['id', 'st1'])

    db.results.push({ data: [{ id: 'st1' }], error: null })
    expect(await removeStep('st1')).toEqual({ ok: true, value: 1 })
  })

  it('adds, moves and removes a document, and passes the database’s refusal on', async () => {
    const d = { key: 'ke-kra-pin', label: 'KRA PIN certificate', applicant_note: null, regulatory_reference: 'Tax Procedures Act 2015',
      required: true, condition: null, validity_months: null, accepted_types: ['pdf'], max_mb: 10, sensitive: false, unlocks: null, sort_order: 5 }
    db.results.push({ data: { id: 'd1', step_id: 'st1', ...d }, error: null })
    const added = await addDocument('st1', d)
    expect(op(0, 'insert')).toEqual([{ step_id: 'st1', ...d }])
    expect(added.ok && added.value.regulatory_reference).toBe('Tax Procedures Act 2015')

    db.results.push({ data: { version_id: 'v9' }, error: null }, { data: { version_id: 'v9' }, error: null },
      { data: { id: 'd1', step_id: 'st2', ...d }, error: null })
    await updateDocument('d1', { stepId: 'st2', required: false })
    expect(db.calls.slice(1, 3).map(c => c.table)).toEqual(['onboarding_requirement_documents', 'onboarding_requirement_steps'])
    expect(op(3, 'update')).toEqual([{ required: false, step_id: 'st2' }])

    db.results.push({ data: { version_id: 'v9' }, error: null }, { data: { version_id: 'v1' }, error: null })
    const across = await updateDocument('d1', { stepId: 'st-other' })
    expect(across).toEqual({ ok: false, missing: false, error: 'A document moves between steps of its own version only.' })
    expect(db.calls.slice(4).some(c => c.ops.some(o => o[0] === 'update'))).toBe(false)

    db.results.push({ data: null, error: { message: 'Document ke-kra-pin belongs to a published version and cannot be changed. Make a new version.', code: 'P0001' } })
    const refused = await removeDocument('d1')
    expect(refused).toEqual({ ok: false, missing: false, error: expect.stringContaining('cannot be changed') })
  })

  it('saves a new order row by row', async () => {
    db.results.push({ data: null, error: null }, { data: null, error: null })
    expect(await saveOrder('steps', [{ id: 'a', sort_order: 1 }, { id: 'b', sort_order: 2 }, { sort_order: 3 }])).toEqual({ ok: true, value: 2 })
    expect(db.calls.map(c => c.table)).toEqual(['onboarding_requirement_steps', 'onboarding_requirement_steps'])
    expect(op(1, 'update')).toEqual([{ sort_order: 2 }])
  })
})

describe('publishing and retiring', () => {
  it('publishes through the function and reads back what it did', async () => {
    db.results.push({ data: { version_id: 'v9', version: 2, retired: 'v1', repaper: [{ key: 'ke-kra-pin', label: 'KRA PIN' }], followups: 3, unplaced: ['PTR-1009'], unplaced_included: false }, error: null })
    const r = await publishVersion('v9', 'KRA PIN for Kenya', true)
    expect(db.calls[0].table).toBe('rpc:publish_requirement_version')
    expect(op(0, 'args')).toEqual([{ p_version: 'v9', p_note: 'KRA PIN for Kenya', p_apply_to_existing: true, p_deadline_days: 30 }])
    expect(r).toEqual({ ok: true, value: { versionId: 'v9', version: 2, retired: 'v1', repaper: [{ key: 'ke-kra-pin', label: 'KRA PIN' }], followups: 3, unplaced: ['PTR-1009'], unplacedIncluded: false } })
  })

  it('retires through the function, and says why when refused', async () => {
    db.results.push({ data: null, error: null })
    expect(await retireVersion('v9', 'Back to default')).toEqual({ ok: true, value: true })
    expect(op(0, 'args')).toEqual([{ p_version: 'v9', p_note: 'Back to default' }])
    db.results.push({ data: null, error: { message: 'The default seller requirements are what every other market falls back to.', code: 'P0001' } })
    const r = await retireVersion('v1', 'x')
    expect(r.ok).toBe(false)
  })
})

describe('templates and follow-ups', () => {
  it('lists templates for an audience', async () => {
    db.results.push({ data: [{ id: 'seller-KE', audience: 'seller', market: 'KE', name: 'Kenya', note: 'Check it' }], error: null })
    const r = await listTemplates('seller')
    expect(op(0, 'eq')).toEqual(['audience', 'seller'])
    expect(r.ok && r.value[0].market).toBe('KE')
  })

  it('lists follow-ups by state and seller, soonest first, and closes one', async () => {
    db.results.push({ data: [{ id: 'f1', audience: 'seller', partner_id: 'PTR-1001', version_id: 'v9', document_key: 'ke-kra-pin',
      document_label: 'KRA PIN', reason: 'Document needed', due_on: '2026-12-31', state: 'open' }], error: null })
    const r = await listFollowups({ state: ['open', 'overdue'], partnerId: 'PTR-1001' })
    expect(op(0, 'in')).toEqual(['state', ['open', 'overdue']])
    expect(op(0, 'eq')).toEqual(['partner_id', 'PTR-1001'])
    expect(op(0, 'order')).toEqual(['due_on'])
    expect(r.ok && r.value[0]).toMatchObject({ id: 'f1', account_id: null, state: 'open' })

    db.results.push({ data: { id: 'f1', audience: 'seller', partner_id: 'PTR-1001', version_id: 'v9', document_key: 'ke-kra-pin',
      document_label: 'KRA PIN', due_on: '2026-12-31', state: 'done', done_by: 'Anika' }, error: null })
    const c = await closeFollowup('f1')
    expect(op(1, 'update')).toEqual([{ state: 'done' }])
    expect(c.ok && c.value.done_by).toBe('Anika')
  })

  it('a seller’s or account’s own read leaves out the note; the operator’s adds it and the name', async () => {
    db.results.push({ data: [], error: null })
    await listFollowups({ accountId: 'ACC-1' })
    const own = String(op(0, 'select')?.[0])
    expect(own).not.toMatch(/\bnote\b/)
    expect(own).not.toContain('partners(')

    db.results.push({ data: [{ id: 'f2', audience: 'business', account_id: 'ACC-1', version_id: 'v9', document_key: 'k',
      document_label: 'K', due_on: '2026-12-31', state: 'open', note: 'n', partner: null, account: { company: 'Meridian Foods' } }], error: null })
    const r = await listFollowups({ withNames: true })
    expect(String(op(1, 'select')?.[0])).toContain('note, partner:partners(name), account:enterprise_accounts(company)')
    expect(r.ok && r.value[0].name).toBe('Meridian Foods')
  })
})
