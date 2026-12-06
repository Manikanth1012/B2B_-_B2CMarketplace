// 20261205200000, checked without a database: commission agreed per category
// (spec 23).
import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const strip = (s: string) => s.replace(/\r\n/g, '\n').replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()
const read = (name: string) => strip(readFileSync(new URL(name, dir), 'utf8'))

const mig = read('20261205200000_commission_agreed_per_category.sql')
const nightly = read('20261112600000_renewals_and_settlement_run_every_night.sql')

/** The text of one function, from `create or replace function` to the end of its body. */
function fn(src: string, name: string): string {
  const re = new RegExp(`create or replace function (public\\.)?${name}\\(`)
  const m = re.exec(src)
  expect(m, `${name} is not defined here`).not.toBeNull()
  const rest = src.slice(m!.index)
  const tag = /as (\$[a-z_]*\$)/.exec(rest)
  expect(tag, `${name} has no dollar-quoted body`).not.toBeNull()
  const open = rest.indexOf(tag![1])
  const close = rest.indexOf(tag![1], open + tag![1].length)
  return rest.slice(0, close + tag![1].length)
}
const squash = (s: string) => s.replace(/\s+/g, ' ').trim()

const API = [
  'save_commission_plan(jsonb)',
  'retire_commission_plan(text, text)',
  'propose_category_plan(text, text, text, date, text)',
  'withdraw_category_plan(text, text)',
  'accept_category_plan(text, text)',
  'waive_category_plans(text, text)',
  'category_plan_for(text, text, date)',
  'commission_categories_requested(text)',
]
const INTERNAL = [
  'commission_tiers_valid(jsonb)',
  'commission_audit(text, text, text, text, text)',
  'commission_plan_on(text, text, date)',
  'commission_rate_on(text, numeric)',
  'commission_partner_agreed(text)',
  'commission_plan_offerable(text)',
  'commission_insert_proposal(text, text, text, date, text)',
  'apply_category_plan_rates(text, date, date)',
  'guard_agreements_gate()',
  'guard_category_needs_plan()',
]

describe('commission agreed per category, as a migration', () => {
  it('is one transaction that checks itself last, rolled back, as the scheduler, then reloads the API', () => {
    expect(mig.trim().startsWith('begin;')).toBe(true)
    expect(mig.trim().endsWith('commit;')).toBe(true)
    expect(mig.match(/^begin;$/gm)?.length).toBe(1)
    expect(mig.match(/^commit;$/gm)?.length).toBe(1)
    const last = mig.slice(mig.lastIndexOf('do $$'))
    expect(last).toContain('if not public.is_scheduler() then')
    expect(last).toContain("raise exception using errcode = 'zz999'")
    expect(last).toContain("exception when sqlstate 'zz999' then")
    expect(last).toContain('set local role authenticated;')
    expect(last).toContain('reset role;')
    expect(last.indexOf("notify pgrst, 'reload schema';")).toBeGreaterThan(last.indexOf('end $$;'))
  })

  it('never names a loop variable through a block label, and labels every plpgsql body', () => {
    expect(mig).not.toMatch(/\bfor\s+\w+\.\w+\s+in\b/)
    for (const name of ['commission_tiers_valid', 'category_plan_for', 'commission_categories_requested',
      'commission_insert_proposal', 'save_commission_plan', 'retire_commission_plan', 'propose_category_plan',
      'withdraw_category_plan', 'accept_category_plan', 'waive_category_plans', 'guard_agreements_gate',
      'guard_category_needs_plan', 'apply_category_plan_rates', 'run_settlements_core']) {
      expect(fn(mig, name)).toMatch(/<<\w+>>/)
    }
  })

  it('is re-runnable', () => {
    expect(mig).toContain('create table if not exists public.partner_category_plans')
    expect(mig).toContain('create table if not exists public.commission_agreement_waivers')
    for (const c of ['supersedes', 'retired_at', 'retired_by']) {
      expect(squash(mig)).toContain(`alter table public.commission_plans add column if not exists ${c}`)
    }
    expect(mig).not.toMatch(/create table public\./)
    expect(mig).not.toMatch(/create function /)
    expect(mig).toContain('drop trigger if exists z_guard_agreements_gate on public.onboarding_gates;')
    expect(mig).toContain('drop trigger if exists z_guard_category_needs_plan on public.partner_categories;')
    expect(squash(mig)).toContain('on conflict (id) do nothing;')
  })

  it('holds the agreement rules in the table', () => {
    const s = squash(mig)
    expect(s).toContain("state text not null check (state in ('proposed', 'accepted', 'superseded', 'withdrawn'))")
    expect(s).toContain("create unique index if not exists partner_category_plans_one_accepted on public.partner_category_plans (partner_id, category_id) where state = 'accepted';")
    expect(s).toContain("create unique index if not exists partner_category_plans_one_proposed on public.partner_category_plans (partner_id, category_id) where state = 'proposed';")
    expect(s).toContain('check (base_rate >= 0 and base_rate <= 100)')
    expect(s).toContain('check (public.commission_tiers_valid(tiers))')
    expect(fn(mig, 'commission_tiers_valid')).toContain('if v_prev is not null and v_from <= v_prev then')
  })

  it('lets only functions write: the operator reads all, a seller their own', () => {
    const s = squash(mig)
    expect(s).toContain('drop policy if exists "operator_write_commission_plans" on public.commission_plans;')
    expect(s).toContain('revoke insert, update, delete, truncate on public.commission_plans from anon, authenticated;')
    expect(s).toContain("for select to authenticated using (public.current_persona() = 'operator');")
    expect(s).toContain('for select to authenticated using (partner_id = public.current_partner_id());')
    expect(s).toContain('revoke insert, update, delete, truncate, references, trigger on public.partner_category_plans from authenticated;')
    expect(s).not.toMatch(/create policy [^;]* on public\.partner_category_plans for (all|insert|update|delete)/)
  })

  it('grants the API functions to authenticated only, and the internal ones to nobody', () => {
    for (const sig of API) {
      expect(mig, sig).toContain(`revoke all on function public.${sig} from public, anon;`)
      expect(mig, sig).toContain(`grant execute on function public.${sig} to authenticated;`)
    }
    for (const sig of INTERNAL) {
      expect(mig, sig).toContain(`revoke all on function public.${sig} from public, anon, authenticated;`)
      expect(mig, sig).not.toContain(`grant execute on function public.${sig}`)
    }
  })

  it('is security definer with a fixed search path, and refuses anybody else with 42501', () => {
    for (const name of ['save_commission_plan', 'retire_commission_plan', 'propose_category_plan',
      'withdraw_category_plan', 'accept_category_plan', 'waive_category_plans', 'category_plan_for',
      'commission_categories_requested', 'apply_category_plan_rates']) {
      const body = fn(mig, name)
      expect(body, name).toContain('security definer set search_path = public')
    }
    for (const name of ['save_commission_plan', 'retire_commission_plan', 'propose_category_plan',
      'withdraw_category_plan', 'waive_category_plans']) {
      const body = squash(fn(mig, name))
      expect(body, name).toContain("if public.current_persona() is distinct from 'operator' then")
      expect(body, name).toContain("using errcode = '42501'")
    }
    const accept = squash(fn(mig, 'accept_category_plan'))
    expect(accept).toContain("v_persona is distinct from 'operator' and v_persona is distinct from 'partner'")
    expect(accept).toContain("if v_behalf and coalesce(btrim(p_note), '') = '' then")
    expect(accept).toContain('if not v_behalf and v_row.partner_id is distinct from public.current_partner_id() then')
    expect(accept.match(/errcode = '42501'/g)?.length).toBe(3)
  })

  it('audits every change', () => {
    for (const name of ['save_commission_plan', 'retire_commission_plan', 'withdraw_category_plan',
      'accept_category_plan', 'waive_category_plans', 'commission_insert_proposal']) {
      expect(fn(mig, name), name).toContain('perform public.commission_audit(')
    }
    expect(squash(fn(mig, 'commission_audit'))).toContain('insert into public.operator_audit_log')
  })

  it('versions a plan in use rather than changing what sellers agreed to', () => {
    const save = squash(fn(mig, 'save_commission_plan'))
    expect(save).toContain("v_root := regexp_replace(v_old.id, '-v[0-9]+$', '');")
    expect(save).toContain("v_id := v_root || '-v' || v_n;")
    expect(save).toContain('or exists (select 1 from public.partner_category_plans q where q.plan_id = v_old.id)')
    expect(save).toContain('or exists (select 1 from public.settlement_statements s where s.plan_id = v_old.id)')
    expect(save).toContain('perform public.commission_insert_proposal(')
  })

  it('copies the settlement run from its latest definition, changing only the rate lookup', () => {
    const was = squash(fn(nightly, 'run_settlements_core'))
    const now = squash(fn(mig, 'run_settlements_core'))
    const added = 'perform public.apply_category_plan_rates(t.partner_id, per.period_start, per.period_end);'
    expect(now).toContain(added)
    expect(now.replace(added + ' ', '')).toBe(was)
    /* No later migration redefines it. */
    expect(was).toContain('<<core>>')
  })

  it('reprices only lines whose category plan is not the seller\'s own plan', () => {
    const ap = squash(fn(mig, 'apply_category_plan_rates'))
    expect(ap).toContain('x.plan_id is distinct from v_fallback')
    expect(ap).toContain('l.statement_id is null')
    expect(ap).toContain('net = l.gross - round(l.gross * pr.rate / 100, 2) - l.fees - l.refunds')
    const on = squash(fn(mig, 'commission_plan_on'))
    expect(on).toContain("q.state in ('accepted', 'superseded')")
    expect(on).toContain('(select pt.plan_id from public.partners pt where pt.id = p_partner)')
  })

  it('seeds every approved category on the seller\'s current plan, effective from approval', () => {
    const s = squash(mig)
    expect(s).toContain("select 'pcp-' || pc.partner_id || '-' || pc.category_id || '-seed'")
    expect(s).toContain('pc.approved_at::date')
    expect(s).toContain('where pc.approved_at is not null and pt.plan_id is not null and not exists')
  })

  it('refuses to clear Agreements until every requested category is accepted, unless waived', () => {
    const g = squash(fn(mig, 'guard_agreements_gate'))
    expect(g).toContain('from public.commission_categories_requested(new.partner_id) r')
    expect(g).toContain('if not exists (select 1 from public.commission_agreement_waivers w where w.partner_id = new.partner_id) then')
    expect(g).toContain("set effective_from = current_date where q.partner_id = new.partner_id and q.state = 'accepted' and q.effective_from is null;")
    expect(squash(mig)).toContain("before update of status on public.onboarding_gates for each row when (new.status = 'cleared' and old.status is distinct from 'cleared')")
  })

  it('snapshots the settlement run before the copy and compares it after', () => {
    const first = mig.indexOf('do $$')
    expect(first).toBeLessThan(mig.indexOf('create or replace function public.run_settlements_core'))
    expect(mig.slice(first, mig.indexOf('end $$;', first))).toContain('commission_settle_before')
    const last = mig.slice(mig.lastIndexOf('do $$'))
    expect(last).toContain('from commission_settle_before')
    expect(last).toContain("today''s settlement run changed")
  })
})
