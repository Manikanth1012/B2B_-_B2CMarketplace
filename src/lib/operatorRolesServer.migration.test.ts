// 20261231400000, checked without a database (spec 38 part 5): one
// transaction that checks itself last; the write map and its grants; the
// policy rewrite read from pg_policy that keeps reads and adds has_capability
// to every operator write; the three definer functions are their latest copies
// with only the stated change; every operator write policy any migration
// creates is on a mapped table; later migrations gate their own; the house
// rules.
import { describe, it, expect } from 'vitest'
import { readFileSync, readdirSync } from 'node:fs'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const FILE = '20261231400000_operator_roles_bind_on_the_server.sql'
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

/* The map's rows, as (table, capability). */
const mapRows = [...sql.matchAll(/^\s*\('([a-z0-9_]+)', '([a-z_.]+)', 'full', false, '[^']+'\)/gm)].map(m => [m[1], m[2]] as const)
const mapped = new Map(mapRows)

/* Every policy the migrations before this one leave standing, roughly as
   p5pol.py rebuilds them (static create/drop policy, foreach loops with
   format templates, the drop-everything pass of 20260729130200 and part 6's
   drop of audit write policies): which tables does an operator write under
   a policy? */
function operatorWriteTables(): Set<string> {
  const pol = new Map<string, { cmd: string; text: string }>()
  const files = readdirSync(dir).filter(f => f.endsWith('.sql') && f < FILE).sort()
  for (const f of files) {
    const s = strip(read(f))
    const ev: { at: number; kind: 'c' | 'd' | 'all' | 'audit' | 'table' | 'rename'; table?: string; name?: string; body?: string }[] = []
    const loops: [number, number][] = []
    for (const m of s.matchAll(/foreach\s+\w+\s+in\s+array\s+array\s*\[([\s\S]*?)\]\s*loop([\s\S]*?)end\s+loop/g)) {
      loops.push([m.index!, m.index! + m[0].length])
      const tabs = [...m[1].matchAll(/'(\w+)'/g)].map(x => x[1])
      for (const fm of m[2].matchAll(/execute\s+format\s*\(\s*(\$\w*\$|')([\s\S]*?)\1/g)) {
        for (const t of tabs) {
          const txt = fm[2].replace(/%1\$s|%1\$i|%i|%s/g, t)
          const c = /create\s+policy\s+"?([^"\s]+)"?\s+on\s+(?:public\.)?"?(\w+)"?([\s\S]*)/.exec(txt)
          const d = /drop\s+policy\s+(?:if\s+exists\s+)?"?([^"\s]+)"?\s+on\s+(?:public\.)?"?(\w+)"?/.exec(txt)
          if (c) ev.push({ at: m.index! + fm.index!, kind: 'c', name: c[1], table: c[2], body: c[3] })
          else if (d) ev.push({ at: m.index! + fm.index!, kind: 'd', name: d[1], table: d[2] })
        }
      }
    }
    const inLoop = (i: number) => loops.some(([a, b]) => i >= a && i < b)
    for (const m of s.matchAll(/create\s+policy\s+"?([^"\s]+)"?\s+on\s+(?:public\.)?"?([\w.]+)"?([\s\S]*?);/g)) {
      if (inLoop(m.index!) || m[0].includes('%') || m[2].includes('.')) continue
      ev.push({ at: m.index!, kind: 'c', name: m[1], table: m[2], body: m[3] })
    }
    for (const m of s.matchAll(/drop\s+policy\s+(?:if\s+exists\s+)?"?([^"\s]+)"?\s+on\s+(?:public\.)?"?(\w+)"?/g)) {
      if (inLoop(m.index!) || m[0].includes('%')) continue
      ev.push({ at: m.index!, kind: 'd', name: m[1], table: m[2] })
    }
    for (const m of s.matchAll(/drop\s+table\s+(?:if\s+exists\s+)?([\w.,\s]+?)(?:\s+cascade|\s+restrict)?;/g)) {
      for (const t of m[1].split(',')) ev.push({ at: m.index!, kind: 'table', table: t.trim().replace(/^public\./, '') })
    }
    /* A renamed table carries its policies with it (20260803040000 renamed
       partner_application* to application*; the first live apply stopped on
       the new names because this scan did not follow the rename). */
    for (const m of s.matchAll(/alter\s+table\s+(?:if\s+exists\s+)?(?:public\.)?(\w+)\s+rename\s+to\s+(\w+)\s*;/g)) {
      ev.push({ at: m.index!, kind: 'rename', table: m[1], name: m[2] })
    }
    if (f.startsWith('20260729130200')) ev.push({ at: s.indexOf('from pg_policies'), kind: 'all' })
    if (f.startsWith('20261231200000')) ev.push({ at: s.indexOf("cmd in ('insert'"), kind: 'audit' })
    ev.sort((a, b) => a.at - b.at)
    for (const e of ev) {
      if (e.kind === 'all') { for (const k of [...pol.keys()]) if (!k.startsWith('profiles.')) pol.delete(k); continue }
      if (e.kind === 'audit') {
        for (const [k, v] of [...pol]) if (/^(operator|consumer)_audit_log\./.test(k) && v.cmd !== 'select') pol.delete(k)
        continue
      }
      if (e.kind === 'table') { for (const k of [...pol.keys()]) if (k.split('.')[0] === e.table) pol.delete(k); continue }
      if (e.kind === 'rename') {
        for (const [k, v] of [...pol]) {
          if (k.split('.')[0] !== e.table) continue
          pol.delete(k)
          pol.set(`${e.name}.${k.split('.').slice(1).join('.')}`, v)
        }
        continue
      }
      const key = `${e.table}.${e.name}`
      if (e.kind === 'd') { pol.delete(key); continue }
      const cmd = /\bfor\s+(all|select|insert|update|delete)\b/.exec(e.body!)?.[1] ?? 'all'
      pol.set(key, { cmd, text: e.body! })
    }
  }
  const out = new Set<string>()
  for (const [k, v] of pol) if (v.cmd !== 'select' && /operator/.test(v.text)) out.add(k.split('.')[0])
  return out
}

describe('operator roles bind on the server, as a migration', () => {
  it('sorts after part 8 (20261231300000), the last applied part', () => {
    const files = readdirSync(dir).filter(f => f.endsWith('.sql')).sort()
    expect(files.indexOf(FILE)).toBeGreaterThan(files.indexOf('20261231300000_links_and_personal_data.sql'))
  })

  it('is one transaction that checks itself last, rolled back with ZZ999, and reloads the API', () => {
    expect(raw.trimStart().startsWith('/*')).toBe(true)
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
    for (const s of ["to_regprocedure('public.has_capability(text,text)')", "to_regprocedure('public.server_actor(text)')",
      "to_regprocedure('public.run_settlements(date,text,text,text)')", "to_regprocedure('public.financing_is_operator()')",
      "to_regprocedure('public.tax_authority_writer()')", "to_regclass('public.operator_capabilities')",
      "r.name = 'operator admin'", "r.name = 'read-only analyst'"]) expect(pre, s).toContain(s)
  })

  it('keeps the map in a table with RLS on, read by operators and written by nobody through the API', () => {
    expect(sql).toContain('create table if not exists public.operator_write_capability (')
    expect(sql).toContain('capability text references public.operator_capabilities(id)')
    expect(sql).toContain("check ((waived and capability is null) or (not waived and capability is not null))")
    expect(sql).toContain('alter table public.operator_write_capability enable row level security;')
    expect(sql).toContain('revoke all on table public.operator_write_capability from public, anon, authenticated;')
    expect(sql).toContain('grant select on table public.operator_write_capability to authenticated, service_role;')
    expect(sql).toContain("for select to authenticated using ((select public.current_persona()) = 'operator');")
    expect(sql).not.toMatch(/grant (insert|update|delete|all)[^;]*on (table )?public\.operator_write_capability/)
  })

  it('maps every table an operator writes under a policy, to a capability the console has', () => {
    const tables = operatorWriteTables()
    expect(tables.size).toBeGreaterThan(150)
    const missing = [...tables].filter(t => !mapped.has(t)).sort()
    expect(missing).toEqual([])
    expect(mapRows.length).toBe(new Set(mapRows.map(r => r[0])).size)
    const caps = new Set([...strip(read('20260806160000_the_console_knows_its_own_categories_and_capabilities.sql'))
      .matchAll(/^\s*\('([a-z_]+)',\s+'.*, (true|false), \d+\)[,;]?$/gm)].map(m => m[1]))
    expect(caps.size).toBeGreaterThan(25)
    for (const [t, c] of mapRows) expect(caps.has(c), `${t} -> ${c}`).toBe(true)
    expect(raw).toContain(`Mapped: ${mapRows.length} tables (all at full). Unmapped and waived: none.`)
  })

  it('covers the groups the spec names', () => {
    const want: Record<string, string[]> = {
      settlement: ['settlement_statements', 'settlement_lines', 'settlement_run', 'settlement_note'],
      billing: ['enterprise_invoices', 'refunds', 'payment_methods'],
      ledger: ['gl_postings', 'gl_periods'],
      catalogue: ['products', 'product_prices'],
      listings: ['operator_listings'],
      promotions: ['operator_promotions'],
      integrations: ['channel_integration'],
      developer_portal: ['api_applications', 'api_credentials'],
      access: ['operator_users'],
      roles: ['operator_roles'],
    }
    for (const [cap, ts] of Object.entries(want)) for (const t of ts) expect(mapped.get(t), t).toBe(cap)
  })

  it('rewrites from pg_policy: the gate in USING and WITH CHECK, reads kept, anon out of the write half', () => {
    const rw = sql.slice(sql.indexOf('<<rw>>'), sql.indexOf('end rw $$;'))
    expect(rw).toContain("p.polcmd in ('a', 'w', 'd', '*')")
    expect(rw).toContain("!~* 'has_capability'")
    expect(rw).toContain("format('((select public.current_persona()) is distinct from %l or (select public.has_capability(%l, %l)))'")
    /* ALL: the read half keeps the name, roles and USING; the write halves carry the gate. */
    expect(rw).toContain("'create policy %i on %i.%i as %s for select to %s using (%s)'")
    expect(rw).toContain("'create policy %i on %i.%i as %s for insert to %s with check ((%s) and %s)'")
    expect(rw).toContain("'create policy %i on %i.%i as %s for update to %s using ((%s) and %s) with check ((%s) and %s)'")
    expect(rw).toContain("'create policy %i on %i.%i as %s for delete to %s using ((%s) and %s)'")
    /* PUBLIC and anon become authenticated, only for a policy that is the operator test alone. */
    expect(rw).toContain("case when o = 0 then 'authenticated' else o::regrole::text end")
    expect(rw).toContain("where o = 0 or o <> 'anon'::regrole::oid")
    expect(rw).toContain("applies to signed-out callers and admits more than an operator")
    expect(rw).toContain("perform set_config('aventa.p5_reads', md5(v_reads), true);")
  })

  it('the self-check asserts the spec\'s three points, and the negative cases', () => {
    const chk = sql.slice(sql.lastIndexOf('<<chk>>'))
    expect(chk).toContain('operator write policies without has_capability')
    expect(chk).toContain('operator write policies on tables missing from operator_write_capability')
    expect(chk).toContain('the read policies changed')
    expect(chk).toContain("where r.name = 'operator admin'")
    expect(chk).toContain("where r.name = 'read-only analyst'")
    expect(chk).toContain("v_ok := public.has_capability('settlement', 'full');")
    expect(chk).toContain("'read-only analyst wrote a note reason'")
    expect(chk).toContain("'read-only analyst ran settlement'")
    expect(chk).toContain("'operator admin was refused a note reason'")
    expect(chk).toContain("'a shopper wrote a note reason'")
    expect(chk).toContain("set local role anon;")
    expect(chk).toContain("'anon wrote a note reason'")
    /* Init-plan rule: capability answers are read into a variable first. */
    expect(chk).not.toMatch(/if\s+(not\s+)?(public\.)?has_capability\(/)
  })

  it('the three definer functions are their latest copies with only the stated change', () => {
    const cases: { name: string; file: string; added: string[]; removed: string[] }[] = [
      { name: 'financing_is_operator', file: '20261220200000_device_financing.sql',
        added: ["select has_capability('integrations', 'full')"], removed: ["select coalesce(current_persona(), '') = 'operator'"] },
      { name: 'tax_authority_writer', file: '20261214300000_tax_authorities_the_operator_manages.sql',
        added: ["or has_capability('tax', 'full')"], removed: ["or coalesce(current_persona(), '') = 'operator'"] },
      { name: 'run_settlements', file: '20261231200000_the_audit_log_is_written_by_the_server.sql',
        added: ["if not is_scheduler() and not has_capability('settlement', 'full') then", "raise exception using errcode = '42501',",
          "message = 'only the marketplace runs settlement, with a role that holds settlement in full.';", 'end if;'], removed: [] },
    ]
    for (const c of cases) {
      const was = latestBefore(c.name)
      expect(was.file, c.name).toBe(c.file)
      const d = diff(was.body, fnIn(sql, c.name)!)
      expect(d.added, c.name).toEqual(c.added)
      expect(d.missing, c.name).toEqual(c.removed)
      expect(raw, c.name).toContain(`Latest copy: ${c.file}`)
    }
    /* The seller's refusal keeps the words the settlement test expects. */
    expect(fnIn(sql, 'run_settlements')).toMatch(/only the marketplace/)
  })

  it('grants: internal functions marked, run_settlements to authenticated, nothing to anon', () => {
    expect(raw).toContain('revoke all on function public.policy_lets_operator(text) from public, anon, authenticated; -- internal: no client role')
    expect(raw).toContain('revoke all on function public.financing_is_operator() from public, anon, authenticated; -- internal: no client role')
    expect(raw).toContain('revoke all on function public.tax_authority_writer() from public, anon, authenticated; -- internal: no client role')
    expect(sql).toContain('revoke all on function public.run_settlements(date, text, text, text) from public, anon;\ngrant execute on function public.run_settlements(date, text, text, text) to authenticated;')
    expect(sql).not.toMatch(/grant [^;]* to [^;]*\banon\b/)
  })

  it('keeps the house rules', () => {
    expect(sql).not.toMatch(/=\s*any\s*\(\s*\(\s*select/)
    /* Every when others re-raises the schema errors first. */
    const ls = sql.split(/\n/).map(l => l.trim())
    ls.forEach((l, i) => {
      if (/when others/.test(l)) expect(ls[i - 1], `line ${i}`).toBe('when undefined_column or undefined_function or undefined_table or datatype_mismatch or ambiguous_column then raise;')
    })
    /* has_capability is defined (part 1) before the functions that call it; this file defines no sql function that calls one it defines later. */
    expect(sql.indexOf('create or replace function public.policy_lets_operator(')).toBeLessThan(sql.indexOf('<<rw>>'))
  })

  it('a later migration that writes an operator policy gates it with has_capability', () => {
    const later = readdirSync(dir).filter(f => f.endsWith('.sql') && f > FILE).sort()
    for (const f of later) {
      const s = strip(read(f))
      for (const m of s.matchAll(/create\s+policy\s+[^;]*?\bfor\s+(all|insert|update|delete)\b[^;]*;/g)) {
        if (/current_persona\(\)\)?\s*=\s*'operator'|current_persona\(\)\)?\s+in\s*\([^)]*'operator'/.test(m[0])) {
          expect(m[0], `${f}: an operator write policy without has_capability`).toMatch(/has_capability\(/)
        }
      }
    }
  })
})

/* Fix round 1 (I1): any definer function, latest copy across every
   migration, from its create to its closing dollar tag. */
function anyFnIn(text: string, name: string): string | null {
  let last: RegExpExecArray | null = null
  const re = new RegExp(`create (or replace )?function (public\\.)?${name}\\s*\\(`, 'g')
  for (let m = re.exec(text); m; m = re.exec(text)) last = m
  if (!last) return null
  const tag = /\bas\s+(\$[a-z_]*\$)/.exec(text.slice(last.index))!
  const open = last.index + tag.index + tag[0].length
  const close = text.indexOf(tag[1] + ';', open)
  return text.slice(last.index, close + tag[1].length + 1)
}
function latestAnyBefore(name: string): { file: string; body: string } {
  const files = readdirSync(dir).filter(f => f.endsWith('.sql') && f < FILE).sort().reverse()
  for (const f of files) {
    const body = anyFnIn(strip(read(f)), name)
    if (body) return { file: f, body }
  }
  throw new Error(`no earlier definition of ${name}`)
}

const GATED: Record<string, string> = {
    approve_note: 'settlement',
    cancel_partner_purchase: 'settlement',
    carry_shortfall: 'settlement',
    save_commission_plan: 'settlement',
    retire_commission_plan: 'settlement',
    withdraw_category_plan: 'settlement',
    waive_category_plans: 'settlement',
    confirm_commission_waiver: 'settlement',
    revoke_commission_waiver: 'settlement',
    withdraw_reseller_plan: 'settlement',
    move_bill_section: 'billing',
    save_bill_section: 'billing',
    save_template: 'billing',
    mark_provider_refund_done: 'billing',
    decide_protection_dispute: 'billing',
    release_credit_hold: 'billing',
    decide_held_order: 'billing',
    set_renewal_date: 'billing',
    reverse_movement: 'promotions',
    set_account_price: 'catalogue',
    issue_credential: 'developer_portal',
    decide_production_access: 'developer_portal',
    publish_event: 'developer_portal',
    subscribe_application: 'developer_portal',
    register_operator_application: 'developer_portal',
    save_channel_integration: 'integrations',
    save_gateway_enabled: 'integrations',
    save_notify_mode: 'integrations',
    save_notify_keyword: 'integrations',
    notify_test_send: 'integrations',
    retry_notification: 'integrations',
    tmf_delete_hub: 'integrations',
    tmf_retry_outbox: 'integrations',
    link_operator_login: 'access',
}
const MIXED = new Set(['cancel_partner_purchase', 'subscribe_application', 'tmf_delete_hub'])
/* Part 5b: the persona-only definer writers left. This list may shrink; it may not grow. */
const DEFERRED = 'accept_application activate_partner_role apply_settlement_adjustments assign_reseller_customer attach_subscription_meter auto_renew_contracts bill_account_orders bill_account_subscriptions close_open_statements close_unanswered_tickets create_requirement_draft decide_attribution_dispute decide_partner_role_step delete_unused_bundle_selections end_partner_role lapse_expired_documents mark_overdue_invoices open_application_by_desk open_pii_grant place_requisition_order publish_requirement_version purge_usage_record rate_usage reassign_enquiry refresh_account_risk remind_basket_owner renew_contract renew_subscriptions request_pii_unmask restore_risk_rule retire_requirement_version retire_risk_rule retry_settlement_holds run_baskets_night run_nightly run_reminders run_settlements_core save_notification_placeholder save_protection_terms save_risk_rule set_risk_bands update_risk_rule withdraw_application'.split(' ')

describe('fix round 1', () => {
  it('I1: section 7\'s definer functions are their latest copies with require_capability added, granted by signature', () => {
    expect(Object.keys(GATED).length).toBe(34)
    for (const [n, cap] of Object.entries(GATED)) {
      const was = latestAnyBefore(n)
      const now = anyFnIn(sql, n)
      expect(now, n).not.toBeNull()
      const d = diff(was.body, now!)
      const want = MIXED.has(n)
        ? ["if coalesce(current_persona(), '') = 'operator' then", `perform require_capability('${cap}', 'full');`, 'end if;']
        : [`perform require_capability('${cap}', 'full');`]
      const handler = ['exception', 'when undefined_column or undefined_function or undefined_table or datatype_mismatch or ambiguous_column then raise;', 'when others then']
      if (n === 'decide_protection_dispute' || n === 'tmf_delete_hub') {
        expect(d.added.filter(l => !want.includes(l) && !handler.includes(l)), n).toEqual([])
        expect(d.missing, n).toEqual(n === 'tmf_delete_hub' ? ['exception when others then'] : ['exception when others then'])
      } else if (n === 'decide_production_access') {
        /* Re-review I3: its search_path is the one 20260806400000 set by
           alter function (public, extensions), which create or replace would
           otherwise drop. That header line is the one other documented change. */
        const header = ') returns jsonb language plpgsql security definer set search_path = public, extensions as $fn$'
        const oldHeader = ') returns jsonb language plpgsql security definer set search_path = public as $fn$'
        expect(d.added.filter(l => l !== header), n).toEqual(want)
        expect(d.missing.filter(l => l !== oldHeader), n).toEqual([])
        expect(now, n).toContain('set search_path = public, extensions')
      } else {
        expect(d.added, n).toEqual(want)
        expect(d.missing, n).toEqual([])
      }
      expect(raw, n).toContain(`Latest copy: ${was.file}. Changed (spec 38 part 5, fix round 1 I1): the operator also needs ${cap} in full`)
      expect(sql, n).toMatch(new RegExp(`revoke all on function public\\.${n}\\([^)]*\\) from public, anon;\\ngrant execute on function public\\.${n}\\([^)]*\\) to authenticated;`))
    }
  })

  it('I1: the persona-only definer writers do not grow beyond the part 5b list', () => {
    const files = readdirSync(dir).filter(f => f.endsWith('.sql')).sort()
    const latest = new Map<string, { definer: boolean; body: string }>()
    const re = /create\s+(?:or\s+replace\s+)?function\s+(?:public\.)?"?(\w+)"?\s*\(([\s\S]*?)\)\s*returns([\s\S]*?)as\s+(\$[a-z_]*\$)([\s\S]*?)\4([\s\S]{0,200})/gi
    for (const f of files) {
      const s = read(f)
      for (const m of s.matchAll(re)) {
        const hdr = m[3] + ' ' + m[6].split(';')[0]
        latest.set(m[1].toLowerCase(), { definer: /security\s+definer/i.test(hdr), body: m[5] })
      }
    }
    const found = [...latest].filter(([, v]) => v.definer
      && /\b(insert\s+into|update\s+\w|delete\s+from)/i.test(v.body)
      && /current_persona\(\)[^;\n]{0,30}'operator'|notify_is_operator\(\)/.test(v.body)
      && !/has_capability|require_capability|operator_capability_level|operator_can\(|financing_is_operator\(\)/.test(v.body))
      .map(([n]) => n).sort()
    const grown = found.filter(n => !DEFERRED.includes(n))
    expect(grown, 'a new definer writer checks only the operator persona; give it require_capability').toEqual([])
    expect(found.length).toBeLessThanOrEqual(DEFERRED.length)
    for (const n of Object.keys(GATED)) expect(found, n).not.toContain(n)
  })

  it('I1: the self-check refuses the Analyst one function of each group and passes Operator Admin', () => {
    const chk = sql.slice(sql.lastIndexOf('<<chk>>'))
    for (const f of ['save_commission_plan', 'move_bill_section', 'reverse_movement', 'set_account_price', 'publish_event', 'save_gateway_enabled', 'link_operator_login'])
      expect(chk, f).toContain(`'select public.${f}(`)
    expect(chk).toContain("'read-only analyst ran: '")
    expect(chk).toContain("'operator admin was refused: '")
    expect(chk).toContain("if sqlerrm not like 'your role does not allow this%' then")
  })

  it('I2: storage.objects is mapped by bucket, rewritten and checked', () => {
    for (const [b, c] of [['evidence', 'compliance'], ['kb-assets', 'support'], ['listing-media', 'catalogue'], ['ticket-attachments', 'tickets']])
      expect(sql, b).toContain(`('storage.objects/${b}', '${c}', 'full', false,`)
    expect(sql).toContain("create or replace function public.policy_map_key(p_schema text, p_table text, p_expr text)")
    expect(raw).toContain('revoke all on function public.policy_map_key(text, text, text) from public, anon, authenticated; -- internal: no client role')
    const scope = "(n.nspname = 'public' or (n.nspname = 'storage' and c.relname = 'objects'))"
    expect(sql.split(scope).length - 1).toBeGreaterThanOrEqual(6)
    expect(sql).not.toMatch(/where n\.nspname = 'public'/)
    expect(sql).toContain("execute format('drop policy %i on %i.%i', r.polname, r.nspname, r.relname);")
    expect(raw).toContain('storage.objects is covered too (fix round 1, I2)')
  })

  it('minors: M1 cross-check, M3 differing lines, M4 role names, M5 split delete, M9 map delete', () => {
    const chk = sql.slice(sql.lastIndexOf('<<chk>>'))
    expect(chk).toContain('write policies that mention operator but are not read as an operator test')
    expect(chk).toContain('before, and not after: %')
    expect(sql).not.toContain('quote_ident(o::regrole::text)')
    expect(chk).toContain("'read-only analyst deleted a note reason'")
    expect(chk).toContain("'operator admin could not delete a note reason'")
    expect(chk).toContain("has_table_privilege('authenticated', 'public.operator_write_capability', 'delete')")
  })
})
