import { describe, expect, it } from 'vitest'
import {
  canGoLive, connectionTone, effectiveDateError, rulesChanged, marketsWithoutRegime, recentCounts, latestClearances,
  clearanceReference, heldByPause, CONNECTION_STATUS_TEXT,
} from './taxAuthority'
import type { AuthorityConnection } from './taxAuthority'
import type { ClearanceRecord, Regime } from './einvoice'

const conn = (over: Partial<AuthorityConnection> = {}): AuthorityConnection => ({
  market: 'IN', endpoint: 'https://irp.example.com', auth_method: 'api_key', secret_hint: '…k3y9', mode: 'sandbox',
  status: 'test_passed', last_test_at: null, last_test_ok: true, last_test_note: null, last_call_at: null,
  last_error: null, last_error_at: null, paused_at: null, pause_reason: null, updated_at: '2026-12-14T00:00:00Z',
  updated_by: null, ...over,
})

const regime: Regime = {
  market: 'IN', authority: 'GSTN', scheme: 'GST e-invoice', clearance: 'before-issue', covers_b2b: true, covers_b2c: false,
  returns_irn: true, returns_qr: true, returns_control_unit: false, cancel_hours: 24, effective_from: '2020-10-01',
  note: null, sort_order: 1,
}

const rec = (over: Partial<ClearanceRecord>): ClearanceRecord => ({
  id: 'EI-1', doc_kind: 'enterprise_invoice', doc_id: 'INV-1', market: 'IN', audience: 'b2b', status: 'cleared',
  irn: null, ack_no: null, ack_date: null, signed_qr: null, cu_invoice_no: null, cu_serial: null, verify_url: null,
  transmission_ref: null, delivered_at: null, submitted_at: null, cleared_at: null, failure_code: null,
  failure_reason: null, cancelled_at: null, cancel_reason: null, attempts: 1, ...over,
})

describe('connection status rules', () => {
  it('goes live only after a passing test of what is saved', () => {
    expect(canGoLive(conn(), false)).toBe(true)
    expect(canGoLive(conn(), true)).toBe(false)
    expect(canGoLive(conn({ last_test_ok: null, status: 'untested' }), false)).toBe(false)
    expect(canGoLive(conn({ last_test_ok: false, status: 'test_failed' }), false)).toBe(false)
    expect(canGoLive(conn({ endpoint: null }), false)).toBe(false)
    expect(canGoLive(conn({ status: 'paused' }), false)).toBe(false)
    expect(canGoLive(null, false)).toBe(false)
  })

  it('names and tones every status', () => {
    for (const s of Object.keys(CONNECTION_STATUS_TEXT) as (keyof typeof CONNECTION_STATUS_TEXT)[]) {
      expect(CONNECTION_STATUS_TEXT[s].length).toBeGreaterThan(0)
    }
    expect(connectionTone('connected')).toBe('success')
    expect(connectionTone('failing')).toBe('danger')
    expect(connectionTone('paused')).toBe('warning')
    expect(connectionTone('not_configured')).toBe('neutral')
  })
})

describe('effective date', () => {
  it('is today or later', () => {
    expect(effectiveDateError('2026-12-14', '2026-12-14')).toBeNull()
    expect(effectiveDateError('2027-01-01', '2026-12-14')).toBeNull()
    expect(effectiveDateError('2026-12-13', '2026-12-14')).toBe('The effective date is today or later.')
    expect(effectiveDateError('', '2026-12-14')).toBe('Pick a date.')
    expect(effectiveDateError('14/12/2026', '2026-12-14')).toBe('Pick a date.')
  })
})

describe('rules and markets', () => {
  it('sees a change to any rule and ignores the description', () => {
    const same = { clearance: 'before-issue', covers_b2b: true, covers_b2c: false, returns_irn: true, returns_qr: true, returns_control_unit: false, cancel_hours: 24 }
    expect(rulesChanged(regime, same)).toBe(false)
    expect(rulesChanged(regime, { ...same, clearance: 'at-issue' })).toBe(true)
    expect(rulesChanged(regime, { ...same, covers_b2c: true })).toBe(true)
    expect(rulesChanged(regime, { ...same, cancel_hours: 0 })).toBe(true)
  })

  it('offers only the markets with no regime', () => {
    const markets = [{ code: 'IN' }, { code: 'KE' }, { code: 'ZA' }]
    expect(marketsWithoutRegime(markets, [regime]).map(m => m.code)).toEqual(['KE', 'ZA'])
  })
})

describe('what a card and a drawer show', () => {
  const now = Date.parse('2026-12-14T12:00:00Z')
  it('counts the last 30 days only', () => {
    const rows = [
      rec({ id: 'a', status: 'cleared', cleared_at: '2026-12-10T00:00:00Z' }),
      rec({ id: 'b', status: 'failed', submitted_at: '2026-12-01T00:00:00Z' }),
      rec({ id: 'c', status: 'pending', submitted_at: '2026-12-13T00:00:00Z' }),
      rec({ id: 'd', status: 'cleared', cleared_at: '2026-10-01T00:00:00Z' }),
      rec({ id: 'e', market: 'KE', status: 'cleared', cleared_at: '2026-12-10T00:00:00Z' }),
      rec({ id: 'f', status: 'not-required', submitted_at: '2026-12-10T00:00:00Z' }),
    ]
    expect(recentCounts(rows, 'IN', now)).toEqual({ cleared: 1, failed: 1, pending: 1 })
  })

  it('lists the newest twenty of one market', () => {
    const rows = Array.from({ length: 25 }, (_, i) =>
      rec({ id: `r${i}`, cleared_at: `2026-11-${String(i + 1).padStart(2, '0')}T00:00:00Z` }))
    const out = latestClearances(rows, 'IN')
    expect(out).toHaveLength(20)
    expect(out[0].id).toBe('r24')
  })

  it('picks the reference the authority returned, and spots a pause', () => {
    expect(clearanceReference(rec({ irn: 'x'.repeat(64) }))).toBe('x'.repeat(64))
    expect(clearanceReference(rec({ cu_invoice_no: '0123' }))).toBe('0123')
    expect(clearanceReference(rec({}))).toBeNull()
    expect(heldByPause(rec({ status: 'pending', failure_code: 'PAUSED' }))).toBe(true)
    expect(heldByPause(rec({ status: 'failed', failure_code: 'PAUSED' }))).toBe(false)
  })
})
