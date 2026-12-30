// 20261230100000, checked without a database: the demo catches up with
// December. Data only (no function, trigger, policy or grant); payments only
// through start_payment and the sandbox; every sign-in cleared after its call;
// no live send; a read-only self-check last.
import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'

const raw = readFileSync(
  new URL('../../supabase/migrations/20261230100000_the_demo_catches_up_with_december.sql', import.meta.url),
  'utf8',
).replace(/\r\n/g, '\n')
const code = raw.replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()

describe('the demo catches up with December, as a migration', () => {
  it('is one transaction that checks itself last, reading only', () => {
    expect(code.trim().startsWith('begin;')).toBe(true)
    expect(code.trim().endsWith('commit;')).toBe(true)
    const last = code.slice(code.lastIndexOf('do $$'))
    expect(last).toContain('<<zz>>')
    expect(last).not.toMatch(/\b(insert into|update public\.|delete from)\b/)
    expect(last).not.toMatch(/perform public\./)
    expect(last).toContain("has_table_privilege('anon', 'public.payment_events', 'select')")
    expect(last).toContain("has_function_privilege('anon', 'public.start_payment(text,text,text,numeric,numeric)', 'execute')")
    expect(last).toContain("has_table_privilege('anon', 'public.notification_log', 'select')")
  })

  it('changes no function, trigger, policy or grant', () => {
    expect(code).not.toMatch(/create (or replace )?(function|trigger|policy|view)\b/)
    expect(code).not.toMatch(/\b(grant|revoke)\b[^;]*\bon\b/)
    expect(code).not.toMatch(/\b(alter|drop) (table|function|trigger|policy)\b/)
    expect(code).not.toMatch(/disable trigger/)
  })

  it('never writes a payment attempt, a payment event or a card token directly', () => {
    expect(code).not.toMatch(/insert into public\.(payment_attempts|payment_events|consumer_payment_tokens)\b/)
    expect(code).not.toMatch(/insert into public\.consumer_payment_methods\b/)
    expect(code).toContain("public.start_payment('order', v_pay, s.method, v_amt, null)")
    expect(code).toContain("public.payment_sandbox_simulate(v_pa ->> 'id', s.outcome, null)")
    expect(code).toContain("public.settle_payment_attempt(v_pa ->> 'id', 'cancelled'")
    expect(code).toContain("public.start_payment('invoice', v_inv.id, 'card'")
    expect(code).toContain("public.start_payment('topup', t.wallet, t.method, t.amount, t.amount)")
    expect(code).toContain("public.payment_sandbox_tokenise(c.brand, c.last4, c.m, c.y)")
  })

  it('writes a basket as checkout does: awaiting payment, no account, lines priced by the triggers', () => {
    const at = code.indexOf('<<a1e>>')
    const block = code.slice(at, code.indexOf('end a1e $$;', at))
    expect(block).toMatch(/insert into public\.orders[\s\S]*'awaiting_payment', 0, 0, 0, 0/)
    expect(block).not.toMatch(/account_id/)
    const items = block.indexOf('insert into public.order_items')
    const start = block.indexOf('public.start_payment(')
    const part = block.indexOf('insert into public.order_part')
    expect(items).toBeGreaterThan(0)
    expect(start).toBeGreaterThan(items)
    expect(part).toBeGreaterThan(start)
    expect(raw).toMatch(/'failed', null/)
    expect(raw).toMatch(/'cancelled', null/)
  })

  it('uses only the public test card numbers', () => {
    const fours = [...raw.matchAll(/'(\d{4})'/g)].map(m => m[1]).filter(d => /^4[24]4[24]$/.test(d))
    expect(new Set(fours)).toEqual(new Set(['4242', '4444']))
    /* Nothing card-shaped: the only long digit runs are migration ids. */
    const long = [...raw.matchAll(/\b\d{12,19}\b/g)].map(m => m[0]).filter(d => !/^20\d{12}$/.test(d))
    expect(long).toEqual([])
  })

  it('clears every sign-in it sets', () => {
    const sets = (code.match(/set_config\('request\.jwt\.claims', json_build_object/g) ?? []).length
    const clears = (code.match(/set_config\('request\.jwt\.claims', null, true\)/g) ?? []).length
    expect(sets).toBeGreaterThan(20)
    expect(clears).toBeGreaterThanOrEqual(sets)
    for (const block of code.split('do $$').slice(1)) {
      if (block.includes("json_build_object('sub'")) expect(block).toContain("set_config('request.jwt.claims', null, true)")
    }
  })

  it('sends nothing live: no Vault secret, no listener, no channel change, nothing re-queued', () => {
    expect(code).not.toMatch(/vault\.create_secret/)
    expect(code).not.toMatch(/tmf_register_hub\(/)
    expect(code).not.toMatch(/insert into public\.tmf_(hubs|outbox)/)
    expect(code).not.toMatch(/channel_integration/)
    expect(code).not.toMatch(/(update|insert into) public\.(operator_channels|notification_log|notify_settings|payment_settings)\b/)
    expect(code).toContain("where x.sandbox and oc.mode = 'sandbox'")
    expect(code).toContain('public.notify_sandbox_run(l.id)')
  })

  it('reports the Kenyan renewals through report_renewal as the vendor (B-1)', () => {
    const at = code.indexOf('<<a1d>>')
    const block = code.slice(at, code.indexOf('end a1d $$;', at))
    expect(block).toContain("'sub-ke-770781', 'sub-ke-771744', 'sub-ke-450121', 'sub-ke-770920'")
    expect(block).toContain("pr.persona = 'partner' and pr.partner_id = s.vendor")
    expect(block).toContain('perform public.report_renewal(s.ref, v_due,')
    expect(block).not.toMatch(/update public\.subscriptions/)
  })

  it('adds reminder steps on the dated events, on and in-app, with a template each (B-3)', () => {
    for (const id of ['nrs-b-inv-due-m3', 'nrs-b-inv-due-0', 'nrs-b-inv-due-p7', 'nrs-c-sub-renew-m7',
      'nrs-b-sub-renew-m7', 'nrs-b-quote-expiry-m2', 'nrs-b-agreement-notice-m14']) {
      expect(code).toContain(`'${id}'`)
    }
    expect(code).toMatch(/insert into public\.notification_rule_steps[\s\S]*array\['inapp'\], true/)
    expect(code).toMatch(/insert into public\.notification_rules[\s\S]*array\['inapp'\], 'every time'/)
    expect(code).not.toMatch(/nrs-[cb]-bsk-clearing-m[17]'\) and not s\.enabled/)
  })

  it('moves statements through their guards: approved before paid, the disputed and open ones left', () => {
    const at = code.indexOf('<<a12>>')
    const block = code.slice(at, code.indexOf('end a12 $$;', at))
    expect(block).toContain("not coalesce(st.disputed, false)")
    expect(block).toContain("st.status in ('pending', 'approved')")
    expect(block.indexOf("set status = 'approved'")).toBeLessThan(block.indexOf("set status = 'paid'"))
    expect(block).toContain("x.status = 'approved'")
  })

  it('is re-runnable: fixed ids and guards on every insert', () => {
    expect(code).toMatch(/insert into public\.notification_rules[\s\S]*?on conflict \(id\) do nothing;/)
    expect(code).toMatch(/insert into public\.notification_step_templates[\s\S]*?on conflict \(step_id, kind_id\) do nothing;/)
    expect(code).toContain("continue when exists (select 1 from public.payment_attempts pa where pa.reference = v_pay)")
    expect(code).toContain("where not exists (select 1 from public.support_tickets t where t.id = v.id)")
  })

  it('re-raises a real SQL mistake in every handler instead of turning it into a NOTICE', () => {
    const reraise = "when sqlstate '42703' or sqlstate '42883' or sqlstate '42p01' or sqlstate '42804' or sqlstate '42702' then raise;"
    let at = code.indexOf('when others')
    let n = 0
    while (at >= 0) {
      const handler = code.lastIndexOf('exception', at)
      const between = code.slice(handler, at).replace(/\s+/g, ' ')
      expect(between, `the handler at ${at} does not re-raise schema errors first`).toContain(reraise)
      n++
      at = code.indexOf('when others', at + 1)
    }
    expect(n).toBeGreaterThan(20)
  })

  it('keeps the rows the integration tests rely on', () => {
    for (const id of ['rfn-3222', 'rfn-3241']) expect(code).not.toMatch(new RegExp(`\\('${id}', '(approve|decline|partial)'`))
    for (const id of ['dsp-2213', 'dsp-2214']) expect(code).not.toMatch(new RegExp(`\\('${id}', '`))
    expect(code).not.toMatch(/'req-55(12|14|21)'/)
    expect(code).not.toMatch(/raised_on = date '2026-12-28'/)
  })

  it('never decides a requisition as postgres', () => {
    const at = code.indexOf('<<a1g>>')
    const block = code.slice(at, code.indexOf('end a1g $$;', at))
    const approve = block.indexOf("set state = 'approved'")
    const signIn = block.lastIndexOf("json_build_object('sub', v_auid", approve)
    expect(signIn).toBeGreaterThan(0)
    expect(block.slice(signIn, approve)).not.toContain('null, true)')
    expect(block).not.toMatch(/decided_by = /)
  })

  it('never writes ANY over a subquery', () => {
    expect(code).not.toMatch(/=\s*any\s*\(\s*\(\s*select/)
  })
})
