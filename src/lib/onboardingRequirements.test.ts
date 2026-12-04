import { describe, it, expect } from 'vitest'
import {
  resolveVersion, diffVersions, applicantView, validateVersion, documentBadges, requirementOf,
  acceptLabel, move, canRemoveStep, validateStep, validateDocument, parseTypes, marketName,
} from './onboardingRequirements'
import type { PublishedSet, RequirementDocument, RequirementStep, VersionContent } from './onboardingRequirements'

const doc = (key: string, over: Partial<RequirementDocument> = {}): RequirementDocument => ({
  key, label: key.toUpperCase(), applicant_note: null, regulatory_reference: null, required: true, condition: null,
  validity_months: null, accepted_types: ['pdf', 'png'], max_mb: 15, sensitive: false, unlocks: null, sort_order: 1, ...over,
})

const step = (key: string, documents: RequirementDocument[] = [], over: Partial<RequirementStep> = {}): RequirementStep => ({
  key, name: key[0].toUpperCase() + key.slice(1), purpose: null, owner: 'applicant', decided_by: 'Desk',
  is_gate: true, target_days: 1, dual_control: false, waivable: false, sort_order: 1, tasks: [], documents, ...over,
})

const sets: PublishedSet[] = [
  { id: 's1', audience: 'seller', market: 'default', published: 'v-def' },
  { id: 's2', audience: 'seller', market: 'IN', published: 'v-in' },
  { id: 's3', audience: 'seller', market: 'AE', published: null },
  { id: 's4', audience: 'business', market: 'default', published: 'b-def' },
]

describe('which version applies', () => {
  it('takes the market’s own published version', () => {
    expect(resolveVersion(sets, 'seller', 'IN')).toEqual({ set: sets[1], version: 'v-in', inherited: false })
  })
  it('falls back to default for a market with no set, or a set with nothing published', () => {
    expect(resolveVersion(sets, 'seller', 'KE')).toEqual({ set: sets[0], version: 'v-def', inherited: true })
    expect(resolveVersion(sets, 'seller', 'AE')).toEqual({ set: sets[0], version: 'v-def', inherited: true })
    expect(resolveVersion(sets, 'business', 'IN').version).toBe('b-def')
  })
  it('treats no market as default, and says when there is nothing at all', () => {
    expect(resolveVersion(sets, 'seller', null)).toEqual({ set: sets[0], version: 'v-def', inherited: false })
    expect(resolveVersion(sets, 'shopper', 'IN')).toEqual({ set: null, version: null, inherited: true })
  })
})

describe('the diff between versions', () => {
  const v1: VersionContent = [
    step('kyc', [doc('inc'), doc('ubo', { required: false })], { sort_order: 1 }),
    step('finance', [doc('bank'), doc('tax', { condition: 'only if registered' })], { sort_order: 2 }),
  ]

  it('is empty against itself', () => {
    const d = diffVersions(v1, structuredClone(v1))
    expect(d.same).toBe(true)
    expect(d.repaperKeys).toEqual([])
  })

  it('finds added, removed and changed steps and documents, flagging a required document added', () => {
    const v2: VersionContent = [
      step('kyc', [doc('inc', { label: 'Certificate' }), doc('ubo', { required: true }), doc('pan')], { sort_order: 1, target_days: 3 }),
      step('golive', [], { sort_order: 3, tasks: [{ key: 'store', title: 'Store', detail: '', owner: 'Marketplace', days: 1 }] }),
    ]
    const d = diffVersions(v1, v2)
    expect(d.same).toBe(false)
    expect(d.steps.added.map(s => s.key)).toEqual(['golive'])
    expect(d.steps.removed.map(s => s.key)).toEqual(['finance'])
    expect(d.steps.changed).toEqual([{ key: 'kyc', name: 'Kyc', changes: [{ field: 'target_days', before: 1, after: 3 }], tasksChanged: false }])
    expect(d.documents.added).toEqual([{ key: 'pan', label: 'PAN', step: 'kyc', requiredAdded: true }])
    expect(d.documents.removed.map(x => x.key).sort()).toEqual(['bank', 'tax'])
    const ubo = d.documents.changed.find(c => c.key === 'ubo')!
    expect(ubo.requiredAdded).toBe(true)
    expect(ubo.changes).toEqual([{ field: 'required', before: false, after: true }])
    const inc = d.documents.changed.find(c => c.key === 'inc')!
    expect(inc.requiredAdded).toBe(false)
    /* Re-papering: newly required (pan, ubo) and a required one that is a different ask (inc's label). */
    expect(d.repaperKeys.sort()).toEqual(['inc', 'pan', 'ubo'])
  })

  it('does not ask anyone again for a change of note, size or file types', () => {
    const v2 = structuredClone(v1)
    v2[0].documents[0] = { ...v2[0].documents[0], applicant_note: 'New words', max_mb: 5, accepted_types: ['pdf'] }
    const d = diffVersions(v1, v2)
    expect(d.documents.changed.map(c => c.key)).toEqual(['inc'])
    expect(d.repaperKeys).toEqual([])
  })

  it('treats a conditional document becoming unconditional as newly required, and the reverse as not', () => {
    const v2 = structuredClone(v1)
    v2[1].documents[1] = { ...v2[1].documents[1], condition: null }
    v2[1].documents[0] = { ...v2[1].documents[0], condition: 'only some' }
    const d = diffVersions(v1, v2)
    expect(d.documents.changed.find(c => c.key === 'tax')!.requiredAdded).toBe(true)
    expect(d.documents.changed.find(c => c.key === 'bank')!.requiredAdded).toBe(false)
    expect(d.repaperKeys).toEqual(['tax'])
  })

  it('treats a blank condition as none, as the database does', () => {
    const v2 = structuredClone(v1)
    v2[0].documents[1] = { ...v2[0].documents[1], required: true, condition: '   ' }
    const d = diffVersions(v1, v2)
    expect(d.documents.changed.find(c => c.key === 'ubo')!.requiredAdded).toBe(true)
    expect(d.repaperKeys).toContain('ubo')
  })

  it('reports a document moved between steps, and validity as a different ask', () => {
    const v2: VersionContent = [
      step('kyc', [doc('inc'), doc('ubo', { required: false }), doc('bank', { validity_months: 12 })]),
      step('finance', [doc('tax', { condition: 'only if registered' })], { sort_order: 2 }),
    ]
    const d = diffVersions(v1, v2)
    const bank = d.documents.changed.find(c => c.key === 'bank')!
    expect(bank.movedFrom).toBe('finance')
    expect(d.repaperKeys).toEqual(['bank'])
  })

  it('against nothing, everything is added', () => {
    const d = diffVersions(null, v1)
    expect(d.steps.added).toHaveLength(2)
    expect(d.documents.added.filter(x => x.requiredAdded).map(x => x.key)).toEqual(['inc', 'bank'])
  })
})

describe('what an applicant sees', () => {
  const content: VersionContent = [
    step('finance', [doc('tax', { condition: 'Only if you claim treaty relief.', required: false, sort_order: 2 }),
      doc('bank', { sensitive: true, validity_months: 12, sort_order: 1 })], { sort_order: 2, target_days: 2, owner: 'marketplace' }),
    step('kyc', [doc('inc'), doc('profile', { required: false, validity_months: 1 })],
      { sort_order: 1, target_days: 3, tasks: [{ key: 'kyc-screen', title: 'Screening', detail: 'Lists', owner: 'Marketplace', days: 2 }] }),
    step('review', [], { sort_order: 3, is_gate: false, target_days: 365 }),
  ]

  it('orders the steps and documents, counts them, and adds up the gates', () => {
    const v = applicantView(content, 'seller', 'Kenya')
    expect(v.title).toBe('What a seller in Kenya sees')
    expect(v.steps.map(s => s.key)).toEqual(['kyc', 'finance', 'review'])
    expect(v.steps[1].documents.map(d => d.key)).toEqual(['bank', 'tax'])
    expect(v.steps[0].actor).toBe('You')
    expect(v.steps[1].actor).toBe('The marketplace')
    expect(v.steps[0].tasks).toEqual([{ title: 'Screening', detail: 'Lists', byYou: false }])
    expect([v.requiredCount, v.conditionalCount, v.optionalCount]).toEqual([2, 1, 1])
    expect(v.targetDays).toBe(5)
  })

  it('shows the badges and what is accepted', () => {
    const bank = applicantView(content, 'business', 'India').steps[1].documents[0]
    expect(bank.badges).toEqual(['Required', 'Sensitive', 'Valid for 12 months'])
    expect(bank.accepts).toBe('PDF or PNG')
    expect(documentBadges(doc('x', { required: false, validity_months: 1 }))).toEqual(['Optional', 'Valid for 1 month'])
    expect(documentBadges(doc('x', { condition: 'if' }))).toEqual(['Conditional'])
  })

  it('lists a shopper’s documents flat, with what they unlock', () => {
    const v = applicantView([step('documents', [doc('id', { unlocks: 'eSIM activation', sensitive: true })], { is_gate: false })], 'shopper', 'Kenya')
    expect(v.title).toBe('What a shopper in Kenya sees')
    expect(v.steps).toEqual([])
    expect(v.documents).toHaveLength(1)
    expect(v.documents[0].unlocks).toBe('eSIM activation')
  })
})

describe('validation', () => {
  it('passes a sound version', () => {
    expect(validateVersion([step('kyc', [doc('inc')])], 'seller')).toEqual([])
  })

  it('refuses no steps, a nameless step and duplicate keys', () => {
    expect(validateVersion([], 'seller')).toEqual(['A version needs at least one step.'])
    const out = validateVersion([
      step('kyc', [doc('inc')]), step('kyc', [doc('inc')], { name: ' ' }),
    ], 'seller')
    expect(out).toContain('Two steps have the key kyc.')
    expect(out).toContain('Step kyc has no name.')
    expect(out).toContain('Two documents have the key inc.')
  })

  it('refuses a validity under a month, a size of nothing, no file types and a bad key', () => {
    const out = validateVersion([step('kyc', [
      doc('a', { validity_months: 0 }), doc('b', { max_mb: 0 }), doc('c', { accepted_types: [] }), doc('Bad Key'),
    ])], 'business')
    expect(out).toContain('A: validity is at least 1 month, or none.')
    expect(out).toContain('B: the maximum size must be more than 0 MB.')
    expect(out).toContain('C: say which file types are accepted.')
    expect(out).toContain('BAD KEY: the key must be lower-case letters, digits, - or _.')
    expect(validateVersion([step('kyc', [doc('a', { validity_months: 1.5 })])], 'seller')).toHaveLength(1)
  })

  it('checks a step’s tasks and a shopper’s single step', () => {
    const out = validateVersion([step('kyc', [], {
      tasks: [{ key: 't', title: '', detail: '', owner: 'Partner', days: -1 }, { key: 't', title: 'x', detail: '', owner: 'Partner', days: 1 }],
    })], 'seller')
    expect(out).toContain('Kyc: a task has no title.')
    expect(out).toContain('Kyc: two tasks have the key t.')
    expect(out.some(m => m.includes('needs whole days'))).toBe(true)
    expect(validateVersion([step('a'), step('b')], 'shopper')).toContain('Shopper requirements list documents only, under one step.')
  })
})

describe('small rules', () => {
  it('says how a document is asked for', () => {
    expect(requirementOf({ required: true, condition: null })).toBe('required')
    expect(requirementOf({ required: false, condition: null })).toBe('optional')
    expect(requirementOf({ required: true, condition: 'if any' })).toBe('conditional')
    expect(acceptLabel(['pdf'])).toBe('PDF')
    expect(acceptLabel(['pdf', 'jpg', '.png'])).toBe('PDF, JPG or PNG')
  })

  it('moves up and down, renumbering, and keeps the only step', () => {
    const list = [{ k: 'a', sort_order: 10 }, { k: 'b', sort_order: 20 }, { k: 'c', sort_order: 30 }]
    expect(move(list, 2, -1).map(x => `${x.k}${x.sort_order}`)).toEqual(['a1', 'c2', 'b3'])
    expect(move(list, 0, -1).map(x => x.k)).toEqual(['a', 'b', 'c'])
    expect(canRemoveStep([step('a')])).toBe(false)
    expect(canRemoveStep([step('a'), step('b')])).toBe(true)
  })
})

describe('one step and one document, field by field', () => {
  it('passes a good step, and names each bad field', () => {
    expect(validateStep(step('kyc'), [step('apply')])).toEqual({})
    const e = validateStep({ key: 'KYC!', name: ' ', target_days: 1.5, tasks: [
      { key: 'a', title: '', detail: '', owner: 'Partner', days: 1 },
      { key: 'a', title: 'B', detail: '', owner: 'Partner', days: -1 },
    ] })
    expect(Object.keys(e).sort()).toEqual(['key', 'name', 'target_days', 'tasks.0.title', 'tasks.1.days', 'tasks.1.key'])
    expect(validateStep(step('kyc'), [step('kyc')]).key).toMatch(/already has the key kyc/)
  })

  it('passes a good document, and names each bad field', () => {
    expect(validateDocument(doc('pan'), ['inc'])).toEqual({})
    expect(validateDocument(doc('inc'), ['inc']).key).toMatch(/already has the key inc/)
    const e = validateDocument({ key: '', label: '', validity_months: 0, max_mb: 0, accepted_types: [] })
    expect(Object.keys(e).sort()).toEqual(['accepted_types', 'key', 'label', 'max_mb', 'validity_months'])
    expect(validateDocument(doc('x', { accepted_types: ['.pdf'] })).accepted_types).toMatch(/without the dot/)
    expect(validateDocument(doc('x', { validity_months: null }))).toEqual({})
    /* Only what the evidence bucket stores: its types, 20 MB at most. */
    expect(validateDocument(doc('x', { accepted_types: ['pdf', 'heic'] })).accepted_types).toMatch(/cannot keep heic/)
    expect(validateDocument(doc('x', { accepted_types: ['xlsx', 'csv', 'txt', 'jpeg'] }))).toEqual({})
    expect(validateDocument(doc('x', { max_mb: 25 })).max_mb).toMatch(/At most 20 MB/)
    expect(validateDocument(doc('x', { max_mb: 20 }))).toEqual({})
  })

  it('reads file types as typed, and names markets', () => {
    expect(parseTypes('pdf, .JPG png  pdf')).toEqual(['pdf', 'jpg', 'png'])
    expect(marketName('default')).toBe('Default')
    expect(marketName('IN', [{ code: 'IN', name: 'India' }])).toBe('India')
    expect(marketName('ZZ')).toBe('ZZ')
  })
})
