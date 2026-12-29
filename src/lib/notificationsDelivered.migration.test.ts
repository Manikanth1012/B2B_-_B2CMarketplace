// 20261224100000, checked without a database (spec 37, phase 1): one
// transaction that checks itself last; the two senders and the night are not
// in the file; the bridge matches the exact wording both senders write; the
// replaced functions are their latest copies with only the stated changes;
// no ANY over a subquery; the init-plan rule; no personal column on the log
// but the hash and the hint.
import { describe, it, expect } from 'vitest'
import { readFileSync, readdirSync } from 'node:fs'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const FILE = '20261224100000_notifications_are_delivered.sql'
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
function latestBefore(name: string, quote = '$$'): { file: string; body: string } {
  const files = readdirSync(dir).filter(f => f.endsWith('.sql') && f < FILE).sort().reverse()
  for (const f of files) {
    const body = fnIn(strip(read(f)), name, quote)
    if (body) return { file: f, body }
  }
  throw new Error(`no earlier definition of ${name}`)
}
const norm = (s: string) => s.replace(/\s+/g, ' ').trim()

describe('notifications are delivered, as a migration', () => {
  it('sorts after the latest migration it was built on', () => {
    const files = readdirSync(dir).filter(f => f.endsWith('.sql')).sort()
    expect(files.indexOf(FILE)).toBeGreaterThan(files.indexOf('20261220200000_device_financing.sql'))
  })

  it('is one transaction that checks itself last, rolled back with ZZ999, and reloads the API', () => {
    expect(sql.trim().startsWith('begin;')).toBe(true)
    expect(sql.match(/^begin;$/gm)?.length).toBe(1)
    expect(sql.match(/^commit;$/gm)?.length).toBe(1)
    expect(sql).toMatch(/notify pgrst, 'reload schema';\s*commit;\s*$/)
    const last = sql.slice(sql.lastIndexOf('<<chk>>'))
    expect(last).toContain("raise exception using errcode = 'zz999'")
    expect(last).toContain("exception when sqlstate 'zz999' then")
    expect(last.match(/raise notice 'spec 37 self-check:/g)!.length).toBeGreaterThanOrEqual(5)
  })

  it('does not copy enquiry_send, run_reminders, guard_ticket or run_nightly', () => {
    for (const f of ['enquiry_send', 'run_reminders', 'guard_ticket', 'run_nightly']) expect(fnIn(sql, f)).toBeNull()
    expect(sql).toMatch(/md5\(pg_get_functiondef/)
  })

  it('bridges exactly the wording both senders write', () => {
    const enquiry = latestBefore('enquiry_send')
    const reminders = latestBefore('run_reminders')
    expect(reminders.file).toBe('20261214200000_notification_placeholders.sql')
    expect(enquiry.body).toContain("'no gateway is connected for ' || k")
    expect(reminders.body).toContain("'no gateway is connected for ' || v_k")
    expect(raw).toContain("new.detail = 'No gateway is connected for ' || new.kind_id")
    expect(latestBefore('protection_send').body).toContain("'no gateway is connected for ' || v_k")
  })

  it('defines every function a LANGUAGE sql function or a view calls before it (42883 otherwise)', () => {
    const earlier = readdirSync(dir).filter(f => f.endsWith('.sql') && f < FILE).map(f => strip(read(f))).join(' ')
    const defined = (c: string, at: number) => {
      const i = sql.search(new RegExp('create or replace function public[.]' + c + '[(]'))
      return (i >= 0 && i < at) || new RegExp('function (public[.])?' + c + '[(]').test(earlier)
    }
    const tables = new Set(['operator_audit_log'])
    const bad: string[] = []
    for (const m of sql.matchAll(/create or replace function public\.(\w+)\(/g)) {
      const open = sql.indexOf('$$', m.index!), close = sql.indexOf('$$', open + 2)
      if (!/language sql/.test(sql.slice(m.index!, open))) continue
      for (const c of new Set([...sql.slice(open, close).matchAll(/public\.(\w+)\s*\(/g)].map(x => x[1])))
        if (!tables.has(c) && !defined(c, m.index!)) bad.push(`${m[1]} -> ${c}`)
    }
    for (const v of sql.matchAll(/create or replace view public\.(\w+)[\s\S]*?;\n/g))
      for (const c of new Set([...v[0].matchAll(/public\.(\w+)\s*\(/g)].map(x => x[1])))
        if (!defined(c, v.index!)) bad.push(`${v[1]} -> ${c}`)
    expect(bad).toEqual([])
  })

  it('revokes every new or replaced function from public and anon', () => {
    const missing = [...sql.matchAll(/create or replace function public\.(\w+)\(/g)].map(m => m[1])
      .filter(n => !new RegExp('revoke all on function public[.]' + n + '[(][^)]*[)]\\s+from public, anon').test(sql))
    expect(missing).toEqual([])
  })

  it('takes direct writes on the integration record away from the API, and guards verified and consent', () => {
    expect(sql).toContain('revoke insert, update, delete on public.channel_integration from authenticated, anon;')
    expect(sql).toMatch(/create trigger channel_integration_verified_guard\s+before insert or update on public.channel_integration/)
    expect(sql).toMatch(/create trigger notification_preferences_consent_guard\s+before insert or update on public.notification_preferences/)
    expect(fnIn(sql, 'save_my_marketing_consent')).toContain("set_config('aventa.notify_consent', 'on', true)")
    expect(fnIn(sql, 'notify_mark_ping')).toContain("set_config('aventa.notify_verify', 'on', true)")
    expect(fnIn(sql, 'notify_due_core')).toContain('least(greatest(coalesce(p_limit, 25), 1), 25)')
    expect(fnIn(sql, 'notify_due_core')).toContain('oc.enabled')
    expect(fnIn(sql, 'notify_mark_sent_core')).toContain('p_error := public.notify_scrub(p_error);')
  })

  it('resends on Retry now, keys each send, and lets a signed-in caller see the guards own refusal (fix round 2)', () => {
    const retry = fnIn(sql, 'retry_notification')!
    expect(retry).toContain('provider_message_id = null, provider_status = null, dispatched_at = null')
    const payload = fnIn(sql, 'notify_payload_core')!
    expect(payload).toContain("'idempotency_key', l.id || ':' || v_try")
    expect(payload).not.toContain("'provider_message_id'")
    for (const g of ['guard_channel_verified', 'guard_preference_consent']) {
      const body = fnIn(sql, g)!
      expect(body).not.toContain('is_scheduler()')
      expect(body).toContain("session_user::text in ('postgres', 'supabase_admin')")
    }
    expect(fnIn(sql, 'test_channel')).toContain("ch.adapter in ('route_mobile', 'meta_whatsapp') and not public.notify_endpoint_ok")
  })

  it('routes in a BEFORE INSERT trigger that sorts before the pricing trigger and never raises', () => {
    expect(sql).toMatch(/create trigger notification_route\s+before insert on public\.notification_log/)
    expect('notification_route' < 'z_price_notification').toBe(true)
    const route = fnIn(sql, 'notification_route')!
    expect(route).toContain('exception when others then')
    expect(route).toContain("new.detail := left('not routed: ' || sqlerrm, 500)")
    expect(route.slice(route.indexOf('exception when others'))).not.toMatch(/\braise\b/)
  })

  it('replaces channel_configured, test_channel and z_price_notification from their latest copies, as stated', () => {
    expect(latestBefore('test_channel').file).toBe('20260807120000_every_message_ever_sent_went_to_india.sql')
    expect(latestBefore('channel_configured').file).toBe('20260807110000_a_gateway_named_route_mobile_and_nothing_behind_the_name.sql')
    const was = latestBefore('z_price_notification').body
    const now = fnIn(sql, 'z_price_notification')!
    /* The original's body is all still there, around the two stated changes. */
    for (const part of ["new.destination := coalesce(new.destination,", "q := public.channel_cost(new.channel_id, new.destination, length(coalesce(new.body, '')));"]) {
      expect(norm(was)).toContain(norm(part))
      expect(norm(now)).toContain(norm(part))
    }
    expect(now).toContain('notify_sms_segments')
    expect(now).toContain("tg_op = 'update'")
    const tc = fnIn(sql, 'test_channel')!
    expect(tc).toContain("errcode = '42501'")
    expect(tc).toContain('notify_secret_present')
    expect(tc).not.toContain('secret_hash')
    expect(fnIn(sql, 'set_channel_secret')).not.toContain('secret_hash =')
  })

  it('never writes = any over a subquery, and keeps writing calls out of IF conditions', () => {
    expect(sql).not.toMatch(/any \(\(select/)
    const writers = ['notify_mark_sent', 'notify_mark_sent_core', 'notify_ingest_receipt', 'notify_ingest_receipt_core', 'notify_sandbox_run',
                     'notify_tick', 'notify_test_send', 'save_notify_mode', 'notify_due_core', 'pg_temp.zz37_tick']
    for (const line of sql.split('\n').filter(l => /^\s*(if|elsif)\b/.test(l))) {
      for (const w of writers) expect(line.includes(w + '(')).toBe(false)
    }
  })

  it('adds no personal column to the log but the hash and the hint, and tags the recipient', () => {
    const block = sql.slice(sql.indexOf('alter table public.notification_log\n  add column'), sql.indexOf('alter table public.notification_log drop constraint if exists notification_log_state_check'))
    const cols = [...block.matchAll(/add column if not exists (\w+)/g)].map(m => m[1])
    expect(cols).toContain('address_hash')
    expect(cols).toContain('address_hint')
    expect(cols.filter(c => /address|phone|email|msisdn|recipient/.test(c))).toEqual(['address_hash', 'address_hint'])
    expect(sql).toContain("('notification_log', 'recipient', 'pi', 'free_text', 'redact'")
    expect(sql).toContain("select public.pii_build_view('notification_log');")
    expect(sql).toContain('revoke select on public.notification_log from anon;')
  })

  it('reads addresses through the protected views only, and never selects * from the log', () => {
    const raw2 = fnIn(sql, 'notify_address_raw')!
    for (const v of ['consumer_profile_protected', 'enterprise_users_protected', 'partner_contacts_protected', 'partners_protected']) expect(raw2).toContain(v)
    expect(raw2).not.toMatch(/from public\.(consumer_profile|enterprise_users|partner_contacts|partners) \w+ where[^;]*(msisdn|email|phone|value)/)
    expect(sql).not.toMatch(/select \* (into \w+ )?from public\.notification_log\b/)
  })

  it('grants the service-only functions to service_role only, and schedules the tick', () => {
    for (const f of ['notify_outbound_payload(text)', 'notify_secret(text)', 'notify_tick()', 'notify_ingest_receipt(text, jsonb)']) {
      expect(sql).toContain(`revoke all on function public.${f} from public, anon, authenticated;`)
    }
    expect(sql).toContain("perform cron.schedule('notify-tick', '* * * * *', 'select public.notify_tick()');")
    expect(sql).toContain("perform cron.unschedule('notify-tick');")
  })

  it('seeds the spec values: sandbox gateways, quiet hours, keywords, classes', () => {
    for (const id of ['ch-sbx-email', 'ch-sbx-sms', 'ch-sbx-push', 'ch-sbx-whatsapp']) expect(sql).toContain(`'${id}'`)
    expect(raw).toContain("('IN', '21:00', '09:00'), ('AE', '21:00', '08:00'), ('KE', '20:00', '08:00')")
    for (const w of ['STOP', 'STOPALL', 'UNSUBSCRIBE', 'CANCEL', 'END', 'QUIT', 'START', 'UNSTOP', 'HELP', 'ROKO', 'SIMAMA', 'إيقاف']) expect(raw).toContain(`'${w}'`)
    expect(raw).toContain("'payment.failed', 'order.failed', 'invoice.due', 'sub.renewing', 'sub.pricechange'")
    expect(raw).toContain("'digest.weekly', 'basket.abandoned'")
    expect(raw).toContain("'Sandbox: number not reachable'")
  })
})
