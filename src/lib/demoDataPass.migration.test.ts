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

  it('is all or nothing: no area swallows its own error', () => {
    // one narrow exception: an old order score_order cannot score is counted, not fatal (area 8)
    const a8 = block('a8')
    expect(a8.split('exception when others').length - 1).toBe(1)
    expect(code.split('exception when others').length - 1).toBe(1)
    expect(code).not.toContain('lenient')
    for (const l of ['a13', 'a12', 'a1a', 'a1b', 'a1c', 'a1d', 'a1e', 'a1f', 'a1g', 'a4', 'a2a', 'a2b', 'a2c', 'a3',
                     'a5', 'a6', 'a7', 'a8', 'a9', 'a10', 'a11', 'a14']) {
      block(l)
    }
  })

  it('reads no table that no longer exists (consumer_tickets was dropped by 20260801200000)', () => {
    expect(code).not.toContain('consumer_tickets')
  })

  it('sends notifications only after Beacon, and only about things that exist', () => {
    expect(code.indexOf('<<a1g>>')).toBeGreaterThan(code.indexOf('end a5 $$;'))
    const b = block('a1g')
    expect(b).toContain("exists (select 1 from public.disputes d where d.id = 'dsp-dp-1009-1')")
    expect(b).toContain("o.order_ref = 'ord-d2612-s06' and o.status = 'held'")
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
    expect(block('a7')).toContain("public.sso_link('av-ke-44928801', 'telco1234', null)")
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

  it('changes no commission plan and relinks no existing requirement version', () => {
    expect(code).not.toContain('accept_category_plan')
    expect(code).not.toContain('propose_category_plan')
    expect(code).not.toMatch(/set requirement_version_id/)
    expect(code).not.toMatch(/insert into public\.identity_links/)
  })

  it('never back-scores a hold onto an order nobody held', () => {
    const b = block('a8')
    expect(b.indexOf("if v_s ->> 'band' = 'hold' then")).toBeLessThan(b.indexOf('insert into public.order_risk'))
  })

  it('numbers a certificate only once its quarter is closed for the seller', () => {
    const b = block('a2c')
    expect(b).toContain('s.closed_on > c.period_end')
    expect(b).toContain("else 'pending' end")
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
    expect(b).toContain("'ord-13013607-1', 'ord-13013607-2', 'ord-13093022-1', 'ord-13093022-2'")
    expect(b).toMatch(/if v_stub <> 6 then\s+raise exception/)
    expect(b).toContain("l.note = 'redeemed for wallet credit — ₹100'")
    expect(b).toMatch(/if v_a1 - v_b1 <> 100 \* v_suite or v_a2 - v_b2 <> 0 then\s+raise exception/)
    expect(b.indexOf("'sub', v_op")).toBeLessThan(b.indexOf('delete from public.orders'))
  })

  it('records itself in the audit log and checks itself without refusing live data', () => {
    expect(block('aud')).toContain("'aud-datapass-20261218200000'")
    const chk = block('chk')
    expect(chk).not.toMatch(/raise exception '/)
    expect(chk).toContain('data pass self-check')
  })
})
