// 20261128200000, checked without a database: section rules (statutory,
// mandatory, optional), adverts on bills, and pick_bill_advert (spec 20).
import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const strip = (s: string) => s.replace(/\r\n/g, '\n').replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()
const read = (name: string) => strip(readFileSync(new URL(name, dir), 'utf8'))
const squash = (s: string) => s.replace(/\s+/g, ' ').trim()

const mig = read('20261128200000_bill_sections_and_bill_adverts.sql')
const prior = read('20260801830000_deleting_a_template_is_not_switching_a_section_off.sql')
const flat = squash(mig)

function fn(src: string, name: string): string {
  const re = new RegExp(`create or replace function (public\\.)?${name}\\(`)
  const m = re.exec(src)
  expect(m, `${name} is not defined here`).not.toBeNull()
  const rest = src.slice(m!.index)
  const tag = /as (\$[a-z_]*\$)/.exec(rest)
  const open = rest.indexOf(tag![1])
  const close = rest.indexOf(tag![1], open + tag![1].length)
  return rest.slice(0, close + tag![1].length)
}

describe('bill sections and adverts, as a migration', () => {
  it('is one transaction that checks itself last, rolled back, as the scheduler', () => {
    expect(mig.trim().startsWith('begin;')).toBe(true)
    expect(mig.trim().endsWith('commit;')).toBe(true)
    expect(mig.match(/^begin;$/gm)?.length).toBe(1)
    expect(mig.match(/^commit;$/gm)?.length).toBe(1)
    const last = mig.slice(mig.lastIndexOf('do $$'))
    expect(last).toContain('<<chk>>')
    expect(last.indexOf('if not public.is_scheduler() then')).toBeLessThan(last.indexOf('update public.invoice_sections'))
    // four rolled-back dry runs (statutory, mandatory, save_template, advert pick), three of them skippable
    expect(last.match(/exception when sqlstate 'zz999' then/g)?.length).toBe(4)
    expect(last.match(/raise exception using errcode = 'zz999', message = 'rolling the/g)?.length).toBe(4)
    expect(last.match(/raise exception using errcode = 'zz999', message = 'skipping the/g)?.length).toBe(3)
    expect(last).toContain("set_config('request.jwt.claims'")
    expect(last).toContain('set local role authenticated;')
    expect(last).toContain('reset role;')
  })

  it('maps locked to rule once, only where the rule is unset, and keeps locked as its mirror', () => {
    expect(mig).toContain('alter table public.invoice_sections add column if not exists rule text;')
    expect(flat).toContain("set rule = (case when locked then 'statutory' else 'optional' end) where rule is null;")
    expect(flat).toContain("check (rule in ('statutory', 'mandatory', 'optional'))")
    expect(flat).toContain("check (locked = (rule = 'statutory'))")
    expect(flat).toContain("check (not custom or rule = 'optional')")
    expect(mig).toContain("new.locked := (new.rule = 'statutory');")
    // the self-check compares every template's sections with a snapshot taken first
    expect(mig.indexOf("set_config('aventa.bill_templates_before'")).toBeLessThan(mig.indexOf('add column if not exists rule'))
    expect(mig).toContain("current_setting('aventa.bill_templates_before', true)")
  })

  it('never hand-names a <table>_<col>_check constraint', () => {
    expect(mig).not.toMatch(/constraint (invoice_sections|bill_adverts)_[a-z_]+_check\b/)
    expect(mig).not.toMatch(/if case/)
  })

  it('guards statutory, mandatory and audience removal for every writer', () => {
    const g = fn(mig, 'guard_invoice_section')
    expect(g).toContain('<<gs>>')
    expect(g).toContain("if old.rule = 'statutory' then")
    expect(g).toContain("elsif new.rule = 'statutory' then")
    expect(g).toContain('cannot stop being offered to')
    expect(g).toContain('cannot be made mandatory while these templates do not carry it')
    expect(g).toContain('public.bill_section_missing_from(new.id, new.audiences)')
    expect(flat).toContain('create trigger invoice_sections_rule_guard before insert or update or delete on public.invoice_sections')
    expect(flat).toContain('create trigger invoice_sections_audit after update on public.invoice_sections')
    expect(fn(mig, 'audit_invoice_section')).toContain('insert into public.operator_audit_log')
  })

  it('replaces guard_invoice_template from its latest definition, adding the mandatory branch', () => {
    const was = squash(fn(prior, 'guard_invoice_template'))
    const now = squash(fn(mig, 'guard_invoice_template'))
    for (const kept of [
      'if not exists (select 1 from invoice_templates where id = old.template_id) then return old; end if;',
      'ships with the marketplace',
      'is still assigned to %',
      "audience in (new.audience, 'any')",
    ]) {
      expect(was).toContain(kept)
      expect(now).toContain(kept)
    }
    expect(now).toContain("if gt.v_rule = 'mandatory' then")
    expect(now).toContain('is mandatory on every % template')
  })

  it('writes rules only through operator-checked functions that can add the section to templates', () => {
    for (const name of ['save_bill_section', 'move_bill_section']) {
      expect(fn(mig, name)).toContain("if public.current_persona() is distinct from 'operator' then")
    }
    expect(fn(mig, 'save_bill_section')).toContain('public.add_section_to_templates(p_section, p_audiences)')
    expect(fn(mig, 'make_section_mandatory')).toContain("'mandatory', p_add_to_templates")
    expect(flat).toContain('grant execute on function public.make_section_mandatory(text, boolean) to authenticated;')
    expect(flat).toContain('revoke all on function public.add_section_to_templates(text, text[]) from public, anon, authenticated;')
  })

  it('creates bill_adverts with RLS: operator writes, signed-in reads, no delete', () => {
    expect(mig).toContain('create table if not exists public.bill_adverts (')
    expect(flat).toContain('banner_id text not null references public.operator_banners(id)')
    expect(flat).toContain('market text references public.markets(code)')
    expect(flat).toContain("audience text not null default 'consumer'")
    expect(flat).toContain("check (audience in ('consumer', 'enterprise'))")
    for (const c of ['created_by', 'created_on', 'edited_by', 'edited_on', 'starts_on', 'ends_on', 'priority', 'enabled']) {
      expect(flat).toMatch(new RegExp(`\\b${c} [a-z]+`))
    }
    expect(mig).toContain('alter table public.bill_adverts enable row level security;')
    expect(flat).toContain('create policy "read_bill_adverts" on public.bill_adverts for select to authenticated using (public.current_persona() is not null);')
    expect(flat).toContain("for insert to authenticated with check (public.current_persona() = 'operator');")
    expect(mig).not.toMatch(/on public\.bill_adverts for (delete|all)/)
    expect(mig).toContain('revoke delete on public.bill_adverts from authenticated;')
    expect(fn(mig, 'guard_bill_advert')).toContain('paused, not deleted')
    expect(fn(mig, 'audit_bill_advert')).toContain("'bill advert paused'")
  })

  it('picks one advert: priority, window, market, live banner, never on dunning or overdue', () => {
    const p = squash(fn(mig, 'pick_bill_advert'))
    expect(p).toContain('p_market text, p_audience text, p_on date, p_kind text default \'bill\', p_overdue boolean default false')
    expect(p).toContain('security definer')
    expect(p).toContain('not coalesce(p_overdue, false)')
    expect(p).toContain("lower(coalesce(p_kind, 'bill')) in ('bill', 'invoice')")
    expect(p).toContain("p_audience in ('consumer', 'enterprise')")
    expect(p).toContain('(a.market is null or a.market = p_market)')
    expect(p).toContain("b.status in ('live', 'scheduled')")
    expect(p).toContain('order by a.priority desc, (a.market is null), a.starts_on desc, a.id limit 1')
  })

  it('dry-runs every rule in the self-check', () => {
    const last = mig.slice(mig.lastIndexOf('do $$'))
    for (const probe of [
      "set rule = 'optional' where s.id = v_s",
      "perform public.make_section_mandatory('support', false)",
      "v_res := public.make_section_mandatory('support', true)",
      "set audiences = array['enterprise', 'partner'] where s.id = 'support'",
      "pick_bill_advert(v_m1, 'consumer', v_d + 12, 'bill', false)",
      "pick_bill_advert(v_m2, 'consumer', v_d, 'bill', false)",
      "array['dunning', 'final_notice', 'final notice', 'credit_note']",
      "pick_bill_advert(v_m1, 'consumer', v_d, 'bill', true)",
      "set status = 'paused' where b.id = 'bn-zz20-a'",
    ]) expect(last).toContain(probe)
  })
})

describe('fix round 1', () => {
  it('enforces mandatory at commit with deferred constraint triggers, and writes a template in one transaction', () => {
    expect(flat).toContain('create constraint trigger invoice_templates_mandatory after insert or update of audience on public.invoice_templates deferrable initially deferred')
    expect(flat).toContain('create constraint trigger invoice_template_sections_mandatory after delete on public.invoice_template_sections deferrable initially deferred')
    expect(fn(mig, 'check_template_mandatory')).toContain('public.bill_section_missing_from(s.id, s.audiences)')
    const st = fn(mig, 'save_template')
    expect(st).toContain("if public.current_persona() is distinct from 'operator' then")
    expect(st).toContain('delete from public.invoice_template_sections ts')
    /* A plain integer loop variable: a label-qualified one (st.v_n) would be a
       new variable, and the body would read the outer null one. */
    expect(st).toContain('for i_pos in reverse array_length(p_sections, 1) .. 1 loop')
    expect(st).toContain('ts.section_id = p_sections[i_pos]')
    expect(st).not.toMatch(/for\s+\w+\.\w+\s+in\s/)
    expect(mig).toContain("notify pgrst, 'reload schema';")
    expect(st).toContain('set constraints public.invoice_templates_mandatory, public.invoice_template_sections_mandatory immediate;')
    expect(flat).toContain('grant execute on function public.save_template(jsonb, text[]) to authenticated;')
  })

  it('dry-runs the refusal and the audience change through save_template', () => {
    const last = mig.slice(mig.lastIndexOf('do $$'))
    expect(last).toContain("perform public.make_section_mandatory('zz20probe', true)")
    expect(last).toContain("must carry zz20 probe section")
    expect(last).toContain('set constraints public.invoice_templates_mandatory immediate;')
    expect(last).toContain("v_res := public.save_template(jsonb_build_object('id', 'bt-zz21', 'audience', 'consumer'),")
  })

  it('checks all five statutory sections, and skips with a notice when data is missing', () => {
    const last = mig.slice(mig.lastIndexOf('do $$'))
    expect(last).toContain("array['masthead', 'parties', 'tax', 'summary', 'fiscal']")
    expect(last.match(/raise notice '\*\*\* 20261128200000 self-check skipped/g)?.length).toBeGreaterThanOrEqual(3)
    expect(last).not.toContain("raise exception 'no shopper and operator profiles")
  })

  it('audits the note, and refuses an empty rule', () => {
    expect(fn(mig, 'audit_bill_advert')).toContain('new.note')
    expect(fn(mig, 'audit_bill_advert')).toContain('old.note')
    expect(fn(mig, 'save_bill_section')).toContain('if p_rule is null then')
  })
})
