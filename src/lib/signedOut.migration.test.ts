// 20261229100000, checked without a database (spec 38 part 1): one
// transaction that checks itself last; the guarded functions are their latest
// copies with only the stated changes; the sweep keeps an allow-list that
// covers what the signed-out app calls; no grant to anon; default privileges;
// no ANY over a subquery; the init-plan rule.
import { describe, it, expect } from 'vitest'
import { readFileSync, readdirSync } from 'node:fs'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const src = new URL('../', import.meta.url)
const FILE = '20261229100000_signed_out_runs_nothing_it_should_not.sql'
const read = (name: string) => readFileSync(new URL(name, dir), 'utf8').replace(/\r\n/g, '\n')
const strip = (s: string) => s.replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()
const raw = read(FILE)
const sql = strip(raw)

/** A function's body: from its header to the closing dollar quote that ends it. */
function fnIn(text: string, name: string, quote = '$$'): string | null {
  const m = new RegExp(`create (or replace )?function (public\\.)?${name}\\(`).exec(text)
  if (!m) return null
  const open = text.indexOf(quote, m.index)
  const close = text.indexOf(quote + ';', open + quote.length)
  return text.slice(m.index, close + quote.length + 1)
}
function latestBefore(name: string): { file: string; body: string } {
  const files = readdirSync(dir).filter(f => f.endsWith('.sql') && f < FILE).sort().reverse()
  for (const f of files) {
    const body = fnIn(strip(read(f)), name)
    if (body) return { file: f, body }
  }
  throw new Error(`no earlier definition of ${name}`)
}
const norm = (s: string) => strip(s).replace(/public\./g, '').replace(/\s+/g, ' ').trim()
/** The new body, with each added piece taken out and each replaced piece put back. */
function undo(body: string, added: string[], replaced: [string, string][] = []): string {
  let t = norm(body)
  for (const a of added) {
    const n = norm(a)
    expect(t, `added piece not found: ${n}`).toContain(n)
    t = t.replace(n, ' ')
  }
  for (const [now, was] of replaced) {
    const n = norm(now)
    expect(t, `replacing piece not found: ${n}`).toContain(n)
    t = t.replace(n, norm(was))
  }
  return t.replace(/\s+/g, ' ').trim()
}

/** Split at commas outside parentheses. */
function topLevel(list: string): string[] {
  const out: string[] = []
  let depth = 0, cur = ''
  for (const ch of list) {
    if (ch === '(') depth++
    else if (ch === ')') depth--
    if (ch === ',' && depth === 0) { out.push(cur); cur = '' } else cur += ch
  }
  if (cur.trim()) out.push(cur)
  return out
}
const SYNONYMS: Record<string, string> = { int: 'integer', int4: 'integer', int8: 'bigint', bool: 'boolean', varchar: 'charactervarying', timestamptz: 'timestamptz' }
/** The identity argument types of a parameter list (named=true) or of a grant's type list (named=false). */
function argTypes(list: string, named: boolean): string[] {
  return topLevel(list).map(p => p.trim()).filter(Boolean).flatMap(p => {
    let t = p.replace(/\s+default\s+[\s\S]*$/, '').replace(/\s*=\s*[\s\S]*$/, '').trim()
    let mode = 'in'
    const m = /^(in|out|inout|variadic)\s+/.exec(t)
    if (m) { mode = m[1]; t = t.slice(m[0].length) }
    if (mode === 'out') return []
    if (named) t = t.replace(/^[a-z_][a-z0-9_]*\s+/, '')
    const norm = t.replace(/public\./g, '').replace(/\s+/g, '')
    return [SYNONYMS[norm] ?? norm]
  })
}
/** Every function a (stripped) migration creates in public, with its identity argument types. */
function createdFunctions(text: string): { name: string; args: string[] }[] {
  const out: { name: string; args: string[] }[] = []
  /* pg_temp helpers, and the zz999_ probe the self-check creates and drops inside its rolled-back block, are not kept. */
  for (const m of text.matchAll(/create (?:or replace )?function (?!pg_temp\.)(?:public\.)?([a-z0-9_]+)\s*\(/g)) {
    if (m[1].startsWith('zz999_')) continue
    let depth = 1, i = m.index! + m[0].length
    const start = i
    for (; i < text.length && depth > 0; i++) {
      if (text[i] === '(') depth++
      else if (text[i] === ')') depth--
    }
    out.push({ name: m[1], args: argTypes(text.slice(start, i - 1), true) })
  }
  return out
}

const SCHED_FULL =`  if not public.is_scheduler() then
    perform public.require_capability('integrations', 'full');
  end if;`
const SCHED_READ = SCHED_FULL.replace("'full'", "'read'")

describe('signed out runs nothing it should not, as a migration', () => {
  it('sorts after the latest migration on main', () => {
    const files = readdirSync(dir).filter(f => f.endsWith('.sql')).sort()
    expect(files.indexOf(FILE)).toBeGreaterThan(files.indexOf('20261225100000_channel_reseller_sales.sql'))
    expect(files.indexOf(FILE)).toBe(files.indexOf('20261225100000_channel_reseller_sales.sql') + 1)
  })

  it('is one transaction that checks itself last, rolled back with ZZ999, and reloads the API', () => {
    expect(sql.trim().startsWith('begin;')).toBe(true)
    expect(sql.trim().endsWith('commit;')).toBe(true)
    expect(sql.match(/^begin;$/gm)?.length).toBe(1)
    expect(sql.match(/^commit;$/gm)?.length).toBe(1)
    expect(sql).toMatch(/notify pgrst, 'reload schema';\s*commit;\s*$/)
    const last = sql.slice(sql.lastIndexOf('<<chk>>'))
    expect(last).toContain("raise exception using errcode = 'zz999'")
    expect(last).toContain("exception when sqlstate 'zz999' then")
    /* Nothing comes after the self-check but the reload. */
    expect(sql.indexOf('<<chk>>')).toBe(sql.lastIndexOf('<<chk>>'))
    expect(sql.slice(sql.lastIndexOf('end chk $$;'))).not.toMatch(/create|grant|revoke|alter/)
  })

  it('checks for each part it builds on before it starts', () => {
    const pre = sql.slice(sql.indexOf('<<pre>>'), sql.indexOf('end pre $$;'))
    for (const f of ['operator_capability_level(text)', 'is_scheduler()', 'tmf_may_manage_application(text)',
      'notify_is_operator()', 'financing_expire_application(text)', 'pii_mask(text,text,text)']) {
      expect(pre, f).toContain(`to_regprocedure('public.${f}') is null`)
    }
    expect(pre).toContain("to_regclass('public.partner_roles') is null")
    expect(pre).toMatch(/apply 20261222100000 .* first/)
    expect(pre).toMatch(/apply 20261225100000 .* first/)
  })

  it('defines has_capability on the ladder none < read < scoped < full, before anything calls it', () => {
    const has = fnIn(sql, 'has_capability')!
    expect(has).toContain('language sql stable security definer set search_path = public')
    expect(has).toContain("coalesce(public.current_persona(), '') = 'operator'")
    expect(has).toContain("when 'full' then 3 when 'scoped' then 2 when 'read' then 1 else 0 end")
    expect(has).toContain("when 'full' then 3 when 'scoped' then 2 when 'read' then 1 when 'none' then 0 end")
    expect(has).toContain('public.operator_capability_level(p_capability)')
    const req = fnIn(sql, 'require_capability')!
    expect(req).toContain("errcode = '42501'")
    expect(raw).toContain("format('Your role does not allow this (needs %s at %s)', p_capability, coalesce(p_level, 'full'))")
    const firstDef = Math.min(sql.indexOf('function public.has_capability('), sql.indexOf('function public.require_capability('))
    const firstUse = Math.min(...['public.has_capability(', 'public.require_capability(']
      .map(c => sql.indexOf(c, sql.indexOf('end rq $$;'))).filter(i => i > 0))
    expect(firstDef).toBeGreaterThan(0)
    expect(firstUse).toBeGreaterThan(firstDef)
    /* Only an earlier migration's functions, which exist by the preflight. */
    expect(has.match(/public\.(\w+)\(/g)!.filter(c => c !== 'public.has_capability(').sort()).toEqual(['public.current_persona(', 'public.operator_capability_level('])
    expect(sql).toContain('revoke all on function public.has_capability(text, text) from public, anon;')
    expect(sql).toContain('grant execute on function public.has_capability(text, text) to authenticated;')
    expect(sql).toContain('grant execute on function public.require_capability(text, text) to authenticated;')
  })

  it('keeps the allow-list as a table no client can read, compared by signature', () => {
    expect(sql).toContain('create table if not exists public.anon_callable (')
    expect(sql).toContain('fn       text primary key')
    expect(sql).toContain('alter table public.anon_callable enable row level security;')
    expect(sql).toContain('revoke all on table public.anon_callable from public, anon, authenticated;')
    /* Never a regprocedure column: pg_upgrade refuses one in a user table. */
    expect(sql.slice(sql.indexOf('create table if not exists public.anon_callable'), sql.indexOf('alter table public.anon_callable'))).not.toContain('regprocedure')
    expect(sql).toContain('to_regprocedure(a.fn) = p.oid')
  })

  it('allow-lists every RPC the applicant, registration and Telco sign-in flows call signed out', () => {
    const listed = sql.slice(sql.indexOf('<<listed>>'), sql.indexOf('end listed $$;'))
    const rpcs = (file: string) => [...readFileSync(new URL(file, src), 'utf8').matchAll(/\.rpc\(\s*'([a-z0-9_]+)'/g)].map(m => m[1])
    /* The applicant is anonymous throughout; only the desk accepts or withdraws. */
    const applicant = rpcs('lib/partnerApplicationRepo.ts').filter(n => !['accept_application', 'withdraw_application'].includes(n))
    expect(applicant.length).toBeGreaterThan(8)
    /* Registration checks the address before it signs up; the Telco sign-in
       begins and signs in before there is a session. The rest run with one. */
    const signedOut = [...applicant, 'email_is_registered', 'sso_begin', 'sso_signin']
    for (const n of signedOut) expect(listed, n).toContain(`('${n}',`)
    expect(rpcs('lib/registerRepo.ts')).toEqual(expect.arrayContaining(['email_is_registered', 'register_as_consumer']))
    for (const n of ['register_as_consumer', 'sso_provision', 'sso_link', 'accept_application', 'withdraw_application']) {
      expect(listed, n).not.toContain(`('${n}',`)
    }
    /* The policy that opens an applicant's uploads, and the persona helpers every policy reads. */
    for (const n of ['application_upload_open', 'current_persona', 'current_partner_id', 'current_account_id',
      'current_audience_ids', 'requirement_version_state']) {
      expect(listed, n).toContain(`('${n}',`)
    }
    expect(listed).toMatch(/\('sso_begin', +'[^']*until spec 38 part 7/)
    expect(listed).toMatch(/\('sso_signin', +'[^']*until spec 38 part 7/)
  })

  it('completes the allow-list at apply time from policies, views, defaults, checks and invoker functions', () => {
    const found = sql.slice(sql.indexOf('<<found>>'), sql.indexOf('end found $$;'))
    expect(found).toContain("pol.polroles && array[0::oid, v_anon]")
    expect(found).toContain("d.classid = 'pg_policy'::regclass")
    expect(found).toContain("d.classid = 'pg_rewrite'::regclass")
    expect(found).toContain("has_table_privilege('anon', c.oid, 'select')")
    expect(found).toContain("d.classid = 'pg_attrdef'::regclass")
    expect(found).toContain("d.classid = 'pg_constraint'::regclass")
    expect(found).toContain('join pg_proc p1 on p1.oid = s.fid and not p1.prosecdef')
    expect(found).toContain("p1.prolang in (select l.oid from pg_language l where l.lanname in ('sql', 'plpgsql'))")
    /* A trigger needs no EXECUTE: only an invoker trigger function is followed. */
    expect(found).toContain('join pg_proc p on p.oid = t.tgfoid and not p.prosecdef')
    expect(found).toContain("'found at apply time: ' || s.why")
    expect(found).toContain('where p.pronamespace = \'public\'::regnamespace and p.prosecdef')
    expect(found).toContain('on conflict (fn) do nothing')
    /* Only policies on relations anon holds a privilege on: anything else fails for anon first. */
    expect(found).toContain("and has_table_privilege('anon', pol.polrelid, 'select,insert,update,delete')")
    /* Names in comments do not count. */
    expect(raw).toContain("regexp_replace(regexp_replace(p1.prosrc, '/\\*.*?\\*/', ' ', 'g'), '--[^' || chr(10) || ']*', ' ', 'g')")
  })

  it('takes anon off order_part and account_credit_position before the apply-time pass (C1, I1)', () => {
    const revoke = 'revoke all on table public.order_part, public.account_credit_position from anon;'
    expect(sql).toContain(revoke)
    expect(sql.indexOf(revoke)).toBeLessThan(sql.indexOf('<<found>>'))
    /* No signed-out page reads either: every reader is a signed-in screen. */
    const readers = (rel: string) => (readdirSync(src, { recursive: true }) as string[])
      .filter(f => /\.(ts|tsx)$/.test(f) && !/\.test\.tsx?$/.test(f))
      .filter(f => readFileSync(new URL(f.replace(/\\/g, '/'), src), 'utf8').includes(`from('${rel}')`))
      .map(f => f.replace(/\\/g, '/')).sort()
    expect(readers('order_part')).toEqual(['components/OrdersView.tsx', 'lib/fulfilmentRepo.ts'])
    expect(readers('account_credit_position')).toEqual(['lib/creditRepo.ts', 'lib/enterpriseRepo.ts'])
    const listed = sql.slice(sql.indexOf('<<listed>>'), sql.indexOf('end listed $$;'))
    for (const n of ['order_is_held', 'order_fraud_cancelled', 'partner_supplies_order', 'contract_in_force']) {
      expect(listed, n).not.toContain(`('${n}',`)
    }
    const last = sql.slice(sql.lastIndexOf('<<chk>>'))
    for (const n of ['contract_in_force', 'account_exposure', 'account_credit_limit', 'order_is_held']) expect(last, n).toContain(`'${n}'`)
    expect(last).toContain("and has_function_privilege('anon', p.oid, 'execute');\n  if v_txt is not null then\n    raise exception 'spec 38 part 1 self-check: anon can still execute %'")
  })

  it('snapshots grants and anon refusals before the sweep, and the self-check raises only on what the sweep caused', () => {
    const snap = sql.slice(sql.indexOf('<<snap>>'), sql.indexOf('end snap $$;'))
    expect(sql.indexOf('<<snap>>')).toBeLessThan(sql.indexOf('<<sweep>>'))
    expect(sql.indexOf('<<snap>>')).toBeGreaterThan(sql.indexOf('function expire_stale_payments('))
    expect(snap).toContain('insert into s38_denied_before (rel, kind, msg)\n  select d.rel, d.kind, d.msg from pg_temp.s38_anon_denials() d;')
    expect(snap).toContain("has_function_privilege('authenticated', p.oid, 'execute')")
    const probe = fnIn(sql, 'pg_temp\\.s38_anon_denials')!
    expect(probe).toContain('set local role anon;')
    expect(probe).toContain('reset role;')
    expect(probe).toContain("when sqlerrm like 'permission denied for function%' then 'function'")
    const last = sql.slice(sql.lastIndexOf('<<chk>>'))
    expect(last).toContain('from pg_temp.s38_anon_denials() d;')
    /* Old and new refusals are matched by relation and message (N3). */
    expect(last).toContain("and not exists (select 1 from s38_denied_before b\n                                                 where b.rel = d.rel and b.msg = d.msg)")
    expect(last).not.toContain('b.kind')
    expect(last).toContain('the sweep took a grant from authenticated or the service role')
    expect(sql).toContain('drop function if exists pg_temp.s38_anon_denials();')
  })

  it('refuses the wrong persona and another tenant, and a non-operator any number but a retail one for themselves (I3)', () => {
    const last = sql.slice(sql.lastIndexOf('<<chk>>'))
    expect(last).toContain("format('select public.assign_number(''msisdn'', ''in'', ''iot'', %l::uuid)', v_uid)")
    expect(last).toContain("format('select public.assign_number(''msisdn'', ''in'', ''retail'', %l::uuid, ''ent-zz999'')', v_uid)")
    expect(last).toContain("where pr.persona = 'consumer'")
    expect(last).toContain("format('select public.assign_number(''msisdn'', ''in'', ''retail'', %l::uuid, %l)', v_who, v_other_acct)")
    expect(last).toContain("v_res := public.receive_units(v_prod, 'zz999', 1);")
  })

  it('every function a migration from 20261229100000 on creates is granted to a client role by its own signature, or marked internal (I4)', () => {
    const later = readdirSync(dir).filter(f => f.endsWith('.sql') && f >= FILE).sort()
    expect(later).toContain(FILE)
    for (const f of later) {
      const rawText = read(f).toLowerCase()
      const text = strip(read(f))
      const created = createdFunctions(text)
      /* This migration creates functions; a later one may create none. */
      if (f === FILE) expect(created.length, f).toBeGreaterThan(14)
      const grants = [...text.matchAll(/grant execute on function (?:public\.)?([a-z0-9_]+)\s*\(([^)]*)\)\s+to\s+([^;]+);/g)]
        .filter(m => /\b(authenticated|anon|service_role)\b/.test(m[3]))
        .map(m => `${m[1]}(${argTypes(m[2], false).join(',')})`)
      for (const fn of created) {
        const sig = `${fn.name}(${fn.args.join(',')})`
        const granted = grants.includes(sig)
        /* Or a revoke of that function with the marker on its line. */
        const internal = new RegExp(`revoke [^;\\n]*on function (public\\.)?${fn.name}\\([^\\n]*-- internal: no client role`).test(rawText)
        expect(granted || internal, `${f}: ${sig} has no grant to a client role and no "-- internal: no client role" marker`).toBe(true)
      }
    }
  })

  it('the I4 rule matches grants by the argument list, not only the name', () => {
    const fns = createdFunctions(strip(`create or replace function public.f(p_a text, p_b integer default 1, out o_c numeric)
returns numeric language sql as $$ select 1 $$;`))
    expect(fns).toEqual([{ name: 'f', args: ['text', 'integer'] }])
    expect(argTypes('text, int', false)).toEqual(['text', 'integer'])
  })

  it('sweeps every definer function off the allow-list, keeping what other roles could run', () => {
    const sweep = sql.slice(sql.indexOf('<<sweep>>'), sql.indexOf('end sweep $$;'))
    expect(sweep).toContain('and p.prosecdef')
    expect(sweep).toContain("p.pronamespace = 'public'::regnamespace")
    expect(sweep).toContain('not exists (select 1 from public.anon_callable a where to_regprocedure(a.fn) = p.oid)')
    expect(sweep).toContain("execute format('revoke execute on routine %s from public, anon', r.sig);")
    expect(sweep).toContain("array['authenticated', 'service_role', 'supabase_auth_admin', 'supabase_storage_admin']")
    /* The explicit grant comes before the revoke that would take it away. */
    expect(sweep.indexOf("grant execute on routine %s to %i")).toBeGreaterThan(0)
    expect(sweep.indexOf("grant execute on routine %s to %i")).toBeLessThan(sweep.indexOf('revoke execute on routine'))
    /* Extensions' functions are not ours to sweep. */
    expect(sweep).toContain("d.deptype = 'e'")
    /* After the guarded copies, so their grants stand, and before the internal revokes. */
    expect(sql.indexOf('<<sweep>>')).toBeGreaterThan(sql.indexOf('function expire_stale_payments('))
    expect(sql.indexOf('<<sweep>>')).toBeLessThan(sql.indexOf('<<internal>>'))
  })

  it('changes the default privileges, both the schema grants and the built-in PUBLIC one', () => {
    expect(sql).toContain('alter default privileges for role postgres in schema public\n  revoke execute on functions from public, anon, authenticated;')
    expect(sql).toContain('alter default privileges for role postgres\n  revoke execute on functions from public;')
    const last = sql.slice(sql.lastIndexOf('<<chk>>'))
    expect(last).toContain('create function public.zz999_spec38_default_acl_probe()')
    expect(last).toContain("has_function_privilege('anon', 'public.zz999_spec38_default_acl_probe()', 'execute')")
  })

  it('grants nothing to anon', () => {
    expect(sql).not.toMatch(/grant[^;]*\bto\b[^;]*\banon\b/)
    expect(sql).not.toMatch(/grant[^;]*\bto\b[^;]*\bpublic\b\s*;/)
  })

  it('takes the internal-only functions from authenticated, and no client calls them', () => {
    const internal = sql.slice(sql.indexOf('<<internal>>'), sql.indexOf('end internal $$;'))
    const names = ['claim_number', 'hold_number', 'open_dispute', 'raise_partner_charges', 'roll_renewals', 'sweep_test_shoppers']
    for (const n of names) expect(internal, n).toContain(`'${n}'`)
    expect(internal).toContain("execute format('revoke all on function %s from public, anon, authenticated', r.sig);")
    const files = (readdirSync(src, { recursive: true }) as string[])
      .filter(f => /\.(ts|tsx)$/.test(f) && !f.endsWith('signedOut.migration.test.ts') && !/\.migration\.test\.ts$/.test(f))
    for (const f of files) {
      const text = readFileSync(new URL(f.replace(/\\/g, '/'), src), 'utf8')
      for (const n of names) {
        const call = new RegExp(`\\.rpc\\(\\s*'${n}'`)
        if (!call.test(text)) continue
        /* The register test sweeps its own shoppers, with the service key. */
        expect(`${f} ${n}`).toMatch(/register\.integration\.test\.ts sweep_test_shoppers/)
        expect(text).toContain('SUPABASE_SERVICE_ROLE_KEY')
      }
    }
  })

  it('copies set_channel_secret and test_channel from spec 37, asking for integrations in full', () => {
    const s = latestBefore('set_channel_secret')
    expect(s.file).toBe('20261224100000_notifications_are_delivered.sql')
    expect(undo(fnIn(sql, 'set_channel_secret')!, ["  perform public.require_capability('integrations', 'full');"])).toBe(norm(s.body))
    const t = latestBefore('test_channel')
    expect(t.file).toBe('20261224100000_notifications_are_delivered.sql')
    expect(undo(fnIn(sql, 'test_channel')!, [], [[SCHED_FULL,
      `  if not public.notify_is_operator() and not public.is_scheduler() then
    raise exception using errcode = '42501', message = 'Only the marketplace operator tests a gateway.';
  end if;`]])).toBe(norm(t.body))
  })

  it('copies the order-manager functions with the operator or scheduler check first, and masks the name, e-mail and MSISDN', () => {
    const cases: [string, string][] = [
      ['com_poll', '20260807510000_the_worst_row_on_the_screen_had_no_button.sql'],
      ['push_to_com', '20260807480000_the_marketplace_sold_the_network_and_never_told_it.sql'],
      ['com_state', '20260807500000_the_marketplace_could_read_every_order_and_move_none.sql'],
    ]
    for (const [name, file] of cases) {
      const was = latestBefore(name)
      expect(was.file, name).toBe(file)
      const now = fnIn(sql, name)!
      expect(now.indexOf('require_capability'), name).toBeLessThan(now.indexOf('select * into') > 0 ? now.indexOf('select * into') : Infinity)
      expect(undo(now, [SCHED_FULL]), name).toBe(norm(was.body))
    }
    const send = latestBefore('com_send')
    expect(send.file).toBe('20261113600000_orders_and_accounts_are_scored_for_risk.sql')
    expect(undo(fnIn(sql, 'com_send')!, [SCHED_FULL,
      "  perform set_config('aventa.com_send', 'on', true);",
      "  perform set_config('aventa.com_send', 'off', true);"])).toBe(norm(send.body))
    const ctx = latestBefore('com_context')
    expect(ctx.file).toBe('20260807480000_the_marketplace_sold_the_network_and_never_told_it.sql')
    expect(undo(fnIn(sql, 'com_context')!, [SCHED_READ, '  v_pi boolean;', `  v_pi := public.is_scheduler()
          or public.operator_can('pii.view_pi')
          or coalesce(current_setting('aventa.com_send', true), '') = 'on';`], [
      [`    'customer_name', case when v_pi then coalesce(o.buyer_name, cp.name)
                          else public.pii_mask('name', 'initials', coalesce(o.buyer_name, cp.name)) end,
    'customer_email', case when v_pi then coalesce(o.buyer_email, cp.email)
                           else public.pii_mask('email', 'partial_email', coalesce(o.buyer_email, cp.email)) end,`,
       `    'customer_name', coalesce(o.buyer_name, cp.name),
    'customer_email', coalesce(o.buyer_email, cp.email),`],
      [`    'msisdn',        case when v_pi then cp.msisdn
                          else public.pii_mask('phone', 'partial_phone', cp.msisdn) end,`,
       "    'msisdn',        cp.msisdn,"]])).toBe(norm(ctx.body))
    /* Spec 25 tags all three as personal information (pi), so pii.view_pi decides. */
    expect(fnIn(sql, 'com_context')).not.toContain('pii.view_pii')
    const pay = latestBefore('com_payload')
    expect(undo(fnIn(sql, 'com_payload')!, [SCHED_READ])).toBe(norm(pay.body))
    /* The flag is set only around the payload com_send stores. */
    expect(sql.match(/set_config\('aventa\.com_send', 'on', true\)/g)).toHaveLength(1)
  })

  it('copies the number and stock functions with the owner-or-operator check (a non-operator: a retail number for themselves)', () => {
    const an = latestBefore('assign_number')
    expect(an.file).toBe('20260807290000_a_marketplace_is_not_the_only_channel_the_telco_sells_through.sql')
    expect(undo(fnIn(sql, 'assign_number')!, [`  if not public.has_capability('inventory', 'full') then
    if p_user is null or p_user is distinct from auth.uid()
       or p_purpose is distinct from 'retail'
       or (p_account is not null and p_account is distinct from public.current_account_id()) then
      perform public.require_capability('inventory', 'full');
    end if;
  end if;`])).toBe(norm(an.body))
    const rn = latestBefore('release_number')
    expect(rn.file).toBe('20260807170000_a_marketplace_that_sold_connectivity_and_held_no_numbers.sql')
    const relNow = fnIn(sql, 'release_number')!
    /* Checked before "No such number", so a refusal says nothing about whether it exists. */
    expect(relNow.indexOf('require_capability')).toBeLessThan(relNow.indexOf('no such number'))
    expect(undo(relNow, [`  if not ((n.user_id is not null and n.user_id = auth.uid())
          or (n.account_id is not null and n.account_id = public.current_account_id())
          or (n.user_id is not null and exists (select 1 from public.enterprise_users eu
                                                 where eu.user_id = n.user_id
                                                   and eu.account_id = public.current_account_id()))) then
    perform public.require_capability('inventory', 'full');
  end if;`])).toBe(norm(rn.body))
    const ru = latestBefore('receive_units')
    expect(ru.file).toBe('20260807150000_give_every_one_of_them_a_serial_and_an_order_to_have_left_on.sql')
    expect(undo(fnIn(sql, 'receive_units')!, [`  if not exists (select 1 from public.products pr
                  where pr.id = p_product and pr.partner_id is not null
                    and pr.partner_id = public.current_partner_id()) then
    perform public.require_capability('inventory', 'full');
  end if;`])).toBe(norm(ru.body))
    const du = latestBefore('despatch_units')
    expect(du.file).toBe('20260807140000_four_thousand_units_on_hand_and_not_one_of_them_identifiable.sql')
    expect(undo(fnIn(sql, 'despatch_units')!, [`  if not exists (select 1 from public.order_items i
                   join public.products pr on pr.id = i.product_id
                  where i.id = p_order_item and pr.partner_id is not null
                    and pr.partner_id = public.current_partner_id()) then
    perform public.require_capability('inventory', 'full');
  end if;`])).toBe(norm(du.body))
  })

  it('copies publish_due_listings: the scheduler and the listings desk publish all, a seller only their own', () => {
    const was = latestBefore('publish_due_listings')
    expect(was.file).toBe('20260805030000_a_seller_runs_the_life_of_their_own_listing.sql')
    expect(undo(fnIn(sql, 'publish_due_listings')!, ['  v_partner text;', `  if not (public.is_scheduler() or public.has_capability('listings', 'full')) then
    v_partner := public.current_partner_id();
    if v_partner is null or coalesce(public.current_persona(), '') <> 'partner' then
      perform public.require_capability('listings', 'full');
    end if;
  end if;`], [['     and go_live_on <= current_date\n     and (v_partner is null or partner_id = v_partner);', '     and go_live_on <= current_date;']])).toBe(norm(was.body))
  })

  it('copies expire_stale_payments: everybody\'s for the scheduler and billing, otherwise only the caller\'s own', () => {
    const was = latestBefore('expire_stale_payments')
    expect(was.file).toBe('20261220200000_device_financing.sql')
    const own = `(select w.id from public.wallets w
                                    where w.user_id = v_uid or (v_acct is not null and w.account_id = v_acct))`
    expect(undo(fnIn(sql, 'expire_stale_payments')!, [
      '  v_all     boolean;\n  v_uid     uuid;\n  v_acct    text;',
      "  v_all  := public.is_scheduler() or public.has_capability('billing', 'full');\n  v_uid  := auth.uid();\n  v_acct := public.current_account_id();",
      `       and (v_all or exists (select 1 from public.payment_attempts pa
                              where pa.id = fa.attempt_id
                                and (pa.user_id = v_uid or pa.wallet_id in ${own})))`,
      `       and (v_all or payment_attempts.user_id = v_uid
            or payment_attempts.wallet_id in ${own})`,
    ])).toBe(norm(was.body))
  })

  it('names the source of every copy, and grants each to authenticated only', () => {
    const copies = ['set_channel_secret', 'test_channel', 'com_send', 'com_poll', 'push_to_com', 'com_state', 'com_context',
      'com_payload', 'assign_number', 'release_number', 'receive_units', 'despatch_units', 'publish_due_listings', 'expire_stale_payments']
    expect(raw.match(/\/\* Latest copy: \d{14}_[a-z0-9_]+\.sql\./g)).toHaveLength(copies.length)
    for (const n of copies) {
      const at = raw.search(new RegExp(`create or replace function (public\\.)?${n}\\(`))
      expect(raw.lastIndexOf('/* Latest copy: ', at), n).toBeGreaterThan(raw.lastIndexOf('$$;', at))
      expect(sql, n).toMatch(new RegExp(`revoke all on function public\\.${n}\\([^)]*\\) from public, anon;\\ngrant execute on function public\\.${n}\\([^)]*\\) to authenticated;`))
    }
  })

  it('checks the three things the spec asks, raising only on its own objects', () => {
    const last = sql.slice(sql.lastIndexOf('<<chk>>'))
    /* 1. nothing outside the allow-list */
    expect(last).toContain("has_function_privilege('anon', p.oid, 'execute')")
    expect(last).toContain('anon can still execute definer functions that are not on the allow-list')
    /* 2. anon reads every relation it may (as anon, in the probe), and a
          function refused that was not refused before the sweep raises */
    const probe = fnIn(sql, 'pg_temp\\.s38_anon_denials')!
    expect(probe).toContain("execute format('select 1 from %s limit 1', v_rel);")
    expect(last).toContain('the sweep broke what anon reads')
    /* 3. the guards refuse a signed-in user with no persona with 42501, and nothing else */
    expect(last).toContain('set local role authenticated;')
    expect(last).toContain("when sqlstate '42501' then\n          null;")
    expect(last).toContain("v_bad := v_bad || (v_call || ': it ran');")
    for (const n of ['set_channel_secret', 'test_channel', 'com_send', 'com_poll', 'push_to_com', 'com_state', 'com_context',
      'com_payload', 'assign_number', 'release_number', 'claim_number', 'hold_number', 'receive_units', 'despatch_units',
      'open_dispute', 'raise_partner_charges', 'roll_renewals', 'publish_due_listings', 'sweep_test_shoppers']) {
      expect(last, n).toContain(`'select public.${n}(`)
    }
    /* expire_stale_payments is narrowed, not refused: nothing of anybody else's moves. */
    expect(last).toContain('v_n := public.expire_stale_payments();')
    /* Live data notices and skips. */
    expect(last.match(/raise notice 'spec 38 part 1 self-check:/g)!.length).toBeGreaterThan(6)
  })

  it('never writes ANY over a subquery, and keeps the init-plan rule', () => {
    expect(raw).not.toMatch(/any\s*\(\s*\(\s*select/i)
    const writers = ['expire_stale_payments', 'publish_due_listings', 'assign_number', 'release_number', 'receive_units',
      'despatch_units', 'com_send', 'com_poll', 'push_to_com', 'com_state', 'test_channel']
    const conds: string[] = []
    let cur: string | null = null
    for (const line of sql.split('\n')) {
      const t = line.trim()
      if (cur === null && /^(if|elsif)\s/.test(t)) cur = ''
      if (cur !== null) {
        cur += ' ' + t
        if (/\bthen$/.test(t)) { conds.push(cur); cur = null } else if (t.endsWith(';')) cur = null
      }
    }
    expect(conds.length).toBeGreaterThan(20)
    for (const c of conds) for (const w of writers) expect(c, c).not.toContain(`${w}(`)
  })
})
