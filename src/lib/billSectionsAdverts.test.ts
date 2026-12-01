// Spec 20: the global section rules and the advert pick, as pure functions.
// They mirror guard_invoice_section and pick_bill_advert (20261128200000).
import { describe, it, expect } from 'vitest'
import {
  type Section, type Template, type TemplateSection, type BillAdvert, type AdvertBanner,
  ruleOf, inScope, mandatoryOn, requiredOn, canRemove, validateTemplate, templatesLacking, templatesUsing,
  checkSectionEdit, catalogueMove, pickAdvert, noAdvertBecause, validateAdvert, advertState, bannerRunning,
  suppressed, type BillFacts, type AdvertDraft, advertQueryFor, isoDate,
} from './billTemplate'

const all = ['consumer', 'enterprise', 'partner'] as const
const s = (id: string, over: Partial<Section> = {}): Section => ({
  id, label: id, note: '', locked: false, audiences: [...all], sort_order: 0, anchor: null, ...over,
})
const SECTIONS: Section[] = [
  s('masthead', { locked: true, rule: 'statutory', sort_order: 1, anchor: 'top' }),
  s('parties', { locked: true, rule: 'statutory', sort_order: 2, anchor: 'top' }),
  s('hero', { rule: 'optional', sort_order: 3 }),
  s('tax', { locked: true, rule: 'statutory', sort_order: 8 }),
  s('summary', { locked: true, rule: 'statutory', sort_order: 9 }),
  s('fiscal', { locked: true, rule: 'statutory', sort_order: 10, anchor: 'after' }),
  s('support', { label: 'Support and contact', rule: 'optional', sort_order: 14 }),
  s('advert', { label: 'Advertisement or banner', rule: 'optional', audiences: ['consumer'], sort_order: 15 }),
  s('slip', { rule: 'optional', audiences: ['consumer', 'enterprise'], sort_order: 17, anchor: 'after' }),
]
const sec = (id: string) => SECTIONS.find(x => x.id === id)!

const tpl = (id: string, name: string, audience: Template['audience']): Template => ({
  id, name, audience, doc_title: 'Bill', accent: '#000000', note: '', system: false, numbering: '{SEQ}',
  next_seq: 1, date_format: '', tax_label: '', rounding: '', language: '', logo: true, show_order_lines: true,
  remittance: '', footer: '', updated_by: null, updated_on: null, sort_order: 0,
})
const CON = tpl('BT-CON', 'Consumer standard', 'consumer')
const ENT = tpl('BT-ENT', 'Enterprise consolidated', 'enterprise')
const PTR = tpl('BT-PTR', 'Seller self-billing', 'partner')
const MIN = tpl('BT-MIN', 'Compact', 'any')
const TEMPLATES = [CON, ENT, PTR, MIN]
const on = (t: string, ...ids: string[]): TemplateSection[] => ids.map((section_id, i) => ({ template_id: t, section_id, sort_order: i + 1 }))
const LAW = ['masthead', 'parties', 'tax', 'summary', 'fiscal']
const CHOSEN = [
  ...on('BT-CON', ...LAW, 'support', 'advert'),
  ...on('BT-ENT', ...LAW, 'support'),
  ...on('BT-PTR', ...LAW),
  ...on('BT-MIN', ...LAW),
]

describe('rule levels', () => {
  it('falls back to locked where the migration is not applied', () => {
    expect(ruleOf({ locked: true })).toBe('statutory')
    expect(ruleOf({ locked: false })).toBe('optional')
    expect(ruleOf({ locked: false, rule: 'mandatory' })).toBe('mandatory')
  })

  it('puts an any template in scope only for a section offered to all three', () => {
    expect(inScope(['consumer'], 'consumer')).toBe(true)
    expect(inScope(['consumer'], 'enterprise')).toBe(false)
    expect(inScope(['consumer'], 'any')).toBe(false)
    expect(inScope([...all], 'any')).toBe(true)
  })

  it('applies mandatory only where the section is offered, and never to a custom one', () => {
    const m = { ...sec('advert'), rule: 'mandatory' as const }
    expect(mandatoryOn(m, 'consumer')).toBe(true)
    expect(mandatoryOn(m, 'enterprise')).toBe(false)
    expect(mandatoryOn(m, 'any')).toBe(false)
    expect(mandatoryOn({ ...m, custom: true }, 'consumer')).toBe(false)
    expect(requiredOn(sec('tax'), 'partner')).toBe(true)
  })

  it('refuses to take a mandatory section off a template it applies to', () => {
    const m = { ...sec('support'), rule: 'mandatory' as const }
    const r = canRemove(m, 'consumer')
    expect(r.ok).toBe(false)
    expect(!r.ok && r.reason).toMatch(/mandatory on every consumer template/)
    expect(canRemove(sec('support'), 'consumer').ok).toBe(true)
    expect(canRemove(sec('tax')).ok).toBe(false)
  })

  it('validateTemplate refuses a template missing a mandatory section, as well as a statutory one', () => {
    const sections = SECTIONS.map(x => x.id === 'support' ? { ...x, rule: 'mandatory' as const } : x)
    const draft = { name: 'A', doc_title: 'Bill', numbering: '{SEQ}', audience: 'consumer' as const }
    const without = validateTemplate(draft, LAW, sections)
    expect(without.ok).toBe(false)
    expect(!without.ok && without.reason).toMatch(/Support and contact is mandatory/)
    expect(validateTemplate(draft, [...LAW, 'support'], sections).ok).toBe(true)
    const noTax = validateTemplate(draft, LAW.filter(x => x !== 'tax'), sections)
    expect(!noTax.ok && noTax.reason).toMatch(/cannot be switched off/)
  })
})

describe('checkSectionEdit', () => {
  const edit = (x: Section, over: Partial<Parameters<typeof checkSectionEdit>[1]> = {}) =>
    checkSectionEdit(x, { label: x.label, note: x.note, rule: ruleOf(x), audiences: [...x.audiences], ...over }, TEMPLATES, CHOSEN)

  it('never changes a statutory rule or its audiences, but allows its label', () => {
    expect(edit(sec('tax'), { rule: 'optional' }).ok).toBe(false)
    expect(edit(sec('tax'), { audiences: ['consumer'] }).ok).toBe(false)
    expect(edit(sec('tax'), { label: 'Tax breakdown', note: 'New' })).toEqual({ ok: true, lacking: [] })
  })

  it('never makes a section statutory, and refuses an empty label or audience list', () => {
    expect(edit(sec('hero'), { rule: 'statutory' }).ok).toBe(false)
    expect(edit(sec('hero'), { label: ' ' }).ok).toBe(false)
    expect(edit(sec('hero'), { audiences: [] }).ok).toBe(false)
  })

  it('lists the templates that lack a section being made mandatory', () => {
    const r = edit(sec('support'), { rule: 'mandatory' })
    expect(r.ok && r.lacking.map(t => t.name)).toEqual(['Seller self-billing', 'Compact'])
    expect(templatesLacking(sec('support'), ['consumer'], TEMPLATES, CHOSEN)).toEqual([])
    expect(templatesUsing(sec('advert'), TEMPLATES, CHOSEN).map(t => t.id)).toEqual(['BT-CON'])
  })

  it('refuses removing an audience that templates of that audience use, naming them', () => {
    const r = edit(sec('support'), { audiences: ['consumer', 'partner'] })
    expect(r.ok).toBe(false)
    expect(!r.ok && r.reason).toMatch(/cannot stop being offered to enterprise .*Enterprise consolidated/)
    expect(edit(sec('support'), { audiences: ['consumer', 'enterprise'] }).ok).toBe(true)
  })
})

describe('catalogueMove', () => {
  it('swaps neighbours, but nothing passes the top blocks and the summary stays above the stamp', () => {
    expect(catalogueMove(SECTIONS, 'support', -1)?.indexOf('support')).toBe(5)
    expect(catalogueMove(SECTIONS, 'hero', -1)).toBeNull()
    expect(catalogueMove(SECTIONS, 'fiscal', -1)).toBeNull()
    expect(catalogueMove(SECTIONS, 'masthead', -1)).toBeNull()
    expect(catalogueMove(SECTIONS, 'slip', 1)).toBeNull()
  })
})

describe('pickAdvert, the mirror of pick_bill_advert', () => {
  const banner = (id: string, over: Partial<AdvertBanner> = {}): AdvertBanner => ({
    id, title: id, subtitle: null, cta: 'See', accent: null, image_url: null, alt: null,
    status: 'live', starts_at: null, ends_at: null, ...over,
  })
  const place = (id: string, over: Partial<BillAdvert>): BillAdvert => ({
    id, banner_id: 'A', market: null, audience: 'consumer', starts_on: '2026-11-20', ends_on: '2026-12-05',
    priority: 50, enabled: true, note: '', created_by: null, created_on: null, edited_by: null, edited_on: null, ...over,
  })
  const BANNERS = [banner('A'), banner('B')]
  const P1 = place('P1', { banner_id: 'A', market: 'IN', priority: 10 })
  const P2 = place('P2', { banner_id: 'B', market: null, priority: 20 })
  const P3 = place('P3', { banner_id: 'A', market: 'IN', priority: 90, starts_on: '2026-12-10', ends_on: '2026-12-20' })
  const ALL = [P1, P2, P3]
  const pick = (q: Partial<Parameters<typeof pickAdvert>[0]>, ps = ALL, bs = BANNERS) =>
    pickAdvert({ market: 'IN', audience: 'consumer', on: '2026-11-29', kind: 'bill', ...q }, ps, bs)?.placement.id ?? null

  it('takes the highest priority live on the date', () => {
    expect(pick({})).toBe('P2')
    expect(pick({ on: '2026-12-12' })).toBe('P3')
    expect(pick({ on: '2027-01-30' })).toBeNull()
    expect(pick({ on: '2026-11-19' })).toBeNull()
  })

  it('takes a placement for the market or every market, never another market', () => {
    expect(pick({ market: 'KE' })).toBe('P2')
    expect(pick({ market: 'KE' }, [P1, { ...P2, enabled: false }])).toBeNull()
    expect(pick({}, [P1, { ...P2, enabled: false }])).toBe('P1')
  })

  it('breaks a priority tie in favour of the bill market', () => {
    expect(pick({}, [{ ...P1, priority: 20 }, P2])).toBe('P1')
  })

  it('never prints on a dunning or final notice, an overdue bill or a seller statement', () => {
    for (const kind of ['dunning', 'final_notice', 'Final notice', 'credit_note']) expect(pick({ kind })).toBeNull()
    expect(pick({ overdue: true })).toBeNull()
    expect(pick({ audience: 'partner' })).toBeNull()
    expect(pick({ kind: 'invoice' })).toBe('P2')
    expect(noAdvertBecause({ market: 'IN', audience: 'consumer', on: '2026-11-29', overdue: true })).toMatch(/overdue/)
    expect(noAdvertBecause({ market: 'IN', audience: 'consumer', on: '2026-11-29', kind: 'dunning' })).toMatch(/dunning/)
    expect(noAdvertBecause({ market: 'IN', audience: 'consumer', on: '2026-11-29' })).toBeNull()
  })

  it('drops a placement whose banner is paused, ended, a draft or outside its own window', () => {
    for (const status of ['paused', 'ended', 'draft'] as const) {
      expect(pick({}, [P2], [banner('B', { status })])).toBeNull()
    }
    expect(pick({}, [P2], [banner('B', { ends_at: '2026-11-01' })])).toBeNull()
    expect(pick({}, [P2], [banner('B', { status: 'scheduled', starts_at: '2026-11-01' })])).toBe('P2')
    expect(bannerRunning(banner('B', { starts_at: '2026-12-01' }), '2026-11-29')).toBe(false)
  })

  it('keeps audiences apart', () => {
    expect(pick({ audience: 'enterprise' })).toBeNull()
    expect(pick({ audience: 'enterprise' }, [place('E', { audience: 'enterprise', banner_id: 'B' })])).toBe('E')
  })

  it('says what a placement is doing', () => {
    expect(advertState(P2, BANNERS[1], '2026-11-29')).toEqual({ label: 'Running', tone: 'success' })
    expect(advertState({ ...P2, enabled: false }, BANNERS[1], '2026-11-29').label).toBe('Paused')
    expect(advertState(P3, BANNERS[0], '2026-11-29').label).toBe('Scheduled')
    expect(advertState(P2, BANNERS[1], '2026-12-30').label).toBe('Ended')
    expect(advertState(P2, banner('B', { status: 'paused' }), '2026-11-29').label).toBe('Banner not running')
  })
})

describe('validateAdvert', () => {
  const d: AdvertDraft = { banner_id: 'A', market: null, audience: 'consumer', starts_on: '2026-11-29', ends_on: null, priority: 50, note: '' }
  it('accepts a consumer placement and warns about an enterprise one', () => {
    expect(validateAdvert(d)).toEqual({ ok: true })
    const e = validateAdvert({ ...d, audience: 'enterprise' })
    expect(e.ok && e.note).toMatch(/some contracts forbid it/)
  })
  it('refuses a seller placement, a missing banner, a backwards window and a priority out of range', () => {
    expect(validateAdvert({ ...d, audience: 'partner' }).ok).toBe(false)
    expect(validateAdvert({ ...d, banner_id: '' }).ok).toBe(false)
    expect(validateAdvert({ ...d, ends_on: '2026-11-01' }).ok).toBe(false)
    expect(validateAdvert({ ...d, priority: 101 }).ok).toBe(false)
    expect(validateAdvert({ ...d, priority: 1.5 }).ok).toBe(false)
    /* An empty priority box is not a priority of 0. */
    expect(validateAdvert({ ...d, priority: null })).toEqual({ ok: false, reason: 'Priority is a whole number from 0 to 100. Higher wins.' })
  })
})

describe('suppressed advert', () => {
  it('says why when the reason is the bill', () => {
    const facts = { advert: null, advertWhy: 'this bill carries an overdue balance' } as unknown as BillFacts
    const why = Object.fromEntries(suppressed(['advert'], { ...facts, clearance: [], terms: [], howToPay: '', paid: 0, credits: 0 } as BillFacts)
      .map(x => [x.id, x.why]))
    expect(why.advert).toMatch(/overdue/)
  })
})

describe('advertQueryFor, one question for the bill and its preview', () => {
  it('uses the document market and issue date, and marks overdue from its own due date', () => {
    expect(advertQueryFor({ market: 'KE', issued: '01 Nov 2026', due: '15 Nov 2026', status: 'open' }, 'consumer', 'bill', '2026-12-01'))
      .toEqual({ market: 'KE', audience: 'consumer', on: '2026-11-01', kind: 'bill', overdue: true })
    expect(advertQueryFor({ market: 'KE', issued: '2026-11-01', due: '2026-11-15', status: 'paid' }, 'consumer', 'bill', '2026-12-01').overdue).toBe(false)
    expect(advertQueryFor({ status: 'overdue', due: '2099-01-01' }, 'enterprise', 'invoice', '2026-12-01'))
      .toMatchObject({ market: null, on: '2026-12-01', kind: 'invoice', overdue: true })
    expect(isoDate('not a date')).toBeNull()
  })
})
