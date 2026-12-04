/* The operator's home dashboard (spec 18): the four headline figures, the
   prioritised "needs attention" list and the marketplace charts. CI has no
   Supabase keys, so the client is a stand-in that answers per table. */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react'

const db = vi.hoisted(() => ({ tables: {} as Record<string, unknown>, updateError: null as string | null }))

vi.mock('../../lib/supabase', () => {
  const builder = (table: string) => {
    const result = () => {
      const v = db.tables[table]
      return v instanceof Error ? { data: null, error: { message: v.message } } : { data: v ?? [], error: null }
    }
    const b: Record<string, unknown> = {}
    let updating = false
    for (const m of ['select', 'eq', 'in', 'order']) b[m] = () => b
    b.update = () => { updating = true; return b }
    b.maybeSingle = async () => result()
    b.then = (ok: (r: unknown) => unknown, bad?: (e: unknown) => unknown) =>
      Promise.resolve(updating ? { data: null, error: db.updateError ? { message: db.updateError } : null } : result()).then(ok, bad)
    return b
  }
  return { supabase: { from: builder } }
})
vi.mock('../../lib/MarketContext', () => ({
  useMarket: () => ({
    fmtIn: (n: number, c: string) => `${c} ${Number(n).toFixed(0)}`,
    book: { currencies: [{ code: 'USD', is_reporting: true }], rates: [] },
  }),
}))
const due = vi.hoisted(() => ({ rows: [] as unknown[], error: null as string | null }))
vi.mock('../../lib/refundDueRepo', () => ({ loadRefundsDue: async () => ({ rows: due.rows, error: due.error }) }))
const toasts = vi.hoisted(() => ({ fn: vi.fn() }))
vi.mock('./shared', async orig => ({ ...(await orig<typeof import('./shared')>()), toast: (...a: unknown[]) => toasts.fn(...a) }))

import { OperatorDashboard } from './OperatorDashboard'

afterEach(cleanup)

const PROFILE = {
  id: 'op', operator_name: 'Aventa', currency: 'USD', gmv: 420000, commission: 50400, commission_rate: 12,
  active_partners: 18, pending_applications: 2, open_tickets: 9, sla_breaches: 2, settlement_due: 2,
  total_orders: 1300, refund_requests: 3, dunning_cases: 4, churn_risk: 0, avg_order_value: 323,
  take_rate: 12, forecast_gmv: 450000, forecast_commission: 54000, forecast_accuracy: 6, updated_at: '',
}

function seed() {
  db.tables = {
    operator_profile: PROFILE,
    support_tickets: [{ id: 'T-1', subject: 'Router offline', priority: 'high', status: 'open', owner: 'Asha', breached: true }],
    settlement_statements: [
      { id: 'S-1', partner_name: 'Nimbus Sensors', period: 'Oct 2026', gross: 1000, net: 880, currency: 'USD', status: 'pending' },
      { id: 'S-2', partner_name: 'Kestrel Devices', period: 'Oct 2026', gross: 200000, net: 176000, currency: 'INR', status: 'pending' },
    ],
    operator_monthly: [
      { id: 'M1', month: 'Aug 2026', gross: 120000, commission: 1, orders: 400, aggregated: true, sort_order: 1 },
      { id: 'M2', month: 'Sep 2026', gross: 140000, commission: 1, orders: 450, aggregated: false, sort_order: 2 },
    ],
    operator_vertical_stats: [
      { category_id: 'consumer', orders: 900, gross: 90000, commission: 9000, sort_order: 1 },
      { category_id: 'iot', orders: 120, gross: 210000, commission: 25200, sort_order: 2 },
    ],
    categories: [
      { id: 'consumer', name: 'Consumer Marketplace', sort_order: 1 },
      { id: 'iot', name: 'IoT Marketplace', sort_order: 2 },
    ],
    operator_listings: [{ id: 'L-1', product_id: 'P-9', status: 'pending' }],
    partners: [{ id: 'PTR-1', status: 'review' }],
    orders: [{ id: 'O-1', order_ref: 'ORD-1', total: 500, currency: 'AED' }],
  }
  db.updateError = null
  due.error = null
  toasts.fn.mockReset()
  due.rows = [{ id: 'PA-1', reference: 'PAY-1', amount: 10, currency: 'KES', provider: null, gateway_ref: null, instrument: null, reason: 'x', decided_at: null }]
}

describe('OperatorDashboard', () => {
  it('leads with four KPI cards, money in several currencies as a breakdown', async () => {
    seed()
    render(<OperatorDashboard onNavigate={vi.fn()} />)
    const row = await screen.findByRole('group', { name: 'Marketplace summary' })
    const cards = row.querySelectorAll('.kpi-card')
    expect(cards).toHaveLength(4)
    /* Settlements: nominal ranking (no rates loaded) puts INR first; USD is listed under it, never added. */
    const settle = [...cards].find(c => c.textContent?.includes('Settlements awaiting approval'))!
    expect(settle.querySelector('.kpi-card__value')?.textContent).toBe('INR 176000')
    const breakdown = settle.querySelector('.kpi-card__breakdown')!
    expect(within(breakdown as HTMLElement).getByText('USD')).toBeTruthy()
    expect(within(breakdown as HTMLElement).getByText('USD 880')).toBeTruthy()
    expect(settle.textContent).not.toMatch(/176880/)
    /* The held-orders card reads the orders table, not an invented figure. */
    const heldCard = [...cards].find(c => c.textContent?.includes('Held for fraud review'))!
    expect(heldCard.querySelector('.kpi-card__value')?.textContent).toBe('1')
    expect(heldCard.className).toContain('kpi-card--risk')
  })

  it('lists what needs attention, most urgent first, and each line goes to its screen', async () => {
    seed()
    const go = vi.fn()
    render(<OperatorDashboard onNavigate={go} />)
    const list = await screen.findByRole('list', { name: 'Needs attention' })
    const titles = within(list).getAllByRole('listitem').map(li => li.querySelector('.attn__title')?.textContent ?? '')
    expect(titles[0]).toMatch(/2 tickets are past the SLA/)
    expect(titles[1]).toMatch(/1 order is held for a fraud review/)
    expect(titles[2]).toMatch(/1 payment is to be refunded at the provider/)
    expect(titles.some(t => /4 accounts are in collections/.test(t))).toBe(true)
    /* Churn risk is zero, so it is not listed. */
    expect(titles.some(t => /churn/.test(t))).toBe(false)

    fireEvent.click(within(list).getByRole('button', { name: /Open Risk/ }))
    expect(go).toHaveBeenLastCalledWith('op-risk', undefined)
    fireEvent.click(within(list).getByRole('button', { name: /Open Orders/ }))
    expect(go).toHaveBeenLastCalledWith('op-orders', undefined)
    fireEvent.click(within(list).getByRole('button', { name: /Review the first listing/ }))
    expect(go).toHaveBeenLastCalledWith('op-catalogue', { focus: 'P-9' })
    fireEvent.click(within(list).getByRole('button', { name: /Open Tickets & SLA/ }))
    expect(go).toHaveBeenLastCalledWith('op-tickets', undefined)
  })

  it('draws orders and gross value as two charts and commission as a ranked bar, each a figure with a data table', async () => {
    seed()
    render(<OperatorDashboard onNavigate={vi.fn()} />)
    await screen.findByRole('group', { name: 'Marketplace summary' })
    const figures = [...document.querySelectorAll('figure.ui-chart')]
    const named = (name: string) => figures.find(f => f.querySelector('table caption')?.textContent === name)
    const orders = named('Orders by marketplace')!
    const gross = named('Gross value by marketplace, in USD')!
    const commission = named('Commission by marketplace, in USD, ranked')!
    for (const f of [orders, gross, commission]) {
      expect(f.querySelector('figcaption')).toBeTruthy()
      expect(f.querySelector('table.sr-only tbody tr')).toBeTruthy()
      /* One tab stop into the marks. */
      expect(f.querySelectorAll('[tabindex="0"]')).toHaveLength(1)
    }
    /* Commission is ranked, largest first, with its share. */
    expect([...commission.querySelectorAll('.ui-bars__label')].map(e => e.textContent)).toEqual(['IoT', 'Consumer'])
    expect(commission.querySelector('.ui-bars__share')?.textContent).toBe('74%')
    /* The same marketplace takes the same colour on both column charts. */
    const colourOf = (f: Element) => (f.querySelector('.ui-chart__bar') as HTMLElement).style.background
    expect(colourOf(orders)).toBe(colourOf(gross))
  })

  it('keeps the KPI links and the quick actions going where they went', async () => {
    seed()
    const go = vi.fn()
    render(<OperatorDashboard onNavigate={go} />)
    await screen.findByRole('group', { name: 'Marketplace summary' })
    fireEvent.click(screen.getByRole('button', { name: /Settlement Runs for the statements/ }))
    expect(go).toHaveBeenLastCalledWith('op-settlement', undefined)
    const quick = screen.getByRole('navigation', { name: 'Quick actions' })
    fireEvent.click(within(quick).getByRole('button', { name: /Partners/ }))
    expect(go).toHaveBeenLastCalledWith('op-partners', undefined)
    expect(within(quick).getByText('18 active · 2 pending')).toBeTruthy()
  })

  it('says it does not know how many orders are held when that read fails', async () => {
    seed()
    db.tables.orders = new Error('permission denied')
    render(<OperatorDashboard onNavigate={vi.fn()} />)
    const row = await screen.findByRole('group', { name: 'Marketplace summary' })
    expect(within(row).getByText('Held orders could not be read')).toBeTruthy()
  })

  it('says it could not check settlements when that read fails, rather than "Nothing waiting"', async () => {
    seed()
    db.tables.settlement_statements = new Error('permission denied for settlement_statements')
    render(<OperatorDashboard onNavigate={vi.fn()} />)
    const row = await screen.findByRole('group', { name: 'Marketplace summary' })
    const card = [...row.querySelectorAll('.kpi-card')].find(c => c.textContent?.includes('Settlements awaiting approval'))!
    expect(card.querySelector('.kpi-card__value')?.textContent).toBe("Couldn't load")
    expect(card.textContent).not.toMatch(/Nothing waiting/)
    expect(screen.getByText('Some of the dashboard did not load')).toBeTruthy()
    const list = screen.getByRole('list', { name: 'Needs attention' })
    expect(within(list).getByText("Couldn't check settlement statements awaiting approval")).toBeTruthy()
  })

  it('says it could not check refunds at the provider when that read fails', async () => {
    seed()
    due.rows = []
    due.error = 'payment_attempts: timeout'
    render(<OperatorDashboard onNavigate={vi.fn()} />)
    const list = await screen.findByRole('list', { name: 'Needs attention' })
    expect(await within(list).findByText("Couldn't check payments to refund at the provider")).toBeTruthy()
  })

  it('keeps a settlement in the list and says so when the approval is refused', async () => {
    seed()
    db.updateError = 'new row violates row-level security policy'
    render(<OperatorDashboard onNavigate={vi.fn()} />)
    const approve = await screen.findByRole('button', { name: 'Approve Nimbus Sensors' })
    fireEvent.click(approve)
    await vi.waitFor(() => expect(toasts.fn).toHaveBeenCalled())
    expect(toasts.fn.mock.calls[0][0]).toMatch(/Nimbus Sensors was not approved: new row violates/)
    expect(toasts.fn.mock.calls[0][1]).toBe('error')
    expect(screen.getByRole('button', { name: 'Approve Nimbus Sensors' })).toBeTruthy()

    db.updateError = null
    fireEvent.click(screen.getByRole('button', { name: 'Approve Nimbus Sensors' }))
    await vi.waitFor(() => expect(screen.queryByRole('button', { name: 'Approve Nimbus Sensors' })).toBeNull())
  })

  it('opens a settlement or a ticket from a named button, and every attention button has its own name', async () => {
    seed()
    const go = vi.fn()
    render(<OperatorDashboard onNavigate={go} />)
    fireEvent.click(await screen.findByRole('button', { name: 'Open Nimbus Sensors in Settlement Runs' }))
    expect(go).toHaveBeenLastCalledWith('op-settlement', { focus: 'S-1' })
    fireEvent.click(screen.getByRole('button', { name: 'Open ticket: Router offline' }))
    expect(go).toHaveBeenLastCalledWith('op-tickets', { focus: 'T-1' })
    /* No row is a tab stop of its own any more. */
    expect(document.querySelectorAll('tr[tabindex]')).toHaveLength(0)
    const names = within(screen.getByRole('list', { name: 'Needs attention' })).getAllByRole('button').map(b => b.textContent)
    expect(new Set(names).size).toBe(names.length)
  })
})
