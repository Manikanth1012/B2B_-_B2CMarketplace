import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
const h = vi.hoisted(() => ({ cfg: vi.fn(), steps: vi.fn(), cat: vi.fn(), save: vi.fn(), retire: vi.fn() }))
vi.mock('../../lib/notificationRepo', async orig => ({
  ...(await orig<object>()),
  loadConfiguration: () => h.cfg(),
  loadPlaceholders: () => h.cat(),
  savePlaceholder: (...a: unknown[]) => h.save(...a),
  retirePlaceholder: (...a: unknown[]) => h.retire(...a),
}))
vi.mock('../../lib/remindersRepo', () => ({ loadSteps: () => h.steps() }))

import { OperatorNotifications } from './OperatorNotifications'
import { fallbackCatalogue } from '../../lib/notifications'
import type { Placeholder } from '../../lib/placeholders'

const ph = (over: Partial<Placeholder> & { key: string }): Placeholder => ({
  label: over.key, description: '', source: 'event', fixed_value: null, format: 'text', sample: 'x', events: [],
  personal: 'none', retired_at: null, updated_by: null, updated_at: null, ...over,
})
const catalogue = {
  placeholders: [
    ph({ key: 'order', label: 'Order', events: ['order.placed'], sample: 'ORD-1' }),
    ph({ key: 'link', label: 'Link', format: 'link', sample: 'https://x.test' }),
    ph({ key: 'recipient', label: 'Recipient', source: 'recipient', personal: 'pii', sample: 'Rajesh' }),
    ph({ key: 'support_email', label: 'Support email', source: 'fixed', fixed_value: 'help@x.test', sample: 'help@x.test' }),
  ],
  missing: false, error: null,
}
const book = {
  kinds: [{ id: 'inapp', label: 'In-app', max_chars: null, needs: 'none', note: '', sort_order: 1 }],
  events: [
    { id: 'order.placed', label: 'Order placed', description: '', personas: ['consumer'], category: 'Orders', sort_order: 1, anchor: null },
    { id: 'partner.golive', label: 'A seller goes live', description: '', personas: ['partner'], category: 'Onboarding', sort_order: 2, anchor: null },
  ],
  rules: [
    { id: 'NR-A', persona: 'consumer', event_id: 'order.placed', name: 'Order placed', audience: 'Everyone', kinds: ['inapp'],
      throttle: 'Every time', severity: 'normal', enabled: true, mandatory: false, why: 'y', last_sent: null, sort_order: 1 },
    { id: 'NR-B', persona: 'partner', event_id: 'partner.golive', name: 'Seller live', audience: 'Everyone', kinds: ['inapp'],
      throttle: 'Every time', severity: 'normal', enabled: true, mandatory: false, why: 'y', last_sent: null, sort_order: 2 },
  ],
  templates: [
    { id: 'T-A', rule_id: 'NR-A', kind_id: 'inapp', subject: 'Order {order}', body: 'See {link}', edited_by: null, edited_on: null },
    { id: 'T-B', rule_id: 'NR-B', kind_id: 'inapp', subject: 'You are live', body: 'Order {order} {link}', edited_by: null, edited_on: null },
  ],
  preferences: [], log: [], gateways: [], recipients: [], integrations: [], rates: [], tests: [],
}

const open = async (cat: unknown = catalogue) => {
  h.cfg.mockResolvedValue(book)
  h.steps.mockResolvedValue({ ok: true, value: [] })
  h.cat.mockResolvedValue(cat)
  const user = userEvent.setup()
  render(<OperatorNotifications />)
  return user
}
const goTo = async (user: ReturnType<typeof userEvent.setup>, tab: string) =>
  user.click(await screen.findByRole('tab', { name: tab }))

afterEach(() => { cleanup(); vi.clearAllMocks() })

describe('Notifications > Placeholders', () => {
  it('lists the catalogue with events, personal data and samples', async () => {
    const user = await open()
    await goTo(user, 'Placeholders')
    expect(await screen.findByText('{order}', { selector: 'strong' })).toBeTruthy()
    expect(screen.getByText('Order placed', { selector: '.status-badge' })).toBeTruthy()
    expect(screen.getByText('Contains personal data')).toBeTruthy()
    expect(screen.getAllByText('Every event').length).toBeGreaterThan(0)
    expect(screen.getByText('help@x.test', { selector: 'td' })).toBeTruthy()
  })

  it('refuses retiring a key that live wording uses, saying where; retires an unused one after asking', async () => {
    const user = await open()
    await goTo(user, 'Placeholders')
    await screen.findByText('{order}', { selector: 'strong' })
    const orderRow = screen.getByText('{order}', { selector: 'strong' }).closest('tr') as HTMLElement
    const retireOrder = within(orderRow).getByRole('button', { name: /Retire/ }) as HTMLButtonElement
    expect(retireOrder.disabled).toBe(true)
    expect(retireOrder.title).toMatch(/Used by Order placed \(inapp\); Seller live \(inapp\)/)

    const row = screen.getByText('{support_email}', { selector: 'strong' }).closest('tr') as HTMLElement
    h.retire.mockResolvedValue({ ok: true, note: '{support_email} retired.' })
    await user.click(within(row).getByRole('button', { name: /Retire/ }))
    const dialog = await screen.findByRole('dialog')
    expect(h.retire).not.toHaveBeenCalled()
    /* A fixed key says what stops being filled in, and a reason is required. */
    expect(within(dialog).getByText('A fixed value stops being filled in')).toBeTruthy()
    const go = within(dialog).getByRole('button', { name: 'Retire' }) as HTMLButtonElement
    expect(go.disabled).toBe(true)
    fireEvent.change(within(dialog).getByLabelText(/^Why is it being retired/), { target: { value: 'Replaced by the help centre link' } })
    await user.click(go)
    await waitFor(() => expect(h.retire).toHaveBeenCalledWith('support_email', 'Replaced by the help centre link'))
  })

  it('is read only when the catalogue failed to load, as before the migration', async () => {
    const user = await open({ placeholders: fallbackCatalogue(), missing: false, error: 'boom' })
    await goTo(user, 'Placeholders')
    expect(await screen.findByText('The catalogue did not load')).toBeTruthy()
    expect(screen.queryByRole('button', { name: /Add placeholder/ })).toBeNull()
    expect(screen.queryByRole('button', { name: /^Edit/ })).toBeNull()
  })

  it('adds a placeholder, and refuses a bad key before it reaches the database', async () => {
    h.save.mockResolvedValue({ ok: true, note: '{support_phone} saved.' })
    const user = await open()
    await goTo(user, 'Placeholders')
    await user.click(await screen.findByRole('button', { name: /Add placeholder/ }))
    const drawer = await screen.findByRole('dialog')
    fireEvent.change(within(drawer).getByLabelText(/^Key/), { target: { value: 'Support Phone' } })
    fireEvent.change(within(drawer).getByLabelText(/^Label/), { target: { value: 'Support phone' } })
    expect(within(drawer).getByText(/for example support_email/)).toBeTruthy()
    expect((within(drawer).getByRole('button', { name: 'Save' }) as HTMLButtonElement).disabled).toBe(true)
    fireEvent.change(within(drawer).getByLabelText(/^Key/), { target: { value: 'support_phone' } })
    fireEvent.change(within(drawer).getByLabelText(/^Sample/), { target: { value: '+1 800 555 0100' } })
    await user.click(within(drawer).getByRole('button', { name: 'Save' }))
    await waitFor(() => expect(h.save).toHaveBeenCalledWith(expect.objectContaining({ key: 'support_phone', sample: '+1 800 555 0100' })))
  })

  it('edits a key without letting its name change', async () => {
    const user = await open()
    await goTo(user, 'Placeholders')
    const row = (await screen.findByText('{link}', { selector: 'strong' })).closest('tr') as HTMLElement
    await user.click(within(row).getByRole('button', { name: /Edit/ }))
    const drawer = await screen.findByRole('dialog')
    expect((within(drawer).getByLabelText(/^Key/) as HTMLInputElement).disabled).toBe(true)
  })
})

describe('The template editor and the catalogue', () => {
  it('offers only the keys the rule\'s event provides, and warns about one it does not', async () => {
    const user = await open()
    await goTo(user, 'Wording')
    await user.click(await screen.findByRole('button', { name: /Edit Seller live/ }))
    const modal = await screen.findByRole('dialog')
    const picker = within(modal).getAllByRole('button').map(b => b.textContent)
    expect(picker).toContain('{link}')
    expect(picker).toContain('{support_email}')
    expect(picker).not.toContain('{order}')
    expect(within(modal).getByText(/\{order\} is not provided by 'A seller goes live'; it would be sent as written/)).toBeTruthy()
    expect((within(modal).getByRole('button', { name: 'Save' }) as HTMLButtonElement).disabled).toBe(false)
  })

  it('refuses a key that is in no catalogue row', async () => {
    const user = await open()
    await goTo(user, 'Wording')
    await user.click(await screen.findByRole('button', { name: /Edit Order placed/ }))
    const modal = await screen.findByRole('dialog')
    fireEvent.change(within(modal).getByLabelText(/^Body/), { target: { value: 'Hi {nickname}' } })
    expect(within(modal).getByText(/Nothing fills in \{nickname\}/)).toBeTruthy()
    expect((within(modal).getByRole('button', { name: 'Save' }) as HTMLButtonElement).disabled).toBe(true)
  })
})

describe('Before the migration', () => {
  it('falls back to today\'s keys, read only, with a notice', async () => {
    const user = await open({ placeholders: fallbackCatalogue(), missing: true, error: null })
    await goTo(user, 'Placeholders')
    expect(await screen.findByText('Placeholders are not managed here yet')).toBeTruthy()
    expect(screen.queryByRole('button', { name: /Add placeholder/ })).toBeNull()
    expect(screen.getByText('{days_left}')).toBeTruthy()
    await goTo(user, 'Wording')
    await user.click(await screen.findByRole('button', { name: /Edit Seller live/ }))
    const modal = await screen.findByRole('dialog')
    const picker = within(modal).getAllByRole('button').map(b => b.textContent)
    expect(picker).toContain('{order}')
    expect(picker).toContain('{items}')
  })
})
