// 20261213100000, checked without a database: commission agreed per category
// (spec 23).
import { describe, it, expect } from 'vitest'
import { readdirSync, readFileSync } from 'node:fs'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const strip = (s: string) => s.replace(/\r\n/g, '\n').replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()
const read = (name: string) => strip(readFileSync(new URL(name, dir), 'utf8'))

const FILE = '20261213100000_commission_agreed_per_category.sql'
const mig = read(FILE)
const nightly = read('20261112600000_renewals_and_settlement_run_every_night.sql')
const catchUp = read('20261112700000_the_demo_catches_up_with_the_calendar.sql')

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
  'confirm_commission_waiver(text)',
  'revoke_commission_waiver(text, text)',
  'commission_plan_in_use(text)',
  'commission_unmatched_requests(text)',
  'category_plan_for(text, text, date)',
  'commission_categories_requested(text)',
]
const INTERNAL = [
  'commission_tiers_valid(jsonb)',
  'commission_audit(text, text, text, text, text)',
  'commission_plan_on(text, text, date)',
  'commission_rate_on(text, numeric)',
  'commission_answer_category(text)',
  'commission_is_agreements_gate(text, text)',
  'commission_partner_agreed(text)',
  'commission_plan_used(text)',
  'commission_plan_offerable(text)',
  'commission_insert_proposal(text, text, text, date, text)',
  'apply_category_plan_rates(text, date, date)',
  'reprice_open_periods(date)',
  'guard_agreements_gate()',
  'guard_category_needs_plan()',
  'audit_partner_plan_change()',
]

describe('commission agreed per category, as a migration', () => {
  it('is ordered after spec 24 (20261205300000), and the old timestamp is gone', () => {
    const names = readdirSync(dir).filter(n => n.endsWith('.sql'))
    expect(names).toContain(FILE)
    expect(names.some(n => n.startsWith('20261205200000'))).toBe(false)
    expect(FILE > '20261205300000').toBe(true)
  })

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

  it('never names a loop variable through a block label, and labels every plpgsql body it writes', () => {
    expect(mig).not.toMatch(/\bfor\s+\w+\.\w+\s+in\b/)
    for (const name of ['commission_tiers_valid', 'category_plan_for', 'commission_categories_requested',
      'commission_unmatched_requests', 'commission_plan_in_use', 'commission_insert_proposal',
      'save_commission_plan', 'retire_commission_plan', 'propose_category_plan', 'withdraw_category_plan',
      'accept_category_plan', 'waive_category_plans', 'confirm_commission_waiver', 'revoke_commission_waiver',
      'guard_agreements_gate', 'guard_category_needs_plan', 'audit_partner_plan_change',
      'apply_category_plan_rates', 'reprice_open_periods', 'run_settlements_core', 'settle_to_date',
      'publish_requirement_version']) {
      expect(fn(mig, name), name).toMatch(/<<\w+>>/)
    }
  })

  it('is re-runnable', () => {
    expect(mig).toContain('create table if not exists public.partner_category_plans')
    expect(mig).toContain('create table if not exists public.commission_agreement_waivers')
    expect(mig).toContain('create table if not exists public.commission_request_aliases')
    for (const c of ['supersedes', 'retired_at', 'retired_by']) {
      expect(squash(mig)).toContain(`alter table public.commission_plans add column if not exists ${c}`)
    }
    expect(squash(mig)).toContain('alter table public.partner_category_plans add column if not exists seeded boolean not null default false;')
    expect(mig).not.toMatch(/create table public\./)
    expect(mig).not.toMatch(/create function /)
    for (const t of ['z_guard_agreements_gate on public.onboarding_gates', 'z_guard_category_needs_plan on public.partner_categories',
      'z_audit_partner_plan_change on public.partners']) {
      expect(mig).toContain(`drop trigger if exists ${t};`)
    }
    expect(squash(mig)).toContain('on conflict (id) do nothing;')
  })

  it('holds the agreement rules in the table, rates to two decimals', () => {
    const s = squash(mig)
    expect(s).toContain("state text not null check (state in ('proposed', 'accepted', 'superseded', 'withdrawn'))")
    expect(s).toContain("create unique index if not exists partner_category_plans_one_accepted on public.partner_category_plans (partner_id, category_id) where state = 'accepted';")
    expect(s).toContain("create unique index if not exists partner_category_plans_one_proposed on public.partner_category_plans (partner_id, category_id) where state = 'proposed';")
    expect(s).toContain('check (base_rate >= 0 and base_rate <= 100 and base_rate = round(base_rate, 2))')
    expect(s).toContain('check (public.commission_tiers_valid(tiers))')
    const tv = squash(fn(mig, 'commission_tiers_valid'))
    expect(tv).toContain('if v_prev is not null and v_from <= v_prev then')
    expect(tv).toContain('v_rate <> round(v_rate, 2)')
    const save = squash(fn(mig, 'save_commission_plan'))
    expect(save).toContain("v_rate := round((p ->> 'base_rate')::numeric, 2);")
    expect(save).toContain("to_jsonb(round((e.x ->> 'rate')::numeric, 2))")
    expect(squash(fn(mig, 'commission_rate_on'))).toMatch(/^.*select round\(coalesce\(.*, 2\) \$\$$/)
  })

  it('lets only functions write: the operator reads all, a seller their own', () => {
    const s = squash(mig)
    expect(s).toContain('drop policy if exists "operator_write_commission_plans" on public.commission_plans;')
    expect(s).toContain('revoke insert, update, delete, truncate on public.commission_plans from anon, authenticated;')
    expect(s).toContain("for select to authenticated using (public.current_persona() = 'operator');")
    expect(s).toContain('for select to authenticated using (partner_id = public.current_partner_id());')
    for (const t of ['partner_category_plans', 'commission_agreement_waivers', 'commission_request_aliases']) {
      expect(s).toContain(`revoke insert, update, delete, truncate, references, trigger on public.${t} from authenticated;`)
    }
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
      'withdraw_category_plan', 'accept_category_plan', 'waive_category_plans', 'confirm_commission_waiver',
      'revoke_commission_waiver', 'commission_plan_in_use', 'category_plan_for', 'commission_categories_requested',
      'commission_unmatched_requests', 'apply_category_plan_rates', 'reprice_open_periods']) {
      expect(fn(mig, name), name).toContain('security definer set search_path = public')
    }
    for (const name of ['save_commission_plan', 'retire_commission_plan', 'propose_category_plan',
      'withdraw_category_plan', 'waive_category_plans', 'confirm_commission_waiver', 'revoke_commission_waiver',
      'commission_plan_in_use']) {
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

  it('audits every change, including a seller\'s own plan changed directly', () => {
    for (const name of ['save_commission_plan', 'retire_commission_plan', 'withdraw_category_plan',
      'accept_category_plan', 'waive_category_plans', 'confirm_commission_waiver', 'revoke_commission_waiver',
      'commission_insert_proposal', 'audit_partner_plan_change']) {
      expect(fn(mig, name), name).toContain('perform public.commission_audit(')
    }
    expect(squash(fn(mig, 'commission_audit'))).toContain('insert into public.operator_audit_log')
    expect(squash(mig)).toContain('after update of plan_id on public.partners for each row when (old.plan_id is distinct from new.plan_id)')
  })

  it('versions a plan in use only when the rate moves', () => {
    const save = squash(fn(mig, 'save_commission_plan'))
    expect(save).toContain("v_root := regexp_replace(v_old.id, '-v[0-9]+$', '');")
    expect(save).toContain("v_id := v_root || '-v' || v_n;")
    expect(save).toContain('v_used := public.commission_plan_used(v_old.id);')
    expect(save).toContain('v_moves := v_old.model <> v_model or v_old.base_rate <> v_rate or v_old.tiers <> v_tiers;')
    expect(save).toContain('if not v_used or not v_moves then')
    expect(save).toContain('perform public.commission_insert_proposal(')
    const used = squash(fn(mig, 'commission_plan_used'))
    expect(used).toContain('from public.settlement_statements s where s.plan_id = p_plan')
    expect(squash(fn(mig, 'commission_plan_in_use'))).toContain('return public.commission_plan_used(p_plan);')
  })

  it('copies the settlement run from its latest definition, changing only the rate lookup', () => {
    const was = squash(fn(nightly, 'run_settlements_core'))
    const now = squash(fn(mig, 'run_settlements_core'))
    const added = 'perform public.apply_category_plan_rates(t.partner_id, per.period_start, per.period_end);'
    expect(now).toContain(added)
    expect(now.replace(added + ' ', '')).toBe(was)
    expect(was).toContain('<<core>>')
  })

  it('copies the nightly settlement job from its latest definition, adding only the open-period repricing', () => {
    const was = squash(fn(catchUp, 'settle_to_date'))
    const now = squash(fn(mig, 'settle_to_date'))
    expect(now).toContain('as $$ <<std>> declare')
    const cut = now
      .replace(' <<std>>', '')
      .replace(' repriced integer;', '')
      .replace(' repriced := public.reprice_open_periods(p_as_of);', '')
      .replace(", 'today', r, 'repriced', repriced);", ", 'today', r);")
    expect(cut).toBe(was)
    expect(mig).not.toMatch(/create or replace function public\.run_nightly\(/)
  })

  it('reprices a line when an agreement made since the migration governs it, whatever its plan', () => {
    const ap = squash(fn(mig, 'apply_category_plan_rates'))
    expect(ap).not.toContain('v_fallback')
    expect(ap).toContain('select q.plan_id, q.seeded from public.partner_category_plans q')
    expect(ap).toContain('and not g.seeded')
    expect(ap).toContain('l.statement_id is null')
    expect(ap).toContain('net = l.gross - round(l.gross * pr.rate / 100, 2) - l.fees - l.refunds')
    const accept = squash(fn(mig, 'accept_category_plan'))
    expect(accept).toContain('perform public.apply_category_plan_rates(v_row.partner_id, v_eff, current_date);')
  })

  it('seeds every approved category on the seller\'s current plan, marked seeded, effective from approval', () => {
    const s = squash(mig)
    expect(s).toContain("select 'pcp-' || pc.partner_id || '-' || pc.category_id || '-seed'")
    expect(s).toContain('accepted_by, accepted_at, effective_from, note, seeded)')
    expect(s).toContain('pc.approved_at::date')
    expect(s).toContain("update public.partner_category_plans q set seeded = true where q.id like '%-seed' and not q.seeded;")
  })

  it('finds the Agreements gate by its key, and refuses it for unmatched answers and unconfirmed waivers', () => {
    expect(squash(fn(mig, 'commission_is_agreements_gate'))).toContain("select p_gate_id = 'og-' || p_partner || '-agree'")
    expect(mig).not.toContain("gate_name = 'agreements'")
    expect(mig).not.toContain("like '%-agree'")
    const g = squash(fn(mig, 'guard_agreements_gate'))
    expect(g).toContain('if not public.commission_is_agreements_gate(new.id, new.partner_id) then')
    expect(g).toContain('from public.commission_unmatched_requests(new.partner_id) u')
    expect(g.indexOf('commission_unmatched_requests')).toBeLessThan(g.indexOf('commission_agreement_waivers'))
    expect(g).toContain('w.partner_id = new.partner_id and w.confirmed_at is not null')
    expect(g).toContain("set effective_from = current_date where q.partner_id = new.partner_id and q.state = 'accepted' and q.effective_from is null;")
    expect(squash(mig)).toContain("before update of status on public.onboarding_gates for each row when (new.status = 'cleared' and old.status is distinct from 'cleared')")
    expect(squash(fn(mig, 'confirm_commission_waiver'))).toContain('auth.uid() is not distinct from v_w.waived_uid')
  })

  it('fails loudly when a published seller version has no Agreements step', () => {
    const last = squash(mig.slice(mig.lastIndexOf('do $$')))
    expect(last).toContain("where st.version_id = v.id and st.key = 'agree' and st.is_gate")
    expect(last).toContain("raise exception 'published seller requirements without an agreements step")
  })

  it('refuses at publish a seller version with no Agreements step, copying publish_requirement_version from its latest definition', () => {
    const was = squash(fn(read('20261201100000_onboarding_requirements_by_region.sql'), 'publish_requirement_version'))
    const now = squash(fn(mig, 'publish_requirement_version'))
    const guard = "if s.audience = 'seller' and not exists (select 1 from public.onboarding_requirement_steps st where st.version_id = v.id and st.key = 'agree' and st.is_gate) then raise exception 'a seller version needs an agreements step"
    expect(now).toContain(guard)
    const i = now.indexOf("if s.audience = 'seller' and not exists")
    const j = now.indexOf('end if;', i) + 'end if; '.length
    expect(now.slice(0, i) + now.slice(j)).toBe(was)
    /* No migration between redefines it. */
    for (const n of readdirSync(dir).filter(f => f.endsWith('.sql') && f > '20261201100000_onboarding_requirements_by_region.sql' && f !== FILE)) {
      expect(read(n), n).not.toMatch(/create or replace function (public\.)?publish_requirement_version\(/)
    }
    const last = squash(mig.slice(mig.lastIndexOf('do $$')))
    expect(last).toContain("perform public.publish_requirement_version(v_draft, 'commission self-check', false);")
    expect(last).toContain("if sqlerrm not like 'a seller version needs an agreements step%' then raise; end if;")
  })

  it('treats a seller past Agreements as agreed even with the gate reopened', () => {
    const a = squash(fn(mig, 'commission_partner_agreed'))
    expect(a).toContain("pt.status in ('live', 'suspended')")
    expect(a).toContain('q.effective_from is not null')
  })

  it('snapshots the settlement run before the copy and compares it after', () => {
    const first = mig.indexOf('do $$')
    expect(first).toBeLessThan(mig.indexOf('create or replace function public.run_settlements_core'))
    expect(mig.slice(first, mig.indexOf('end $$;', first))).toContain('commission_settle_before')
    const last = mig.slice(mig.lastIndexOf('do $$'))
    expect(last).toContain('from commission_settle_before')
    expect(last).toContain("today''s settlement run changed")
    expect(last).toContain('changed outside the functions')
  })
})
