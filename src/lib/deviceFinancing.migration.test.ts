// 20261220200000, checked without a database (spec 36): one transaction that
// checks itself last; the replaced functions are their latest copies with
// only the stated changes; the settlement side is not in the file; no ANY
// over a subquery; the init-plan rule; no personal column in the outbox.
import { describe, it, expect } from 'vitest'
import { readFileSync, readdirSync } from 'node:fs'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const FILE = '20261220200000_device_financing.sql'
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
function latestBefore(name: string, quote = '$$'): { file: string; body: string } {
  const files = readdirSync(dir).filter(f => f.endsWith('.sql') && f < FILE).sort().reverse()
  for (const f of files) {
    const body = fnIn(strip(read(f)), name, quote)
    if (body) return { file: f, body }
  }
  throw new Error(`no earlier definition of ${name}`)
}
const norm = (s: string) => s.replace(/<<\w+>>/g, '').replace(/\bend \w+ \$(function)?\$;/g, m => m.replace(/end \w+ /, 'end ')).replace(/public\./g, '').replace(/\s+/g, ' ').trim()

describe('device financing, as a migration', () => {
  it('sorts after the latest migration on main', () => {
    const files = readdirSync(dir).filter(f => f.endsWith('.sql')).sort()
    expect(files.indexOf(FILE)).toBeGreaterThan(files.indexOf('20261220100000_reverse_charge_and_exempt_in_the_ledger.sql'))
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
    /* On live data it notices and skips: every setup failure says so and rolls back. */
    expect(last.match(/raise notice 'spec 36 self-check:/g)!.length).toBeGreaterThan(10)
  })

  it('copies settle_payment_attempt into a core without the caller check, and keeps the public signature', () => {
    const was = latestBefore('settle_payment_attempt', '$function$')
    expect(was.file).toBe('20261128100000_followups_for_specs_13_14_17.sql')
    const core = fnIn(sql, 'settle_payment_attempt_core', '$function$')!
    const expected = was.body
      .replace('create or replace function public.settle_payment_attempt(', 'create or replace function public.settle_payment_attempt_core(')
      .replace("if not mine then\n    raise exception 'that payment is not yours.';\n  end if;\n\n", '')
    expect(norm(core)).toBe(norm(expected))
    const pub = fnIn(sql, 'settle_payment_attempt', '$function$')!
    expect(pub).toContain("raise exception 'that payment is not yours.';")
    expect(pub).toContain("if m.kind = 'financing' and p_outcome = 'succeeded' and a.state = 'initiated' then")
    expect(pub).toContain('v_res := public.settle_payment_attempt_core(')
    expect(sql).toContain('grant execute on function public.settle_payment_attempt(text,text,text,text,text,integer,numeric,text)\n  to authenticated;')
    expect(sql).toMatch(/revoke all on function public\.settle_payment_attempt_core\(text,text,text,text,text,integer,numeric,text\)\s+from public, anon, authenticated;/)
  })

  it('copies expire_stale_payments, expiring applications past their hold and skipping those inside it', () => {
    const was = latestBefore('expire_stale_payments')
    expect(was.file).toBe('20260806030000_two_things_the_second_customer_found.sql')
    const now = fnIn(sql, 'expire_stale_payments')!
    /* Added: two declarations, the loop that expires applications past their
       hold, and the skip for one still inside it. Nothing else. */
    const decl = '\n  v_fa      record;\n  v_x       text;'
    const loop = now.slice(now.indexOf('  for v_fa in'), now.indexOf('  end loop;') + '  end loop;'.length)
    const skip = `\n       and not exists (select 1 from public.financing_applications fa
                        where fa.attempt_id = payment_attempts.id
                          and fa.state in ('submitted', 'pending', 'referred', 'approved')
                          and fa.hold_until > now())`
    expect(now).toContain(decl)
    expect(now).toContain(skip)
    expect(loop).toContain('fa.hold_until <= now()')
    expect(loop).toContain('v_x := public.financing_expire_application(v_fa.id);')
    expect(loop).toContain('exception when others then')
    expect(norm(now.replace(decl, '').replace(loop, '').replace(skip, ''))).toBe(norm(was.body))
  })

  it('gives every fixture order the NOT NULL columns, and lets the fixtures raise', () => {
    const inserts = [...sql.matchAll(/insert into public\.orders\s*\(([^)]*)\)/g)].map(m => m[1])
    expect(inserts.length).toBeGreaterThan(0)
    for (const cols of inserts) for (const c of ['order_ref', 'currency', 'market', 'tax_rate']) expect(cols, c).toContain(c)
    const last = sql.slice(sql.lastIndexOf('<<chk>>'))
    expect(last).not.toContain('could not build')
    expect(last).not.toContain('could not make a zz')
    expect(last).not.toMatch(/:= public\.expire_stale_payments\(\)/)
    expect(last).not.toMatch(/:= public\.run_financing\(/)
  })

  it('copies run_nightly with financing just before settlements, fourteen jobs', () => {
    const was = latestBefore('run_nightly')
    expect(was.file).toBe('20261219100000_usage_billing.sql')
    const now = fnIn(sql, 'run_nightly')!
    const expected = was.body
      .replace("'risk', 'settlements']", "'risk', 'financing', 'settlements']")
      .replace("        when 'settlements'", "        when 'financing'                then public.run_financing(p_as_of)\n        when 'settlements'")
    expect(norm(now)).toBe(norm(expected))
    const jobs = now.match(/foreach j in array array\[([^\]]+)\]/)![1].split(',').map(s => s.trim().replace(/'/g, ''))
    expect(jobs).toHaveLength(14)
    expect(jobs.indexOf('financing')).toBe(jobs.indexOf('settlements') - 1)
  })

  it('leaves the settlement side alone and compares it by digest', () => {
    for (const f of ['post_settlement_line', 'settlement_write_items', 'run_settlements_core', 'score_order']) {
      expect(fnIn(sql, f), f).toBeNull()
    }
    expect(sql).toContain("p.proname in ('post_settlement_line', 'settlement_write_items', 'run_settlements_core')")
  })

  it('never writes ANY over a subquery, and references no dropped table', () => {
    expect(raw).not.toMatch(/any\s*\(\s*\(\s*select/i)
    expect(sql).not.toContain('consumer_tickets')
  })

  it('keeps the init-plan rule: no IF calls a writing function beside a subquery', () => {
    const writers = ['financing_apply', 'financing_accept_offer', 'financing_ingest_event', 'financing_ingest_core',
      'financing_sandbox_run', 'simulate_financing_decision', 'record_financing_payout', 'financing_record_payout_core',
      'accept_payout_difference', 'financing_accept_difference_core', 'post_financing_entry', 'run_financing',
      'expire_stale_payments', 'settle_payment_attempt', 'financing_mark_sent', 'financing_move_application', 'financing_move_plan']
    /* Each IF or ELSIF condition, from its keyword at the start of a line to
       the THEN that ends a line. */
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
    expect(conds.length).toBeGreaterThan(100)
    for (const c of conds) {
      const writes = writers.some(w => new RegExp(`\\b${w}\\(`).test(c))
      if (writes) expect(c, c.slice(0, 120)).not.toMatch(/\(\s*select\b/)
    }
  })

  it('keeps no personal column in the outbox, and builds the payload at send time from the protected views', () => {
    const t = sql.slice(sql.indexOf('create table if not exists public.financing_outbox'), sql.indexOf('create unique index if not exists financing_outbox_once'))
    for (const c of ['name', 'email', 'msisdn', 'mobile', 'phone', 'address', 'city', 'dob', 'payload', 'body']) {
      expect(t, c).not.toMatch(new RegExp(`\\n\\s+${c}\\s`))
    }
    const payload = fnIn(sql, 'financing_outbound_payload')!
    expect(payload).toContain('from public.consumer_profile_protected cp')
    expect(payload).toContain('from public.orders_protected op2')
    expect(payload).not.toMatch(/from public\.consumer_profile\s/)
  })

  it('tags the decision as personal data and builds the protected view', () => {
    expect(sql).toContain("('financing_applications', 'decision_reason',       'pii', 'free_text', 'redact',")
    expect(sql).toContain("('financing_applications', 'provider_customer_ref', 'pi',  'free_text', 'hash',")
    expect(sql).toContain("select public.pii_build_view('financing_applications');")
  })

  it('gives the webhook and the dispatcher their functions only to the service role, and anon nothing', () => {
    for (const f of ['financing_ingest_event(text, text, jsonb)', 'financing_outbound_payload(uuid)', 'financing_mark_sent(uuid, boolean, integer, text, jsonb)', 'financing_due_calls(integer)', 'financing_secret(text)']) {
      expect(sql, f).toContain(`grant execute on function public.${f} to service_role;`)
    }
    expect(sql).not.toMatch(/grant execute on function [^;]* to anon/)
    expect(sql).not.toMatch(/grant (select|insert|update|delete)[^;]* to anon/)
  })

  it('seeds a risk rule on device_plan scored like o-carrier-emi, and the signal\'s example', () => {
    expect(sql).toContain("'custom', 'payment_method', 'in', '[\"device_plan\"]'::jsonb")
    expect(sql).toContain("set hint = s.hint || ', device_plan'")
  })

  it('holds stock during a referral and gives it back', () => {
    expect(fnIn(sql, 'financing_move_application')).toContain('v_n := public.financing_hold_stock(v_a.id);')
    expect(fnIn(sql, 'financing_release_stock')).toContain("set state = 'in_stock', hold_reason = null, order_id = null")
  })
})
