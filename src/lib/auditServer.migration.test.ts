// 20261231200000, checked without a database (spec 38 part 6): one
// transaction that checks itself last; both client insert policies dropped and
// the client roles' writes revoked; audit_stamp stamps actor, role, time and
// the chain under an advisory lock; log_event keeps each persona to its own
// categories; verify_audit_chain is audit at read; the replaced functions are
// their latest copies with one line changed; every function granted by its own
// signature or marked internal; no grant to anon; the house rules.
import { describe, it, expect } from 'vitest'
import { readFileSync, readdirSync } from 'node:fs'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const FILE = '20261231200000_the_audit_log_is_written_by_the_server.sql'
const read = (name: string) => readFileSync(new URL(name, dir), 'utf8').replace(/\r\n/g, '\n')
const strip = (s: string) => s.replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()
const raw = read(FILE)
const sql = strip(raw)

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
const lines = (s: string) => s.replace(/public\./g, '').split('\n').map(l => l.replace(/\s+/g, ' ').trim()).filter(Boolean)
/** The new body minus the old one, as lines; and the old lines it lost. */
function diff(was: string, now: string): { added: string[]; missing: string[] } {
  const n = lines(now)
  const missing: string[] = []
  const used = new Set<number>()
  let at = 0
  for (const l of lines(was)) {
    const i = n.indexOf(l, at)
    if (i < 0) missing.push(l)
    else { used.add(i); at = i + 1 }
  }
  return { added: n.filter((_, i) => !used.has(i)), missing }
}

describe('the audit log is written by the server, as a migration', () => {
  it('sorts after part 4 (20261231100000) and the December demo data', () => {
    const files = readdirSync(dir).filter(f => f.endsWith('.sql')).sort()
    expect(FILE > '20261231100000_~').toBe(true)
    const demo = files.find(f => f.startsWith('20261230100000_'))!
    expect(files.indexOf(FILE)).toBeGreaterThan(files.indexOf(demo))
  })

  it('is one transaction that checks itself last, rolled back with ZZ999, and reloads the API', () => {
    expect(sql.trim().startsWith('begin;')).toBe(true)
    expect(sql.match(/^begin;$/gm)?.length).toBe(1)
    expect(sql.match(/^commit;$/gm)?.length).toBe(1)
    expect(sql).toMatch(/notify pgrst, 'reload schema';\s*commit;\s*$/)
    const last = sql.slice(sql.lastIndexOf('<<chk>>'))
    expect(last).toContain("raise exception using errcode = 'zz999'")
    expect(last).toContain("exception when sqlstate 'zz999' then")
    expect(sql.slice(sql.lastIndexOf('end chk $$;'))).not.toMatch(/create|grant|revoke|alter/)
  })

  it('checks what it needs first', () => {
    const pre = sql.slice(sql.indexOf('<<pre>>'), sql.indexOf('end pre $$;'))
    for (const s of ["to_regprocedure('public.has_capability(text,text)')", "to_regprocedure('public.requirement_actor()')",
      "p.proname = 'digest' and n.nspname in ('extensions', 'public')", "to_regprocedure('public.run_settlements(date,text,text,text)')",
      "to_regprocedure('public.notify_iana(text)')"]) expect(pre).toContain(s)
  })

  it('drops both client insert policies and takes every write away from the client roles (part 6 rule)', () => {
    expect(sql).toContain('drop policy if exists "staff_insert_operator_audit_log" on public.operator_audit_log;')
    expect(sql).toContain('drop policy if exists "owner_insert_consumer_audit_log" on public.consumer_audit_log;')
    expect(sql).toContain("and p.cmd in ('insert', 'update', 'delete', 'all')")
    for (const t of ['operator_audit_log', 'consumer_audit_log']) {
      expect(sql).toContain(`revoke insert, update, delete, truncate, references, trigger on public.${t} from public, anon, authenticated;`)
    }
    expect(sql).not.toMatch(/create policy[^;]*audit_log/)
    expect(sql).not.toMatch(/grant (insert|update|delete|all)[^;]*audit_log/)
  })

  it('adds the columns the chain needs, and only to the two logs', () => {
    for (const c of ['seq      bigint', 'actor_id uuid']) expect(sql).toContain(`alter table public.operator_audit_log add column if not exists ${c};`)
    for (const c of ['seq', 'when_ts', 'actor', 'role', 'actor_id', 'hash', 'prev_hash']) {
      expect(sql).toMatch(new RegExp(`alter table public\\.consumer_audit_log add column if not exists ${c} +[a-z]+;`))
    }
    expect(sql).toContain('create unique index if not exists operator_audit_log_seq_key')
    expect(sql).toContain('create table if not exists public.audit_chain_head')
    expect(sql).toContain('revoke all on table public.audit_chain_head from public, anon, authenticated;')
  })

  it('audit_stamp overwrites actor, role, time and the link, under an advisory lock', () => {
    const st = fnIn(sql, 'audit_stamp')!
    expect(st).toContain("perform pg_advisory_xact_lock(hashtext('audit_chain:' || tg_table_name));")
    expect(st).toContain('for update;')
    for (const s of ['new.actor := public.server_actor(new.actor);', 'new.role := public.server_actor_role(new.role);',
      'new.actor_id := v_uid;', 'new.when_ts := now();', 'new.seq := v_head.seq + 1;', 'new.prev_hash := v_head.hash;',
      'new.hash := public.operator_audit_hash(v_op);', 'new.hash := public.consumer_audit_hash(v_co);']) {
      expect(st, s).toContain(s)
    }
    /* Only a direct database session (a migration, pg_cron) may backdate. */
    expect(st).toContain('if not (v_db and new.when_ts is not null) then')
    expect(st).toContain('v_db   boolean := public.is_scheduler();')
    /* A customer's entry is always about their own account. */
    expect(st).toContain('new.user_id := v_uid;')
    for (const t of ['operator_audit_log', 'consumer_audit_log']) {
      expect(sql).toContain(`create trigger zzz_audit_stamp before insert on public.${t}\n  for each row execute function public.audit_stamp();`)
      expect(sql).toContain(`create trigger audit_append_only before update on public.${t}\n  for each row execute function public.audit_append_only();`)
    }
  })

  it('names nobody a client chose: a signed-in login is named by its persona, a signed-out JWT is nobody', () => {
    const sa = fnIn(sql, 'server_actor')!
    expect(sa).toContain('if v_uid is not null then')
    expect(sa.indexOf('if v_uid is not null then')).toBeLessThan(sa.lastIndexOf('p_given'))
    expect(sa).toContain("if coalesce(v_role, '') in ('anon', 'authenticated') then\n    return 'signed-out visitor';")
    expect(sa).toContain("public.operator_actor_name()")
  })

  it('hashes the previous hash and a fixed list of fields, timestamps in UTC', () => {
    for (const f of ['operator_audit_hash', 'consumer_audit_hash']) {
      const h = fnIn(sql, f)!
      expect(h).toContain("encode(digest(coalesce(r.prev_hash, '') || '|' || jsonb_build_array(")
      expect(h).toContain(`to_char(r.when_ts at time zone 'utc', 'yyyy-mm-dd"t"hh24:mi:ss.us"z"')`)
      expect(h).toContain("set search_path = public, extensions")
      expect(h).not.toContain('r.hash')
    }
    /* The consumer's user_id is cleared by its foreign key when an account goes. */
    expect(fnIn(sql, 'consumer_audit_hash')!).not.toContain('r.user_id')
  })

  it('chains the existing rows once, and only while no head exists', () => {
    const ch = sql.slice(sql.indexOf('<<chain>>'), sql.indexOf('end chain $$;'))
    expect(ch).toContain("if not exists (select 1 from public.audit_chain_head h where h.tbl = 'operator_audit_log') then")
    expect(ch).toContain("if not exists (select 1 from public.audit_chain_head h where h.tbl = 'consumer_audit_log') then")
    expect(ch).toContain('order by a.when_ts nulls first, a.id')
    expect(ch).toContain("perform set_config('aventa.audit_chain', 'on', true);")
    /* Before the triggers, so nothing else writes while it runs. */
    expect(sql.indexOf('<<chain>>')).toBeLessThan(sql.indexOf('create trigger zzz_audit_stamp'))
    expect(sql.indexOf('lock table public.operator_audit_log, public.consumer_audit_log in share row exclusive mode;'))
      .toBeLessThan(sql.indexOf('<<chain>>'))
  })

  it('log_event keeps each persona to its own categories and never takes an actor', () => {
    const le = fnIn(sql, 'log_event')!
    expect(le).toMatch(/^create or replace function public\.log_event\(p_category text, p_action text, p_target text,\s+p_outcome text default 'success', p_detail jsonb default '\{\}'::jsonb\)/)
    expect(le).toContain("if v_cat not in ('preferences', 'security', 'privacy') then")
    expect(le).toContain("if v_persona = 'partner' and v_cat not in ('partners', 'onboarding', 'commercial') then")
    expect(le).toContain('not exists (select 1 from public.operator_audit_categories c where c.id = v_cat)')
    expect(le).toContain("raise exception using errcode = '42501', message = 'this sign-in does not write to the audit log.';")
    expect(le).toContain("raise exception using errcode = '42501', message = 'sign in to write to the audit log.';")
    /* Sixty a minute per login. */
    expect(le.match(/if v_recent >= 60 then/g)?.length).toBe(2)
    /* The actor and role it inserts are blanks the trigger fills. */
    expect(le).toContain("(v_id, now(), '', '', v_action, v_target, v_cat, v_sev")
    expect(le).not.toMatch(/p_actor|p_by\b|p_who/)
    expect(sql).toContain('revoke all on function public.log_event(text, text, text, text, jsonb) from public, anon;\ngrant execute on function public.log_event(text, text, text, text, jsonb) to authenticated;')
  })

  it('verify_audit_chain needs audit at read and reports the first broken link', () => {
    const v = fnIn(sql, 'verify_audit_chain')!
    expect(v.indexOf("perform public.require_capability('audit', 'read');")).toBeGreaterThan(0)
    expect(v.indexOf("perform public.require_capability('audit', 'read');")).toBeLessThan(v.indexOf('select * into v_head'))
    for (const s of ['its contents no longer match its hash.', 'its link does not match the row before it.',
      'a row is missing before it', 'it carries no link', 'rows are missing at the end']) expect(v).toContain(s)
    expect(sql).toContain('grant execute on function public.verify_audit_chain(text, timestamptz) to authenticated;')
  })

  it('adds the categories the server writers use, without changing an existing one', () => {
    expect(sql).toContain("('commercial',    'commercial',")
    expect(sql).toMatch(/\('notifications', 'notifications', [^\n]+\n\)?on conflict \(id\) do nothing;/)
  })

  it('every function is granted by its own signature or marked internal, and nothing to anon', () => {
    expect(sql).not.toMatch(/grant[^;]*\bto\b[^;]*\banon\b/)
    expect(sql).not.toMatch(/grant[^;]*\bto\b[^;]*\bpublic\b\s*;/)
    const lower = raw.toLowerCase()
    for (const f of ['server_actor(text)', 'server_actor_role(text)', 'operator_audit_hash(public.operator_audit_log)',
      'consumer_audit_hash(public.consumer_audit_log)', 'audit_stamp()', 'audit_append_only()']) {
      expect(lower, f).toContain(`revoke all on function public.${f} from public, anon, authenticated; -- internal: no client role`)
    }
    expect(sql).toContain('revoke execute on function public.run_settlements_core(date, text, text, text) from public, anon, authenticated;')
  })

  it('the replaced functions are their latest copies with the actor line alone changed', () => {
    const cases: { name: string; file: string; added: string | string[]; removed?: string }[] = [
      { name: 'run_settlements', file: '20261217200000_settlement_run_never_stops_for_one_seller.sql', added: 'p_actor := server_actor(p_actor);' },
      /* Fix round 1 (I1): the approval updates run under aventa.approve_note. */
      { name: 'approve_note', file: '20260808150000_the_only_way_to_pay_a_seller_differently_was_to_misstate_the_sale.sql',
        added: ['p_actor := server_actor(p_actor);', "perform set_config('aventa.approve_note', p_id, true);",
          "perform set_config('aventa.approve_note', p_id, true);", "perform set_config('aventa.approve_note', '', true);"] },
      { name: 'confirm_partner_bank_change', file: '20261215100000_personal_data_masked_by_role.sql', added: 'v_by := server_actor(p_by);',
        removed: "v_by := coalesce(nullif(btrim(coalesce(p_by, '')), ''), risk_operator_name());" },
      { name: 'release_credit_hold', file: '20260808530000_a_hold_that_did_not_stop_the_order.sql', added: 'p_who := server_actor(p_who);' },
      { name: 'renew_subscriptions', file: '20261113100000_a_bundle_is_bought_whole.sql', added: 'p_actor := server_actor(p_actor);' },
      { name: 'test_channel', file: '20261229100000_signed_out_runs_nothing_it_should_not.sql', added: 'p_by := server_actor(p_by);' },
    ]
    for (const c of cases) {
      const was = latestBefore(c.name)
      expect(was.file, c.name).toBe(c.file)
      const d = diff(was.body, fnIn(sql, c.name)!)
      expect(d.added, c.name).toEqual(Array.isArray(c.added) ? c.added : [c.added])
      expect(d.missing, c.name).toEqual(c.removed ? [c.removed] : [])
      expect(raw, c.name).toContain(`Latest copy: ${c.file}. Changed (spec 38 part 6):`)
    }
  })

  it('the self-check\'s text scan holds on this file (emulated offline)', () => {
    /* The self-check asks pg_get_functiondef for '.server_actor(p_' in each
       replaced function; the stored body is this file's body. */
    for (const n of ['run_settlements', 'approve_note', 'confirm_partner_bank_change', 'release_credit_hold',
      'renew_subscriptions', 'test_channel']) {
      const body = fnIn(raw.toLowerCase(), n)!
      expect(body.slice(body.indexOf('$$')), n).toContain('.server_actor(p_')
    }
  })

  it('a credit note is raised under the server name and approved only through approve_note (fix round 1, I1)', () => {
    const g = fnIn(sql, 'guard_note_approval')!
    expect(g).toContain('if auth.uid() is null then\n    return new;')
    expect(g).toContain('new.raised_by := public.server_actor(new.raised_by);')
    expect(g).toContain('new.raised_by := old.raised_by;')
    expect(g).toContain("if coalesce(current_setting('aventa.approve_note', true), '') = new.id then")
    for (const c of ['approved_by', 'approved_on', 'second_approved_by', 'second_approved_on']) {
      expect(g).toContain(`new.${c} is distinct from old.${c}`)
    }
    expect(g).toContain("and new.state in ('pending', 'issued')\n         and (old.state not in ('disputed', 'applied') or old.approved_by is null))")
    expect(sql).toContain('create trigger z_guard_note_approval before insert or update on public.settlement_note')
    /* It runs before z_guard_settlement_note, so the name checks read the stamped raiser. */
    expect('z_guard_note_approval' < 'z_guard_settlement_note').toBe(true)
    expect(raw.toLowerCase()).toContain('revoke all on function public.guard_note_approval() from public, anon, authenticated; -- internal: no client role')
    const chk = sql.slice(sql.lastIndexOf('<<chk>>'))
    for (const s of ['a forged raised_by survived on a credit note', 'a direct patch issued a credit note under invented approvers',
      'a direct patch moved a draft note to issued', 'a note was approved by the operator who raised it']) expect(chk).toContain(s)
  })

  it('fix round 1 minors: no truncate by anyone, anon reads nothing, only the FK clears user_id, client rows marked, from by seq', () => {
    expect(sql).toContain('revoke truncate on public.operator_audit_log, public.consumer_audit_log from service_role;')
    expect(sql).toContain('revoke select on public.operator_audit_log, public.consumer_audit_log from anon;')
    expect(sql).toContain('revoke insert, update, delete, truncate, references, trigger on public.audit_chain_head from service_role;')
    for (const t of ['operator_audit_log', 'consumer_audit_log']) {
      expect(sql).toContain(`create trigger audit_no_truncate before truncate on public.${t}\n  for each statement execute function public.audit_no_truncate();`)
      expect(sql).toMatch(new RegExp(`alter table public\.${t} add column if not exists source +text not null default 'server'`))
    }
    expect(fnIn(sql, 'audit_append_only')!).toContain("(to_jsonb(old) ->> 'user_id') is not null and (to_jsonb(new) ->> 'user_id') is null")
    for (const f of ['operator_audit_hash', 'consumer_audit_hash']) expect(fnIn(sql, f)!).toContain('r.source)::text')
    expect(fnIn(sql, 'log_event')!.match(/'client'\);/g)?.length).toBe(2)
    const v = fnIn(sql, 'verify_audit_chain')!
    expect(v).toContain('a.seq >= v_from_seq')
    expect(v).not.toContain('(p_from is null or a.when_ts >= p_from)')
    expect(sql).toMatch(/marked paid\.', 19\)/)
    const chk = sql.slice(sql.lastIndexOf('<<chk>>'))
    for (const s of ['an audit log was truncated', 'a customer\'\'s audit row was moved to another account']) expect(chk).toContain(s)
  })

  it('fix round 2: an approved note is not edited, a draft is not disputed, nothing is issued without an approver, the truncate case can fail', () => {
    const g = fnIn(sql, 'guard_note_approval')!
    expect(g).toContain("if (old.state <> 'draft' or old.approved_by is not null)")
    for (const c of ['amount', 'tax', 'tax_rate', 'kind', 'reason_id', 'partner_id', 'currency', 'ref', 'evidence', 'detail', 'period']) {
      expect(g).toContain(`new.${c} is distinct from old.${c}`)
    }
    /* The content pin comes before the approve_note flag, so it holds inside approve_note too. */
    expect(g.indexOf('new.amount is distinct from old.amount')).toBeLessThan(g.indexOf("current_setting('aventa.approve_note', true)"))
    expect(g).toContain("if new.state = 'disputed' and old.state in ('draft', 'pending') then")
    expect(g).toContain("(old.state not in ('disputed', 'applied') or old.approved_by is null)")
    const chk = sql.slice(sql.lastIndexOf('<<chk>>'))
    for (const s of ['a draft note was moved to disputed', 'the amount of an approved note was changed',
      'a truncate was refused, but not by audit_no_truncate']) expect(chk).toContain(s)
    const tr = chk.slice(chk.indexOf('truncate public.operator_audit_log;'), chk.indexOf('a truncate was refused, but not by'))
    expect(tr).not.toContain('when others')
    expect(tr).toContain("when sqlstate '42501' then")
  })

  it('never writes ANY over a subquery', () => {
    expect(sql).not.toMatch(/=\s*any\s*\(\s*\(\s*select/)
  })

  it('keeps the init-plan rule: no IF calls a writing function', () => {
    const ifs = [...sql.matchAll(/^\s*(?:if|elsif)\b([^;]*?)\bthen\b/gm)].map(m => m[1].replace(/'(?:[^']|'')*'/g, "''"))
    expect(ifs.length).toBeGreaterThan(30)
    for (const cond of ifs) expect(cond).not.toMatch(/\b(log_event|pii_audit)\(/)
  })

  it('defines its LANGUAGE sql functions after what they call', () => {
    const at = (s: string) => sql.indexOf(s)
    expect(at('alter table public.operator_audit_log add column if not exists seq')).toBeLessThan(at('function public.operator_audit_hash('))
    expect(at('alter table public.consumer_audit_log add column if not exists prev_hash')).toBeLessThan(at('function public.consumer_audit_hash('))
    expect(at('function public.operator_audit_hash(')).toBeLessThan(at('<<chain>>'))
    expect(at('function public.server_actor(')).toBeLessThan(at('function public.audit_stamp('))
  })

  it('re-raises the undefined-object errors before any other handler', () => {
    const handlers = [...sql.matchAll(/exception\s*\n\s*when ([^\n]+)/g)].map(m => m[1])
    expect(handlers.length).toBeGreaterThan(10)
    for (const h of handlers) {
      if (h.startsWith('others')) throw new Error('a when others handler comes first')
    }
    for (const m of sql.matchAll(/when others then/g)) {
      const before = sql.slice(Math.max(0, m.index! - 200), m.index!)
      expect(before).toContain("when sqlstate '42703' or sqlstate '42883' or sqlstate '42p01' or sqlstate '42804' or sqlstate '42702' then raise;")
    }
  })

  it('reads no spec 25 column from a base table', () => {
    for (const t of ['partner_users', 'enterprise_users', 'consumer_household', 'telco_identities', 'applications']) {
      expect(sql, t).not.toMatch(new RegExp(`\\bpublic\\.${t}\\b`))
    }
    /* consumer_profile only for the time zone; partners only for the name, not contact or email. */
    expect([...sql.matchAll(/\bcp\.([a-z_]+)/g)].map(m => m[1]).sort()).toEqual(['id', 'time_zone', 'user_id'])
    expect(sql).not.toMatch(/\bp\.(contact|email)\b/)
  })

  it('the self-check covers the spec\'s cases and the negative ones', () => {
    const chk = sql.slice(sql.lastIndexOf('<<chk>>'))
    for (const s of ['set local role anon', 'anon wrote an audit entry through log_event', 'anon inserted an audit row',
      'anon verified the audit chain', 'a signed-in operator inserted an audit row directly', 'a customer inserted an audit row directly',
      'a forged actor or role survived', 'a forged time survived', 'a forged hash, link or place in the chain survived',
      'log_event did not stamp the operator from the claims', 'two entries did not chain',
      'a hand-broken link on a zz999 row was not found', 'a changed zz999 row was not found',
      'a customer filed an orders entry', 'a seller filed a security entry', 'a customer verified the audit chain',
      'an audit row was changed after it was written', 'a server writer with nobody signed in did not chain']) {
      expect(chk, s).toContain(s)
    }
  })
})
