// 20261220100000, checked without a database: reverse-charge and exempt
// invoices in the ledger (the spec 30 ledger gap).
import { describe, it, expect } from 'vitest'
import { readFileSync, readdirSync } from 'node:fs'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const FILE = '20261220100000_reverse_charge_and_exempt_in_the_ledger.sql'
const read = (name: string) => readFileSync(new URL(name, dir), 'utf8').replace(/\r\n/g, '\n')
const strip = (s: string) => s.replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()
const raw = read(FILE)
const sql = strip(raw)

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

/** Labels and whitespace normalised, for comparing copies. */
const norm = (s: string) => s.replace(/<<\w+>>/g, '').replace(/\s+/g, ' ').trim()

const GUARD_WAS = 'if v_l.gross - v_l.commission - v_l.fees < 0 then'
const GUARD_SIGN = "if v_l.source = 'tax_basis' then if (v_l.commission <> 0 and sign(v_l.commission) <> sign(v_l.gross)) " +
  'or (v_l.fees <> 0 and sign(v_l.fees) <> sign(v_l.gross)) or abs(v_l.commission + v_l.fees) > abs(v_l.gross) then'

describe('reverse charge in the ledger migration', () => {
  it('is one transaction, after spec 32, ending with the schema reload', () => {
    expect(sql.trimStart().startsWith('begin;')).toBe(true)
    expect(sql.match(/^begin;/gm)?.length).toBe(1)
    expect(sql.match(/^commit;/gm)?.length).toBe(1)
    expect(sql.lastIndexOf("notify pgrst, 'reload schema';")).toBeGreaterThan(sql.lastIndexOf('<<chk>>'))
    const files = readdirSync(dir).filter(f => f.endsWith('.sql')).sort()
    expect(files.indexOf(FILE)).toBeGreaterThan(files.indexOf('20261219100000_usage_billing.sql'))
  })

  it('adds the tax basis to lines and invoices, the source and the fault kind', () => {
    expect(sql).toContain("alter table public.settlement_lines add column if not exists tax_basis text not null default 'standard';")
    expect(sql).toContain("alter table public.enterprise_invoices add column if not exists tax_basis text not null default 'standard';")
    expect(sql).toContain("check (tax_basis in ('standard', 'reverse_charge', 'exempt'))")
    expect(sql).toContain("check (source is null or source in ('order', 'subscription', 'refund', 'tax_basis'))")
    expect(sql).toContain("check (kind in ('part', 'order', 'invoice_line', 'refund', 'posting', 'retax'))")
  })

  it('lets only a correcting line carry negative figures', () => {
    for (const col of ['gross', 'tax', 'commission', 'fees']) {
      expect(sql).toContain(`add constraint settlement_lines_${col}_check\n  check (${col} >= 0 or source = 'tax_basis');`)
    }
    expect(sql).toContain("check (fee_flat >= 0 and (fee_flat <= fees or (source = 'tax_basis' and fee_flat = 0)))")
    expect(sql).not.toMatch(/refunds_check/)
  })

  it('raises no NOTICE of its own before the size of the correction', () => {
    const first = sql.indexOf('raise notice')
    expect(sql.slice(first, first + 200)).toContain('ledger gap:')
    const before = sql.slice(0, sql.indexOf('<<bf>>'))
    expect(before).not.toContain('drop constraint if exists')
    expect(before.match(/drop trigger if exists [a-z_]+/g)).toEqual(['drop trigger if exists zz_collect_on_invoice_paid'])
  })

  it('works out which basis a line wants from its invoice, else its account', () => {
    const acc = fn('account_tax_basis')
    expect(acc.indexOf("'reverse_charge'")).toBeLessThan(acc.indexOf("'exempt'"))
    const otb = fn('order_tax_basis')
    expect(otb).toContain("v_pm is distinct from 'on_account'")
    expect(otb).toContain('v_at < public.billing_floor()')
    expect(otb).toContain('coalesce(v_basis, public.account_tax_basis(v_acc))')
    const sltb = fn('settlement_line_tax_basis')
    expect(sltb).toContain('public.settlement_line_account(p_line)')
    expect(sltb).toContain("return 'standard';")
  })

  it('prices an untaxed line exactly as the invoice line is written', () => {
    const inv = previous('bill_account_orders').body
    expect(inv).toContain('round(x.price * x.quantity / x.gross, 2)')
    expect(inv).toContain('1 + coalesce(o.tax_rate, m.tax_rate, 0) / 100.0 as gross')
    const wi = fn('settlement_write_items')
    expect(wi).toContain('round(i.price * i.quantity / (1 + wi.v_rt / 100.0), 2)')
    expect(wi).toContain('v_rt := coalesce(v_o.tax_rate,')
    const fig = fn('settlement_line_retax_figures')
    expect(fig).toContain('round(v_price * v_qty / (1 + v_rt / 100.0), 2)')
    expect(fig).toContain('v_rt := coalesce(v_otax, v_mrate, 0);')
    expect(fig).toContain('o_fees := least(o_fees, greatest(o_gross - o_commission, 0));')
    expect(fig).toContain('o_fee_flat := least(v_l.fee_flat, o_fees);')
  })

  it('re-taxes by difference: rewrites an unsettled line, corrects a settled one in the open period', () => {
    const rt = fn('settlement_line_retax')
    expect(rt).toContain("if v_w.o_basis = v_l.tax_basis then\n      return 0;")
    expect(rt).toContain("raise exception 'refunds of % exceed the untaxed gross %; the operator decides.'")
    expect(rt).toContain("v_id := 'sl-tb-' || p_line || '-' || (v_c.n + 1);")
    expect(rt).toContain("public.settlement_line_date(v_l.partner_id, coalesce(v_l.late_from, v_l.occurred_on))")
    expect(rt).toContain("'tax_basis', v_l.part_id, p_line,")
    expect(rt).toContain('v_dg - v_dc - v_df')
    expect(rt).toContain("format('tax not collected: %s · %s'")
    // a settled line is never updated
    const settled = rt.slice(rt.indexOf('select count(*) as n, coalesce(sum(c.gross), 0)'))
    expect(settled).not.toMatch(/update public\.settlement_lines/)
  })

  it('replaces each copied function with its latest definition, changing only what the spec says', () => {
    const cases: [string, string, [string, string][]][] = [
      ['settlement_line_account', '20261217100000_pay_on_account.sql', [
        ["v_src not in ('order', 'refund')", "v_src not in ('order', 'refund', 'tax_basis')"]]],
      ['collect_on_invoice_paid', '20261217100000_pay_on_account.sql', [
        ["where l.source in ('order', 'refund')", "where l.source in ('order', 'refund', 'tax_basis')"]]],
      ['apply_category_plan_rates', '20261216100000_sales_reach_settlement_and_ledger.sql', [
        ['and l.occurred_on between p_from and p_to and not g.seeded',
          "and l.occurred_on between p_from and p_to and l.source is distinct from 'tax_basis' and not g.seeded"]]],
      ['settlement_try', '20261216100000_sales_reach_settlement_and_ledger.sql', [
        ['v_n := public.post_settlement_line(p_ref); else',
          "v_n := public.post_settlement_line(p_ref); elsif p_kind = 'retax' then v_n := public.settlement_line_retax(p_ref); else"],
        ["elsif p_kind = 'posting' then select", "elsif p_kind in ('posting', 'retax') then select"]]],
      ['post_settlement_line', '20261217100000_pay_on_account.sql', [
        [GUARD_WAS + " raise exception 'the entry for % does not balance: commission and fees (%) exceed the gross %. not posted.', p_line, v_l.commission + v_l.fees, v_l.gross; end if;",
          GUARD_SIGN + " raise exception 'the entry for % does not balance: commission and fees (%) do not have the sign of the gross %, or exceed it. not posted.', p_line, v_l.commission + v_l.fees, v_l.gross; end if; elsif v_l.gross - v_l.commission - v_l.fees < 0 then raise exception 'the entry for % does not balance: commission and fees (%) exceed the gross %. not posted.', p_line, v_l.commission + v_l.fees, v_l.gross; end if;"]]],
      ['settlement_line_unbalanced', '20261217100000_pay_on_account.sql', [
        [GUARD_WAS + " v_out := format('commission and fees (%s) exceed the gross %s.', v_l.commission + v_l.fees, v_l.gross); end if;",
          GUARD_SIGN + " v_out := format('commission and fees (%s) do not have the sign of the gross %s, or exceed it.', v_l.commission + v_l.fees, v_l.gross); end if; elsif v_l.gross - v_l.commission - v_l.fees < 0 then v_out := format('commission and fees (%s) exceed the gross %s.', v_l.commission + v_l.fees, v_l.gross); end if;"]]],
      ['open_subscription_invoice', '20261217100000_pay_on_account.sql', [
        ['v_sort integer; begin', 'v_sort integer; v_basis text; begin'],
        ["v_rate := 0; v_note := format('reverse charge", "v_rate := 0; v_basis := 'reverse_charge'; v_note := format('reverse charge"],
        ["v_rate := 0; v_note := format('exempt", "v_rate := 0; v_basis := 'exempt'; v_note := format('exempt"],
        ['v_rate := m.tax_rate; v_note', "v_rate := m.tax_rate; v_basis := 'standard'; v_note"],
        ['fx_rate, fx_as_of) values', 'fx_rate, fx_as_of, tax_basis) values'],
        ['v_fx, v_fx_at);', 'v_fx, v_fx_at, v_basis);']]],
    ]
    cases.push(['write_subscription_settlement_line', '20261219100000_usage_billing.sql', [
      ['v_pname text; begin', 'v_pname text; v_basis text; v_trate numeric; begin'],
      ['v_orig := v_il.amount + round(v_il.amount * coalesce(v_inv.tax_rate, 0) / 100, 2);',
        "v_basis := coalesce(v_inv.tax_basis, 'standard'); v_trate := (case when v_basis = 'standard' then coalesce(v_inv.tax_rate, 0) else 0 end); v_orig := v_il.amount + round(v_il.amount * v_trate / 100, 2);"],
      ['settlement_line_money(v_gross, v_inv.tax_rate, v_crate, v_fees, 0)', 'settlement_line_money(v_gross, v_trate, v_crate, v_fees, 0)'],
      ['written_at = now() where l.id = v_exist.id', 'written_at = now(), tax_basis = wss.v_basis where l.id = v_exist.id'],
      ['held_reason, held_for, late_from, written_at) values', 'held_reason, held_for, late_from, written_at, tax_basis) values'],
      ['v_date.o_late_from end, now()); end if;', 'v_date.o_late_from end, now(), v_basis); end if;']]])
    for (const [name, file, reps] of cases) {
      const before = previous(name)
      expect(before.file, name).toBe(file)
      let expected = norm(before.body)
      for (const [was, now] of reps) {
        expect(expected, `${name}: ${was}`).toContain(was)
        expected = expected.split(was).join(now)
      }
      expect(norm(fn(name)), `${name} differs from ${file} beyond the spec's change`).toBe(expected)
    }
    expect(previous('bill_account_orders').file).toBe('20261217100000_pay_on_account.sql')
    expect(previous('settlement_write_items').file).toBe('20261216100000_sales_reach_settlement_and_ledger.sql')
  })

  it('bill_account_orders stamps the invoice and re-taxes what it contradicts, nothing else', () => {
    const before = norm(previous('bill_account_orders').body)
    let expected = before
    const reps: [string, string][] = [
      ["skips jsonb := '[]'::jsonb; begin", "skips jsonb := '[]'::jsonb; v_basis text; v_rl record; begin"],
      ["raise exception 'only the schedule, or the marketplace, raises invoices.';",
        "raise exception 'only the schedule, or the marketplace, raises invoices.' using errcode = '42501';"],
      ["v_rate := 0; v_note := format('reverse charge", "v_rate := 0; v_basis := 'reverse_charge'; v_note := format('reverse charge"],
      ["v_rate := 0; v_note := format('exempt", "v_rate := 0; v_basis := 'exempt'; v_note := format('exempt"],
      ['v_rate := m.tax_rate; v_note', "v_rate := m.tax_rate; v_basis := 'standard'; v_note"],
      ['fx_rate, fx_as_of) values', 'fx_rate, fx_as_of, tax_basis) values'],
      ['g.currency, v_fx, v_fx_at);', 'g.currency, v_fx, v_fx_at, v_basis);'],
      ['n_inv := n_inv + 1; end loop;',
        "n_inv := n_inv + 1; for v_rl in select l.id from public.settlement_lines l where l.source = 'order' and l.held_reason is null " +
        'and l.order_ref in (select o.order_ref from public.orders o where o.invoice_id = v_id) order by coalesce(l.late_from, l.occurred_on), l.id loop ' +
        'if public.settlement_line_carried_basis(v_rl.id) is distinct from public.settlement_line_tax_basis(v_rl.id) then ' +
        "perform public.settlement_try('retax', v_rl.id); end if; end loop; end loop;"],
    ]
    for (const [was, now] of reps) {
      expect(expected, was).toContain(was)
      expected = expected.split(was).join(now)
    }
    expect(norm(fn('bill_account_orders'))).toBe(expected)
  })

  it('settlement_write_items changes only the untaxed price, its tax and the recorded basis', () => {
    let expected = norm(previous('settlement_write_items').body)
    const reps: [string, string][] = [
      ['v_o public.orders%rowtype;', 'v_o record;'],
      ['select * into v_o from public.orders o where o.id = p_order;',
        'select o.id, o.status, o.account_id, o.tax_rate, o.order_ref, o.created_at, o.currency into v_o from public.orders o where o.id = p_order;'],
      ['v_rf record; begin', 'v_rf record; v_basis text; v_rt numeric; begin'],
      ['v_r := coalesce(v_o.tax_rate, 0); insert into s15_scope',
        'v_r := coalesce(v_o.tax_rate, 0); v_basis := public.order_tax_basis(v_o.order_ref); v_rt := coalesce(v_o.tax_rate, ' +
        '(select mk.tax_rate from public.enterprise_accounts ea join public.markets mk on mk.code = ea.market where ea.id = v_o.account_id), 0); insert into s15_scope'],
      ['p.category_id, i.quantity, case when v_o.account_id is null',
        "p.category_id, i.quantity, case when wi.v_basis <> 'standard' then round(i.price * i.quantity / (1 + wi.v_rt / 100.0), 2) when v_o.account_id is null"],
      ['settlement_line_money(v_gross, v_o.tax_rate, v_crate, v_fees, 0)',
        "settlement_line_money(v_gross, (case when wi.v_basis = 'standard' then v_o.tax_rate else 0 end), v_crate, v_fees, 0)"],
      ['written_at = now() where l.order_item_id', 'written_at = now(), tax_basis = wi.v_basis where l.order_item_id'],
      ['held_reason, held_for, late_from, written_at) values', 'held_reason, held_for, late_from, written_at, tax_basis) values'],
      ['v_date.o_late_from end, now()); end if;', 'v_date.o_late_from end, now(), v_basis); end if;'],
    ]
    for (const [was, now] of reps) {
      expect(expected, was).toContain(was)
      expected = expected.split(was).join(now)
    }
    expect(norm(fn('settlement_write_items'))).toBe(expected)
  })

  it('backfills by difference, says the size first, tells each seller once and audits only a run that moved', () => {
    const bf = sql.slice(sql.indexOf('<<bf>>'), sql.indexOf('<<chk>>'))
    expect(bf).toContain("like 'reverse charge —%' then 'reverse_charge'")
    expect(bf).toContain("like 'exempt —%' then 'exempt'")
    expect(bf).toContain('alter table public.enterprise_invoices disable trigger guard_enterprise_invoice_currency;')
    expect(bf.indexOf('not pg_has_role(current_user,')).toBeGreaterThan(-1)
    expect(bf.indexOf('not pg_has_role(current_user,')).toBeLessThan(bf.indexOf('disable trigger'))
    expect(bf).toContain("using errcode = '42501'")
    expect(bf).toContain('alter table public.enterprise_invoices enable trigger guard_enterprise_invoice_currency;')
    expect(bf).toContain("l.source = 'subscription' and l.invoice_line_id = il.id")
    expect(bf.indexOf("raise notice 'ledger gap: % (% sales)")).toBeLessThan(bf.indexOf("settlement_try('retax'"))
    expect(bf).toContain("public.settlement_try('retax', v_line.line_id)")
    expect(bf).toContain("'inapp'")
    expect(bf).toContain("'tax corrected on reverse-charge and exempt sales'")
    expect(bf).toContain("'aud-ledgergap-backfill-'")
    expect(bf).toContain('if v_inv = 0 and v_subs = 0 and v_ret = 0 and v_corr = 0 then\n    return;')
  })

  it('self-checks the shape, the statements, both retax paths, the invoice path, the gap and the balance', () => {
    const chk = sql.slice(sql.indexOf('<<chk>>'))
    for (const s of ['---- 1. the shape', '---- 2. raised statements are unchanged', '---- 3. the round trip',
      '---- 4. a settled line on account', '---- 5. the invoice path', '---- 6. the gap after the backfill',
      '---- 7. every line the backfill touched']) {
      expect(raw.toLowerCase()).toContain(s)
    }
    expect(chk.match(/errcode = 'zz999'/g)!.length).toBeGreaterThanOrEqual(10)
    expect(chk).toContain('public.bill_account_orders(current_date)')
    expect(chk).toContain("update public.enterprise_invoices i set status = 'paid', paid_on = current_date")
  })

  it('keeps every function off the API and follows the house rules', () => {
    for (const f of ['account_tax_basis(text)', 'order_tax_basis(text)', 'settlement_line_tax_basis(text)',
      'settlement_line_carried_basis(text)', 'settlement_line_retax_figures(text)', 'settlement_line_retax(text)']) {
      expect(sql).toContain(`revoke all on function public.${f} from public, anon, authenticated;`)
    }
    expect(sql).not.toMatch(/=\s*any\s*\(\(select/)
    expect(sql).not.toContain('consumer_tickets')
    expect(sql).not.toMatch(/buyer_name|buyer_email|shipping_address/)
    expect(sql).not.toMatch(/grant execute/)
    for (const name of ['settlement_line_retax', 'settlement_line_retax_figures', 'order_tax_basis', 'settlement_line_tax_basis']) {
      expect(fn(name)).toContain('security definer set search_path = public')
    }
  })
})
