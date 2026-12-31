// 20261231500000, checked without a database: the ledger follow-ups (I3 and
// the ledger gap's deferred minors). One transaction that checks itself
// last; each replaced function is its latest copy with only the stated
// changes; no grant to anon; no spec 25 column read from a base table.
import { describe, it, expect } from 'vitest'
import { readFileSync, readdirSync } from 'node:fs'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const FILE = '20261231500000_ledger_follow_ups.sql'
const read = (name: string) => readFileSync(new URL(name, dir), 'utf8').replace(/\r\n/g, '\n')
const strip = (s: string) => s.replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()
const raw = read(FILE)
const sql = strip(raw)

function fnIn(text: string, name: string): string | null {
  const m = new RegExp(`create (or replace )?function (public\\.)?${name}\\(`).exec(text)
  if (!m) return null
  const open = text.indexOf('$$', m.index)
  const close = text.indexOf('$$;', open + 2)
  return text.slice(m.index, close + 3)
}
function latestBefore(name: string): { file: string; body: string } {
  const files = readdirSync(dir).filter(f => f.endsWith('.sql') && f < FILE).sort().reverse()
  for (const f of files) {
    const body = fnIn(strip(read(f)), name)
    if (body) return { file: f, body }
  }
  throw new Error(`no earlier definition of ${name}`)
}
const lines = (s: string) => s.replace(/public\./g, '').split('\n').map(l => l.replace(/\s+/g, ' ').trim()).filter(Boolean)
/** Every line of the old body is in the new one, in order, apart from the changed ones. */
function keepsEveryLine(was: string, now: string, changed: string[] = []): string[] {
  const n = lines(now)
  const missing: string[] = []
  let at = 0
  for (const l of lines(was)) {
    if (changed.some(c => l.includes(c))) continue
    const i = n.indexOf(l, at)
    if (i < 0) missing.push(l)
    else at = i + 1
  }
  return missing
}
const now = (name: string) => fnIn(sql, name)!

describe('ledger follow-ups, as a migration', () => {
  it('sorts after spec 38 part 8 and is one transaction that checks itself last', () => {
    const files = readdirSync(dir).filter(f => f.endsWith('.sql')).sort()
    expect(files.indexOf(FILE)).toBeGreaterThan(files.indexOf('20261231300000_links_and_personal_data.sql'))
    expect(sql.trim().startsWith('begin;')).toBe(true)
    expect(sql.match(/^begin;$/gm)?.length).toBe(1)
    expect(sql.match(/^commit;$/gm)?.length).toBe(1)
    expect(sql).toMatch(/notify pgrst, 'reload schema';\s*commit;\s*$/)
    const last = sql.slice(sql.lastIndexOf('<<chk>>'))
    expect(last).toContain("raise exception using errcode = 'zz999'")
    expect(last).toContain("when sqlstate 'zz999' then null;")
    expect(sql.lastIndexOf('<<chk>>')).toBeGreaterThan(sql.lastIndexOf('create or replace function'))
  })

  it('apply_refund_to_settlement is the part 3 copy, with the untaxed rule added and refunds read by column', () => {
    const was = latestBefore('apply_refund_to_settlement')
    expect(was.file).toBe('20261229300000_wallets_refunds_and_invoices_move_through_functions.sql')
    const body = now('apply_refund_to_settlement')
    expect(keepsEveryLine(was.body, body, ['v_r refunds%rowtype', 'select * into v_r from', 'if not found or v_r.first_party'])).toEqual([])
    expect(body).toContain('if v_r.first_party or v_r.partner_id is null then return 0; end if;')
    expect(body).not.toContain('select * into v_r')
    expect(body).not.toMatch(/\b(r\.customer|r\.detail|r\.evidence)\b/)
    expect(body).toContain('v_basis := settlement_line_carried_basis(v_line.id)'.replace('settlement', 'public.settlement'))
    /* C1 (fix round 1): applied as stated, never scaled; a cent over is absorbed */
    expect(body).not.toContain('v_want := round(v_want / (1 +')
    expect(body).toContain('v_stated := v_want;')
    expect(body).toContain('if v_excess > 0.01 then')
    expect(body).toContain('select sum(round(i.price * i.quantity / (1 + v_rt / 100.0), 2)) into v_gross')
    expect(body).toContain("perform public.settlement_fault('refund_untaxed', p_refund, v_r.partner_id,")
    expect(body).toContain("where f.id = 'refund_untaxed:' || p_refund and f.resolved_at is null;")
    /* the lock and the cap of part 3 are kept */
    expect(body).toContain("pg_advisory_xact_lock(hashtextextended('refund_line:'")
    expect(body).toContain('v_cap := round(v_gross - v_other, 2);')
  })

  it('settlement_try is the latest copy with the refund_untaxed kind, which it does not clear itself', () => {
    const was = latestBefore('settlement_try')
    expect(was.file).toBe('20261220100000_reverse_charge_and_exempt_in_the_ledger.sql')
    const body = now('settlement_try')
    expect(keepsEveryLine(was.body, body,
      ["elsif p_kind = 'refund' then", 'where f.id = p_kind'])).toEqual([])
    /* I1 (fix round 1): the catch-all is kept; schema errors re-raised only under the self-check's flag */
    expect(body).toContain("if coalesce(current_setting('settlement.strict', true), '') = 'on'")
    expect(body).toContain("and sqlstate in ('42703', '42883', '42p01', '42804', '42702') then")
    expect(body).not.toMatch(/when sqlstate '42703'/)
    expect(body).toContain("and p_kind <> 'refund_untaxed';")
    expect(body).toContain("elsif p_kind in ('refund', 'refund_untaxed') then")
    expect(sql).toMatch(/check \(kind in \('part', 'order', 'invoice_line', 'refund', 'posting', 'retax', 'reseller', 'refund_untaxed'\)\)/)
  })

  it('bill_account_orders is the latest copy, testing orders by column (M3) and skipping untaxed-to-untaxed settled lines (M4)', () => {
    const was = latestBefore('bill_account_orders')
    expect(was.file).toBe('20261220100000_reverse_charge_and_exempt_in_the_ledger.sql')
    const body = now('bill_account_orders')
    const missing = keepsEveryLine(was.body, body, [
      'order_is_billable(o, bl.v_before)', 'select l.id', 'from settlement_lines l',
      "where l.source = 'order'", 'and l.order_ref in', 'order by coalesce(l.late_from',
      'if settlement_line_carried_basis(v_rl.id)', "perform settlement_try('retax'", 'end if;', 'end loop;'])
    expect(missing).toEqual([])
    expect(body).not.toContain('order_is_billable(o,')
    expect(body.match(/order_is_billable_cols\(o\.account_id, o\.invoice_id, o\.created_at, o\.failed, o\.status, o\.stages, o\.stage, bl\.v_before\)/g)?.length).toBe(4)
    expect(body).toContain("and not (v_rl.statement_id is not null and v_cb <> 'standard' and v_wb <> 'standard')")
    expect(body).toContain("where f.id = 'retax:' || v_rl.id and f.resolved_at is null;")
    expect(body).toContain("errcode = '42501'")
  })

  it('the narrowed helper is the same test as order_is_billable, on columns', () => {
    const old = latestBefore('order_is_billable').body
    const body = now('order_is_billable_cols')
    const norm = (s: string) => lines(s.slice(s.indexOf('$$'))).join(' ').replace(/p_order\./g, 'p_')
    expect(norm(body)).toBe(norm(old))
    expect(body).toContain('language sql stable')
  })

  it('the reports count tax corrections as no line (M5) and are otherwise their latest copies', () => {
    for (const name of ['report_commission_by_seller', 'report_sales_by_category']) {
      const was = latestBefore(name)
      expect(was.file).toBe('20261225100000_channel_reseller_sales.sql')
      const body = now(name)
      expect(keepsEveryLine(was.body, body, ['count(*)::bigint', 'select l.partner_id, l.category_id, l.gross, l.tax, l.commission,'])).toEqual([])
      expect(body).toMatch(/\(count\(\*\) filter \(where [xl]\.source is distinct from 'tax_basis'\)\)::bigint/)
      expect(sql).toContain(`grant execute on function public.${name}(jsonb) to authenticated;`)
    }
  })

  it('grants nothing to anon and marks every internal function', () => {
    expect(sql).not.toMatch(/grant [^;]* to [^;]*\banon\b/)
    for (const sig of ['apply_refund_to_settlement(text)', 'settlement_try(text, text)', 'bill_account_orders(date)',
      'order_is_billable_cols(text, text, timestamptz, boolean, text, text[], integer, timestamptz)']) {
      expect(raw).toContain(`revoke all on function public.${sig} from public, anon, authenticated; -- internal: no client role`)
    }
  })

  it('never writes ANY over a subquery, and re-raises the schema errors first', () => {
    expect(sql).not.toMatch(/=\s*any\s*\(\s*\(\s*select/)
    /* settlement_try is the one documented exception (I1): its job is to turn any failure into a fault. */
    const st = now('settlement_try')
    const rest = sql.replace(st, '')
    for (const h of rest.split('when others then').slice(1)) {
      const before = rest.slice(0, rest.indexOf(h)).slice(-400)
      expect(before).toContain("sqlstate '42703' or sqlstate '42883' or sqlstate '42p01' or sqlstate '42804' or sqlstate '42702' then raise;")
    }
  })

  it('checks itself: the untaxed refund, its fault and retry, the standard case, the invoice run and the report counts', () => {
    const last = sql.slice(sql.lastIndexOf('<<chk>>'))
    for (const s of ["'rfn-zz999-lfa'", "'rfn-zz999-lfb'", "'rfn-zz999-lfd'", "'rfn-zz999-lfe'",
      "perform set_config('settlement.strict', 'on', true);", "public.settlement_line_carried_basis(l.id) <> 'standard'",
      "public.settlement_try('refund_untaxed', 'rfn-zz999-lfb')", "set local role anon;",
      "v_res := public.bill_account_orders(current_date);",
      "public.report_commission_by_seller('{}'::jsonb)", "public.report_sales_by_category('{}'::jsonb)",
      "i.tax_rate = 0 and i.tax_basis = 'standard'", 'backlog n2']) expect(last).toContain(s)
  })
})
