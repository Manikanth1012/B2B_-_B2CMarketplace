import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react'
import { FinancingTerms } from './FinancingTerms'
import type { RateCardRow } from '../../lib/financing'

const row = (over: Partial<RateCardRow>): RateCardRow => ({
  id: 'r', provider_id: 'sandbox', provider: 'Aventa Sandbox Financier', sandbox: true, complaints_url: null, help_phone: null,
  market: 'IN', currency: 'INR', term_months: 12, interest_rate_pct: 15.24, apr_pct: 16, upfront_fee: 199, monthly_fee: 0,
  funded_by: 'buyer', min_amount: 5000, max_amount: 200000, category_ids: ['device'], cooling_off_days: 14,
  representative_amount: 50000, representative_example: 'Representative example: 50,000 over 12 months.', ...over,
})
const fmt = (n: number) => `₹${n.toLocaleString('en-US', { minimumFractionDigits: 2, maximumFractionDigits: 2 })}`

afterEach(cleanup)

describe('the device-plan option at checkout', () => {
  it('discloses APR, monthly, total payable, cost of credit, fees, term and who pays, up front', () => {
    const choose = vi.fn()
    render(<FinancingTerms amount={50000} fmt={fmt} chosen={null} onChoose={choose} rows={[
      row({ id: 'six', term_months: 6, interest_rate_pct: 0, apr_pct: 0, upfront_fee: 0, funded_by: 'marketplace' }),
      row({ id: 'twelve' }),
    ]} />)
    expect(screen.getByText('Sandbox: simulated financier')).toBeTruthy()
    const twelve = screen.getByText('12 months').closest('label')!
    expect(within(twelve).getByText('₹4,518.58/mo')).toBeTruthy()
    expect(within(twelve).getByText('16.0%')).toBeTruthy()
    expect(within(twelve).getByText('₹54,421.96')).toBeTruthy()
    expect(within(twelve).getByText('₹4,421.96')).toBeTruthy()
    expect(within(twelve).getByText('₹199.00 once')).toBeTruthy()
    expect(within(twelve).getByText('Interest paid by you')).toBeTruthy()
    expect(within(twelve).getByText('12 monthly payments')).toBeTruthy()
    const six = screen.getByText('6 months').closest('label')!
    expect(within(six).getByText('0%: interest paid by Aventa')).toBeTruthy()
    expect(within(six).getByText('0.0%')).toBeTruthy()
    expect(within(six).getByText('₹50,000.00')).toBeTruthy()
    expect(screen.getByText(/Representative\. Aventa Sandbox Financier confirms your plan before you accept\./)).toBeTruthy()
    fireEvent.click(within(twelve).getByRole('radio'))
    expect(choose).toHaveBeenCalledWith('twelve')
  })

  it('shows nothing when no term covers the basket', () => {
    const { container } = render(<FinancingTerms amount={50000} fmt={fmt} chosen={null} onChoose={() => {}} rows={[]} />)
    expect(container.textContent).toBe('')
  })
})
