// 20261217200000, checked without a database: the settlement run carries a
// shortfall, isolates each seller, catches up every closed period and records
// when it finished.
import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'

const sql = readFileSync(
  new URL('../../supabase/migrations/20261217200000_settlement_run_never_stops_for_one_seller.sql', import.meta.url),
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
    expect(g).not.toContain('new.net := 0')
    expect(g).toContain("new.note := concat_ws(' ', v_note,")
    expect(g).toMatch(/if tg_op = 'update' and new\.net = old\.net and new\.payout_net >= 0 then\s+return new;/)
    expect(g).toMatch(/if new\.status = 'open' then[\s\S]*?carried when the period closes[\s\S]*?return new;/)
    expect(g).toContain('from public.settlement_payout_leg(')
    expect(g).toContain('new.carried_out := v_leg.carried_out')
    // outside a run it still refuses
    expect(g).toMatch(/if not v_in_run then\s+(\/\*[^]*?\*\/\s+)?if tg_op/)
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
    expect(fn('run_settlements_core')).toContain('v_an := public.apply_notes(stmt_id)')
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
      'after_wht, held, carried, v_leg.carried_out, res.withheld, res.released,',
      'perform public.apply_category_plan_rates(t.partner_id, per.period_start, per.period_end)',
      'select * into res from public.reserve_on(t.partner_id, agg.gross, payable, per.closed_on)',
    ]) expect(c).toContain(line)
  })

  it('stays a definer with an explicit search path and explicit grants', () => {
    for (const f of ['run_settlements_core', 'run_settlements', 'guard_statement_not_negative',
      'apply_settlement_adjustments', 'carry_shortfall']) {
      expect(fn(f)).toMatch(/security definer\s+set search_path (to 'public'|= public)/)
    }
    expect(code).toContain('grant execute on function public.run_settlements(date, text, text, text) to authenticated;')
    expect(code).toContain('grant execute on function public.run_settlements_core(date, text, text, text) to authenticated;')
  })

  it('deducts a debt carried in from the payout, never below zero, and carries the rest on', () => {
    const leg = fn('settlement_payout_leg')
    expect(leg).toContain('least(coalesce(p_carried_in, 0), 0)')
    expect(leg).toMatch(/case when d\.v < 0 then 0::numeric else round\(d\.v \* coalesce\(p_fx, 1\), 2\) end/)
    expect(leg).toMatch(/case when d\.v < 0 then d\.v else coalesce\(p_held_back, 0\) end/)
    const c = fn('run_settlements_core')
    expect(c).toMatch(/from public\.settlement_payout_leg\(\s+after_wht, res\.withheld, res\.released, carried, held, v_rate\)/)
    expect(c).toContain('v_leg.payout_net,')
    const a = fn('apply_settlement_adjustments')
    expect(a).toContain('<<asa>>')
    expect(a).toContain('payout_net = l.payout_net')
    expect(a).toContain('from public.settlement_payout_leg(')
  })

  it('corrects carry_shortfall so it deducts rather than pays, and says nothing calls it', () => {
    const cs = fn('carry_shortfall')
    expect(cs).toContain('<<cs>>')
    expect(cs).not.toContain('coalesce(carried_out, 0) + v_short')
    expect(cs).toContain('set carried_out = v_leg.carried_out')
    expect(cs).not.toContain('net = 0')
    expect(sql).toMatch(/`creditRepo\.ts` wraps it/)
  })

  it('backfills finished_at on complete runs that have none', () => {
    expect(code).toMatch(/update public\.settlement_run\s+set finished_at = started_at\s+where status = 'complete' and finished_at is null;/)
  })

  it('self-checks recovery and the remainder, and NOTICEs live refusals instead of aborting', () => {
    const last = code.slice(code.lastIndexOf('do $$'))
    expect(last).toContain('did not come off the next payout exactly')
    expect(last).toContain('the remainder was not carried on')
    expect(last).toContain('on live data the run could not settle')
    expect(last).toContain("raise exception 'the run stopped for one seller: %'")
    expect(last).toContain('payouts below zero')
  })

  it('walks from the day after the latest statement and reports orphan lines instead of settling them', () => {
    const c = fn('run_settlements_core')
    expect(c).toContain('v_cursor := greatest(v_last + 1, t.starts_on)')
    expect(c).toContain("'orphan_lines', v_orphans")
    expect(c).not.toMatch(/raise notice 'settlement: % \(%\) has % unsettled lines/)
    expect(c).toContain("raise notice 'settlement: % unsettled lines dated on or before their seller''s latest statement")
  })

  it('raises an empty statement only for a debt', () => {
    expect(fn('run_settlements_core')).toContain('if agg.lines = 0 and carried >= 0 then')
  })

  it('never deletes a run row with statements, and adds to its count on a re-run', () => {
    const c = fn('run_settlements_core')
    expect(c).toContain('not exists (select 1 from public.settlement_statements s where s.run_id = core.run_id)')
    expect(c).toContain('settled = r.settled + core.settled')
  })

  it('leaves a past quarter’s certificate pending, not filed', () => {
    expect(fn('run_settlements_core')).toContain("then 'accruing' else 'pending' end")
    expect(code).toContain("check (status in ('accruing', 'pending', 'filed', 'issued'))")
  })

  it('lets only the marketplace apply notes, only on the latest statement, within the payout leg', () => {
    const a = fn('apply_settlement_adjustments')
    expect(a).toContain("errcode = '42501'")
    expect(a).toContain("format('notes go on the latest statement, %s.")
    expect(a).toContain('room := round(base - st.reserve_withheld + st.reserve_released + least(coalesce(st.carried_in, 0), 0), 2)')
    const n = fn('apply_notes')
    expect(n).toContain('<<an>>')
    expect(n).toContain("errcode = '42501'")
    expect(n).toContain("perform set_config('settlement.carry_shortfall', 'on', true)")
    expect(code).toContain('revoke all on function public.apply_settlement_adjustments(text) from public, anon, authenticated;')
    expect(code).not.toContain('grant execute on function public.apply_settlement_adjustments')
    expect(code).toContain('revoke all on function public.apply_notes(text) from public, anon;')
  })

  it('counts an open statement as later, carries nothing on one, and closes it through the payout leg', () => {
    const a = fn('apply_settlement_adjustments')
    expect(a).not.toContain("s2.status <> 'open' or st.status = 'open'")
    expect(a).toContain("carried_out = case when s.status = 'open' then s.carried_out")
    const cos = fn('close_open_statements')
    expect(cos).toContain('<<cos>>')
    expect(cos).toContain('from public.settlement_payout_leg(')
    expect(cos).toContain('payout_net = v_leg.payout_net')
    expect(cos).not.toContain('payout_net = round((st.net - res.withheld + res.released) * v_rate, 2)')
    expect(code).toContain('revoke all on function public.close_open_statements(date) from public, anon, authenticated;')
  })

  it('self-checks the catch-up on closed periods, the chain, the guard outside a run and the latest-statement rule', () => {
    const last = code.slice(code.lastIndexOf('do $$'))
    expect(last).not.toContain("interval '100 years'")
    expect(last).toContain('closing % short did not carry its debt')
    expect(last).toContain('an open statement was carried')
    expect(last).toContain('outside a run the guard let % go below zero')
    expect(last).toContain('notes were accepted on % although % follows it')
    expect(last).toContain('orphan lines')
    expect(last).toContain('the carried statement does not reconcile')
  })

  it('never lands notes on a void statement, and records notes the run could not land', () => {
    const a = fn('apply_settlement_adjustments')
    expect(a).toMatch(/if st\.status = 'void' then\s+return jsonb_build_object\('ok', false/)
    const c = fn('run_settlements_core')
    expect(c).toContain('v_an := public.apply_notes(stmt_id);')
    expect(c).toContain("'notes_waiting', true")
  })

  it('works out the expected figure before asserting a carry on an open statement', () => {
    const last = code.slice(code.lastIndexOf('do $$'))
    expect(last).toContain('covers the test debit')
    expect(last).toContain('from public.reserve_on(v_s1.partner_id')
  })

  it('checks that statements already raised are unchanged', () => {
    const last = code.slice(code.lastIndexOf('do $$'))
    expect(last).toContain("raise exception 'a settlement statement changed'")
    expect(last).toContain('the run went on to all')
    expect(last).toContain('in order, chained, finished_at set')
  })
})
