// 20261218100000, checked without a database: business units (spec 31).
import { describe, it, expect } from 'vitest'
import { readFileSync, readdirSync } from 'node:fs'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const FILE = '20261218100000_business_units.sql'
const read = (name: string) => readFileSync(new URL(name, dir), 'utf8').replace(/\r\n/g, '\n')
const strip = (s: string) => s.replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()
const sql = strip(read(FILE))

/** A function's body in a text: from its header to the `$$;` that closes it. */
function fnIn(text: string, name: string): string | null {
  const m = new RegExp(`create (or replace )?function (public\\.)?${name}\\(`).exec(text)
  if (!m) return null
  const open = text.indexOf('$$', m.index)
  const close = text.indexOf('$$;', open + 2)
  return text.slice(m.index, close + 3)
}
const fn = (name: string) => {
  const f = fnIn(sql, name)
  expect(f, `${name} is not defined`).not.toBeNull()
  return f!
}

/** The newest migration before this one that defines a function, with or without `public.`. */
function previous(name: string): { file: string; body: string } {
  const files = readdirSync(dir).filter(f => f.endsWith('.sql') && f < FILE).sort().reverse()
  for (const f of files) {
    const body = fnIn(strip(read(f)), name)
    if (body) return { file: f, body }
  }
  throw new Error(`no earlier definition of ${name}`)
}

/** Labels, `public.` prefixes and whitespace normalised, for comparing copies. */
const norm = (s: string) => s.replace(/<<\w+>>/g, '').replace(/\bend \w+ \$\$;/g, () => 'end $$;').replace(/public\./g, '').replace(/\s+/g, ' ').trim()

const replaceAll = (body: string, pairs: [string, string][]) =>
  pairs.reduce((b, [was, now]) => { expect(b, `expected "${was.slice(0, 60)}"`).toContain(was); return b.replace(was, now) }, body)

const selfCheck = sql.slice(sql.lastIndexOf('<<chk>>'))

describe('business units migration', () => {
  it('is one transaction, after spec 30, ending with the schema reload', () => {
    expect(sql.trimStart().startsWith('begin;')).toBe(true)
    expect(sql.trimEnd().endsWith('commit;')).toBe(true)
    expect(sql.match(/^begin;/gm)?.length).toBe(1)
    expect(sql.lastIndexOf("notify pgrst, 'reload schema';")).toBeGreaterThan(sql.lastIndexOf('<<chk>>'))
    const files = readdirSync(dir).filter(f => f.endsWith('.sql')).sort()
    expect(files.indexOf(FILE)).toBeGreaterThan(files.indexOf('20261217100000_pay_on_account.sql'))
  })

  it('builds the tree with one root, a stored path, four levels and the backfill', () => {
    expect(sql).toContain('create unique index if not exists enterprise_units_one_root on public.enterprise_units (account_id) where parent_id is null;')
    expect(sql).toContain('check (depth between 0 and 3)')
    expect(sql).toContain('on public.enterprise_units using gin (path)')
    expect(sql).toContain("lower(btrim(name))")
    expect(fn('enterprise_unit_tree')).toContain('new.path := v_parent.path || new.id;')
    expect(fn('enterprise_unit_tree')).toContain('new.id = any (v_parent.path)')
    expect(fn('ensure_unit_root')).toContain("values ('bu-' || p_account, p_account, null, v_name, 'bu-' || p_account")
    expect(sql).toContain('alter table public.enterprise_users alter column unit_id set not null;')
    expect(sql).toContain('alter table public.enterprise_cost_centres alter column unit_id set not null;')
    expect(sql).toContain('foreign key (unit_id, account_id) references public.enterprise_units (id, account_id)')
    expect(sql).toContain("select public.pii_build_view('enterprise_users');")
    expect(sql).toContain('check (self_approve is distinct from true)')
    expect(sql).toContain("check (off_contract is null or off_contract in ('allow', 'reason', 'approval'))")
  })

  it('replaces each copied function with its latest definition, changing only what the spec says', () => {
    expect(previous('guard_requisition').file).toBe('20260801000000_enterprise_account.sql')
    expect(previous('guard_enterprise_user').file).toBe('20260801400000_enterprise_roles_and_details.sql')
    expect(previous('guard_requisition_line_price').file).toBe('20261112100000_an_account_buys_at_its_own_price.sql')
    expect(previous('add_list_to_requisition').file).toBe('20261216300000_reorder_lists.sql')
    expect(previous('report_spend_against_budget').file).toBe('20261216200000_reports_operations_and_consoles.sql')

    const lp = previous('guard_requisition_line_price').body
    expect(norm(fn('guard_requisition_line_price'))).toBe(norm(replaceAll(lp, [
      ['select r.id, r.currency, r.account_id into v_req', 'select r.id, r.currency, r.account_id, r.cost_centre into v_req'],
      ["select coalesce((select b.off_contract from enterprise_buying_rules b where b.account_id = v_req.account_id), 'allow')\n      into v_rule;",
       "select x.off_contract into v_rule\n      from unit_rules_for(requisition_unit(v_req.account_id, v_req.cost_centre)) x;\n    v_rule := coalesce(v_rule,\n      (select b.off_contract from enterprise_buying_rules b where b.account_id = v_req.account_id), 'allow');"],
    ])))

    const al = previous('add_list_to_requisition').body
    const now = norm(fn('add_list_to_requisition'))
    const was = norm(al)
    for (const part of was.split(/(?<=;)\s/)) {
      if (/v_nocc|'currency', v_cur|c\.id in \(select ll\.cost_centre/.test(part)) continue
      expect(now, 'add_list_to_requisition lost a statement of spec 29').toContain(part)
    }
    expect(now).toContain("'cost_centre_dropped', v_dropped")
    expect(now).toContain('c.id = any (v_scope)')

    const sp = norm(fn('report_spend_against_budget'))
    expect(sp).toContain("v_unit text := report_filter(filters, 'unit');")
    expect(sp).toContain('or o.cost_centre = any ((select my_cost_centre_scope())::text[])')
    expect(sp).toContain('and (v_unit is null or v_unit = any (un.path))')
    const ra = norm(fn('report_requisition_approvals'))
    expect(ra).toContain('group by x.month, x.cc, x.need, x.state, x.cur, x.unit')
    expect(ra).toContain('security invoker')
    expect(sp).toContain('security invoker')
  })

  it('gives every account a root, now and when it is made (fix round 1, C1)', () => {
    const e = fn('ensure_unit_root')
    expect(e).toContain("coalesce(nullif(btrim(a.company), ''), a.id)")
    expect(e).toContain('on conflict do nothing;')
    expect(sql).toContain('create trigger enterprise_accounts_z_unit_root after insert on public.enterprise_accounts')
    expect(fn('enterprise_user_unit')).toContain('public.ensure_unit_root(new.account_id)')
    expect(fn('enterprise_cost_centre_unit')).toContain('public.ensure_unit_root(new.account_id)')
    expect(sql).not.toContain('left(btrim(a.company), 80)')
    expect(read(FILE)).toContain('/* ---- 1b. a new account gets a root')
  })

  it('keeps the account policy and buying rules at the root (I1)', () => {
    for (const name of ['account_write_enterprise_approval_policy', 'account_insert_enterprise_buying_rules', 'account_update_enterprise_buying_rules']) {
      const at = sql.indexOf(`create policy "${name}"`)
      expect(at, name).toBeGreaterThan(0)
      expect(sql.slice(at, sql.indexOf(';', at))).toContain('(select public.my_scope_is_root())')
    }
    expect(sql).not.toMatch(/create or replace function public\.account_may_set_policy/)
  })

  it('takes the business sign-in off business orders, and checks it (I2)', () => {
    expect(sql).toContain("where o.account_id is not null and o.user_id is not null")
    expect(sql.indexOf('<<owner>>')).toBeLessThan(sql.indexOf('<<snap>>'))
    expect(selfCheck).toContain("business orders still carry a business sign-in''s user_id")
    expect(sql).not.toMatch(/(create|drop) policy[^;]*owner_read_orders/)
  })

  it('checks who places an order, on the latest copy of place_requisition_order (I5)', () => {
    const before = previous('place_requisition_order')
    expect(before.file).toBe('20261217100000_pay_on_account.sql')
    const now = fn('place_requisition_order')
    const check = now.slice(now.indexOf('  if not (public.is_scheduler()'), now.indexOf("places its order.', p_req_id);") + 40)
    expect(check).toContain("errcode = '42501'")
    expect(check).toContain('req.account_id is distinct from public.current_account_id()')
    expect(check).toContain('public.my_member_id() in (req.raised_by, req.decided_by)')
    // never falls through on a null (a requisition with no cost centre, a caller with no member row)
    expect(check).toContain('coalesce(req.cost_centre = any (public.my_cost_centre_scope()), false)')
    expect(check).toContain('coalesce(public.my_member_id() in (req.raised_by, req.decided_by), false)')
    const without = now.replace(now.slice(now.indexOf('  if not (public.is_scheduler()'), now.indexOf('  if req.state <>')), '')
    expect(norm(without)).toBe(norm(before.body))
    expect(selfCheck).toContain("place_requisition_order let a sibling or another account in")
  })

  it('keeps every check guard_requisition made, and adds scope, need on insert and the unit’s self-approval', () => {
    const was = norm(previous('guard_requisition').body)
    const now = norm(fn('guard_requisition'))
    for (const kept of [
      "if current_persona() is distinct from 'enterprise' then return new; end if;",
      "raise exception '% cannot raise a requisition on this account', me.name;",
      "raise exception '% was already %, and a decision is not re-openable', old.id, old.state;",
      "raise exception 'only the person who raised % can withdraw it', old.id;",
      "raise exception '% is not an approver on this account', me.name;",
      "if old.need in ('finance', 'both') and not me.approves_finance then",
      "if me.approve_limit is not null and old.amount > me.approve_limit then",
      'new.decided_by := me.id; new.decided_on := current_date;',
    ]) {
      expect(was).toContain(kept)
      expect(now).toContain(kept)
    }
    expect(was).toContain('not coalesce(pol.self_approve, false)')
    expect(now).toContain('not coalesce(v_rules.self_approve, false)')
    expect(now).toContain('check_requisition_raise(new.id, new.account_id, new.cost_centre, me.unit_id')
    expect(now).toContain('your approvals cover % and the units below it')
    expect(fn('check_requisition_raise')).toContain('need_minimum(p_amount, p_vertical, v_rules.threshold, v_rules.security_signoff)')
    expect(fn('need_minimum')).toContain('round(p_amount, 2) >= round(p_threshold, 2)')
  })

  it('treats a unit change as user management and counts the lockout at the root', () => {
    const was = norm(previous('guard_enterprise_user').body)
    const now = norm(fn('guard_enterprise_user'))
    for (const kept of [
      "raise exception 'you cannot change your own role. somebody else who manages users has to do it.';",
      "raise exception 'you cannot suspend or remove yourself';",
      'new.can_raise := role.can_raise;',
    ]) {
      expect(was).toContain(kept)
      expect(now).toContain(kept)
    }
    expect(now).toContain('and new.unit_id is not distinct from old.unit_id then return new;')
    expect(now).toContain('you cannot move yourself to another unit')
    expect(now.match(/and u\.unit_id = v_root/g)?.length).toBe(2)
  })

  it('narrows only the business policies, calling the helpers as (select …)', () => {
    for (const name of ['account_read_enterprise_requisitions', 'account_write_enterprise_requisitions', 'account_read_orders',
      'account_read_order_items', 'account_read_enterprise_cost_centres', 'account_read_enterprise_subscriptions',
      'account_renew_enterprise_subscriptions']) {
      const at = sql.search(new RegExp(`create policy "?${name}"? on`))
      expect(at, name).toBeGreaterThan(0)
      const body = sql.slice(at, sql.indexOf(';', at))
      expect(body).toMatch(/my_(unit|cost_centre)_scope/)
      expect(body.replace(/\(select public\.my_[a-z_]+\(\)\)/g, '')).not.toMatch(/my_(unit_scope|cost_centre_scope|scope_is_root|member_id)\(/)
    }
    expect(sql).not.toMatch(/create policy "?(owner|partner|operator)_[a-z_]*"? on public\.(orders|order_items|enterprise_requisitions)/)
    expect(sql).not.toMatch(/drop policy if exists "?(owner|partner)_/)
  })

  it('grants nothing direct on the new tables; helpers and calls to authenticated, triggers revoked', () => {
    expect(sql).not.toMatch(/grant (insert|update|delete|all)[^;]* on public\.enterprise_unit/)
    for (const t of ['enterprise_units', 'enterprise_unit_rules', 'enterprise_unit_log']) {
      expect(sql).toContain(`revoke insert, update, delete, truncate, references, trigger on public.${t} from authenticated;`)
      expect(sql).toContain(`grant select on public.${t} to authenticated;`)
    }
    for (const f of ['save_business_unit(text, text, text, text)', 'delete_business_unit(text)', 'move_cost_centre_to_unit(text, text)',
      'set_user_unit(text, text)', 'save_unit_rules(text, jsonb)', 'unit_effective_rules(text)', 'my_cost_centre_scope()']) {
      expect(sql).toContain(`grant execute on function public.${f} to authenticated;`)
    }
    for (const f of ['guard_requisition()', 'guard_enterprise_user()', 'enterprise_unit_tree()', 'enterprise_user_unit()',
      'unit_rules_for(text)', 'unit_log(text, text, text, text, jsonb)']) {
      expect(sql).toContain(`revoke all on function public.${f} from public, anon, authenticated;`)
    }
  })

  it('labels every plpgsql block and is security definer where it acts for somebody', () => {
    const fns = [...sql.matchAll(/create or replace function public\.([a-z_]+)\(/g)].map(m => m[1])
    for (const name of fns) {
      const body = fn(name)
      if (body.includes('language plpgsql')) expect(body, `${name} has no label`).toMatch(/\$\$\s*<<\w+>>/)
      /* place_requisition_order keeps spec 30's search_path ('public', 'extensions'). */
      if (!/need_minimum|need_covers/.test(name)) expect(body, `${name} is not security definer`).toMatch(/security definer\s+set search_path (= public|to 'public', 'extensions')/)
    }
    expect([...sql.matchAll(/do \$\$\s*<<\w+>>/g)].length).toBe([...sql.matchAll(/do \$\$/g)].length)
    expect(sql).not.toMatch(/for \w+\.\w+ in /)
  })

  it('never calls a writing function in an IF beside reads of its effects (the init-plan rule)', () => {
    const writers = ['save_business_unit', 'delete_business_unit', 'move_cost_centre_to_unit', 'set_user_unit', 'save_unit_rules', 'add_list_to_requisition']
    for (const line of selfCheck.split('\n')) {
      if (!/^\s*(if|elsif)\b/.test(line)) continue
      for (const w of writers) expect(line, line).not.toContain(`${w}(`)
    }
    for (const w of writers) {
      for (const m of selfCheck.matchAll(new RegExp(`public\\.${w}\\(`, 'g'))) {
        if (selfCheck[m.index! - 1] === "'") continue
        const before = selfCheck.slice(Math.max(0, m.index! - 20), m.index)
        expect(before, `${w} is not called into a variable`).toMatch(/(v_res :=|perform)\s*$/)
      }
    }
  })

  it('self-checks last, inside a block rolled back with ZZ999, notices and skips on live data', () => {
    const fx = selfCheck.slice(selfCheck.indexOf('<<fx>>'), selfCheck.indexOf('end fx;'))
    expect(fx).toContain("raise exception using errcode = 'zz999', message = 'rolling the business unit checks back';")
    expect(selfCheck).toContain("exception when sqlstate 'zz999' then")
    expect(fx).toContain("raise exception using errcode = 'zz999', message = 'setup fault';")
    expect(fx).not.toMatch(/\braise;/)
    expect(selfCheck).toContain("set_config('request.jwt.claims', null, true)")
    expect(selfCheck).toContain('is_scheduler()')
    for (const n of ['1.', '2.', '3.', '4.', '5.', '6.', '7.', '8.', '9.', '10.', '11.', '12.', '13.']) {
      expect(read(FILE), `self-check item ${n}`).toContain(`/* ---- ${n} `)
    }
    expect(read(FILE)).toContain('SPEC 31 ORDERS READ TIMING')
  })

  it('never writes = any ((select ...)) — Postgres reads that as ANY over subquery rows, not over the array (42883 text = text[])', () => {
    const files = readdirSync(dir).filter(f => f.endsWith('.sql') && f >= '20261218100000')
    for (const f of files) {
      const t = readFileSync(new URL(f, dir), 'utf8')
      expect(t, f).not.toMatch(/any\s*\(\s*\(\s*select[^)]*\(\s*\)\s*\)\s*\)/i)
    }
    expect(sql).toContain('cost_centre = any ((select public.my_cost_centre_scope())::text[])')
  })
})
