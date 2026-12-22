// 20261217100000, checked without a database: pay on account (spec 30).
import { describe, it, expect } from 'vitest'
import { readFileSync, readdirSync } from 'node:fs'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const FILE = '20261217100000_pay_on_account.sql'
const read = (name: string) => readFileSync(new URL(name, dir), 'utf8').replace(/\r\n/g, '\n')
const strip = (s: string) => s.replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()
const sql = strip(read(FILE))

/** A function's body as defined in a given text, from its header to `end $$;` (or `$$;` for SQL). */
function fnIn(text: string, name: string): string {
  const at = text.indexOf(`create or replace function public.${name}(`)
  expect(at, `${name} is not defined`).toBeGreaterThanOrEqual(0)
  const plp = text.indexOf('end $$;', at)
  const sqlEnd = text.indexOf('\n$$;', at)
  const ends = [plp >= 0 ? plp + 7 : -1, sqlEnd >= 0 ? sqlEnd + 4 : -1].filter(n => n > 0)
  return text.slice(at, Math.min(...ends))
}
const fn = (name: string) => fnIn(sql, name)

/** The newest migration before this one that defines a function. */
function previous(name: string): { file: string; body: string } {
  const files = readdirSync(dir).filter(f => f.endsWith('.sql') && f < FILE).sort().reverse()
  for (const f of files) {
    const t = strip(read(f))
    if (t.includes(`create or replace function public.${name}(`)) return { file: f, body: fnIn(t, name) }
  }
  throw new Error(`no earlier definition of ${name}`)
}

/** The body with labels and whitespace normalised, for comparing copies. */
const norm = (s: string) => s.replace(/<<\w+>>/g, '').replace(/\s+/g, ' ').trim()

const WRITERS = ['place_requisition_order', 'release_credit_hold', 'post_settlement_line', 'bill_account_orders',
  'settlement_try', 'pii_build_view']

describe('pay on account migration', () => {
  it('is one transaction, after spec 15, ending with the schema reload', () => {
    expect(sql.trimStart().startsWith('begin;')).toBe(true)
    expect(sql.trimEnd().endsWith('commit;')).toBe(true)
    expect(sql.match(/^begin;/gm)?.length).toBe(1)
    expect(sql.lastIndexOf("notify pgrst, 'reload schema';")).toBeGreaterThan(sql.lastIndexOf('<<chk>>'))
    const files = readdirSync(dir).filter(f => f.endsWith('.sql')).sort()
    expect(files.indexOf(FILE)).toBeGreaterThan(files.indexOf('20261216100000_sales_reach_settlement_and_ledger.sql'))
  })

  it('adds on_account to the catalogue and to no market', () => {
    expect(sql).toMatch(/'bnpl','account'\)\)/)
    expect(sql).toContain("('on_account', 'on account', 'account',")
    expect(sql).toContain("delete from public.payment_method_markets where method_id = 'on_account';")
    expect(sql).not.toMatch(/insert into public\.payment_method_markets/)
    expect(sql).toContain("hint = 'card, wallet, carrier_billing, emi, on_account'")
  })

  it('stores days to pay as a number, filled once, copied to billing, protected view rebuilt', () => {
    expect(sql).toContain('alter table public.enterprise_contract add column if not exists net_days integer;')
    expect(sql).toContain('alter table public.enterprise_contract alter column net_days set not null;')
    expect(sql).toContain('check (net_days between 0 and 120)')
    expect(sql).toContain('alter table public.enterprise_billing add column if not exists net_days integer;')
    expect(sql).toContain("select public.pii_build_view('enterprise_billing');")
    expect(sql).toContain('so they are on net 30')
    const st = fn('stamp_contract_terms')
    expect(st).toContain('set terms = new.terms, net_days = new.net_days where account_id = new.account_id')
    expect(sql).toContain('after insert or update of terms, net_days, state, starts_on, ends_on on public.enterprise_contract')
    expect(fn('account_net_days')).toContain('public.contract_in_force(p_account)')
  })

  it('replaces each copied function with its latest definition, changing only what the spec says', () => {
    const cases: [string, string, string][] = [
      ['place_requisition_order', "'on account — net 30'", "'on_account'"],
      ['bill_account_orders', "coalesce(nullif(substring(coalesce(a.terms, '') from '(\\d+)'), '')::integer, 30)", 'public.account_net_days(g.account_id)'],
      ['open_subscription_invoice', "coalesce(nullif(substring(coalesce(a.terms, '') from '(\\d+)'), '')::integer, 30)", 'public.account_net_days(p_account)'],
    ]
    for (const [name, was, now] of cases) {
      const before = previous(name)
      expect(before.body, `${name} in ${before.file}`).toContain(was)
      const expected = norm(before.body.replace(was, now))
      expect(norm(fn(name)), `${name} differs from ${before.file} beyond the one change`).toBe(expected)
    }
    expect(previous('place_requisition_order').file).toBe('20261111200000_a_requisition_is_ordered_line_by_line.sql')
    expect(previous('bill_account_orders').file).toBe('20261113400000_a_business_is_invoiced_for_what_it_ordered.sql')
    expect(previous('open_subscription_invoice').file).toBe('20261128100000_followups_for_specs_13_14_17.sql')
    expect(previous('post_settlement_line').file).toBe('20261216100000_sales_reach_settlement_and_ledger.sql')
    expect(previous('settlement_line_unbalanced').file).toBe('20261216100000_sales_reach_settlement_and_ledger.sql')
    expect(previous('guard_requisition_credit').file).toBe('20260808500000_who_we_are_exposed_to_and_what_we_hold_against_it.sql')
    expect(previous('account_exposure').file).toBe('20260808500000_who_we_are_exposed_to_and_what_we_hold_against_it.sql')
    expect(previous('stamp_contract_terms').file).toBe('20260809100000_what_the_account_is_actually_buying_under.sql')
  })

  it('shows net_days on account_contract, appended to its latest copy, as its caller', () => {
    const at = sql.indexOf('create or replace view public.account_contract as')
    const view = sql.slice(at, sql.indexOf(';', at))
    expect(view).toMatch(/c\.sort_order,\s+c\.net_days\s+from public\.enterprise_contract c/)
    expect(view).toContain("when current_date > c.ends_on and c.superseded_by is not null then 'superseded'")
    expect(sql).toContain('alter view public.account_contract set (security_invoker = on);')
  })

  it('no longer parses the terms text in either billing function', () => {
    expect(fn('bill_account_orders')).not.toContain('substring(')
    expect(fn('open_subscription_invoice')).not.toContain('substring(')
  })

  it('counts exposure once at each step, other currencies at the latest rate', () => {
    const items = fn('account_exposure_items')
    expect(items).toContain("i.status in ('open', 'overdue', 'disputed')")
    expect(items).toContain('not coalesce(r.credit_hold, false)')
    expect(items).toContain('not exists (select 1 from public.orders o where o.requisition_id = r.id)')
    expect(items).toContain("o.payment_method = 'on_account'")
    expect(items).toContain('o.invoice_id is null')
    expect(items).toContain("not in ('cancelled', 'failed', 'refunded', 'awaiting_payment')")
    expect(items).toContain('o.created_at >= public.billing_floor()')
    expect(items).not.toContain('po_ref')
    for (const t of ['i.total, coalesce(i.currency', 'r.amount, coalesce(r.currency', 'o.total, coalesce(o.currency']) {
      expect(items).toContain(`public.fx_convert(${t}`)
    }
    const ex = fn('account_exposure')
    expect(ex).toContain('sum(x.converted)')
    const fx = fn('fx_convert')
    expect(fx).toContain("f.base = 'usd' and f.quote = p_from and f.as_of <= p_on")
    expect(fx).toContain('order by f.as_of desc limit 1')
    expect(fx).toContain('return null;')
    expect(sql).toContain('grant execute on function public.account_exposure(text) to authenticated;')
    expect(sql).toContain('grant execute on function public.account_exposure_unconverted(text) to authenticated;')
  })

  it('defines the billing floor once and reads it everywhere', () => {
    expect(fn('billing_floor')).toContain("timestamptz '2026-08-01 00:00:00+00'")
    expect(sql.match(/2026-08-01/g)?.length).toBe(1)
    expect(fn('order_is_billable')).toContain('p_order.created_at >= public.billing_floor()')
    expect(fn('settlement_line_account')).toContain('v_at < public.billing_floor()')
    const before = previous('order_is_billable')
    expect(norm(before.body.replace("timestamptz '2026-08-01 00:00:00+00'", 'public.billing_floor()'))).toBe(norm(fn('order_is_billable')))
  })

  it('never re-derives days to pay from the wording; a renewal keeps the previous figure', () => {
    const f = fn('fill_contract_net_days')
    expect(f).toMatch(/if new\.net_days is not null then\s+return new;/)
    expect(f).toContain('v_prev := old.net_days;')
    expect(f).toContain('order by (c.id = public.contract_in_force(new.account_id)) desc')
    expect(f).not.toMatch(/new\.terms is distinct from old\.terms/)
    const chk = sql.slice(sql.indexOf('<<chk>>'))
    expect(chk).toContain("set terms = '2/10 net 30', net_days = 30")
    expect(chk).toContain('moved net_days to % rather than keeping 30')
    expect(chk).toContain('took % days rather than the previous contract')
  })

  it('keeps the position view\'s columns in order and adds five, as its caller', () => {
    const at = sql.indexOf('create or replace view public.account_credit_position as')
    const view = sql.slice(at, sql.indexOf(';', at))
    const order = ['b.account_id', 'a.company', 'a.currency', 'lim.o_limit::numeric(12,2) as credit_limit', 'b.deposit_held', 'e.owed',
      'e.committed', 'as exposure', 'as headroom', 'as over_limit', 'c.band', 'c.next_review',
      'as overdue_count', 'as oldest_overdue_due', 'as net_days', 'as on_account,', 'as on_account_reason']
    let last = -1
    for (const o of order) {
      const i = view.indexOf(o, last + 1)
      expect(i, `${o} out of order`).toBeGreaterThan(last)
      last = i
    }
    expect(sql).toContain('alter view public.account_credit_position set (security_invoker = on);')
  })

  it('holds for a refused band, then overdue (not disputed), then a missing rate, then the limit, on insert too', () => {
    const g = fn('guard_requisition_credit')
    const a = g.indexOf("v_band = 'refused'"), b = g.indexOf('elsif v_od_id is not null'),
      c = g.indexOf('elsif v_norate is not null'), d = g.indexOf('v_ex.total + v_amt > v_limit then')
    expect(a).toBeGreaterThan(0)
    expect(b).toBeGreaterThan(a)
    expect(c).toBeGreaterThan(b)
    expect(d).toBeGreaterThan(c)
    expect(g).toContain("i.status = 'overdue'")
    expect(g).not.toContain('disputed')
    expect(g).toContain('v_amt := public.fx_convert(new.amount, coalesce(new.currency, v_acur), v_acur);')
    expect(g).not.toContain('v_ex.total + new.amount')
    for (const r of ['refused_band', 'overdue', 'no_rate', 'over_limit']) expect(g).toContain(`new.credit_hold_reason := '${r}'`)
    expect(g).toContain('against a limit of %s. finance can release it against an early payment.')
    expect(sql).toMatch(/create trigger z_guard_requisition_credit\s+before insert or update on public\.enterprise_requisitions/)
    expect(sql).toContain("check (credit_hold_reason is null or credit_hold_reason in ('refused_band', 'overdue', 'no_rate', 'over_limit'))")
    expect(sql).toContain("when lim.o_no_rate or (nr.n > 0 and lim.o_limit is not null) then 'no_rate'")
    expect(sql).toContain("when lim.o_limit is not null and e.total >= lim.o_limit then 'over_limit'")
    expect(g).toContain('from public.account_credit_limit(new.account_id) l')
    expect(sql).not.toMatch(/create or replace function public\.release_credit_hold\(/)
  })

  it('keeps orders before the floor off the receivable, and resolves an invoice-level fault', () => {
    expect(fn('collect_on_invoice_paid')).toContain("where f.id = 'posting:' || new.id and f.resolved_at is null")
    const chk = sql.slice(sql.indexOf('<<chk>>'))
    expect(chk).toContain('from before the billing floor')
    expect(chk).toContain('could not be reposted on live data')
  })

  it('answers credit figures only to the operator, the schedule and the account itself', () => {
    const who = fn('may_read_account_figures')
    expect(who).toContain('public.is_scheduler()')
    expect(who).toContain("public.current_persona() is not distinct from 'operator'")
    expect(who).toContain('public.current_account_id() is not distinct from p_account')
    for (const f of ['account_exposure', 'account_exposure_items', 'account_exposure_unconverted', 'account_credit_limit']) {
      const b = fn(f)
      expect(b, f).toContain('if not public.may_read_account_figures(p_account) then')
      expect(b, f).toContain("using errcode = '42501'")
    }
    expect(sql).toContain('revoke all on function public.may_read_account_figures(text) from public, anon, authenticated;')
    expect(sql).toContain('revoke all on function public.account_exposure(text) from public, anon;')
    const chk = sql.slice(sql.indexOf('<<chk>>'))
    expect(chk).toContain("a business user was refused their own account''s credit figures")
    expect(chk).toContain("a business user read another account''s credit figures")
    expect(chk).toContain("a shopper read a business account''s credit figures")
  })

  it('compares the limit and the exposure in one currency, in the view and the guard', () => {
    const l = fn('account_credit_limit')
    expect(l).toContain('o_limit := public.fx_convert(v_lim, coalesce(v_bcur, v_acur), v_acur);')
    expect(l).toContain('o_no_rate := v_lim is not null and o_limit is null;')
    expect(sql).toContain('round(lim.o_limit - e.total, 2) as headroom')
    expect(sql).toContain('(e.total > lim.o_limit) as over_limit')
    const chk = sql.slice(sql.indexOf('<<chk>>'))
    expect(chk).toContain('was not compared in % at the latest rate')
    expect(chk).toContain('the guard did not compare against the limit converted from')
    expect(chk).toContain('was not no_rate in the guard (%) and the view (%)')
  })

  it('writes the backfill audit row only when the run changed something', () => {
    const bf = sql.slice(sql.indexOf('<<bf>>'), sql.indexOf('<<chk>>'))
    expect(bf).toContain('if v_rewrote = 0 and v_held = 0 and v_posted = 0 and v_faults = 0 then')
  })

  it('posts orders on account to the receivable and collects on payment, by difference', () => {
    expect(sql).toContain("('order.gross.account', '1100', '2010',")
    expect(sql).toContain("('order.refund.account', '2010', '1100',")
    expect(sql).toContain("('order.collected', '1010', '1100',")
    for (const f of ['post_settlement_line', 'settlement_line_unbalanced']) {
      const b = fn(f)
      expect(b).toContain('public.settlement_line_account(p_line)')
      expect(b).toContain("('order.gross.account'")
      expect(b).toContain("('order.refund.account'")
      expect(b).toContain("('order.collected'")
    }
    const p = fn('post_settlement_line')
    expect(p).toContain('v_delta := v_c.want - v_posted;')
    expect(p).toContain('continue when v_delta = 0;')
    expect(p).toContain('v_gap := public.settlement_line_unbalanced(p_line);')
    const u = fn('settlement_line_unbalanced')
    expect(u).toContain('seller payable (%s) moved %s against the net %s.')
    expect(u).toContain('receivable (%s) moved %s against %s still owed.')
    const c = fn('collect_on_invoice_paid')
    expect(c).toContain("perform public.settlement_try('posting', v_l.id);")
    expect(c).toContain('exception when others then')
    expect(sql).toMatch(/after update of status on public\.enterprise_invoices/)
  })

  it('rewrites the old spellings, names anything else, and reposts every line on account', () => {
    const bf = sql.slice(sql.indexOf('<<bf>>'), sql.indexOf('<<chk>>'))
    expect(bf).toContain("o.payment_method like 'on account%' or o.payment_method = 'invoice'")
    expect(bf).toContain('name another way of paying and are left as they are')
    expect(bf).toContain("v_n := public.settlement_try('posting', v_line.id);")
    expect(bf).toContain('insert into public.operator_audit_log')
  })

  it('writers are definers with a search path and hidden from the API', () => {
    for (const f of ['account_net_days', 'guard_requisition_credit', 'stamp_contract_terms', 'fill_contract_net_days',
      'collect_on_invoice_paid', 'settlement_line_account', 'post_settlement_line', 'settlement_line_unbalanced',
      'bill_account_orders', 'open_subscription_invoice']) {
      expect(fn(f), f).toMatch(/security definer set search_path (to 'public'|= public)/)
      expect(sql, f).toMatch(new RegExp(`revoke all on function public\\.${f}\\([^)]*\\) from public, anon, authenticated;`))
    }
  })

  it('self-checks every case the spec lists, rolled back with ZZ999', () => {
    const chk = sql.slice(sql.indexOf('<<chk>>'))
    expect(chk.indexOf('public.is_scheduler()')).toBeLessThan(chk.indexOf('raise exception using errcode'))
    for (const s of [
      'on_account is offered in a market', 'still spell on account their own way',
      'an approval under the limit was held', 'was ordered as % rather than on_account',
      'was not held over_limit', 'does not give the corrected exposure',
      'a disputed invoice held an approval', 'was not held overdue', 'a refused band did not hold',
      'inserted already approved past the limit was not held', 'did not refuse a held requisition',
      'release_credit_hold did not place', 'was not counted once', 'counted twice or not at all',
      'did not clear the exposure', 'was not counted at its rate', 'was not held no_rate', 'a held requisition was counted',
      'did not refuse a requisition held for an overdue invoice', 'did not refuse a requisition held for a refused band',
      'posted % to order.refund.account', 'a refund after payment left the bank', 'an invoice back from paid left the bank',
      'did not reach billing', 'account_net_days does not follow the contract', 'is due % rather than % days',
      'no dr 1100 / cr 2010 posting', 'moved the bank by % and the receivable by', 'collected % against % gross less refunds',
      'a second post of a collected line posted again', 'do not balance after the repost',
      'the settlement run was changed', 'a settlement statement changed', 'the lines under a settlement statement changed',
      'exposure % % before, % after', 'charge no tax (reverse charge or exempt)',
    ]) expect(chk, s).toContain(s)
    expect(chk).toContain("errcode = 'zz999'")
    expect(chk).toContain("exception when sqlstate 'zz999' then")
  })

  it('self-check raises only its own failures: live data and writer faults are said', () => {
    const chk = sql.slice(sql.indexOf('<<chk>>'))
    for (const m of chk.matchAll(/v_(?:ref|res) := public\.(place_requisition_order|bill_account_orders)\(/g)) {
      // the call sits in a block whose handler follows before the block ends
      const after = chk.slice(m.index!, m.index! + 900)
      const handler = after.indexOf('exception when others then')
      expect(handler, `unguarded writer call: ${after.slice(0, 80)}`).toBeGreaterThan(0)
      expect(after.slice(0, handler)).not.toMatch(/end;/)
    }
  })

  it('never calls a writer inside an IF condition (scalar subqueries there run first)', () => {
    const conditions = [...sql.matchAll(/\b(?:if|elsif)\s+([\s\S]*?)\s+then\b/g)].map(m => m[1])
      .filter(c => !c.includes(';'))
      .map(c => c.replace(/'[^']*'/g, "''"))
    expect(conditions.length).toBeGreaterThan(20)
    for (const c of conditions) {
      for (const w of WRITERS) expect(c, `IF condition calls ${w}: ${c.slice(0, 120)}`).not.toContain(`${w}(`)
    }
  })

  it('names every block, never qualifies a FOR loop variable, has no bare CASE statement', () => {
    const labels = [...sql.matchAll(/<<(\w+)>>/g)].map(m => m[1])
    const dollar = [...sql.matchAll(/\bas \$\$\s*\n?\s*(<<\w+>>)?/g)]
    const doBlocks = [...sql.matchAll(/\bdo \$\$\s*\n\s*(<<\w+>>)?/g)]
    for (const d of doBlocks) expect(d[1], 'a DO block without a label').toBeTruthy()
    const plpgsql = [...sql.matchAll(/language plpgsql[^$]*\$\$\s*\n?\s*(<<\w+>>)?/g)]
    for (const p of plpgsql) expect(p[1], 'a plpgsql function without a label').toBeTruthy()
    expect(dollar.length).toBeGreaterThan(0)
    const loopVars = [...new Set([...sql.matchAll(/\bfor\s+(\w+)\s+in\b/g)].map(m => m[1]))]
    for (const l of labels) for (const v of loopVars) expect(sql).not.toMatch(new RegExp(`\\b${l}\\.${v}\\b`))
    expect(sql).not.toContain('end case;')
  })

  it('reads no tagged column of a table it added to without going through the protected view', () => {
    // enterprise_billing is tagged: the view and the functions here read only its untagged columns.
    for (const tagged of ['holder', 'account_number', 'mandate_signed_by', 'billing_contact']) {
      expect(sql).not.toMatch(new RegExp(`\\bb\\.${tagged}\\b`))
    }
  })
})
