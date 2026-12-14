// 20261214300000, checked without a database: the e-invoicing authorities the
// operator manages (spec 27).
import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const raw = readFileSync(new URL('20261214300000_tax_authorities_the_operator_manages.sql', dir), 'utf8').replace(/\r\n/g, '\n')
const sql = raw.replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()

function fn(name: string): string {
  const at = sql.indexOf(`create or replace function public.${name}(`)
  expect(at, `${name} is not defined here`).toBeGreaterThanOrEqual(0)
  const end = sql.indexOf('$fn$;', at)
  return sql.slice(at, end > 0 ? end : at + 6000)
}

describe('tax authorities migration', () => {
  it('is one transaction ending with the schema reload', () => {
    expect(sql.trimStart().startsWith('begin;')).toBe(true)
    expect(sql.trimEnd().endsWith('commit;')).toBe(true)
    expect(sql.match(/^begin;/gm)?.length).toBe(1)
    expect(sql.lastIndexOf("notify pgrst, 'reload schema';")).toBeGreaterThan(sql.lastIndexOf('<<chk>>'))
  })

  it('creates idempotently, with RLS and no client writes', () => {
    for (const t of ['tax_authority_connection', 'tax_regime_revision']) {
      expect(sql).toContain(`create table if not exists public.${t} (`)
      expect(sql).toMatch(new RegExp(`alter table public\\.${t}\\s+enable row level security`))
    }
    expect(sql).toContain('add column if not exists gated_on_connection')
    expect(sql).toContain('drop policy if exists operator_all_tax_regime')
    expect(sql).toMatch(/revoke insert, update, delete, truncate on public\.tax_regime from authenticated/)
  })

  it('never stores a secret, only a hint', () => {
    const table = sql.slice(sql.indexOf('create table if not exists public.tax_authority_connection'), sql.indexOf('create table if not exists public.tax_regime_revision'))
    expect(table).toContain('secret_hint')
    expect(table).not.toMatch(/\b(secret|api_key|password|token|credential)\s+text/)
    const save = fn('save_tax_authority_connection')
    expect(save).toContain("v_hint := '…' || right(btrim(p_secret), 4)")
    expect(save).not.toMatch(/set[^;]*\bp_secret\b/)
  })

  it('every operator function is security definer, operator-only and audited', () => {
    for (const name of ['save_tax_regime', 'save_tax_authority_connection', 'test_tax_authority_connection',
      'pause_tax_authority', 'resume_tax_authority', 'record_tax_authority_call', 'apply_due_tax_regime_changes']) {
      const body = fn(name)
      expect(body).toContain('security definer set search_path = public')
      expect(body).toContain('public.tax_authority_writer()')
      expect(body).toContain("errcode = '42501'")
    }
    for (const name of ['save_tax_regime', 'save_tax_authority_connection', 'test_tax_authority_connection',
      'pause_tax_authority', 'resume_tax_authority']) {
      expect(fn(name)).toContain('public.tax_authority_audit(')
    }
    expect(sql.slice(sql.indexOf('create or replace function public.tax_authority_writer()'))).toContain('public.is_scheduler()')
  })

  it('revokes from public and anon, grants to authenticated, hides the internals', () => {
    for (const sig of ['save_tax_regime(jsonb)', 'save_tax_authority_connection(text, text, text, text, text)',
      'test_tax_authority_connection(text)', 'pause_tax_authority(text, text)', 'resume_tax_authority(text)',
      'record_tax_authority_call(text, boolean, text)', 'apply_due_tax_regime_changes()']) {
      expect(sql).toContain(`revoke all on function public.${sig} from public, anon;`)
      expect(sql).toContain(`grant execute on function public.${sig} to authenticated;`)
    }
    expect(sql).toContain('revoke all on function public.tax_authority_writer() from public, anon, authenticated;')
    expect(sql).toContain('revoke all on function public.tax_regime_promote_due() from public, anon, authenticated;')
  })

  it('goes live only after a passing test, and a failing test returns it to sandbox', () => {
    const save = fn('save_tax_authority_connection')
    expect(save).toContain('test the connection and get a pass before it goes live.')
    expect(save).toContain('resume the authority before it goes live.')
    const test = fn('test_tax_authority_connection')
    expect(test).toContain("mode = case when v_ok then x.mode else 'sandbox' end")
    expect(test).toContain('last_test_ok = v_ok')
  })

  it('a regime change takes effect from a date, today or later, and never from the past', () => {
    const save = fn('save_tax_regime')
    expect(save).toContain('the effective date is today or later.')
    expect(save).toContain('v_eff = current_date')
    expect(save).toContain('insert into public.tax_regime_revision')
    expect(sql).toContain('create or replace function public.tax_regime_at(')
    expect(fn('tax_regime_at')).toContain('v.effective_from > p_on')
  })

  it('replaces the clearing functions and honours the gate and the pause', () => {
    const at = sql.indexOf('create or replace function public.clear_einvoice(')
    const clear = sql.slice(at, sql.indexOf('grant execute on function public.clear_einvoice', at))
    expect(clear).toContain('r.gated_on_connection')
    expect(clear).toContain("conn.mode is distinct from 'live'")
    expect(clear).toContain("conn.status = 'paused'")
    expect(clear).toContain("'paused'")
    expect(clear).toContain('public.tax_regime_at(p_market, p_when::date)')
    expect(sql).toContain('create or replace function public.guard_einvoice_clearance()')
    /* Nothing is deleted: clearances are evidence. */
    expect(sql).not.toMatch(/delete\s+from\s+public\.einvoice_clearance/)
  })

  it('seeds a sandbox connection per regime without overwriting', () => {
    expect(sql).toMatch(/insert into public\.tax_authority_connection \(market, mode, status\)\s+select t\.market, 'sandbox', 'not_configured'/)
    expect(sql).toContain('where not exists (select 1 from public.tax_authority_connection k where k.market = t.market)')
  })

  it('ends with a self-check rolled back with ZZ999', () => {
    const chk = sql.slice(sql.indexOf('<<chk>>'))
    expect(chk).toContain('public.is_scheduler()')
    expect(chk).toContain("errcode = 'zz999'")
    expect(chk).toContain("set local role authenticated")
    expect(chk).toContain("set_config('request.jwt.claims'")
  })

  it('keeps only the changed rules in a scheduled change and merges them on promotion', () => {
    const save = fn('save_tax_regime')
    expect(save).toContain('jsonb_object_agg(n.key, n.value)')
    expect(save).toContain('values (v_market, v_eff, v_diff, v_actor)')
    const promote = fn('tax_regime_promote_due')
    expect(promote).toContain('v_merged := v_prior || rev.rules')
    /* The regime's own start date is not moved by a change. */
    expect(promote).not.toMatch(/effective_from\s*=\s*rev/)
    expect(promote).toContain("'tax regime change took effect'")
  })

  it('audits discarding and replacing a scheduled change', () => {
    const save = fn('save_tax_regime')
    expect(save).toContain("'scheduled tax regime change discarded'")
    expect(save).toContain("'scheduled tax regime change replaced'")
  })

  it('resolves held rows when the document is not required, and counts only what it settled', () => {
    const at = sql.indexOf('create or replace function public.clear_einvoice(')
    const clear = sql.slice(at, sql.indexOf('revoke all on function public.clear_einvoice', at))
    expect(clear.match(/status = 'not-required', failure_code = null, failure_reason = null/g)?.length).toBe(2)
    const resume = fn('resume_tax_authority')
    expect(resume).toContain("in ('cleared', 'not-required')")
    expect(resume).toContain("'held', v_held")
  })

  it('narrows clear_einvoice to the operator and the schedule', () => {
    const at = sql.indexOf('create or replace function public.clear_einvoice(')
    const clear = sql.slice(at, sql.indexOf('grant execute on function public.clear_einvoice', at))
    expect(clear).toContain('public.tax_authority_writer()')
    expect(clear).toContain("errcode = '42501'")
    expect(clear).toContain('revoke all on function public.clear_einvoice(text,text,text,text,timestamptz) from public, anon;')
  })

  it('adds the tax-rules job before invoices, and the help says twelve', () => {
    const nightly = fn('run_nightly').replace(/\s+/g, ' ')
    expect(nightly).toContain("'baskets', 'tax-rules', 'invoices'")
    expect(nightly).toContain("when 'tax-rules' then jsonb_build_object('applied', public.tax_regime_promote_due())")
    expect(sql).toContain("'runs twelve jobs, one after the other'")
  })

  it('shows pending rules only to the operator, and labels the guard', () => {
    expect(fn('tax_regime_at')).toContain('if public.tax_authority_writer() then')
    expect(sql).toContain('<<ge>>')
  })

  it('keeps to the house style', () => {
    expect(sql).not.toMatch(/for\s+\w+\.\w+\s+in\b/)
    expect(sql).not.toMatch(/\bif\s+case\b/)
  })
})
