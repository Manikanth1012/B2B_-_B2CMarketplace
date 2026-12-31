// 20261231300000, checked without a database (spec 38 part 8): one
// transaction that checks itself last; the replaced functions are their
// latest copies with only the stated changes; the URL rule runs the shared
// case table; no grant to anon; statutory records are never a retention
// target; erasure needs compliance and an approved request and keeps the
// money; the night runs sixteen jobs with retention last; no ANY over a
// subquery; the init-plan rule.
import { describe, it, expect } from 'vitest'
import { readFileSync, readdirSync } from 'node:fs'
import urlCases from './urlCases.json'
import { JOB_NAMES } from './jobLog'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const FILE = '20261231300000_links_and_personal_data.sql'
const read = (name: string) => readFileSync(new URL(name, dir), 'utf8').replace(/\r\n/g, '\n')
const strip = (s: string) => s.replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()
const raw = read(FILE)
const sql = strip(raw)

/** A function's body: from its header to the closing dollar quote that ends it. */
function fnIn(text: string, name: string, quote = '$$'): string {
  const m = new RegExp(`create (or replace )?function (public\\.)?${name}\\(`).exec(text)
  if (!m) throw new Error(`no ${name}`)
  const open = text.indexOf(quote, m.index)
  const close = text.indexOf(quote, open + quote.length)
  return text.slice(m.index, close + quote.length)
}
const norm = (s: string) => strip(s).replace(/public\./g, '').replace(/\s+/g, ' ').trim()
/** The new body with each added piece taken out and each replaced piece put back. */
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
    t = t.split(n).join(norm(was))
  }
  return t.replace(/\s+/g, ' ').trim()
}
const FIN = strip(read('20261220200000_device_financing.sql'))

describe('links and personal data, as a migration', () => {
  it('sorts after the December demo data and the parts built beside it', () => {
    const files = readdirSync(dir).filter(f => f.endsWith('.sql')).sort()
    expect(files.indexOf(FILE)).toBeGreaterThan(files.indexOf('20261230100000_the_demo_catches_up_with_december.sql'))
    expect(FILE > '20261231200000').toBe(true)
  })

  it('is one transaction that checks itself last, rolled back with ZZ999, and reloads the API', () => {
    expect(sql.trim().startsWith('begin;')).toBe(true)
    expect(sql.trim().endsWith('commit;')).toBe(true)
    expect(sql.match(/^begin;$/gm)).toHaveLength(1)
    const last = sql.slice(sql.lastIndexOf('<<chk>>'))
    expect(last).toContain("raise exception using errcode = 'zz999'")
    expect(last).toContain("exception when sqlstate 'zz999' then")
    expect(sql.indexOf('<<chk>>')).toBeGreaterThan(sql.indexOf('end night $$;'))
    expect(sql).toContain("notify pgrst, 'reload schema';")
  })

  it('checks for each part it builds on before it starts', () => {
    const pre = sql.slice(sql.indexOf('<<pre>>'), sql.indexOf('end pre $$;'))
    for (const s of ['has_capability(text,text)', 'pii_build_view(text)', 'notification_log_protected', 'consumer_data_requests',
      'run_nightly(date)', 'tmf_ipv4_from_numeric(text)', 'financing_ingest_core(text,text,jsonb,bigint)',
      'consumer_payment_tokens', "'auth.sessions'"]) expect(pre, s).toContain(s)
  })

  it('grants nothing to anon, and every function to a role by its signature or marked internal', () => {
    expect(sql).not.toMatch(/grant[^;]*\bto\b[^;]*\banon\b/)
    expect(sql).not.toMatch(/grant[^;]*\bto\b[^;]*\bpublic\b\s*;/)
    for (const sig of ['decide_data_request(text, text, text)', 'erase_customer(uuid, text)',
      'save_retention_policy(text, integer, boolean)', 'save_financing_connection(jsonb)', 'financing_apply(text, text, boolean)']) {
      expect(sql, sig).toContain(`grant execute on function public.${sig} to authenticated;`)
    }
    for (const sig of ['run_retention(date, boolean)', 'erase_customer_auth(uuid, text)', 'is_safe_external_url(text, text[])',
      'safe_url_authority(text)']) {
      expect(sql, sig).toContain(`grant execute on function public.${sig} to service_role;`)
      expect(sql, sig).toContain(`revoke all on function public.${sig} from public, anon, authenticated;`)
    }
  })

  it('runs the shared URL case table in the self-check, row for row', () => {
    const q = (v: string | null) => (v === null ? 'null::text' : `'${v.replace(/'/g, "''")}'::text`)
    for (const [why, url, kept] of urlCases.cases as [string, string | null, boolean][]) {
      expect(raw, why).toContain(`(${q(why)}, ${q(url)}, ${kept})`)
    }
    expect(raw).toContain(`v_allowed  text[] := array[${urlCases.allowed.map(a => `'${a}'`).join(', ')}];`)
  })

  it('reads numeric hosts as spec 34 does, and refuses every private, loopback, link-local and CGNAT range', () => {
    const auth = fnIn(sql, 'safe_url_authority')
    expect(auth).toContain('public.tmf_ipv4_from_numeric(v_host)')
    expect(auth).toContain("position('@' in v_auth) > 0")
    expect(auth).toContain("position('%' in v_auth) > 0")
    const rule = fnIn(sql, 'is_safe_external_url')
    expect(rule).toContain("v_url !~* '^https://'")
    for (const r of ['10.0.0.0/8', '100.64.0.0/10', '127.0.0.0/8', '169.254.0.0/16', '172.16.0.0/12', '192.168.0.0/16',
      '0.0.0.0/8', '::/96', '::ffff:0:0/96', '64:ff9b::/32', '2001::/32', '2002::/16', 'fc00::/7', 'fe80::/10', 'fec0::/10', 'ff00::/8']) expect(rule, r).toContain(`'${r}'`)
    expect(rule).toContain("v_a[1] ~ '\\.(localhost|local|internal)$'")
    /* An IP literal matches only exactly; a name, exactly or as a subdomain. */
    expect(rule).toContain("if v_a[3] = 'name' and v_e[3] = 'name' and right(v_a[1], char_length(v_e[1]) + 1) = '.' || v_e[1] then")
  })

  it('copies save_financing_connection with only the endpoint check', () => {
    const now = fnIn(sql, 'save_financing_connection')
    const was = fnIn(FIN, 'save_financing_connection')
    const added = now.slice(now.indexOf('if v_ep is not null and (v_ep is distinct from c.endpoint'),
      now.indexOf('end if;', now.indexOf("errcode = '22023'")) + 'end if;'.length)
    expect(undo(now, [added])).toBe(norm(was))
    expect(added).toContain('public.is_safe_external_url(v_ep, public.financing_provider_hosts(c.provider_id))')
    expect(sql.indexOf('function public.is_safe_external_url(')).toBeLessThan(sql.indexOf('function public.save_financing_connection('))
  })

  it('copies financing_ingest_core, dropping a link off the provider\'s hosts before it is stored or applied', () => {
    const now = fnIn(sql, 'financing_ingest_core')
    const was = fnIn(FIN, 'financing_ingest_core')
    const loop = now.slice(now.indexOf('v_hosts := public.financing_provider_hosts(p_provider);'),
      now.indexOf('end loop;') + 'end loop;'.length)
    expect(undo(now, ['v_event jsonb := p_event; v_hosts text[]; v_key text; v_link text;', loop], [
      ["(v_event ->> 'occurred_at')::timestamptz", "(p_event ->> 'occurred_at')::timestamptz"],
      ["coalesce(v_event ->> 'application_ref', v_event ->> 'provider_ref'), financing_event_body(v_event)",
        "coalesce(p_event ->> 'application_ref', p_event ->> 'provider_ref'), financing_event_body(p_event)"],
      ['financing_apply_event(p_provider, p_market, v_event)', 'financing_apply_event(p_provider, p_market, p_event)'],
      ['error = coalesce(v_err, v_link)', 'error = v_err'],
    ])).toBe(norm(was))
    expect(loop).toContain("'link refused: not on the provider''s allowed hosts'")
  })

  it('copies financing_mark_sent_core and financing_apply with only the redirect rule', () => {
    const now = fnIn(sql, 'financing_mark_sent_core')
    const was = fnIn(FIN, 'financing_mark_sent_core')
    const check = now.slice(now.indexOf("if v_keep ->> 'redirect_url' is not null"),
      now.indexOf('end if;', now.indexOf("if v_keep ->> 'redirect_url' is not null")) + 'end if;'.length)
    expect(undo(now, ['v_link text;', check], [['last_error = v_link, response = v_keep', 'last_error = null, response = v_keep']]))
      .toBe(norm(was))
    const apply = fnIn(sql, 'financing_apply')
    const safe = "'redirect_url', case when public.is_safe_external_url(fa.redirect_url, public.financing_provider_hosts(fa.provider_id)) then fa.redirect_url end,"
    expect(apply.split(safe)).toHaveLength(3)
    expect(undo(apply, [], [[safe, "'redirect_url', fa.redirect_url,"]])).toBe(norm(fnIn(FIN, 'financing_apply')))
  })

  it('copies z_price_notification with only the clearing pass-through', () => {
    const now = fnIn(sql, 'z_price_notification')
    const was = fnIn(strip(read('20261224100000_notifications_are_delivered.sql')), 'z_price_notification')
    expect(undo(now, ["if tg_op = 'update' and coalesce(current_setting('aventa.pii_scrub', true), '') = 'on' then return new; end if;"]))
      .toBe(norm(was))
  })

  it('runs sixteen jobs, retention last, from spec 33\'s copy with only that change', () => {
    const now = fnIn(sql, 'run_nightly', '$fn$')
    const was = fnIn(strip(read('20261221100000_escrow_order_protection.sql')), 'run_nightly', '$fn$')
    const branch = now.slice(now.indexOf("when 'retention'"), now.indexOf('end)', now.indexOf("when 'retention'")) + 'end)'.length)
    expect(undo(now, [branch], [["'financing', 'settlements', 'retention'] loop", "'financing', 'settlements'] loop"]]))
      .toBe(norm(was))
    expect(branch).toContain('public.run_retention(p_as_of, false)')
    expect(branch).toContain('public.is_scheduler()')
    const list = /foreach j in array array\[([^\]]+)\]/.exec(now)![1].split(',').map(s => s.trim().replace(/'/g, ''))
    expect(list).toEqual([...JOB_NAMES])
    expect(list).toHaveLength(16)
    expect(list[15]).toBe('retention')
    expect(sql).toContain("revoke all on function public.run_nightly(date) from public, anon, authenticated;")
  })

  it('copies log_stock_unit with only the name taken out, and rewrites the events written before (review I1)', () => {
    const now = fnIn(sql, 'log_stock_unit')
    const was = fnIn(strip(read('20260807140000_four_thousand_units_on_hand_and_not_one_of_them_identifiable.sql')), 'log_stock_unit')
    expect(undo(now, [], [
      ["'delivered to the customer' || coalesce(' on ' || new.order_ref, '')", "'delivered to ' || coalesce(new.customer, 'the customer')"],
      ["'came back from the customer' || coalesce(' on ' || new.order_ref, '')", "'came back from ' || coalesce(new.customer, 'the customer')"],
    ])).toBe(norm(was))
    expect(now).not.toContain('new.customer')
    expect(sql).toContain("update public.stock_unit_event e\n   set detail = substring(e.detail from '^(delivered to|came back from) ') || ' the customer'")
    expect(fnIn(sql, 'erase_customer')).toContain("'unit_events'")
  })

  it('never lets a retention policy touch a statutory record', () => {
    const table = sql.slice(sql.indexOf('create table if not exists public.retention_policies'),
      sql.indexOf(');', sql.indexOf('retention_policies_statutory_check')))
    for (const t of ['orders', 'order_items', 'consumer_bills', 'enterprise_invoices', 'enterprise_invoice_lines', 'gl_postings',
      'wallet_ledger', 'payment_attempts', 'settlement_lines', 'settlement_statements', 'refunds', 'operator_audit_log',
      'consumer_audit_log']) expect(table, t).toContain(`'${t}'`)
    expect(table).toContain("action = 'keep' or table_name not in (")
    const run = fnIn(sql, 'run_retention')
    expect(run).toContain("where rp.enabled and rp.action <> 'keep'")
    /* Only the tables written in the function: no table name from the policy row reaches SQL unchecked. */
    expect(run).toContain("'not a table the retention job acts on.'")
    expect(run).toContain("'not a column the retention job clears.'")
    expect(run).toContain("raise exception using errcode = '42501', message = 'retention runs only on the schedule.'")
    expect(fnIn(sql, 'save_retention_policy')).toContain("perform public.require_capability('compliance', 'full');")
    /* The controller's decision: the API call log policy is seeded off on the demo project. */
    expect(sql).toMatch(/\('api_call_log', 'api_call_log', null, 'delete_row', interval '90 days',[\s\S]*?false, 10\)/)
    expect(sql).not.toMatch(/grant (insert|update|delete)[^;]*retention_policies[^;]*to authenticated/)
  })

  it('erases only under compliance and an approved erasure request, and keeps the money', () => {
    const erase = fnIn(sql, 'erase_customer')
    expect(erase.indexOf("perform public.require_capability('compliance', 'full');")).toBeLessThan(erase.indexOf('for update'))
    expect(erase).toContain("v_r.kind is distinct from 'erasure'")
    expect(erase).toContain("if v_r.status <> 'approved' then")
    expect(erase).not.toMatch(/delete from (public\.)?(orders|order_items|refunds|stock_unit|payment_attempts|wallet_ledger|consumer_bills|notification_log)\b/)
    expect(erase).not.toMatch(/set[^;]*\b(total|amount|subtotal|tax|refunded|order_ref|payment_ref)\s*=/)
    expect(erase).toContain("perform set_config('request.jwt.claims', coalesce(v_claims, ''), true);")
    /* Review I2: nothing on the profile or in a ticket still points at the person. */
    expect(erase).toContain("city = '', payment_method = '', verified_by = null, verified_at = null, identity_source = 'self'")
    expect(erase).toContain("then msg.value || jsonb_build_object('who', v_tag, 'text', '[erased]')")
    expect(erase).toContain("replace(msg.value ->> 'text', v_name, v_tag)")
    expect(erase.indexOf('into v_name from public.consumer_profile')).toBeLessThan(erase.indexOf('update public.consumer_profile'))
    const auth = fnIn(sql, 'erase_customer_auth')
    expect(auth).toContain("(v_claims::jsonb ->> 'role') = 'service_role'")
    expect(auth).toContain("v_r.status is distinct from 'completed'")
    expect(sql).toContain('revoke all on public.erasure_psp_tokens from public, anon, authenticated;')
  })

  it('lets a shopper raise only an open request', () => {
    expect(sql).toContain("with check (user_id = auth.uid() and current_persona() = 'consumer' and status = 'open');")
    expect(sql).toContain('revoke insert, update, delete, truncate on public.consumer_data_requests from authenticated;')
    expect(sql).toContain('grant insert (id, kind, raised, due, status) on public.consumer_data_requests to authenticated;')
  })

  it('tags the refund, unit and message columns, keeps spec 37\'s tag, and takes the untagged columns back from anon', () => {
    for (const t of ["('refunds',          'customer'", "('refunds',          'detail'", "('refunds',          'evidence'",
      "('stock_unit',       'customer'", "('notification_log', 'body'"]) expect(sql, t).toContain(t)
    expect(sql).not.toMatch(/delete from (public\.)?pii_columns/)
    for (const t of ['refunds', 'stock_unit', 'notification_log', 'telco_identities']) {
      expect(sql).toContain(`select public.pii_build_view('${t}');`)
    }
    expect(sql).toContain('revoke select on public.refunds, public.stock_unit, public.notification_log, public.telco_identities from anon;')
  })

  it('re-raises the structural errors first in every handler it writes', () => {
    const own = sql.replace(fnIn(sql, 'run_nightly', '$fn$'), '').replace(fnIn(sql, 'financing_ingest_core'), '')
    let n = 0
    for (const m of own.matchAll(/when others then/g)) {
      n++
      /* The block this handler belongs to: from its `exception` to here. */
      const block = own.slice(own.lastIndexOf('exception', m.index!), m.index!)
      expect(block, own.slice(m.index! - 160, m.index! + 40))
        .toMatch(/^exception\s+when sqlstate '42703' or sqlstate '42883' or sqlstate '42p01' or sqlstate '42804' or sqlstate '42702' then raise;/)
    }
    expect(n).toBeGreaterThan(1)
  })

  it('never writes ANY over a subquery, and keeps the init-plan rule', () => {
    expect(raw).not.toMatch(/any\s*\(\s*\(\s*select/i)
    const writers = ['run_retention', 'erase_customer', 'erase_customer_auth', 'decide_data_request', 'save_retention_policy',
      'save_financing_connection', 'financing_ingest_core', 'financing_mark_sent_core', 'log_event']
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
    expect(conds.length).toBeGreaterThan(40)
    for (const c of conds) {
      const code = c.replace(/'[^']*'/g, "''")
      for (const w of writers) expect(code, c).not.toContain(`${w}(`)
    }
  })
})
