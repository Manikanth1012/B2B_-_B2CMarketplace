// 20261216400000, checked without a database: the settlement run carries a
// shortfall, isolates each seller, catches up every closed period and records
// when it finished.
import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'

const sql = readFileSync(
  new URL('../../supabase/migrations/20261216400000_settlement_run_never_stops_for_one_seller.sql', import.meta.url),
  'utf8',
).replace(/\r\n/g, '\n')
const code = sql.replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()

function fn(name: string): string {
  const at = code.indexOf(`create or replace function public.${name}(`)
  expect(at, `${name} is not defined here`).toBeGreaterThanOrEqual(0)
  const rest = code.slice(at)
  const tag = rest.includes('as $function$') && rest.indexOf('as $function$') < rest.indexOf('as $$') ? '$function$' : '$$'
  const open = rest.indexOf(tag)
  const close = rest.indexOf(tag, open + tag.length)
  return rest.slice(0, close + tag.length)
}

describe('the settlement run never stops for one seller, as a migration', () => {
  it('is one transaction, self-checks last with rolled-back dry runs, and reloads the schema', () => {
    expect(code.trim().startsWith('begin;')).toBe(true)
    expect(code.trim().endsWith('commit;')).toBe(true)
    expect(code).toContain("notify pgrst, 'reload schema';")
    const last = code.slice(code.lastIndexOf('do $$'))
    expect(last).toContain("errcode = 'zz999'")
    expect(last).toContain("exception when sqlstate 'zz999' then")
    expect(last).toContain('raise notice')
  })

  it('says it changes the run deliberately, against spec 15’s md5 check', () => {
    expect(sql).toMatch(/Spec 15 \(20261216100000\) md5-checked/)
    expect(sql).toMatch(/changes it on purpose/)
  })

  it('carries a shortfall in the guard only while a run is in progress', () => {
    const g = fn('guard_statement_not_negative')
    expect(g).toContain('<<guard>>')
    expect(g).toContain("current_setting('settlement.carry_shortfall', true)")
    expect(g).toContain('new.net := 0')
    expect(g).toContain('new.carried_out := round(coalesce(new.held_back, 0) + v_due, 2)')
    // outside a run it still refuses
    expect(g).toMatch(/if not v_in_run then\s+raise exception/)
  })

  it('settles each period in its own subtransaction and records a failure instead of stopping', () => {
    const c = fn('run_settlements_core')
    expect(c).toContain('<<core>>')
    expect(c).toContain('<<periods>>')
    expect(c).toContain('<<one_period>>')
    expect(c).toMatch(/exception when others then\s+v_failed := v_failed \|\|/)
    expect(c).toContain("perform set_config('settlement.carry_shortfall', 'on', true)")
    expect(c).toContain("'failed', v_failed")
    expect(c).toContain("'partial'")
  })

  it('walks every closed period from the oldest not settled up to the latest', () => {
    const c = fn('run_settlements_core')
    expect(c).toContain('v_cursor := w.period_end + 1')
    expect(c).toContain('w.period_start > v_latest')
    expect(c).toContain("'statements', v_raised")
  })

  it('applies notes per statement in the core, and run_settlements only calls the core', () => {
    expect(fn('run_settlements_core')).toContain('perform public.apply_notes(stmt_id)')
    const r = fn('run_settlements')
    expect(r).toContain('<<rs>>')
    expect(r).not.toContain('apply_notes')
  })

  it('sets finished_at whenever a run completes', () => {
    const c = fn('run_settlements_core')
    expect(c).toContain('finished_at = now()')
    expect(c).toContain('finished_at = null')
  })

  it('keeps the statement arithmetic of 20261213100000', () => {
    const c = fn('run_settlements_core')
    for (const line of [
      'payable   := round(after_wht - held + carried, 2)',
      'v_paid := round(after_wht - res.withheld + res.released, 2)',
      'perform public.apply_category_plan_rates(t.partner_id, per.period_start, per.period_end)',
      'select * into res from public.reserve_on(t.partner_id, agg.gross, payable, per.closed_on)',
    ]) expect(c).toContain(line)
  })

  it('stays a definer with an explicit search path and explicit grants', () => {
    for (const f of ['run_settlements_core', 'run_settlements', 'guard_statement_not_negative']) {
      expect(fn(f)).toMatch(/security definer\s+set search_path to 'public'/)
    }
    expect(code).toContain('grant execute on function public.run_settlements(date, text, text, text) to authenticated;')
    expect(code).toContain('grant execute on function public.run_settlements_core(date, text, text, text) to authenticated;')
  })

  it('checks that statements already raised are unchanged', () => {
    const last = code.slice(code.lastIndexOf('do $$'))
    expect(last).toContain("raise exception 'a settlement statement changed'")
    expect(last).toContain('the run went on to all')
    expect(last).toContain('in order, finished_at set')
  })
})
