// 20261219200000, checked without a database: the holdback and the minimum
// payout are kept back on new statements, with a cut-over that never pays a
// holdback twice, and everything else as 20261217200000 left it.
import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'

const read = (name: string) => readFileSync(
  new URL(`../../supabase/migrations/${name}`, import.meta.url), 'utf8').replace(/\r\n/g, '\n')
const sql = read('20261219200000_holdback_and_minimum_payout_withhold.sql')
const code = sql.replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()

function fn(name: string, from = 0): string {
  const at = code.indexOf(`create or replace function public.${name}(`, from)
  expect(at, `${name} is not defined here`).toBeGreaterThanOrEqual(0)
  const rest = code.slice(at)
  const tag = rest.includes('as $function$') && rest.indexOf('as $function$') < rest.indexOf('as $$') ? '$function$' : '$$'
  const open = rest.indexOf(tag)
  const close = rest.indexOf(tag, open + tag.length)
  return rest.slice(0, close + tag.length)
}

describe('the holdback and the minimum payout, as a migration', () => {
  it('is one transaction, self-checks last with rolled-back dry runs, and reloads the schema', () => {
    expect(code.trim().startsWith('begin;')).toBe(true)
    expect(code.trim().endsWith('commit;')).toBe(true)
    expect(code).toContain("notify pgrst, 'reload schema';")
    const last = code.slice(code.lastIndexOf('do $$'))
    expect(last).toContain('<<chk>>')
    expect(last).toContain("errcode = 'zz999'")
    expect(last).toContain("exception when sqlstate 'zz999' then")
    expect(last).toContain('raise notice')
  })

  it('marks every statement on file as having paid its carry, and new ones as not', () => {
    expect(code).toMatch(/add column if not exists carry_paid boolean not null default true;\s+alter table public\.settlement_statements\s+alter column carry_paid set default false;/)
    // Never an update that rewrites the rows on file.
    expect(code).not.toMatch(/update public\.settlement_statements\s+set carry_paid/)
  })

  it('counts a positive carry from before the cut-over as 0', () => {
    const c = fn('settlement_carry_in')
    expect(c).toContain('security definer set search_path = public')
    expect(c).toContain('when s.carried_out > 0 and s.carry_paid then 0::numeric')
    expect(code).toContain('revoke all on function public.settlement_carry_in(text, date) from public, anon, authenticated;')
  })

  it('has an enforced leg that keeps the old one for statements on file', () => {
    const leg = fn('settlement_payout_leg')
    expect(leg).toContain('p_minimum numeric, p_carry_paid boolean')
    expect(leg).toContain('when coalesce(p_carry_paid, true) then o.payout_net')
    expect(leg).toContain('from public.settlement_payout_leg(p_net, p_withheld, p_released, p_carried_in, p_held_back, p_fx) o')
    expect(leg).toMatch(/round\(\(d\.v - d\.hold\) \* coalesce\(p_fx, 1\), 2\) < coalesce\(p_minimum, 0\)/)
    expect(leg).toContain('least(greatest(coalesce(p_held_back, 0), 0), greatest(x.v, 0))')
    expect(code).toContain('grant execute on function public.settlement_payout_leg(numeric, numeric, numeric, numeric, numeric, numeric, numeric, boolean) to authenticated;')
  })

  it('runs on the enforced leg and no longer pays a small payment it calls carried', () => {
    const c = fn('run_settlements_core')
    expect(c).toContain('<<core>>')
    expect(c).toContain('<<one_period>>')
    expect(c).toContain('carried := coalesce(public.settlement_carry_in(t.partner_id, per.period_start), 0);')
    expect(c).toContain('if agg.lines = 0 and carried = 0 then')
    expect(c).toMatch(/after_wht, res\.withheld, res\.released, carried, held, v_rate,\s+t\.minimum_payout, false\);/)
    expect(c).not.toContain('held := round(held + payable, 2)')
    expect(c).toContain("'pending', run_id, 0, note, false);")
    expect(sql).toContain('Held back until %s:')
    expect(sql).toContain('Below the minimum payout, carried to next period:')
    // The debt chain and the catch-up are kept.
    expect(c).toMatch(/exception when others then\s+v_failed := v_failed \|\|/)
    expect(c).toContain("perform set_config('settlement.carry_shortfall', 'on', true)")
    expect(c).toContain('owed from earlier periods: %s usd')
  })

  it('bounds wholesale by the enforced leg less the holdback, and rewrites the carry', () => {
    const a = fn('apply_settlement_adjustments')
    expect(a).toContain('<<asa>>')
    expect(a).toContain("errcode = '42501'")
    expect(a).toContain('notes go on the latest statement, %s.')
    expect(a).toMatch(/room := round\(base - st\.reserve_withheld \+ st\.reserve_released \+ coalesce\(st\.carried_in, 0\)\s+- greatest\(coalesce\(st\.held_back, 0\), 0\), 2\);/)
    expect(a).toContain('when asa.v_new then l.carried_out')
    expect(a).toContain('asa.v_min, st.carry_paid) l')
    expect(code).toContain('revoke all on function public.apply_settlement_adjustments(text) from public, anon, authenticated;')
  })

  it('closes, carries a shortfall and guards on the statement’s own rule', () => {
    const cos = fn('close_open_statements')
    expect(cos).toContain('<<cos>>')
    expect(cos).toContain('v_carry := coalesce(public.settlement_carry_in(st.partner_id, st.period_start), 0);')
    expect(cos).toContain('v_min, st.carry_paid);')
    const g = fn('guard_statement_not_negative')
    expect(g).toContain('<<guard>>')
    expect(g).toContain('coalesce(v_min, 0), new.carry_paid);')
    const cs = fn('carry_shortfall')
    expect(cs).toContain('<<cs>>')
    expect(cs).toContain('coalesce(v_min, 0), st.carry_paid);')
    for (const f of [g, cs, cos, fn('run_settlements_core'), fn('apply_settlement_adjustments')]) {
      expect(f).toMatch(/security definer\s+set search_path to 'public'|security definer set search_path (to 'public'|= public)/)
    }
  })

  it('projects the running period with the carry the run will read', () => {
    expect(code).toContain('create or replace view public.settlement_accruing with (security_invoker = on) as')
    expect(code).toMatch(/case when s\.carried_out > 0::numeric and s\.carry_paid then 0::numeric\s+else s\.carried_out::numeric end/)
    expect(code).toContain('grant select on public.settlement_accruing to authenticated;')
  })

  it('checks statements on file are unchanged, leaving the new column out of the digest', () => {
    const digests = code.match(/string_agg\(\(to_jsonb\(s\) - 'carry_paid'\)::text/g) ?? []
    expect(digests.length).toBe(2)
    expect(code).toContain("raise exception 'a settlement statement changed'")
    expect(code).toContain('lost their cut-over mark')
  })

  it('self-checks each rule it promises', () => {
    for (const what of ['holdback check', 'minimum check', 'cut-over check', 'debt check']) {
      expect(code).toContain(`rolling the ${what} back`)
    }
    expect(code).toContain('the run stored % payouts below zero')
  })

  it('fix round 1: 42501, no PII read, the reserve bound, the tiebreak', () => {
    const c = fn('run_settlements_core')
    expect(c).toContain("raise exception using errcode = '42501', message = 'only the marketplace runs settlement.'")
    expect(fn('carry_shortfall')).toContain("errcode = '42501', message = 'only the marketplace carries a shortfall.'")
    expect(fn('close_open_statements')).toContain("errcode = '42501', message = 'only the marketplace runs settlement.'")
    expect(c).not.toContain('select * into pt')
    expect(c).not.toContain('select * into bank')
    expect(c).toContain('select p.id, p.name, p.status, p.plan_id, p.market into pt from public.partners p')
    expect(c).toContain('select b.tax_residence, b.treaty_on_file into bank from public.partner_bank b')
    expect(c).toContain('payable   := round(after_wht - greatest(held, 0) + carried, 2);')
    expect(fn('settlement_carry_in')).toContain('order by s.period_end desc, s.id desc')
    expect(code).toMatch(/order by s\.period_end desc, s\.id desc\s+limit 1\), 0::numeric\) as carried_in/)
  })

  it('keeps to the house rules', () => {
    expect(code).not.toMatch(/=\s*any\s*\(\(select/)
    expect(code).not.toMatch(/for\s+\w+\.\w+\s+in/)
    // Every function body it defines is labelled, or plain SQL.
    const plpgsql = code.match(/language plpgsql[\s\S]*?\$(function)?\$\s*<<\w+>>/g) ?? []
    expect(plpgsql.length).toBe(5)
  })
})
