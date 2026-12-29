// 20261216200000, checked without a database: the Operations reports and the
// seller's and business buyer's report sets (spec 28, task 2).
import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'
import { REPORTS as ALL_REPORTS } from './reports'
/* Up to this migration; the usage reports are spec 32's (20261219100000), channel sales spec 35's (20261223100000). */
const REPORTS = ALL_REPORTS.filter(r => !['report_usage', 'report_channel_sales'].includes(r.rpc ?? `report_${r.id}`))
import { rpcOf, totalsReportOf } from './reports/framework'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const read = (f: string) => readFileSync(new URL(f, dir), 'utf8').replace(/\r\n/g, '\n')
const strip = (s: string) => s.replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()
const sql = strip(read('20261216200000_reports_operations_and_consoles.sql'))
const task1 = strip(read('20261215200000_reports.sql'))

const NEW = ['report_orders_by_status', 'report_ticket_sla', 'report_onboarding_funnel', 'report_risk',
  'report_sales_by_category', 'report_fulfilment_times', 'report_spend_against_budget', 'report_requisition_approvals']

function fn(name: string): string {
  const at = sql.indexOf(`create function public.${name}(`)
  expect(at, `${name} is not defined here`).toBeGreaterThanOrEqual(0)
  return sql.slice(at, sql.indexOf(' $$;', at))
}

const totalsBody = () => {
  const at = sql.indexOf('create or replace function public.report_totals(')
  return sql.slice(at, sql.indexOf(' $$;', at))
}

describe('reports migration, task 2', () => {
  it('is one transaction ending with the schema reload, and leaves task 1\'s migration alone', () => {
    expect(sql.trimStart().startsWith('begin;')).toBe(true)
    expect(sql.trimEnd().endsWith('commit;')).toBe(true)
    expect(sql.match(/^begin;/gm)?.length).toBe(1)
    expect(sql.lastIndexOf("notify pgrst, 'reload schema';")).toBeGreaterThan(sql.lastIndexOf('<<chk>>'))
    /* Task 1's report functions are not redefined here. */
    expect(sql).not.toContain('function public.report_settlements(')
    expect(sql).not.toContain('function public.report_revenue_by_market(')
  })

  it('defines every function a report reads, across both migrations', () => {
    for (const r of REPORTS) {
      const name = rpcOf(r)
      expect(sql.includes(`create function public.${name}(`) || task1.includes(`create function public.${name}(`), name).toBe(true)
    }
  })

  it('runs every new report as the caller with explicit grants, labelled, no CASE as an IF condition', () => {
    for (const name of NEW) {
      const body = fn(name)
      expect(sql).toContain(`drop function if exists public.${name}(jsonb);`)
      expect(body, name).toContain('security invoker set search_path = public')
      expect(body, name).not.toContain('security definer')
      expect(body, name).toMatch(/<<\w+>>/)
      expect(body, name).not.toMatch(/\blimit \d+/)
      expect(sql).toContain(`revoke all on function public.${name}(jsonb) from public, anon;`)
      expect(sql).toContain(`grant execute on function public.${name}(jsonb) to authenticated;`)
    }
    expect(sql).not.toMatch(/for\s+\w+\.\w+\s+in/)
    expect(sql).not.toMatch(/\bif\s+case\b/)
  })

  it('never reads a personal-data column (spec 25)', () => {
    for (const name of NEW) {
      const body = fn(name)
      for (const col of ['buyer_name', 'buyer_email', 'shipping_address', 'opened_by', 'contact_name', 'email', 'phone',
        'contact', 'owner', 'raised_by', 'decided_by', 'claimant', 'customer', 'legal_name', 'holder']) {
        expect(body, `${name} reads ${col}`).not.toMatch(new RegExp(`\\.${col}\\b`))
      }
      expect(body, name).not.toMatch(/select \*/)
    }
  })

  it('names a currency on every money row', () => {
    for (const name of ['report_orders_by_status', 'report_risk', 'report_sales_by_category', 'report_spend_against_budget', 'report_requisition_approvals']) {
      expect(fn(name), name).toMatch(/returns table \([^)]*currency text/)
    }
  })

  it('holds a seller to their own parts as well as by RLS', () => {
    const body = fn('report_fulfilment_times')
    expect(body).toContain("public.current_persona() = 'partner' then public.current_partner_id()")
    expect(body).toContain('(not v_is_pt or op.partner_id = v_partner)')
  })

  it('sets a budget beside spend in the account\'s currency only', () => {
    const body = fn('report_spend_against_budget')
    expect(body).toContain('(case when x.cur = max(x.acct_cur) then max(x.cap) end)')
    expect(body).toContain('a.currency as acct_cur')
  })

  it('sets the quarterly budget against spend inside that quarter, never against the range (spec 28 I1)', () => {
    const body = fn('report_spend_against_budget')
    /* The quarter's own dates come from cc.quarter, and q_spend is limited to them. */
    expect(body).toContain('public.report_quarter_start(cc.quarter, a.fy_starts)')
    expect(body).toContain('o2.created_at::date >= ccq.q_start')
    expect(body).toContain("o2.created_at::date < (ccq.q_start + interval '3 months')::date")
    /* Computed once per cost centre (a CTE), not per order line; an index backs it. */
    expect(body).toContain('), qs as (')
    expect(body).not.toMatch(/\(select sum\(i2/)
    expect(sql).toContain('create index if not exists orders_cost_centre_idx on public.orders (cost_centre)')
    /* Both quarter shapes are dated; a fiscal label needs the account's fy_starts. */
    const h = sql.slice(sql.indexOf('create function public.report_quarter_start('), sql.indexOf('create index if not exists orders_cost_centre_idx'))
    expect(h).toContain("'^[0-9]{4}-q[1-4]$'")
    expect(h).toContain("'^q[1-4] fy[0-9]{2}$' and p_fy_starts is not null")
    /* An undated quarter keeps its budget but gets no quarter spend. */
    expect(body).toContain('bool_or(x.dated)')
    /* The share is the quarter's spend over the cap, not the range's spend. */
    expect(body).toContain('round(100 * coalesce(max(x.q_spend), 0) / max(x.cap), 1)')
    expect(body).not.toContain('sum(x.amount) / max(x.cap)')
    expect(body).toMatch(/returns table \([^)]*quarter text, budget numeric,\s*quarter_spend numeric, share_of_budget numeric\)/)
  })

  it('scopes business spend to the account by an explicit predicate, not RLS alone (spec 28 I2)', () => {
    const body = fn('report_spend_against_budget')
    expect(body.split("(public.current_persona() = 'operator' or o.account_id = public.current_account_id())").length - 1).toBe(1)
    expect(body).toContain("(public.current_persona() = 'operator' or o2.account_id = public.current_account_id())")
    expect(body).toContain("'held'")
    const chk = sql.slice(sql.indexOf('<<chk>>'))
    expect(chk).toContain("a business account''s spend report counts % lines; it has exactly % of its own")
    expect(chk).toContain('where o.account_id = v_acct and o.created_at::date between v_from and current_date')
  })

  it("proves a seller's fulfilment count exactly and reads no null-partner parts (spec 28 m6, m7, m10)", () => {
    const chk = sql.slice(sql.indexOf('<<chk>>'))
    expect(chk).toContain("a seller''s fulfilment report counts % parts; at most % are theirs")
    expect(chk).toContain('where i.order_id = o.id and p.partner_id = v_ptid')
    expect(chk).toContain("these cost centre quarters cannot be dated")
    expect(fn('report_fulfilment_times')).not.toContain('is not distinct from v_partner')
    expect(sql).not.toContain('<<of>>')
  })

  it('replaces report_totals from its latest definition, changing only the list', () => {
    const now = totalsBody()
    const at = task1.lastIndexOf('create or replace function public.report_totals(')
    const was = task1.slice(at, task1.indexOf(' $$;', at))
    const list = /p_report = any \(array\[[^\]]*\]\)/
    expect(now.replace(list, 'LIST')).toBe(was.replace(list, 'LIST'))
    for (const r of REPORTS) expect(now, r.id).toContain(`'${totalsReportOf(r)}'`)
  })

  it('self-checks last: scheduler first, operator, seller and business by claims, rolled back with ZZ999', () => {
    const chk = sql.slice(sql.indexOf('<<chk>>'))
    expect(chk.indexOf('if not public.is_scheduler() then')).toBeGreaterThan(0)
    expect(chk.indexOf('if not public.is_scheduler() then')).toBeLessThan(chk.indexOf('set local role authenticated'))
    for (const who of ['v_op', 'v_pt', 'v_en']) expect(chk).toContain(`json_build_object('sub', ${who}, 'role', 'authenticated')`)
    expect(chk.match(/reset role/g)!.length).toBeGreaterThanOrEqual(chk.match(/set local role authenticated/g)!.length)
    expect(chk).toContain("a seller''s sales report (%) is not exactly their own lines (%)")
    expect(chk).toContain("a business account''s spend report shows % cost centres of other accounts")
    expect(chk).toContain("a business account''s requisition report counts %; it has %")
    expect(chk).toContain("raise exception using errcode = 'zz999'")
    expect(chk).toContain("exception when sqlstate 'zz999' then")
  })

  it('adds the seller\'s and the business buyer\'s help articles once', () => {
    expect(sql).toContain("if not exists (select 1 from public.kb_articles where view = 'pt-reports') then")
    expect(sql).toContain("if not exists (select 1 from public.kb_articles where view = 'en-reports') then")
  })
})
