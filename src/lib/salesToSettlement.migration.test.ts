// 20261216100000, checked without a database: every sale reaches the seller's
// settlement and the ledger (spec 15).
import { describe, it, expect } from 'vitest'
import { readFileSync, readdirSync } from 'node:fs'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const FILE = '20261216100000_sales_reach_settlement_and_ledger.sql'
const raw = readFileSync(new URL(FILE, dir), 'utf8').replace(/\r\n/g, '\n')
const sql = raw.replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()

function fn(name: string): string {
  const at = sql.indexOf(`create or replace function public.${name}(`)
  expect(at, `${name} is not defined here`).toBeGreaterThanOrEqual(0)
  const end = sql.indexOf('end $$;', at)
  return sql.slice(at, end > 0 ? end + 7 : at + 8000)
}

const WRITERS = [
  'write_settlement_lines', 'write_order_settlement_lines', 'write_subscription_settlement_line',
  'settlement_write_items', 'apply_refund_to_settlement', 'post_settlement_line',
  'release_held_settlement_lines', 'settlement_try', 'retry_settlement_holds', 'run_settlements_core',
  'settlement_gl_period', 'settlement_fault',
]

describe('sales reach settlement migration', () => {
  it('is one transaction ending with the schema reload', () => {
    expect(sql.trimStart().startsWith('begin;')).toBe(true)
    expect(sql.trimEnd().endsWith('commit;')).toBe(true)
    expect(sql.match(/^begin;/gm)?.length).toBe(1)
    expect(sql.lastIndexOf("notify pgrst, 'reload schema';")).toBeGreaterThan(sql.lastIndexOf('<<chk>>'))
  })

  it('is the latest migration and leaves the settlement run alone', () => {
    const files = readdirSync(dir).filter(f => f.endsWith('.sql')).sort()
    expect(files[files.length - 1]).toBe(FILE)
    expect(sql).not.toMatch(/create (or replace )?function public\.run_settlements_core\(/)
    expect(sql).not.toMatch(/create (or replace )?function public\.run_settlements\(/)
    expect(sql).not.toMatch(/create (or replace )?function public\.settle_to_date\(/)
    expect(sql).not.toMatch(/create (or replace )?function public\.apply_category_plan_rates\(/)
    expect(sql).not.toMatch(/alter function public\.run_settlements/)
    // and proves it: the definitions are fingerprinted before and compared after
    expect(sql).toContain("'run_core', md5(pg_get_functiondef('public.run_settlements_core(date,text,text,text)'")
    expect(sql).toContain("raise exception 'the settlement run was changed'")
  })

  it('adds the columns idempotently, with one line per item and per invoice line', () => {
    for (const c of ['orig_currency', 'orig_gross', 'fx_rate', 'fx_as_of', 'held_reason', 'held_for', 'late_from',
      'refund_of', 'order_item_id', 'invoice_line_id', 'source']) {
      expect(sql).toContain(`alter table public.settlement_lines add column if not exists ${c} `)
    }
    expect(sql).toMatch(/create unique index if not exists settlement_lines_order_item_uq\s+on public\.settlement_lines \(order_item_id\)/)
    expect(sql).toMatch(/create unique index if not exists settlement_lines_invoice_line_uq/)
    expect(sql).toContain('add column if not exists settlement_line_id')
    expect(sql).toContain('create table if not exists public.settlement_refund_applied')
    expect(sql).toContain('create table if not exists public.settlement_line_faults')
  })

  it('keeps a held line out of the unchanged run: no seller on it, no statement', () => {
    expect(sql).toMatch(/held_reason is null or \(partner_id is null and statement_id is null\)/)
    const wi = fn('settlement_write_items')
    expect(wi).toContain('partner_id      = case when wi.v_hold is null then v_seller end')
    expect(wi).toContain('settling would invent a conversion')
    expect(wi).toContain('no settlement terms are agreed')
    expect(wi).toContain('no commission plan is agreed')
  })

  it('prices as the spec says: order-date rate, agreed plan at the trailing tier, fee once, net', () => {
    const wi = fn('settlement_write_items')
    expect(wi).toMatch(/f\.as_of <= wi\.v_odate\s+order by f\.as_of desc limit 1/)
    expect(wi).toContain('public.commission_rate_on(public.commission_plan_on(v_seller, v_it.category_id, v_on), v_vol)')
    expect(wi).toContain("(wi.v_on - interval '12 months')::date")
    expect(wi).toContain('case when v_k = 1 and v_due')
    expect(wi).toContain('case when v_first then v_flat else 0 end')
    const money = fn('settlement_line_money')
    expect(money).toContain('round(coalesce(p_gross, 0) * coalesce(p_comm_rate, 0) / 100, 2)')
    expect(money).toContain('- coalesce(p_fees, 0) - coalesce(p_refunds, 0)')
  })

  it('moves a late line to the day after the last settled period, keeping its date', () => {
    const d = fn('settlement_line_date')
    expect(d).toContain('max(s.period_end)')
    expect(d).toContain('o_occurred_on := v_last + 1')
    expect(d).toContain('o_late_from := p_on')
  })

  it('posts through gl_mapping, by difference, and refuses an unbalanced entry', () => {
    const p = fn('post_settlement_line')
    for (const c of ["'order.gross'", "'order.tax'", "'order.commission'", "'fee.perorder'", "'order.refund'"]) expect(p).toContain(c)
    expect(p).toContain('from public.gl_mapping g where g.charge_id = v_c.charge')
    expect(p).toContain('v_delta := v_c.want - v_posted')
    expect(p).toContain('does not balance')
    expect(fn('settlement_gl_period')).toContain("exit when v_status = 'open'")
  })

  it('never changes a raised statement: a refund on a settled line writes a refund line', () => {
    const r = fn('apply_refund_to_settlement')
    expect(r).toContain('if v_line.statement_id is null then')
    expect(r).toContain("'refund', v_line.part_id, v_line.id")
    expect(r).toMatch(/v_target\.statement_id is not null/)
  })

  it('never fails a delivery, refund or invoice: the triggers go through settlement_try', () => {
    const t = fn('settlement_try')
    expect(t).toContain('exception when others then')
    expect(t).toContain('raise warning')
    expect(t).toContain('public.settlement_fault(')
    for (const trg of ['settle_delivered_part', 'settle_delivered_order', 'settle_refund', 'settle_subscription_line', 'repost_settlement_line']) {
      expect(fn(trg)).toContain('public.settlement_try(')
    }
    for (const trg of ['release_on_rate', 'release_on_terms']) expect(fn(trg)).toContain('exception when others then')
    expect(sql).toMatch(/create trigger zz_settle_delivered_part\s+after insert or update of state on public\.order_part/)
    expect(sql).toMatch(/create trigger zz_settle_refund\s+after insert or update of state, refunded, amount on public\.refunds/)
    expect(sql).toMatch(/create trigger zz_settle_subscription_line\s+after insert on public\.enterprise_invoice_lines/)
  })

  it('writers are definers with a search path, hidden from the API; retry is operator-only', () => {
    for (const name of ['settlement_write_items', 'write_settlement_lines', 'write_order_settlement_lines',
      'write_subscription_settlement_line', 'apply_refund_to_settlement', 'post_settlement_line',
      'release_held_settlement_lines', 'settlement_try', 'retry_settlement_holds']) {
      expect(fn(name)).toContain('security definer set search_path = public')
    }
    for (const sig of ['settlement_write_items(uuid, text, date)', 'write_settlement_lines(text, date)',
      'apply_refund_to_settlement(text)', 'post_settlement_line(text)', 'settlement_try(text, text)']) {
      expect(sql).toContain(`revoke all on function public.${sig} from public, anon, authenticated;`)
    }
    expect(sql).toContain('revoke all on function public.retry_settlement_holds() from public, anon;')
    expect(sql).toContain('grant execute on function public.retry_settlement_holds() to authenticated;')
    const retry = fn('retry_settlement_holds')
    expect(retry).toContain("errcode = '42501'")
    expect(retry).toContain('insert into public.operator_audit_log')
  })

  it('backfills since 1 Aug 2026, names who it skipped, and reports per seller', () => {
    const bf = sql.slice(sql.indexOf('<<bf>>'), sql.indexOf('<<chk>>'))
    expect(bf).toContain(">= date '2026-08-01'")
    expect(bf).toContain('skipped (no settlement terms)')
    expect(bf).toContain("raise notice 'spec 15 backfill:")
    expect(bf).toContain('insert into public.operator_audit_log')
    expect(bf).toContain('exception when others then')
  })

  it('self-checks every case the spec lists, scheduler first, rolled back', () => {
    const chk = sql.slice(sql.indexOf('<<chk>>'))
    expect(chk.indexOf('public.is_scheduler()')).toBeLessThan(chk.indexOf('raise exception using errcode'))
    for (const s of ['writing a delivered part again', 'agreed plan', 'order-date rate', 'adjust its unsettled line',
      'refund lines', 'in a settled period', 'do not balance', 'a failed part wrote', 'run left',
      'a settlement statement changed', 'the lines under a settlement statement changed', 'a shopper retried settlement']) {
      expect(chk).toContain(s)
    }
    expect(chk).toContain("errcode = 'zz999'")
    expect(chk).toContain('set local role authenticated')
    expect(chk).toContain('reset role')
  })

  it('never calls a writer inside an IF condition (scalar subqueries there run first)', () => {
    // `if [not] exists` in DDL is not a condition: a real one never spans a `;`.
    const conditions = [...sql.matchAll(/\b(?:if|elsif)\s+([\s\S]*?)\s+then\b/g)].map(m => m[1])
      .filter(c => !c.includes(';'))
      // a name inside a string (has_function_privilege) is not a call
      .map(c => c.replace(/'[^']*'/g, "''"))
    expect(conditions.length).toBeGreaterThan(20)
    for (const c of conditions) {
      for (const w of WRITERS) expect(c, `IF condition calls ${w}: ${c.slice(0, 120)}`).not.toContain(`${w}(`)
    }
  })

  it('never qualifies a FOR loop variable with its block label', () => {
    const labels = [...sql.matchAll(/<<(\w+)>>/g)].map(m => m[1])
    const loopVars = [...new Set([...sql.matchAll(/\bfor\s+(\w+)\s+in\b/g)].map(m => m[1]))]
    expect(labels.length).toBeGreaterThan(10)
    for (const l of labels) for (const v of loopVars) expect(sql).not.toContain(`${l}.${v}.`)
    for (const l of labels) for (const v of loopVars) expect(sql).not.toMatch(new RegExp(`\\b${l}\\.${v}\\b`))
  })

  it('has no bare CASE statement inside an IF', () => {
    // CASE is used only as an expression (inside parentheses or after = / then / ,).
    expect(sql).not.toMatch(/\bthen\s+case\s+\w+\s+when\b[\s\S]{0,200}?\bend case;/)
    expect(sql).not.toContain('end case;')
  })
})
