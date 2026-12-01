// Spec 20 on Bill Templates: the Sections tab (edit drawer, mandatory with
// "Add to the N templates", audience refusal, order), the Bill adverts tab
// (add, pause, preview), and both tabs without migration 20261128200000.
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { chooseOption } from '../ui/Dropdown.testing'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/MarketContext', () => ({ useMarket: () => ({ fmtIn: (n: number) => String(n) }) }))
vi.mock('../../lib/einvoiceRepo', () => ({ loadClearanceBook: async () => ({ regimes: [], docs: [] }), clearDocument: vi.fn() }))
const repo = vi.hoisted(() => ({
  load: vi.fn(), saveSection: vi.fn(), move: vi.fn(), saveAdvert: vi.fn(), setEnabled: vi.fn(),
}))
vi.mock('../../lib/billTemplateRepo', () => ({
  loadBillTemplates: () => repo.load(),
  saveBillSection: (a: unknown) => repo.saveSection(a),
  moveBillSection: (id: string, dir: number) => repo.move(id, dir),
  saveBillAdvert: (a: unknown) => repo.saveAdvert(a),
  setBillAdvertEnabled: (id: string, on: boolean) => repo.setEnabled(id, on),
  saveTemplate: vi.fn(), duplicateTemplate: vi.fn(), deleteTemplate: vi.fn(), assignTemplate: vi.fn(),
  removeOverride: vi.fn(), saveIssuer: vi.fn(), addCustomSection: vi.fn(), removeCustomSection: vi.fn(),
}))

import { OperatorBillTemplates } from './OperatorBillTemplates'
import type { BillTemplateBook } from '../../lib/billTemplateRepo'
import type { Section, Template, TemplateSection, BillAdvert, AdvertBanner } from '../../lib/billTemplate'
import { isoDay } from './shared'

const all = ['consumer', 'enterprise', 'partner'] as const
const sec = (id: string, label: string, sort_order: number, over: Partial<Section> = {}): Section => ({
  id, label, note: `${label} note`, locked: false, rule: 'optional', audiences: [...all], sort_order, anchor: null, ...over,
})
const SECTIONS: Section[] = [
  sec('masthead', 'Masthead and logos', 1, { locked: true, rule: 'statutory', anchor: 'top' }),
  sec('parties', 'Billed to and bill from', 2, { locked: true, rule: 'statutory', anchor: 'top' }),
  sec('tax', 'Taxation breakdown', 3, { locked: true, rule: 'statutory' }),
  sec('summary', 'Summary and total', 4, { locked: true, rule: 'statutory' }),
  sec('support', 'Support and contact', 5),
  sec('advert', 'Advertisement or banner', 6, { audiences: ['consumer'] }),
  sec('terms', 'Terms and conditions', 7),
]
const tpl = (id: string, name: string, audience: Template['audience']): Template => ({
  id, name, audience, doc_title: 'Bill', accent: '#000000', note: '', system: true, numbering: 'B-{SEQ}',
  next_seq: 1, date_format: 'DD MMM YYYY', tax_label: 'Tax', rounding: '', language: 'English', logo: true,
  show_order_lines: true, remittance: '', footer: '', updated_by: null, updated_on: null, sort_order: 1,
})
const TEMPLATES = [tpl('BT-CON', 'Consumer standard', 'consumer'), tpl('BT-ENT', 'Enterprise consolidated', 'enterprise'),
  tpl('BT-PTR', 'Seller self-billing', 'partner')]
const law = ['masthead', 'parties', 'tax', 'summary']
const on = (t: string, ids: string[]): TemplateSection[] => ids.map((section_id, i) => ({ template_id: t, section_id, sort_order: i + 1 }))
const CHOSEN = [...on('BT-CON', [...law, 'support', 'advert']), ...on('BT-ENT', [...law, 'support']), ...on('BT-PTR', law)]

const today = isoDay(new Date())
const BANNERS: AdvertBanner[] = [
  { id: 'bn-1', name: 'Second line', title: 'Add a second line', subtitle: null, cta: 'See', accent: null,
    image_url: 'https://example.invalid/1.png', alt: 'Two phones', status: 'live', starts_at: null, ends_at: null },
  { id: 'bn-2', name: 'Handset cover', title: 'Cover your handset', subtitle: null, cta: 'See', accent: null,
    image_url: null, alt: null, status: 'live', starts_at: null, ends_at: null },
]
const ADVERTS: BillAdvert[] = [
  { id: 'BAD-1', banner_id: 'bn-1', market: null, audience: 'consumer', starts_on: '2026-01-01', ends_on: null,
    priority: 60, enabled: true, note: '', created_by: null, created_on: null, edited_by: null, edited_on: null },
]

const book = (over: Partial<BillTemplateBook> = {}): BillTemplateBook => ({
  sections: SECTIONS, templates: TEMPLATES, chosen: CHOSEN, assignments: [], issuers: [], issuer: null,
  samples: { consumer: null, enterprise: null, partner: null },
  rulesReady: true, adverts: ADVERTS, advertsState: 'ready', banners: BANNERS, markets: ['IN', 'KE'], ...over,
})

beforeEach(() => {
  repo.load.mockResolvedValue(book())
  repo.saveSection.mockResolvedValue({ ok: true, note: 'Saved', added: [] })
  repo.move.mockResolvedValue({ ok: true, note: 'Order saved' })
  repo.saveAdvert.mockResolvedValue({ ok: true, id: 'BAD-2', note: 'Placement added.' })
  repo.setEnabled.mockResolvedValue({ ok: true, note: 'Placement paused.' })
})
afterEach(() => { cleanup(); vi.clearAllMocks() })

const openTab = async (user: ReturnType<typeof userEvent.setup>, name: string) => {
  await user.click(await screen.findByRole('tab', { name }))
  const panel = screen.getByRole('tabpanel')
  expect(panel.getAttribute('aria-labelledby')).toBe(screen.getByRole('tab', { name }).id)
  return panel
}
const rowOf = (text: string) => screen.getByText(text, { selector: 'div' }).closest('tr')!

describe('Sections tab', () => {
  it('lists every section with its rule, audiences, users and order', async () => {
    const user = userEvent.setup()
    render(<OperatorBillTemplates />)
    await openTab(user, 'Sections')
    expect(within(rowOf('Taxation breakdown')).getByText('Required by law')).toBeTruthy()
    expect(within(rowOf('Support and contact')).getByText('Optional')).toBeTruthy()
    expect(within(rowOf('Advertisement or banner')).getByText('Consumer')).toBeTruthy()
    expect(within(rowOf('Support and contact')).getByText('Consumer standard, Enterprise consolidated')).toBeTruthy()
    expect(screen.getByText(/Section kinds are code, not configuration/)).toBeTruthy()
  })

  it('keeps a statutory rule and its audiences fixed, but lets its label change', async () => {
    const user = userEvent.setup()
    render(<OperatorBillTemplates />)
    await openTab(user, 'Sections')
    await user.click(within(rowOf('Taxation breakdown')).getByRole('button', { name: /Edit/ }))
    const drawer = screen.getByRole('dialog', { name: 'Edit Taxation breakdown' })
    expect(within(drawer).queryByRole('combobox', { name: 'Rule' })).toBeNull()
    expect(within(drawer).getByText('Required by law')).toBeTruthy()
    for (const s of within(drawer).getAllByRole('switch')) expect((s as HTMLButtonElement).disabled).toBe(true)
    const label = within(drawer).getByRole('textbox', { name: /Label/ })
    await user.clear(label)
    await user.type(label, 'Tax breakdown')
    await user.click(within(drawer).getByRole('button', { name: 'Save section' }))
    expect(repo.saveSection).toHaveBeenCalledWith({
      id: 'tax', addToTemplates: false,
      edit: { label: 'Tax breakdown', note: 'Taxation breakdown note', rule: 'statutory', audiences: [...all] },
    })
  })

  it('making a section mandatory lists the templates that lack it and adds it to them', async () => {
    repo.saveSection.mockResolvedValue({ ok: true, note: 'Saved', added: ['Seller self-billing'] })
    const user = userEvent.setup()
    render(<OperatorBillTemplates />)
    await openTab(user, 'Sections')
    await user.click(within(rowOf('Support and contact')).getByRole('button', { name: /Edit/ }))
    const drawer = screen.getByRole('dialog', { name: 'Edit Support and contact' })
    chooseOption(within(drawer).getByRole('combobox', { name: 'Rule' }), 'mandatory')
    expect(await within(drawer).findByText('1 template does not carry Support and contact')).toBeTruthy()
    expect(within(drawer).getByText('Seller self-billing')).toBeTruthy()

    await user.click(within(drawer).getByRole('button', { name: 'Save section' }))
    expect(repo.saveSection).not.toHaveBeenCalled()
    await user.click(within(drawer).getByRole('button', { name: 'Add to the 1 template' }))
    expect(repo.saveSection).toHaveBeenCalledWith(expect.objectContaining({
      id: 'support', addToTemplates: true, edit: expect.objectContaining({ rule: 'mandatory' }),
    }))
    await vi.waitFor(() => expect(screen.queryByRole('dialog')).toBeNull())
    expect(repo.load).toHaveBeenCalledTimes(2)
  })

  it('refuses taking away an audience that templates of that audience use, naming them', async () => {
    const user = userEvent.setup()
    render(<OperatorBillTemplates />)
    await openTab(user, 'Sections')
    await user.click(within(rowOf('Support and contact')).getByRole('button', { name: /Edit/ }))
    const drawer = screen.getByRole('dialog', { name: 'Edit Support and contact' })
    await user.click(within(drawer).getByRole('switch', { name: 'Enterprise' }))
    expect(within(drawer).getByRole('alert').textContent).toMatch(/cannot stop being offered to enterprise.*Enterprise consolidated/)
    expect((within(drawer).getByRole('button', { name: 'Save section' }) as HTMLButtonElement).disabled).toBe(true)
  })

  it('moves a section with keyboard-operable Up and Down buttons', async () => {
    const user = userEvent.setup()
    render(<OperatorBillTemplates />)
    await openTab(user, 'Sections')
    const up = screen.getByRole('button', { name: 'Move Advertisement or banner up' })
    up.focus()
    await user.keyboard('{Enter}')
    expect(repo.move).toHaveBeenCalledWith('advert', -1)
    /* Focus stays on the arrow after the reload, so a second press works. */
    await vi.waitFor(() => expect(repo.load).toHaveBeenCalledTimes(2))
    await vi.waitFor(() =>
      expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Move Advertisement or banner up' })))
    await user.keyboard('{Enter}')
    expect(repo.move).toHaveBeenCalledTimes(2)

    /* Nothing moves past the top blocks: refused, but still focusable. */
    const tax = screen.getByRole('button', { name: 'Move Taxation breakdown up' }) as HTMLButtonElement
    expect(tax.getAttribute('aria-disabled')).toBe('true')
    expect(tax.disabled).toBe(false)
    tax.focus()
    await user.keyboard('{Enter}')
    expect(repo.move).toHaveBeenCalledTimes(2)
    expect(document.activeElement).toBe(tax)
  })
})

describe('Bill adverts tab', () => {
  it('lists placements with thumbnail and alt text, and previews the pick', async () => {
    const user = userEvent.setup()
    render(<OperatorBillTemplates />)
    await openTab(user, 'Bill adverts')
    const row = rowOf('Second line')
    expect(within(row).getByRole('img', { name: 'Two phones' })).toBeTruthy()
    expect(within(row).getByText('Alt text: Two phones')).toBeTruthy()
    expect(within(row).getByText('All markets')).toBeTruthy()
    expect(within(row).getByText('Running')).toBeTruthy()
    expect(screen.getByTestId('advert-preview').textContent).toMatch(/market IN, audience consumer would carry Second line/)

    chooseOption(screen.getByRole('combobox', { name: 'Audience' }), 'partner')
    expect(screen.getByTestId('advert-preview').textContent).toMatch(/would carry no advert: a seller statement never carries an offer/)
  })

  it('adds a placement', async () => {
    const user = userEvent.setup()
    render(<OperatorBillTemplates />)
    await openTab(user, 'Bill adverts')
    await user.click(screen.getByRole('button', { name: /Add placement/ }))
    const drawer = screen.getByRole('dialog', { name: 'Add placement' })
    const save = within(drawer).getByRole('button', { name: 'Add placement' }) as HTMLButtonElement
    expect(save.disabled).toBe(true)
    chooseOption(within(drawer).getByRole('combobox', { name: /Storefront banner/ }), 'bn-2')
    chooseOption(within(drawer).getByRole('combobox', { name: 'Market' }), 'KE')
    chooseOption(within(drawer).getByRole('combobox', { name: /Audience/ }), 'enterprise')
    expect(within(drawer).getByText(/some contracts forbid it/)).toBeTruthy()
    await user.click(save)
    expect(repo.saveAdvert).toHaveBeenCalledWith({
      id: null,
      draft: { banner_id: 'bn-2', market: 'KE', audience: 'enterprise', starts_on: today, ends_on: null, priority: 50, note: '' },
    })
  })

  it('pauses instead of deleting', async () => {
    const user = userEvent.setup()
    render(<OperatorBillTemplates />)
    await openTab(user, 'Bill adverts')
    const row = rowOf('Second line')
    expect(within(row).queryByRole('button', { name: /Delete/ })).toBeNull()
    await user.click(within(row).getByRole('button', { name: /Pause/ }))
    expect(repo.setEnabled).toHaveBeenCalledWith('BAD-1', false)
  })

  it('shows a paused placement as paused, with Resume', async () => {
    repo.load.mockResolvedValue(book({ adverts: [{ ...ADVERTS[0], enabled: false }] }))
    const user = userEvent.setup()
    render(<OperatorBillTemplates />)
    await openTab(user, 'Bill adverts')
    const row = rowOf('Second line')
    expect(within(row).getByText('Paused')).toBeTruthy()
    await user.click(within(row).getByRole('button', { name: /Resume/ }))
    expect(repo.setEnabled).toHaveBeenCalledWith('BAD-1', true)
    expect(screen.getByTestId('advert-preview').textContent).toMatch(/would carry no advert/)
  })
})

describe('without migration 20261128200000', () => {
  it('both tabs say so calmly and the rest of the page keeps working', async () => {
    repo.load.mockResolvedValue(book({
      sections: SECTIONS.map(({ rule: _r, ...s }) => s), rulesReady: false, adverts: [], advertsState: 'missing',
    }))
    const user = userEvent.setup()
    render(<OperatorBillTemplates />)
    expect((await screen.findAllByText('Consumer standard')).length).toBeGreaterThan(0)

    const sections = await openTab(user, 'Sections')
    expect(within(sections).getByText(/Section rules arrive with migration 20261128200000/)).toBeTruthy()
    expect(within(sections).queryByRole('table')).toBeNull()

    const adverts = await openTab(user, 'Bill adverts')
    expect(within(adverts).getByText(/Bill adverts arrive with migration 20261128200000/)).toBeTruthy()
    expect(within(adverts).queryByRole('button', { name: /Add placement/ })).toBeNull()

    await openTab(user, 'Templates')
    expect(screen.getAllByText('Enterprise consolidated').length).toBeGreaterThan(0)
  })
})
