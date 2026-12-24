// 20261221100000, checked without a database: buyer protection (spec 33).
// Each replaced function is its latest copy with only the stated changes; the
// night gains `protection` between `risk` and `settlements`; the run, the
// posting and the mapping are untouched; grants as spec 33 section 13.
import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'

const read = (name: string) => readFileSync(
  new URL(`../../supabase/migrations/${name}`, import.meta.url), 'utf8').replace(/\r\n/g, '\n')
const strip = (s: string) => s.replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()
const sql = read('20261221100000_escrow_order_protection.sql')
const code = strip(sql)

function fnIn(src: string, name: string, tag = '$$'): string {
  const at = src.indexOf(`create or replace function public.${name}(`)
  expect(at, `${name} is not defined`).toBeGreaterThanOrEqual(0)
  const rest = src.slice(at)
  const open = rest.indexOf(tag)
  const close = rest.indexOf(tag, open + tag.length)
  return rest.slice(0, close + tag.length)
}
const fn = (name: string) => fnIn(code, name)
const lines = (s: string) => s.split('\n').map(l => l.trim()).filter(Boolean)
const removed = (before: string, after: string) => lines(before).filter(l => !lines(after).includes(l))

describe('buyer protection, as a migration', () => {
  it('is one transaction, self-checks last with a ZZ999 rollback, and reloads the schema', () => {
    expect(code.trim().startsWith('begin;')).toBe(true)
    expect(code.trim().endsWith('commit;')).toBe(true)
    expect(code).toContain("notify pgrst, 'reload schema';")
    const last = code.slice(code.lastIndexOf('do $$'))
    expect(last).toContain('<<chk>>')
    expect(last).toContain("errcode = 'zz999'")
    expect(last).toContain("exception when sqlstate 'zz999' then")
  })

  it('starts every market off at 0 days, with the spec defaults on the table', () => {
    expect(code).toContain("select m.code, false, 0, 0, 5, 'seeded by spec 33'")
    expect(code).toContain('shipped_days   integer not null default 7 check (shipped_days between 0 and 30)')
    expect(code).toContain('activated_days integer not null default 2 check (activated_days between 0 and 14)')
    expect(code).toContain('on conflict (market) do nothing;')
  })

  it('keeps one protection per order, part and seller, released exactly when released', () => {
    expect(code).toContain("on public.order_protection (order_id, coalesce(part_id, ''), partner_id);")
    expect(code).toMatch(/check \(\(state = 'released'\) = \(released_on is not null\)\s+and \(state = 'released'\) = \(released_how is not null\)\)/)
    expect(code).toContain('create unique index if not exists disputes_protection_uq')
  })

  it('replaces settlement_write_items with its latest copy and only the fourth hold and kept-amount commission', () => {
    // The latest copy is the ledger gap's (20261220100000).
    const before = fnIn(strip(read('20261220100000_reverse_charge_and_exempt_in_the_ledger.sql')), 'settlement_write_items')
    const after = fn('settlement_write_items')
    expect(removed(before, after).sort()).toEqual([
      'v_fees := 0; v_fflat := 0;',
      'v_comm := round(v_gross * v_crate / 100, 2);',
      'v_fees := least(v_fee_left, greatest(v_gross - v_comm, 0));',
      'commission      = case when wi.v_hold is null then wi.v_money.o_commission else 0 end,',
      'net             = case when wi.v_hold is null then wi.v_money.o_net else 0 end,',
      'tax_basis       = wi.v_basis',
      'held_reason, held_for, late_from, written_at, tax_basis)',
      'case when v_hold is null then v_money.o_commission else 0 end,',
      'case when v_hold is null then v_money.o_net else 0 end,',
      'case when v_hold is null then v_date.o_late_from end, now(), v_basis);',
    ].sort())
    expect(after).toContain('v_basis := public.order_tax_basis(v_o.order_ref);')
    expect(after).toContain('protection_id   = wi.v_prot')
    expect(after).toContain("pr.partner_id = v_seller and pr.state in ('protected', 'disputed')")
    expect(after).toContain('if v_prot is not null and v_hold is null then')
    expect(after).toContain('v_comm := round((v_gross - v_rel) * v_crate / 100, 2);')
    expect(after).toContain('v_fees := least(v_fee_left, greatest(v_gross - v_rel - v_comm, 0));')
    expect(after).toContain('commission_relief = case when wi.v_hold is null then wi.v_rel else 0 end')
    // Relief rounded per refund, as apply_refund_to_settlement applies them (R1).
    expect(after).toContain('sum(round(coalesce(r.refunded, r.amount) / wi.v_fx, 2))')
    expect(code).toContain("'ord-zzs33-20'")
    // A scope refunded in full under protection is never written again (I1).
    expect(after).toMatch(/continue when exists \(select 1 from public\.order_protection pr[\s\S]{0,200}pr\.state = 'refunded'\);/)
  })

  it('keeps commission on what was kept through every repricing: the run and the retax', () => {
    const lg = strip(read('20261220100000_reverse_charge_and_exempt_in_the_ledger.sql'))
    expect(code).toContain('add column if not exists commission_relief numeric(14,2) not null default 0;')
    expect(removed(fnIn(lg, 'apply_category_plan_rates'), fn('apply_category_plan_rates'))).toEqual([
      'commission = round(l.gross * pr.rate / 100, 2),',
      'net = l.gross - round(l.gross * pr.rate / 100, 2) - l.fees - l.refunds',
    ])
    expect(fn('apply_category_plan_rates')).toContain('commission = round(greatest(l.gross - l.commission_relief, 0) * pr.rate / 100, 2),')
    expect(removed(fnIn(lg, 'settlement_line_retax_figures'), fn('settlement_line_retax_figures'))).toEqual([
      'o_commission := round(o_gross * v_l.commission_rate / 100, 2);',
    ])
    expect(fn('settlement_line_retax_figures')).toContain('o_commission := round(greatest(o_gross - v_l.commission_relief, 0) * v_l.commission_rate / 100, 2);')
    // The self-check reprices a part-refunded line and checks the kept amount.
    expect(code).toContain('v_n := public.apply_category_plan_rates(v_seller, v_line.occurred_on, v_line.occurred_on);')
  })

  it("prices protections through the ledger gap's tax basis, and routes a full part refund to a full one", () => {
    const items = fn('protection_order_items')
    expect(items).toContain('public.order_tax_basis(o.order_ref) as basis')
    expect(items).toContain('then round(i.price * i.quantity / (1 + b.rt / 100.0), 2)')
    expect(fn('protection_items_of')).toContain('public.protection_order_items(pr.order_id, pr.part_id, pr.partner_id)')
    expect(fn('open_order_protection')).toContain('from public.protection_order_items(p_order, p_part, v_ppartner) x;')
    const d = fn('decide_protection_dispute')
    expect(d).toMatch(/if v_full then\s+v_outcome := 'refunded';/)
    expect(d).toContain("set status = 'resolved', outcome = v_outcome")
  })

  it('replaces drop_dead_held_lines and guard_dispute with only the stated changes', () => {
    const s15 = strip(read('20261216100000_sales_reach_settlement_and_ledger.sql'))
    expect(removed(fnIn(s15, 'drop_dead_held_lines'), fn('drop_dead_held_lines')))
      .toEqual(["where i.id = l.order_item_id and o.status = 'cancelled'));"])
    expect(fn('drop_dead_held_lines')).toContain("where pr.id = l.protection_id and pr.state = 'refunded'));")
    const desk = strip(read('20260808310000_four_kinds_of_dispute_and_one_desk.sql'))
    expect(removed(fnIn(desk, 'guard_dispute'), fn('guard_dispute'))).toEqual([])
    expect(fn('guard_dispute')).toContain("current_setting('protection.deciding', true)")
    expect(fn('guard_dispute')).toContain('decide it on buyer protection, so the money moves with the decision.')
  })

  it('runs fourteen jobs with protection between risk and settlements, the other thirteen in order', () => {
    const spec36 = strip(read('20261220200000_device_financing.sql'))
    const before = fnIn(spec36, 'run_nightly')
    const after = fnIn(code, 'run_nightly', '$fn$')
    const jobs = (s: string) => /foreach j in array array\[([^\]]*)\]/.exec(s)![1].split(',').map(x => x.trim().replace(/'/g, ''))
    const was = jobs(before), now = jobs(after)
    expect(was).toHaveLength(14)
    expect(now).toHaveLength(15)
    expect(now.filter(j => j !== 'protection')).toEqual(was)
    expect(now.slice(now.indexOf('risk'), now.indexOf('risk') + 4)).toEqual(['risk', 'protection', 'financing', 'settlements'])
    expect(after).toContain("when 'financing'                then public.run_financing(p_as_of)")
    expect(after).toContain("when 'protection'               then public.release_due_protections(p_as_of)")
    // Only when the night on file is spec 32's copy; said otherwise.
    expect(code).toContain('if position(v_14 in v_def) = 0 and position(v_15 in v_def) = 0 then')
    expect(code).toContain("execute 'revoke all on function public.run_nightly(date) from public, anon, authenticated'")
  })

  it('does not touch the run, the payout leg, the posting, the mapping or the ledger accounts', () => {
    for (const name of ['run_settlements_core', 'settlement_payout_leg', 'post_settlement_line',
                        'settlement_line_unbalanced', 'release_held_settlement_lines', 'retry_settlement_holds',
                        'open_dispute', 'release_source_on_resolution', 'apply_refund_to_settlement',
                        'settlement_line_retax', 'reprice_open_periods', 'settle_to_date']) {
      expect(code, name).not.toContain(`create or replace function public.${name}(`)
    }
    expect(code).not.toMatch(/insert into public\.gl_(mapping|accounts)/)
    expect(code).not.toMatch(/update public\.gl_(mapping|accounts)/)
  })

  it('opens before spec 15 writes: zy_ triggers after insert or update of state / status', () => {
    expect(code).toMatch(/create trigger zy_protect_delivered_part\s+after insert or update of state on public\.order_part/)
    expect(code).toMatch(/create trigger zy_protect_delivered_order\s+after update of status on public\.orders/)
  })

  it('writes through definer calls only, with 42501 for the wrong persona, and grants as section 13', () => {
    for (const t of ['order_protection', 'order_protection_terms']) {
      expect(code).toContain(`revoke all on public.${t} from public, anon;`)
      expect(code).toContain(`revoke insert, update, delete, truncate, references, trigger on public.${t} from authenticated;`)
    }
    const api = ['confirm_order_protection(text)', 'raise_protection_dispute(text, text, text)',
                 'withdraw_protection_dispute(text)', 'decide_protection_dispute(text, text, jsonb, text)',
                 'save_protection_terms(text, boolean, integer, integer, integer)', 'release_due_protections(date)',
                 'protection_list(uuid[])', 'protection_scope_items(text)']
    for (const sig of api) {
      expect(code, sig).toContain(`revoke all on function public.${sig} from public, anon;`)
      expect(code, sig).toContain(`grant execute on function public.${sig} to authenticated;`)
    }
    for (const sig of ['open_order_protection(uuid, text)', 'release_order_protection(text, text, text)',
                       'close_dead_protections(text, uuid)', 'notify_protection(text, text)',
                       'protection_hold_reason(uuid, text, text)', 'protection_terms_for(text)',
                       'protection_items_of(text)', 'protection_caller_may(text, boolean)',
                       'protection_send(text, jsonb, uuid, text, boolean, text)']) {
      expect(code, sig).toContain(`revoke all on function public.${sig} from public, anon, authenticated;`)
    }
    for (const name of ['decide_protection_dispute', 'save_protection_terms', 'protection_scope_items', 'release_due_protections']) {
      expect(fn(name), name).toContain("errcode = '42501'")
    }
    for (const name of ['confirm_order_protection', 'raise_protection_dispute', 'withdraw_protection_dispute']) {
      expect(fn(name), name).toContain('if not public.protection_caller_may(p_id, true) then')
    }
    for (const name of ['open_order_protection', 'release_order_protection', 'confirm_order_protection',
                        'decide_protection_dispute', 'notify_protection', 'protection_send']) {
      expect(fn(name), name).toContain('security definer set search_path = public')
    }
  })

  it('reads no personal data from base tables', () => {
    expect(code).not.toMatch(/buyer_name|buyer_email|shipping_address/)
    expect(code).not.toMatch(/select \* (into \w+ )?from public\.(partners|partner_bank|enterprise_users)\b/)
    expect(code).not.toMatch(/from public\.enterprise_users u[\s\S]{0,80}u\.(name|email|phone)/)
    expect(code).not.toContain('any ((select')
    expect(code).not.toContain('consumer_tickets')
  })

  it('never calls a writing function in an IF whose subqueries read its effects', () => {
    // A writer called inside an IF's condition, before its THEN.
    const writers = /\b(els)?if\b((?!\bthen\b)[^;])*(?<!')public\.(confirm_order_protection|raise_protection_dispute|decide_protection_dispute|release_due_protections|release_order_protection|settlement_try|settle_to_date)\(/
    expect(code).not.toMatch(writers)
  })

  it('raises in the self-check only for its own objects; live data is said and skipped', () => {
    const last = code.slice(code.lastIndexOf('do $$'))
    expect(last).toContain("raise notice 'spec 33 self-check: no live seller")
    expect(last).toContain("raise notice 'spec 33 self-check: run_nightly is not spec 36''s copy")
    expect(last).toContain("public.run_settlements_core(current_date, 'spec 33 self-check', 'manual', v_seller)")
    expect(last).not.toMatch(/exception when others then\s+null;/)
  })
})
