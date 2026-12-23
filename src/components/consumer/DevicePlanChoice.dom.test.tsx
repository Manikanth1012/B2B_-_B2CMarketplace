import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen } from '@testing-library/react'
vi.mock('../../lib/supabase', () => ({ supabase: {} }))
import { DevicePlanChoice } from './DevicePlanChoice'
import type { RateCardRow } from '../../lib/financing'

const row = (over: Partial<RateCardRow> = {}): RateCardRow => ({
  id: 'r12', provider_id: 'sandbox', provider: 'Aventa Sandbox Financier', sandbox: true, complaints_url: null, help_phone: null,
  market: 'IN', currency: 'INR', term_months: 12, interest_rate_pct: 15.24, apr_pct: 16, upfront_fee: 199, monthly_fee: 0,
  funded_by: 'buyer', min_amount: 5000, max_amount: 200000, category_ids: ['device'], cooling_off_days: 14,
  representative_amount: 50000, representative_example: 'Representative example.', ...over,
})
const device = [{ category_id: 'device', model: 'oneoff' }]
const fmt = (n: number) => n.toFixed(2)

afterEach(cleanup)

describe('the device-plan row at checkout', () => {
  it('lists the terms and lets the buyer choose one', () => {
    const choose = vi.fn()
    render(<DevicePlanChoice lines={device} rateCard={[row()]} amount={50000} screened={{ eligible: true, reasons: [] }} fmt={fmt} chosen={null} onChoose={choose} />)
    fireEvent.click(screen.getByRole('radio'))
    expect(choose).toHaveBeenCalledWith('r12')
    expect(screen.getByText('APR (nominal)')).toBeTruthy()
  })
  it('says why it cannot be chosen: a mixed basket, the amount, the pre-screen', () => {
    const { rerender } = render(<DevicePlanChoice lines={[...device, { category_id: 'plan', model: 'monthly' }]} rateCard={[row()]} amount={50000} screened={null} fmt={fmt} chosen={null} onChoose={() => {}} />)
    expect(screen.getByText('Instalments cover devices only. Buy the other items in a separate order.')).toBeTruthy()
    rerender(<DevicePlanChoice lines={device} rateCard={[row()]} amount={1000} screened={null} fmt={fmt} chosen={null} onChoose={() => {}} />)
    expect(screen.getByText('No device plan covers this amount. Pay another way.')).toBeTruthy()
    rerender(<DevicePlanChoice lines={device} rateCard={[row()]} amount={50000} fmt={fmt} chosen={null} onChoose={() => {}}
      screened={{ eligible: false, reasons: [{ code: 'open_application', text: 'You have an application waiting on Acme. You can apply again once they decide.' }] }} />)
    expect(screen.getByText(/You have an application waiting on Acme/)).toBeTruthy()
    expect(screen.queryByRole('radio')).toBeNull()
  })
  it('before the migration (no rate card) says device plans are not available', () => {
    render(<DevicePlanChoice lines={device} rateCard={null} amount={50000} screened={null} fmt={fmt} chosen={null} onChoose={() => {}} />)
    expect(screen.getByText('Device plans are not available right now. Pay another way.')).toBeTruthy()
  })
})
