// 20261215200000, checked without a database: the report functions and saved
// views (spec 28, task 1).
import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'
import { FINANCE_REPORTS } from './reports/finance'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const raw = readFileSync(new URL('20261215200000_reports.sql', dir), 'utf8').replace(/\r\n/g, '\n')
const sql = raw.replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()

const FUNCTIONS = FINANCE_REPORTS.map(r => `report_${r.id}`)

function fn(name: string): string {
  const at = sql.indexOf(`create function public.${name}(`)
  expect(at, `${name} is not defined here`).toBeGreaterThanOrEqual(0)
  const end = sql.indexOf(' $$;', at)
  return sql.slice(at, end > 0 ? end : at + 6000)
}

describe('reports migration', () => {
  it('is one transaction ending with the schema reload', () => {
    expect(sql.trimStart().startsWith('begin;')).toBe(true)
    expect(sql.trimEnd().endsWith('commit;')).toBe(true)
    expect(sql.match(/^begin;/gm)?.length).toBe(1)
    expect(sql.lastIndexOf("notify pgrst, 'reload schema';")).toBeGreaterThan(sql.lastIndexOf('<<chk>>'))
  })

  it('defines one function per Finance report, re-runnably', () => {
    expect(FUNCTIONS).toHaveLength(6)
    for (const name of FUNCTIONS) {
      expect(sql).toContain(`drop function if exists public.${name}(jsonb);`)
      fn(name)
    }
  })

  it('runs every report as the caller, so RLS applies, with explicit grants', () => {
    for (const name of [...FUNCTIONS, 'report_range', 'report_filter']) {
      const body = name.startsWith('report_range') || name === 'report_filter'
        ? sql.slice(sql.indexOf(`function public.${name}(`), sql.indexOf(`function public.${name}(`) + 900)
        : fn(name)
      expect(body, name).toContain('security invoker set search_path = public')
      expect(body, name).not.toContain('security definer')
      expect(sql).toContain(`revoke all on function public.${name}(`)
      expect(sql).toMatch(new RegExp(`grant execute on function public\\.${name}\\([^)]*\\) to authenticated;`))
    }
    expect(sql).not.toMatch(/grant execute on function public\.report_\w+\([^)]*\) to [^;]*anon/)
  })

  it('labels every block, and never qualifies a loop variable by label', () => {
    for (const name of FUNCTIONS) expect(fn(name)).toMatch(/<<\w+>>/)
    expect(sql).not.toMatch(/for\s+\w+\.\w+\s+in/)
    /* No CASE used as an IF condition. */
    expect(sql).not.toMatch(/\bif\s+case\b/)
  })

  it('limits the range to 24 months and caps the rows at 5,001', () => {
    expect(sql).toContain("interval '24 months'")
    for (const name of FUNCTIONS) expect(fn(name), name).toContain('limit 5001')
  })

  it('names a currency on every money row and never reads personal data', () => {
    for (const name of FUNCTIONS.filter(n => n !== 'report_einvoice_clearance')) {
      expect(fn(name), name).toMatch(/returns table \([^)]*currency text/)
    }
    for (const name of FUNCTIONS) {
      const body = fn(name)
      for (const col of ['buyer_name', 'buyer_email', 'shipping_address', 'claimant', 'customer', 'email', 'contact', 'legal_name']) {
        expect(body, `${name} reads ${col}`).not.toMatch(new RegExp(`\\.${col}\\b`))
      }
    }
  })

  it('uses the spec 23 agreed plan and the spec 27 clearance', () => {
    expect(fn('report_commission_by_seller')).toContain("q.state = 'accepted'")
    expect(fn('report_commission_by_seller')).toContain('public.partner_category_plans')
    expect(fn('report_einvoice_clearance')).toContain('public.einvoice_clearance')
    expect(fn('report_settlements')).toContain('sum(s.withholding)')
  })

  it('keeps saved views to their owner', () => {
    expect(sql).toContain('create table if not exists public.report_views (')
    expect(sql).toMatch(/alter table public\.report_views enable row level security/)
    for (const p of ['read', 'insert', 'update', 'delete']) {
      expect(sql).toContain(`drop policy if exists "owner_${p}_report_views"`)
      expect(sql).toContain(`create policy "owner_${p}_report_views"`)
    }
    expect(sql.match(/user_id = auth\.uid\(\)/g)!.length).toBeGreaterThanOrEqual(5)
    expect(sql).toContain('revoke all on public.report_views from public, anon;')
  })

  it('self-checks last: scheduler first, personas by claims, rolled back with ZZ999', () => {
    const chk = sql.slice(sql.indexOf('<<chk>>'))
    expect(chk.indexOf('if not public.is_scheduler() then')).toBeGreaterThan(0)
    expect(chk.indexOf('if not public.is_scheduler() then')).toBeLessThan(chk.indexOf('set local role authenticated'))
    expect(chk).toContain("set_config('request.jwt.claims', json_build_object('sub', v_op")
    expect(chk).toContain("set_config('request.jwt.claims', json_build_object('sub', v_pt")
    expect(chk.match(/reset role/g)!.length).toBeGreaterThanOrEqual(chk.match(/set local role authenticated/g)!.length)
    expect(chk).toContain("raise exception using errcode = 'zz999'")
    expect(chk).toContain("exception when sqlstate 'zz999' then")
    expect(chk).toContain('a seller read % commission rows of other sellers')
    expect(chk).toContain('raise notice')
  })

  it('adds the Reports help article once', () => {
    expect(sql).toContain("if not exists (select 1 from public.kb_articles where view = 'op-reports') then")
  })
})
