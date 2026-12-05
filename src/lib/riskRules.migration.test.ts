// 20261205100000, checked without a database: risk rules the operator adds,
// retires and switches (spec 22).
import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const strip = (s: string) => s.replace(/\r\n/g, '\n').replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()
const read = (name: string) => strip(readFileSync(new URL(name, dir), 'utf8'))

const mig = read('20261205100000_risk_rules_the_operator_manages.sql')
const risk = read('20261113600000_orders_and_accounts_are_scored_for_risk.sql')
const records = read('20261127100000_orders_are_records_once_paid.sql')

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
/** `s` without the first stretch from `from` up to and including `to`. */
function cut(s: string, from: string, to: string): string {
  const i = s.indexOf(from)
  expect(i, `no "${from}"`).toBeGreaterThanOrEqual(0)
  const j = s.indexOf(to, i)
  expect(j, `no "${to}" after "${from}"`).toBeGreaterThan(i)
  return s.slice(0, i) + s.slice(j + to.length)
}
/** `s` without the custom branch: from its `elsif` to the `end if;` closing the chain. */
function withoutCustom(s: string): string {
  const i = s.indexOf(" elsif rr.kind = 'custom' then")
  expect(i, 'no custom branch').toBeGreaterThanOrEqual(0)
  const j = s.indexOf(' end if; if v_pts <> 0', i)
  expect(j).toBeGreaterThan(i)
  return s.slice(0, i) + s.slice(j)
}
const newLoop = (applies: string) =>
  `select r.*, sg.type as signal_type from public.risk_rules r left join public.risk_signals sg on sg.id = r.signal where r.applies = '${applies}' and r.enabled and r.retired_at is null order by r.sort_order, r.id`
const oldLoop = (applies: string) =>
  `select r.* from public.risk_rules r where r.applies = '${applies}' and r.enabled order by r.sort_order, r.id`

describe('risk rules the operator manages, as a migration', () => {
  it('is one transaction that checks itself last, rolled back, as the scheduler, then reloads the API', () => {
    expect(mig.trim().startsWith('begin;')).toBe(true)
    expect(mig.trim().endsWith('commit;')).toBe(true)
    expect(mig.match(/^begin;$/gm)?.length).toBe(1)
    expect(mig.match(/^commit;$/gm)?.length).toBe(1)
    const last = mig.slice(mig.lastIndexOf('do $$'))
    expect(last).toContain('if not public.is_scheduler() then')
    expect(last).toContain("raise exception using errcode = 'zz999'")
    expect(last).toContain("exception when sqlstate 'zz999' then")
    expect(last).toContain('raise notice \'risk rules self-check skipped')
    expect(last.indexOf("notify pgrst, 'reload schema';")).toBeGreaterThan(last.indexOf('end $$;'))
  })

  it('never names a loop variable through a block label', () => {
    expect(mig).not.toMatch(/\bfor\s+\w+\.\w+\s+in\b/)
    for (const name of ['score_order', 'score_account_on', 'update_risk_rule', 'save_risk_rule',
      'retire_risk_rule', 'restore_risk_rule', 'risk_condition_holds']) {
      expect(fn(mig, name)).toMatch(/<<\w+>>/)
    }
  })

  it('adds the rule columns idempotently, with the shape, retired and label checks', () => {
    for (const c of ["kind text not null default 'built_in'", 'signal text', 'comparator text', 'value jsonb',
      'per_each boolean not null default false', 'retired_at timestamptz', 'retired_by text',
      'created_at timestamptz not null default now()', 'created_by text']) {
      expect(mig).toContain(`alter table public.risk_rules add column if not exists ${c.split(' ')[0]}`)
      expect(squash(mig)).toContain(squash(c))
    }
    expect(mig).toContain('alter table public.risk_rule_changes add column if not exists note text;')
    expect(squash(mig)).toContain("(kind = 'custom' and signal is not null and comparator is not null) or (kind = 'built_in' and signal is null and comparator is null")
    expect(mig).toContain('check (retired_at is null or not enabled)')
    expect(squash(mig)).toContain('create unique index if not exists risk_rules_live_label_key on public.risk_rules (applies, lower(label)) where retired_at is null;')
    for (const k of ['risk_rules_kind_check', 'risk_rules_comparator_check', 'risk_rules_shape_check',
      'risk_rules_retired_off_check', 'risk_rules_signal_fkey']) {
      expect(mig).toContain(`drop constraint if exists ${k};`)
    }
  })

  it('seeds the 18 signals once, read by the operator only', () => {
    expect(mig).toContain('create table if not exists public.risk_signals (')
    expect(mig).toContain('alter table public.risk_signals enable row level security;')
    expect(squash(mig)).toContain("create policy \"operator_read_risk_signals\" on public.risk_signals for select to authenticated using (public.current_persona() = 'operator');")
    const seed = mig.slice(mig.indexOf('insert into public.risk_signals'), mig.indexOf('on conflict (id) do nothing;', mig.indexOf('insert into public.risk_signals')))
    const ids = [...seed.matchAll(/\('([a-z0-9_]+)',\s+'(order|account)',\s+'(number|boolean|text)',\s+(true|false)/g)]
    expect(ids.map(m => m[1])).toEqual([
      'order_total_usd', 'account_age_days', 'earlier_orders', 'failed_payments_24h', 'orders_last_hour',
      'has_sim_line', 'guest_checkout', 'payment_method', 'market', 'currency', 'channel', 'account_band',
      'refunds_90d', 'disputes_180d', 'failed_payments_30d', 'overdue_invoices', 'over_credit_limit', 'orders_30d',
    ])
    expect(ids.filter(m => m[4] === 'true').map(m => m[1]))
      .toEqual(['refunds_90d', 'disputes_180d', 'failed_payments_30d', 'overdue_invoices', 'orders_30d'])
  })

  it('scores an order exactly as before, plus the facts, retired rules skipped and the custom branch', () => {
    let now = squash(fn(mig, 'score_order'))
    expect(now).toContain(newLoop('order'))
    expect(now).toContain("elsif rr.kind = 'custom' then if public.risk_condition_holds(rr.signal_type, rr.comparator, rr.value, v_facts -> rr.signal) then")
    now = now.replace(' v_facts jsonb;', '')
    now = cut(now, ' v_facts := jsonb_build_object(', "'account_band', v_band_acct);")
    now = withoutCustom(now.replace(newLoop('order'), oldLoop('order')))
    expect(now).toBe(squash(fn(records, 'score_order')))
    expect(mig).toContain('revoke all on function public.score_order(uuid) from public, anon, authenticated;')
  })

  it('scores an account exactly as before, plus the facts when a custom account rule is on', () => {
    let now = squash(fn(mig, 'score_account_on'))
    expect(now).toContain(newLoop('account'))
    expect(now).toContain("if exists (select 1 from public.risk_rules c where c.applies = 'account' and c.kind = 'custom' and c.enabled and c.retired_at is null) then")
    now = cut(now, " v_facts jsonb := '{}'::jsonb;", 'f_orders integer := 0;')
    now = cut(now, ' if exists (select 1 from public.risk_rules c', "'orders_30d', f_orders); end if;")
    now = withoutCustom(now.replace(newLoop('account'), oldLoop('account')))
    expect(now).toBe(squash(fn(risk, 'score_account_on')))
    expect(mig).toContain('revoke all on function public.score_account_on(text, text, date) from public, anon, authenticated;')
  })

  it('gives a custom rule its points for each one, capped, and never fires on an unknown fact', () => {
    const so = squash(fn(mig, 'score_order'))
    expect(so).toContain('v_pts := floor((v_facts ->> rr.signal)::numeric)::integer * rr.points;')
    expect(so).toContain('v_pts := least(v_pts, rr.threshold::integer);')
    const holds = squash(fn(mig, 'risk_condition_holds'))
    expect(holds).toContain("if p_fact is null or jsonb_typeof(p_fact) = 'null' then return false; end if;")
    expect(mig).toContain('revoke all on function public.risk_condition_holds(text, text, jsonb, jsonb) from public, anon, authenticated;')
  })

  it('keeps update_risk_rule as it was, refusing a retired rule and a non-operator with 42501', () => {
    let now = squash(fn(mig, 'update_risk_rule'))
    expect(now).toContain("raise exception 'only the marketplace tunes the risk rules.' using errcode = '42501';")
    now = now.replace(" using errcode = '42501'", '')
    now = cut(now, ' if r.retired_at is not null then', "restore it before changing it.', r.label; end if;")
    expect(now).toBe(squash(fn(risk, 'update_risk_rule')))
  })

  it('adds, edits, retires and restores through operator-only functions, granted to signed-in users only', () => {
    for (const [name, sig] of [['save_risk_rule', 'jsonb'], ['retire_risk_rule', 'text, text'],
      ['restore_risk_rule', 'text'], ['update_risk_rule', 'text, integer, boolean, numeric']] as const) {
      const body = squash(fn(mig, name))
      expect(body).toContain('security definer set search_path = public')
      expect(body).toMatch(/if public\.current_persona\(\) is distinct from 'operator' then raise exception '[^']+' using errcode = '42501';/)
      expect(mig).toContain(`revoke all on function public.${name}(${sig}) from public, anon;`)
      expect(mig).toContain(`grant execute on function public.${name}(${sig}) to authenticated;`)
    }
  })

  it('checks a saved rule as the screen does, and audits creation and every changed field', () => {
    const save = squash(fn(mig, 'save_risk_rule'))
    expect(save).toContain("(sg.type = 'number' and v_cmp in ('>=', '>', '<=', '<', '='))")
    expect(save).toContain("(sg.type = 'boolean' and v_cmp = 'true')")
    expect(save).toContain("(sg.type = 'text' and v_cmp in ('=', 'in'))")
    expect(save).toContain("then 'o-c-' else 'a-c-' end")
    expect(save).toContain("values (v_id, 'created', null, v_label, v_by);")
    for (const f of ['label', 'signal', 'comparator', 'value', 'points', 'per_each', 'threshold', 'enabled']) {
      expect(save).toContain(`values (r.id, '${f}',`)
    }
    const retire = squash(fn(mig, 'retire_risk_rule'))
    expect(retire).toContain("values (r.id, 'retired', 'false', 'true', v_by,")
    expect(retire).toContain('set retired_at = now(), retired_by = v_by, enabled = false')
    const restore = squash(fn(mig, 'restore_risk_rule'))
    expect(restore).toContain("values (r.id, 'retired', 'true', 'false', v_by);")
    expect(restore).toContain('set retired_at = null, retired_by = null')
  })

  it('proves the custom rule, retire, restore and refusals in the self-check, and the built-in scores unchanged', () => {
    const last = mig.slice(mig.lastIndexOf('do $$'))
    for (const s of [
      'the rule order_total_usd >= 0 did not score order',
      'a shopper restored a risk rule',
      'the signal catalogue can be read anonymously or written through the api',
      'a retired rule still scored order',
      'a restored rule is still retired, or came back switched on',
      'a yes-or-no signal took "at least"',
      'a shopper added a risk rule',
      'a shopper retired a risk rule',
      'scored % before and % now',
    ]) expect(last).toContain(s)
    expect(last).toContain('set local role authenticated;')
    expect(last).toContain('exception when insufficient_privilege then')
    expect(mig).toContain('create temp table if not exists risk_scores_before')
  })

  it('picks the sample order by the same latest-rate lookup score_order makes, and tests >= 0', () => {
    const last = squash(mig.slice(mig.lastIndexOf('do $$')))
    expect(last).toContain("or (select f.rate from public.fx_rates f where f.base = 'usd' and f.quote = o.currency and f.as_of <= coalesce(o.created_at, now())::date order by f.as_of desc limit 1) > 0")
    expect(last).toContain("'comparator', '>=', 'value', 0, 'points', 7")
  })

  it('grants the catalogue to signed-in users for reading only, and marks channel as not recorded', () => {
    expect(mig).toContain('revoke all on public.risk_signals from public, anon;')
    expect(mig).toContain('revoke insert, update, delete, truncate, references, trigger on public.risk_signals from authenticated;')
    expect(mig).toContain('grant select on public.risk_signals to authenticated;')
    expect(mig).toContain('alter table public.risk_signals add column if not exists available boolean not null default true;')
    expect(mig).toContain("update public.risk_signals s set available = false where s.id = 'channel' and s.available;")
    expect(squash(fn(mig, 'save_risk_rule'))).toContain('if not sg.available and (v_new or r.signal is distinct from sg.id) then')
  })

  it('takes a whole cap from 1 to 10000, counts age in whole days, and words a racing duplicate label', () => {
    const save = squash(fn(mig, 'save_risk_rule'))
    expect(save).toContain('(v_cap <> trunc(v_cap) or v_cap < 1 or v_cap > 10000)')
    expect(save.split('exception when unique_violation then').length - 1).toBe(2)
    expect(squash(fn(mig, 'restore_risk_rule'))).toContain('exception when unique_violation then')
    expect(squash(fn(mig, 'score_order'))).toContain("'account_age_days', floor(extract(epoch from (v_at - v_joined)) / 86400)::integer,")
  })
})
