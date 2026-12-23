/* Spec 32: the bill's `usage` section from usage lines, `credits` from credit
   lines (the hard-coded 0 gone), and a usage-only line printed "Included". */
import { afterEach, describe, expect, it } from 'vitest'
import { cleanup, render, screen } from '@testing-library/react'
import { BillDocument } from './BillDocument'
import { invoiceFacts, reconciles } from '../lib/documentFacts'
import type { InvoiceLineRow, InvoiceRow } from '../lib/documentFacts'
import type { Template } from '../lib/billTemplate'

afterEach(cleanup)

const TEMPLATE = {
  doc_title: 'Consolidated bill', accent: '#1B5E20', tax_label: 'GST', logo: false, show_order_lines: true,
  remittance: 'By bank transfer.', footer: 'Issued by Aventa Telecom.', audience: 'enterprise', language: 'English',
} as unknown as Template

const INVOICE: InvoiceRow = {
  id: 'INV-2007-202612-INR-S', account_id: 'ENT-2007', period: 'Dec 2026', issued: '2027-01-01', due: '2027-01-31',
  recurring: 1240, oneoff: 89.92 - 10, tax_rate: 18, tax: 237.59, total: 1557.51, status: 'open', po_ref: null, currency: 'INR',
} as InvoiceRow

const line = (l: Partial<InvoiceLineRow>): InvoiceLineRow => ({
  invoice_id: INVOICE.id, seller: 'Aventa Telecom', cost_centre: null, requisition_id: null,
  quantity: null as unknown as number, unit_price: null as unknown as number, kind: 'usage', description: '', amount: 0, ...l,
})

const LINES: InvoiceLineRow[] = [
  line({ kind: 'subscription', description: 'IoT Connect 2 GB', quantity: 400, unit_price: 3.1, amount: 1240 }),
  line({ kind: 'subscription', description: 'Archive (usage only)', quantity: 1, unit_price: 0, amount: 0 }),
  line({ kind: 'usage', description: 'IoT Connect 2 GB — Data, Dec 2026: 912.4 GB used, 800 GB included, 112.4 GB at 0.80', amount: 89.92 }),
  line({ kind: 'credit', description: 'IoT Connect 2 GB — Correction to Nov 2026 data usage: −12.5 GB', amount: -10 }),
]

describe('a bill with usage on it', () => {
  it('prints usage lines in their section, credits under Credits and adjustments, and a usage-only line as Included', () => {
    const facts = invoiceFacts(INVOICE, LINES, { issuer: null, account: null, template: TEMPLATE })
    expect(facts.usage.map(u => u.amount)).toEqual([89.92])
    expect(facts.credits).toBe(-10)
    expect(facts.lines.find(l => l.label.startsWith('Archive'))?.shown).toBe('Included')
    expect(reconciles(facts)).toBe(true)
    render(<BillDocument template={TEMPLATE} ids={['subs', 'usage', 'credits']} facts={facts} reference={facts.reference} />)
    expect(screen.getByText(/912\.4 GB used, 800 GB included/)).toBeTruthy()
    expect(screen.getByText('Included')).toBeTruthy()
    const credits = screen.getByText('Credits and adjustments').parentElement!
    expect(credits.textContent).toMatch(/-10\.00|−10\.00/)
  })

  it('reads exactly as before when there is no usage', () => {
    const flat = LINES.slice(0, 1)
    const facts = invoiceFacts({ ...INVOICE, oneoff: 0, tax: 223.2, total: 1463.2 }, flat, { issuer: null, account: null, template: TEMPLATE })
    expect(facts.usage).toEqual([])
    expect(facts.credits).toBe(0)
    expect(facts.lines[0].shown).toBeUndefined()
  })
})
