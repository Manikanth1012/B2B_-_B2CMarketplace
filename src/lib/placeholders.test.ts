import { describe, expect, it } from 'vitest'
import {
  BLANK_DRAFT, checkPlaceholders, formatSample, pickable, providedBy, retireBlock, sampleMap, toPayload, usedBy,
  validateDraft,
} from './placeholders'
import type { Placeholder } from './placeholders'
import { fallbackCatalogue, preview, templateWarnings, validateTemplate } from './notifications'
import type { Kind } from './notifications'

const ph = (over: Partial<Placeholder> & { key: string }): Placeholder => ({
  label: over.key, description: '', source: 'event', fixed_value: null, format: 'text', sample: 'x', events: [],
  personal: 'none', retired_at: null, updated_by: null, updated_at: null, ...over,
})
const cat: Placeholder[] = [
  ph({ key: 'order', events: ['order.placed'], sample: 'ORD-1' }),
  ph({ key: 'link' }),
  ph({ key: 'marketplace', source: 'fixed', fixed_value: 'Aventa', sample: 'Aventa' }),
  ph({ key: 'old', retired_at: '2026-12-01T00:00:00Z' }),
]
const kinds = [{ id: 'email', label: 'Email', max_chars: null, needs: 'email', note: '', sort_order: 1 }] as Kind[]

describe('the catalogue as rules', () => {
  it('an empty events list means every event; a list means only those', () => {
    expect(providedBy(cat[1], 'partner.golive')).toBe(true)
    expect(providedBy(cat[0], 'order.placed')).toBe(true)
    expect(providedBy(cat[0], 'partner.golive')).toBe(false)
    expect(providedBy(cat[0], null)).toBe(true)
  })

  it('the picker lists live keys the event provides', () => {
    expect(pickable(cat, 'partner.golive').map(p => p.key)).toEqual(['link', 'marketplace'])
    expect(pickable(cat, 'order.placed').map(p => p.key)).toEqual(['order', 'link', 'marketplace'])
  })

  it('an unknown or retired key is an error; a key the event does not provide is a warning', () => {
    const v = checkPlaceholders('{order} {nickname} {old} {link}', cat, 'partner.golive', 'A seller goes live')
    expect(v.errors).toHaveLength(2)
    expect(v.errors[0]).toContain('{nickname}')
    expect(v.errors[1]).toContain('retired')
    expect(v.warnings).toEqual(["{order} is not provided by 'A seller goes live'; it would be sent as written"])
  })

  it('validateTemplate refuses an unknown key against the catalogue and saves with a warning only', () => {
    const t = { subject: 'Hi', body: '{nickname}', kind_id: 'email' as const }
    expect(validateTemplate(t, kinds, cat).ok).toBe(false)
    const warn = { subject: 'Hi', body: '{order}', kind_id: 'email' as const }
    expect(validateTemplate(warn, kinds, cat).ok).toBe(true)
    expect(templateWarnings(warn, cat, 'partner.golive', 'A seller goes live')).toHaveLength(1)
    expect(validateTemplate({ ...t, body: '{old}' }, kinds, cat).ok).toBe(false)
    /* A retired key the wording already held is not newly added: unchanged wording still saves. */
    const held = { subject: 'Hi', body: '{old}' }
    expect(validateTemplate({ ...t, body: '{old}' }, kinds, cat, held).ok).toBe(true)
    expect(validateTemplate({ ...t, body: '{old} {old}' }, kinds, cat, held).ok).toBe(true)
    expect(validateTemplate({ ...t, body: '{old} {nickname}' }, kinds, cat, held).ok).toBe(false)
  })

  it('without a catalogue the fixed list still applies', () => {
    expect(validateTemplate({ subject: 's', body: '{order} {days_left}', kind_id: 'email' }, kinds).ok).toBe(true)
    expect(validateTemplate({ subject: 's', body: '{support_email}', kind_id: 'email' }, kinds).ok).toBe(false)
    expect(fallbackCatalogue()).toHaveLength(13)
  })
})

describe('the preview', () => {
  it('formats each sample by its format', () => {
    expect(formatSample(ph({ key: 'a', format: 'date', sample: '2026-12-04' }))).toBe('04 Dec 2026')
    expect(formatSample(ph({ key: 'a', format: 'money', sample: '142' }))).toBe('USD 142.00')
    expect(formatSample(ph({ key: 'a', format: 'money', sample: '142' }), 'KES')).toBe('KES 142.00')
    expect(formatSample(ph({ key: 'a', format: 'money', sample: '€12,50' }))).toBe('€12,50')
    expect(formatSample(ph({ key: 'a', format: 'number', sample: ' 3 ' }))).toBe('3')
  })

  it('uses a fixed value over its sample, skips retired keys, and leaves the rest as written', () => {
    const m = sampleMap([...cat, ph({ key: 'support_email', source: 'fixed', fixed_value: 'help@x.test', sample: 'old' })])
    expect(preview('{marketplace} {support_email} {order} {old} {zzz}', m)).toBe('Aventa help@x.test ORD-1 {old} {zzz}')
  })
})

describe('retiring and drafting', () => {
  const wording = [
    { id: '1', label: 'Order failed (email)', text: 'Order {order} failed' },
    { id: '2', label: 'Paid (inapp)', text: 'Paid {link}' },
  ]
  it('names the live wording that uses a key', () => {
    expect(usedBy('order', wording)).toEqual(['Order failed (email)'])
    expect(retireBlock(cat[0], wording)).toBe('Used by Order failed (email)')
    expect(retireBlock(cat[2], wording)).toBeNull()
    expect(retireBlock(cat[3], wording)).toBe('Already retired')
  })

  it('validates a draft as the database does', () => {
    const d = { ...BLANK_DRAFT, key: 'support_phone', label: 'Phone', source: 'fixed' as const, fixed_value: '+1 800' }
    expect(validateDraft(d, cat, true).ok).toBe(true)
    expect(validateDraft({ ...d, key: 'Support-Phone' }, cat, true).ok).toBe(false)
    expect(validateDraft({ ...d, key: 'order' }, cat, true).ok).toBe(false)
    expect(validateDraft({ ...d, fixed_value: ' ' }, cat, true).ok).toBe(false)
    expect(validateDraft({ ...BLANK_DRAFT, key: 'x', label: 'X' }, cat, true).ok).toBe(false)
    expect(toPayload(d)).toMatchObject({ key: 'support_phone', fixed_value: '+1 800', sample: '+1 800' })
  })
})
