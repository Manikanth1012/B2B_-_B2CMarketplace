/* The business buyer's home dashboard (spec 18): the account's own figures,
   money in several currencies as a breakdown, a prioritised "needs attention"
   list and charts that are figures with data tables. CI has no Supabase keys,
   so the reads are mocked. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react'

const data = vi.hoisted(() => ({ book: null as unknown, orders: [] as unknown[], enquiries: [] as unknown[], ordersError: null as string | null }))

vi.mock('../../lib/supabase', () => ({
  supabase: {
    from: () => {
      const b: Record<string, unknown> = {}
      b.select = () => b
      b.order = async () => (data.ordersError ? { data: null, error: { message: data.ordersError } } : { data: data.orders, error: null })
      return b
    },
  },
}))
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({
    fmtIn: (n: number, c: string) => `${c} ${Number(n).toFixed(0)}`,
    book: { currencies: [{ code: 'USD', is_reporting: true }], rates: [] },
  }),
}))
vi.mock('../../lib/enterpriseRepo', () => ({ loadAccount: async () => data.book }))
vi.mock('../../lib/enquiryRepo', () => ({ loadEnquiries: async () => ({ enquiries: data.enquiries }) }))

import { EnterpriseDashboard } from './EnterpriseDashboard'

afterEach(cleanup)

const sub = (id: string, vertical: string, monthly: number, status = 'active', why: string | null = null) => ({
  id, account_id: 'A', product_id: null, name: `Sub ${id}`, seller: 'S', partner_id: null, vertical, quantity: 1, seats_used: 1,
  unit_price: monthly, unit: 'seat', monthly, cost_centre: null, started: '2026-01-01', renews: '2027-01-01', status,
  auto_renew: true, contract_ref: null, why_suspended: why, sort_order: 0,
})
const inv = (id: string, period: string, issued: string, total: number, currency: string, status: string) => ({
  market: 'KE', id, account_id: 'A', period, currency, kind: 'recurring', issued, due: issued, recurring: total, oneoff: 0,
  tax_rate: 0, tax: 0, total, status, paid_on: null, po_ref: null, note: null, sort_order: 0,
})

function seed() {
  data.book = {
    account: { id: 'ENT-2007', company: 'Harbourpoint', sites: 3, staff: 1200, terms: 'Net 30', currency: 'KES', fy_starts: '2026-04-01', budget_year: 10000000 },
    me: null, members: [{ id: 'U1', name: 'Wanjiru' }], roles: [], centres: [], policy: null,
    requisitions: [
      { id: 'R1', title: 'Gateways', raised_by: 'U1', raised_on: '2026-11-01', raised_at: '1 Nov', vertical: 'iot', need: 'finance', amount: 250000, currency: 'KES', state: 'pending', sort_order: 1 },
      { id: 'R2', title: 'Licences', raised_by: 'U1', raised_on: '2026-11-02', raised_at: '2 Nov', vertical: 'security', need: 'it', amount: 900, currency: 'USD', state: 'pending', sort_order: 2 },
      { id: 'R3', title: 'Done', raised_by: 'U1', raised_on: '2026-10-02', raised_at: '2 Oct', vertical: 'iot', need: 'none', amount: 1, currency: 'KES', state: 'approved', sort_order: 3 },
    ],
    lines: [],
    subscriptions: [sub('1', 'iot', 60000), sub('2', 'security', 20000), sub('3', 'device', 5000, 'suspended', 'Seller withdrew the product')],
    invoices: [
      inv('I1', 'Sep 2026', '2026-09-01', 80000, 'KES', 'paid'),
      inv('I2', 'Oct 2026', '2026-10-01', 85000, 'KES', 'overdue'),
      inv('I3', 'Nov 2026', '2026-11-01', 400, 'USD', 'open'),
    ],
    invoiceLines: [], currencies: ['KES', 'USD'], rates: [], credit: null, prices: [], rules: {}, preferences: [],
  }
  data.orders = [
    { order_ref: 'ORD-9', seller: 'Nimbus', total: 1000, currency: 'KES', placed_date: '2026-11-20', failed: true, stage: 0, stages: ['Placed', 'Live'] },
    { order_ref: 'ORD-8', seller: 'Kestrel', total: 50, currency: 'USD', placed_date: '2026-11-19', failed: false, stage: 0, stages: ['Placed', 'Live'] },
  ]
  data.enquiries = []
  data.ordersError = null
}

describe('EnterpriseDashboard', () => {
  it('shows four KPIs; money waiting in two currencies is a headline and a breakdown, not a sum', async () => {
    seed()
    render(<EnterpriseDashboard onNavigate={vi.fn()} />)
    const row = await screen.findByRole('group', { name: 'Account summary' })
    const cards = [...row.querySelectorAll('.kpi-card')]
    expect(cards).toHaveLength(4)
    const card = (label: string) => cards.find(c => c.querySelector('.kpi-card__label')?.textContent === label)!
    const approvals = card('Awaiting approval')
    expect(approvals.querySelector('.kpi-card__value')?.textContent).toBe('KES 250000')
    expect(within(approvals.querySelector('.kpi-card__breakdown') as HTMLElement).getByText('USD 900')).toBeTruthy()
    expect(approvals.textContent).not.toMatch(/250900/)
    const due = card('Invoices due')
    expect(due.querySelector('.kpi-card__value')?.textContent).toBe('KES 85000')
    expect(within(due.querySelector('.kpi-card__breakdown') as HTMLElement).getByText('USD 400')).toBeTruthy()
    expect(due.className).toContain('kpi-card--risk')
  })

  it('lists what needs attention, most urgent first, and each line navigates', async () => {
    seed()
    const go = vi.fn()
    render(<EnterpriseDashboard onNavigate={go} />)
    const list = await screen.findByRole('list', { name: 'Needs attention' })
    const titles = within(list).getAllByRole('listitem').map(li => li.querySelector('.attn__title')?.textContent ?? '')
    expect(titles[0]).toMatch(/Sub 3 has been suspended by the marketplace/)
    expect(titles[1]).toMatch(/1 invoice is overdue/)
    expect(titles[2]).toMatch(/1 order has failed/)
    expect(titles[3]).toMatch(/2 requests are waiting on an approver/)
    fireEvent.click(within(list).getByRole('button', { name: /See the subscription/ }))
    expect(go).toHaveBeenLastCalledWith('en-subs')
    fireEvent.click(within(list).getByRole('button', { name: /Open Billing/ }))
    expect(go).toHaveBeenLastCalledWith('en-billing')
    fireEvent.click(within(list).getByRole('button', { name: /Open approvals/ }))
    expect(go).toHaveBeenLastCalledWith('en-approvals')
  })

  it('draws spend by marketplace and invoices by period as figures with data tables', async () => {
    seed()
    render(<EnterpriseDashboard onNavigate={vi.fn()} />)
    await screen.findByRole('group', { name: 'Account summary' })
    const figures = [...document.querySelectorAll('figure.ui-chart')]
    const named = (name: string) => figures.find(f => f.querySelector('table caption')?.textContent === name)
    const spend = named('Monthly recurring spend by marketplace, in KES, ranked')!
    const invoiced = named('Invoice totals by period, in KES')!
    for (const f of [spend, invoiced]) {
      expect(f.querySelector('figcaption')).toBeTruthy()
      expect(f.querySelector('table.sr-only tbody tr')).toBeTruthy()
      expect(f.querySelectorAll('[tabindex="0"]')).toHaveLength(1)
    }
    /* Active subscriptions only, ranked. */
    expect([...spend.querySelectorAll('.ui-bars__label')].map(e => e.textContent)).toEqual(['IoT', 'Security'])
    /* Only the account's own currency is drawn; the USD invoice is said, not plotted. */
    expect([...invoiced.querySelectorAll('tbody th')].map(t => t.textContent)).toEqual(['Sep 2026', 'Oct 2026'])
    expect(screen.getByText(/1 invoice in other currencies not drawn/)).toBeTruthy()
    /* The old chart spread the year's spend over twelve invented months. */
    expect(screen.queryByText('Spend against budget')).toBeNull()
  })

  it('keeps the header actions and the marketplace tiles going where they went', async () => {
    seed()
    const go = vi.fn()
    render(<EnterpriseDashboard onNavigate={go} />)
    await screen.findByRole('group', { name: 'Account summary' })
    fireEvent.click(screen.getByRole('button', { name: /Approvals \(2\)/ }))
    expect(go).toHaveBeenLastCalledWith('en-approvals')
    fireEvent.click(screen.getByRole('button', { name: /Browse catalogue/ }))
    expect(go).toHaveBeenLastCalledWith('en-browse')
    fireEvent.click(screen.getByRole('button', { name: /Security Marketplace/ }))
    expect(go).toHaveBeenLastCalledWith('en-security')
    fireEvent.click(screen.getByRole('button', { name: 'All orders' }))
    expect(go).toHaveBeenLastCalledWith('en-orders')
  })

  it('adds only home-currency invoices to the budget and says what it left out', async () => {
    seed()
    render(<EnterpriseDashboard onNavigate={vi.fn()} />)
    const row = await screen.findByRole('group', { name: 'Account summary' })
    const budget = [...row.querySelectorAll('.kpi-card')].find(c => c.querySelector('.kpi-card__label')?.textContent === 'Budget used')!
    /* KES 80,000 + 85,000 of a 10,000,000 budget; the USD 400 invoice is named, not added. */
    expect(budget.querySelector('.kpi-card__value')?.textContent).toBe('1.7%')
    expect(budget.querySelector('.kpi-card__unit')?.textContent).toBe('% of budget')
    expect(budget.className).not.toContain('kpi-card--money')
    expect(budget.textContent).toMatch(/excludes USD 400/)
  })

  it('shows "Couldn’t load" rather than "Nothing unpaid" when the invoices did not load, and says the orders did not', async () => {
    seed()
    ;(data.book as Record<string, unknown>).invoices = []
    ;(data.book as Record<string, unknown>).loadError = 'Some of this did not load (invoices: permission denied).'
    data.ordersError = 'timeout'
    render(<EnterpriseDashboard onNavigate={vi.fn()} />)
    const row = await screen.findByRole('group', { name: 'Account summary' })
    const card = (label: string) => [...row.querySelectorAll('.kpi-card')].find(c => c.querySelector('.kpi-card__label')?.textContent === label)!
    expect(card('Invoices due').querySelector('.kpi-card__value')?.textContent).toBe("Couldn't load")
    expect(card('Invoices due').textContent).not.toMatch(/Nothing unpaid/)
    expect(card('Budget used').querySelector('.kpi-card__value')?.textContent).toBe("Couldn't load")
    /* Requisitions loaded, so that card still counts. */
    expect(card('Awaiting approval').querySelector('.kpi-card__value')?.textContent).toBe('KES 250000')
    expect(screen.getByText('Some of your account did not load')).toBeTruthy()
    expect(await screen.findByText(/Your orders did not load \(timeout\)/)).toBeTruthy()
    const list = screen.getByRole('list', { name: 'Needs attention' })
    expect(within(list).getByText("Couldn't check invoices")).toBeTruthy()
    expect(within(list).getByText("Couldn't check orders")).toBeTruthy()
  })

  it('tells two invoices in one period apart by their kind', async () => {
    seed()
    const book = data.book as { invoices: unknown[] }
    book.invoices.push({ ...(book.invoices[1] as object), id: 'I2b', kind: 'oneoff', total: 3000, issued: '2026-10-05', status: 'open' })
    render(<EnterpriseDashboard onNavigate={vi.fn()} />)
    await screen.findByRole('group', { name: 'Account summary' })
    const invoiced = [...document.querySelectorAll('figure.ui-chart')].find(f => f.querySelector('table caption')?.textContent === 'Invoice totals by period, in KES')!
    const labels = [...invoiced.querySelectorAll('tbody th')].map(t => t.textContent)
    expect(labels).toEqual(['Sep 2026', 'Oct 2026 (recurring)', 'Oct 2026 (one-off)'])
  })

  it('names the suspended subscription on its button', async () => {
    seed()
    render(<EnterpriseDashboard onNavigate={vi.fn()} />)
    const list = await screen.findByRole('list', { name: 'Needs attention' })
    expect(within(list).getByRole('button', { name: /^See the subscription\W+Sub 3$/ })).toBeTruthy()
  })
})
