// 20261205300000, checked without a database: ticket SLAs and escalations
// from the central ticketing system (spec 24).
import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const raw = readFileSync(new URL('20261205300000_ticket_sla_from_central_ticketing.sql', dir), 'utf8').replace(/\r\n/g, '\n')
const sql = raw.replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()

function fn(name: string): string {
  const at = sql.indexOf(`create or replace function public.${name}(`)
  expect(at, `${name} is not defined here`).toBeGreaterThanOrEqual(0)
  const end = sql.indexOf('$fn$;', at)
  return sql.slice(at, end > 0 ? end : undefined)
}

describe('ticket SLA migration', () => {
  it('is one transaction ending with the schema reload', () => {
    expect(sql.trimStart().startsWith('begin;')).toBe(true)
    expect(sql.trimEnd().endsWith('commit;')).toBe(true)
    expect(sql.match(/^begin;/gm)?.length).toBe(1)
    const notify = sql.lastIndexOf("notify pgrst, 'reload schema';")
    expect(notify).toBeGreaterThan(sql.lastIndexOf('<<chk>>'))
  })

  it('creates the tables idempotently, with RLS on each', () => {
    for (const t of ['ticketing_connection', 'ticket_escalation_matrix', 'ticket_sla', 'ticket_escalations', 'ticketing_outbox']) {
      expect(sql).toContain(`create table if not exists public.${t} (`)
      expect(sql).toContain(`alter table public.${t}`)
      expect(sql).toMatch(new RegExp(`alter table public\\.${t}\\s+enable row level security`))
    }
  })

  it('never stores a secret, only a hint', () => {
    const table = sql.slice(sql.indexOf('create table if not exists public.ticketing_connection'), sql.indexOf('create table if not exists public.ticket_escalation_matrix'))
    expect(table).toContain('secret_hint')
    expect(table).not.toMatch(/\b(secret|api_key|password|token)\s+text/)
    const save = fn('save_ticketing_connection')
    expect(save).toContain("v_hint := '…' || right(btrim(p_secret), 4)")
    expect(save).not.toMatch(/set[^;]*\bp_secret\b/)
  })

  it('defines every function security definer with search_path, and writes only for operator or scheduler', () => {
    for (const name of ['ingest_ticket_sla', 'estimate_ticket_sla', 'refresh_local_ticket_sla', 'request_ticket_escalation',
      'save_ticketing_connection', 'test_ticketing_connection', 'record_ticketing_sync_error']) {
      const body = fn(name)
      expect(body).toContain('security definer set search_path = public')
      expect(body).toContain('public.ticketing_writer()')
      expect(body).toContain("errcode = '42501'")
    }
    const demo = fn('demo_ticket_sla_sync')
    expect(demo).toContain("errcode = '42501'")
    expect(demo).toContain("'the demo sync runs in sandbox only.'")
    const writer = sql.slice(sql.indexOf('create or replace function public.ticketing_writer()'))
    expect(writer).toContain('public.is_scheduler()')
    expect(writer).toContain("public.current_persona(), '') = 'operator'")
  })

  it('revokes from public and anon and grants to authenticated; internals are not callable', () => {
    for (const sig of ['ingest_ticket_sla(jsonb)', 'estimate_ticket_sla(text)', 'refresh_local_ticket_sla(text)',
      'request_ticket_escalation(text, text)', 'save_ticketing_connection(text, text, text, text, text)',
      'test_ticketing_connection()', 'demo_ticket_sla_sync(text)']) {
      expect(sql).toContain(`revoke all on function public.${sig} from public, anon;`)
      expect(sql).toMatch(new RegExp(`grant execute on function public\\.${sig.replace(/[()]/g, '\\$&')} to authenticated`))
    }
    for (const sig of ['ticket_sla_estimate_core(text, timestamptz, integer)', 'ticket_sla_apply_estimate(text, timestamptz)',
      'ticketing_writer()', 'support_tickets_refresh_sla()']) {
      expect(sql).toContain(`revoke all on function public.${sig} from public, anon, authenticated;`)
    }
  })

  it('is idempotent on (external_key, updated_at) and refuses an older payload', () => {
    const ingest = fn('ingest_ticket_sla')
    expect(ingest).toContain("'result', 'stale'")
    expect(ingest).toContain("'result', 'unchanged'")
    expect(ingest).toContain('v_updated < cur.central_updated_at')
    expect(ingest).toContain('v_updated = cur.central_updated_at and cur.external_key is not distinct from v_key')
  })

  it('keeps a central row only while the connection is live; otherwise it goes back to the estimate', () => {
    const apply = fn('ticket_sla_apply_estimate')
    expect(apply).toContain("if cur.source = 'central' and public.ticketing_is_live()")
    /* A failed sync is not the official clock either (R3). */
    expect(apply).toContain("c.status = 'sync_failed'")
    expect(sql).toContain("'a central row stayed central after its sync failed'")
    /* The self-check claims its own request first, whatever else is queued (R1). */
    expect(sql).toContain("set requested_at = '-infinity' where o.id = v_oid;\n    perform public.claim_ticketing_outbox(1);")
    /* Ingest's own flag updates do not re-estimate the row it just wrote. */
    expect(fn('ingest_ticket_sla')).toContain("set_config('aventa.sla_ingesting', 'on', true)")
    expect(fn('support_tickets_refresh_sla')).toContain("current_setting('aventa.sla_ingesting', true)")
  })

  it('lets the integration claim and fail outbox requests, and expires unconfirmed ones', () => {
    for (const name of ['claim_ticketing_outbox', 'fail_ticketing_outbox']) {
      const body = fn(name)
      expect(body).toContain('public.ticketing_writer()')
      expect(body).toContain("errcode = '42501'")
    }
    expect(fn('claim_ticketing_outbox')).toContain('for update skip locked')
    expect(sql).toContain('grant execute on function public.claim_ticketing_outbox(integer) to authenticated, service_role;')
    expect(fn('request_ticket_escalation')).toContain("o.requested_at < now() - interval '30 minutes'")
  })

  it('refuses a reused key, a future time and content feedback on ingest', () => {
    const ingest = fn('ingest_ticket_sla')
    expect(ingest).toContain("v_updated > now() + interval '5 minutes'")
    expect(ingest).toContain('is already linked to another marketplace ticket')
    expect(ingest).toContain("v_cat is not distinct from 'content feedback'")
  })

  it('labels demo data as a demo and runs it on open tickets only', () => {
    const demo = fn('demo_ticket_sla_sync')
    expect(demo).toContain("v_sys := 'demo (sandbox)'")
    expect(demo).toContain("'the demo sync runs on open tickets only.'")
    expect(demo).not.toMatch(/'at', now\(\)/)
  })

  it('escalates through the outbox when live and locally otherwise', () => {
    const rq = fn('request_ticket_escalation')
    expect(rq).toContain('if public.ticketing_is_live() then')
    expect(rq).toContain('insert into public.ticketing_outbox')
    expect(rq).toContain("'manual', v_by, 'local_estimate'")
  })

  it('goes live only after a passing test', () => {
    const save = fn('save_ticketing_connection')
    expect(save).toContain("if v_mode = 'live' and (v_change or c.last_test_ok is distinct from true) then")
  })

  it('gives requesters a narrow view without names or clock internals', () => {
    const at = sql.indexOf('create or replace view public.ticket_sla_requester with (security_barrier = true) as')
    expect(at).toBeGreaterThan(0)
    const view = sql.slice(at, sql.indexOf(';', at))
    for (const col of ['escalated_to', 'next_escalation_to', 'escalation_level', 'elapsed_mins', 'external_key']) {
      expect(view).not.toContain(col)
    }
    expect(view).toContain('public.current_account_id()')
    expect(view).toContain('auth.uid()')
    expect(view).toContain('public.current_partner_id()')
    expect(sql).toContain('revoke all on public.ticket_sla_requester from public, anon;')
  })

  it('seeds a default matrix and no live connection', () => {
    expect(sql).toContain("('p1', 1, 50, 'team lead'), ('p1', 2, 100, 'service manager'), ('p1', 3, 150, 'head of support')")
    expect(sql).toMatch(/insert into public\.ticketing_connection \(id, mode, status\)\s+select 1, 'sandbox', 'not_configured'/)
  })

  it('follows the house rules for plpgsql', () => {
    expect(sql).not.toMatch(/\bfor\s+[a-z_]+\.[a-z_]+\s+in\b/)
    expect(sql).not.toMatch(/\bif\b[^;]*\bthen\s+case\b/)
    const dos = sql.match(/do \$\$\n<<[a-z]+>>/g) ?? []
    expect(dos.length).toBe(2)
  })

  it('self-checks last, as the scheduler, rolled back', () => {
    const chk = sql.slice(sql.indexOf('<<chk>>'))
    expect(chk.indexOf('if not public.is_scheduler() then')).toBeLessThan(chk.indexOf('to_regclass'))
    expect(chk).toContain("errcode = 'zz999'")
    expect(chk).toContain("exception when sqlstate 'zz999'")
    expect(chk).toContain('set local role authenticated')
    expect(chk).toContain('reset role')
    expect(chk).toContain("set_config('request.jwt.claims'")
    expect(chk).toContain("'stale'")
    expect(chk).toContain("'unchanged'")
    expect(chk).toContain('raise notice')
    expect(chk).not.toMatch(/now\(\)/)
    /* Scoping for each requester kind, skipped by name when there is none. */
    for (const who of ['shopper', 'business', 'seller']) expect(chk).toContain(`no ${who === 'business' ? 'business user' : who === 'seller' ? 'seller user' : 'shopper'} with a service ticket`)
    /* Central assertions run with the connection live. */
    expect(chk.indexOf("set mode = 'live'")).toBeLessThan(chk.indexOf("'unchanged'"))
  })
})
