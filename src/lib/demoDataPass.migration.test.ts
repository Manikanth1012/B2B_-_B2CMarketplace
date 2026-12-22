// 20261218200000, checked without a database: the demo data pass catches the
// demo up to December and fills in the screens the persona audit found blank,
// through the paths the app uses, and deletes only the test leftovers.
import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'

const sql = readFileSync(
  new URL('../../supabase/migrations/20261218200000_the_demo_catches_up_and_fills_in.sql', import.meta.url),
  'utf8',
).replace(/\r\n/g, '\n')
const code = sql.replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()

function block(label: string): string {
  const at = code.indexOf(`<<${label}>>`)
  expect(at, `block ${label} is missing`).toBeGreaterThan(0)
  return code.slice(at, code.indexOf(`end ${label} $$;`, at))
}

describe('the demo data pass, as a migration', () => {
  it('is one transaction, and reloads the schema last', () => {
    expect(code.trim().startsWith('begin;')).toBe(true)
    expect(code).toContain('\ncommit;')
    expect(code.trim().endsWith("notify pgrst, 'reload schema';")).toBe(true)
  })

  it('replaces no function and disables no trigger', () => {
    expect(code).not.toMatch(/create\s+(or\s+replace\s+)?function/)
    expect(code).not.toMatch(/disable\s+trigger/)
    expect(code).not.toMatch(/session_replication_role/)
  })

  it('runs every area in its own block, which says when it failed and carries on', () => {
    for (const l of ['a13', 'a12', 'a1a', 'a1b', 'a1c', 'a1f', 'a1g', 'a4', 'a2a', 'a2b', 'a2c', 'a3',
                     'a5', 'a6', 'a7', 'a8', 'a9', 'a10', 'a11', 'a14']) {
      const b = block(l)
      expect(b, l).toContain('exception when others then')
      expect(b, l).toMatch(/raise warning 'data pass area [0-9a-z]+ failed/)
    }
  })

  it('places orders the way the app does', () => {
    const shop = block('a1d')
    expect(shop).toContain("'awaiting_payment'")
    expect(shop).toContain("public.settle_payment_attempt(v_pa, 'succeeded'")
    const biz = block('a1e')
    expect(biz.indexOf("set state = 'approved'")).toBeLessThan(biz.indexOf('public.place_requisition_order(r.req)'))
    expect(biz).toContain('public.release_credit_hold(r.req')
    expect(block('a1f')).toContain("set state = 'delivered'")
  })

  it('goes through the functions that own the data', () => {
    expect(block('a1c')).toContain('public.report_renewal(')
    expect(block('a1c')).toContain("v_s.vendor = 'ptr-1009' and v_due >= date '2026-12-01'")
    expect(block('a3')).toContain("public.clear_einvoice('enterprise_invoice'")
    expect(block('a3')).toContain("public.clear_einvoice('consumer_bill'")
    expect(block('a5')).toContain('public.raise_quote(')
    expect(block('a5')).toContain('public.send_quote(')
    expect(block('a8')).toContain('public.score_order(')
    expect(block('a9')).toContain('public.create_requirement_draft(')
    expect(block('a9')).toContain('public.publish_requirement_version(')
    expect(block('a11')).toContain('public.save_reorder_list(')
    expect(block('a14')).toContain('public.accept_category_plan(')
  })

  it('signs in only for a call and always signs out again', () => {
    const sets = code.match(/set_config\('request\.jwt\.claims', json_build_object/g) ?? []
    const clears = code.match(/set_config\('request\.jwt\.claims', null, true\)/g) ?? []
    expect(sets.length).toBeGreaterThan(5)
    expect(clears.length).toBeGreaterThanOrEqual(sets.length)
  })

  it('writes no statement by hand; the nightly run raises them, dry-run in the self-check', () => {
    expect(code).not.toMatch(/insert into public\.settlement_statements/)
    expect(block('chk')).toContain('public.settle_to_date(current_date)')
    expect(block('chk')).toContain("errcode = 'zz999'")
  })

  it('moves orphan lines into the open period and keeps when they happened', () => {
    const b = block('a2b')
    expect(b).toContain('occurred_on = lp.last_end + 1')
    expect(b).toContain('late_from   = coalesce(l.late_from, l.occurred_on)')
    expect(b).toContain('l.statement_id is null')
  })

  it('keeps exactly one overdue invoice, on SmartBuild', () => {
    const b = block('a12')
    expect(b).toContain("i.account_id = 'ent-2007' and i.status = 'overdue'")
    expect(b).toContain('i.id is distinct from v_keep')
  })

  it('deletes only the leftovers, dependants first', () => {
    const deletes = code.match(/delete from public\.[a-z_]+/g) ?? []
    expect([...new Set(deletes)].sort()).toEqual([
      'delete from public.com_order', 'delete from public.loyalty_ledger', 'delete from public.orders',
      'delete from public.payment_attempts', 'delete from public.stock_unit_event', 'delete from public.subscriptions',
    ])
    const b = block('a13')
    expect(b.indexOf('delete from public.payment_attempts')).toBeLessThan(b.indexOf('delete from public.orders'))
    expect(b).toContain("l.id like 'ltx-26%'")
    expect(b).toContain("l.id like 'ltx-rdx-1101-26%'")
  })

  it('records itself in the audit log and checks itself without refusing live data', () => {
    expect(block('aud')).toContain("'aud-datapass-20261218200000'")
    const chk = block('chk')
    expect(chk).not.toMatch(/raise exception '/)
    expect(chk).toContain('data pass self-check')
  })
})
