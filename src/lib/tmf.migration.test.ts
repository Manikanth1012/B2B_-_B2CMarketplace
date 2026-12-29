// 20261222100000, checked without a database: TM Forum Open APIs (spec 34).
import { describe, it, expect } from 'vitest'
import { readFileSync, readdirSync } from 'node:fs'
import { LIFECYCLE, QUOTE_STATE, PATCH_STATUS, RETRY_MINUTES, HUB_FILTERS } from './tmf'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const FILE = '20261222100000_tmf_open_apis.sql'
const read = (name: string) => readFileSync(new URL(name, dir), 'utf8').replace(/\r\n/g, '\n')
const raw = read(FILE)
const strip = (s: string) => s.replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()
const sql = strip(raw)

function fnIn(text: string, name: string): string | null {
  const m = new RegExp(`create (or replace )?function (public\\.)?${name}\\(`).exec(text)
  if (!m) return null
  const open = text.indexOf('$', m.index + m[0].length)
  const tag = text.slice(open, text.indexOf('$', open + 1) + 1)
  const close = text.indexOf(tag, open + tag.length)
  return text.slice(m.index, close + tag.length)
}
const fn = (name: string) => {
  const f = fnIn(sql, name)
  expect(f, `${name} is not defined`).not.toBeNull()
  return f!.replace(/[ 	]+/g, ' ')
}

function previous(name: string): { file: string; body: string } {
  const files = readdirSync(dir).filter(f => f.endsWith('.sql') && f < FILE).sort().reverse()
  for (const f of files) {
    const body = fnIn(strip(read(f)), name)
    if (body) return { file: f, body }
  }
  throw new Error(`no earlier definition of ${name}`)
}

describe('the migration', () => {
  it('is one transaction ending in notify pgrst', () => {
    expect(sql.trim().startsWith('begin;')).toBe(true)
    expect(sql.trim().endsWith('commit;')).toBe(true)
    expect((sql.match(/^begin;$/gm) ?? []).length).toBe(1)
    expect((sql.match(/^commit;$/gm) ?? []).length).toBe(1)
    expect(sql).toContain("notify pgrst, 'reload schema';")
  })

  it('is idempotent: if not exists, or replace, drop before create', () => {
    for (const m of sql.matchAll(/create table (\S+)/g)) expect(m[1], 'create table').toBe('if')
    for (const m of sql.matchAll(/create (?:unique )?index (\S+)/g)) expect(m[1]).toBe('if')
    for (const m of sql.matchAll(/create sequence (\S+)/g)) expect(m[1]).toBe('if')
    for (const m of sql.matchAll(/create policy (\w+) on ([\w.]+)/g)) {
      expect(sql, `policy ${m[1]}`).toContain(`drop policy if exists ${m[1]} on ${m[2]}`)
    }
    for (const m of sql.matchAll(/create trigger (\w+)\s+(?:after|before)[^;]*? on ([\w.]+)/g)) {
      expect(sql, `trigger ${m[1]}`).toContain(`drop trigger if exists ${m[1]} on ${m[2]}`)
    }
    for (const m of sql.matchAll(/add constraint (\w+)/g)) expect(sql).toContain(`drop constraint if exists ${m[1]}`)
    expect(sql).not.toMatch(/create function /)
    expect(sql).not.toMatch(/create view /)
  })

  it('has its preflight, naming what to apply first', () => {
    for (const thing of ['applications_protected', 'partners_protected', 'onboarding_requirement_versions', 'partner_category_plans', 'vault.create_secret']) {
      expect(raw).toContain(thing)
    }
    expect(raw).toMatch(/apply … first/)
  })

  it('follows the house rules', () => {
    expect(sql).not.toMatch(/any \(\(select/)
    expect(sql).not.toContain('consumer_tickets')
    expect(sql).not.toMatch(/select \* from (public\.)?(partners|partner_bank|orders|applications)\b/)
    expect(sql).not.toMatch(/for (\w+)\.(\w+) in /)
    // Every plpgsql function and DO block carries a label.
    const bodies = [...sql.matchAll(/language plpgsql[^$]*\$(\w*)\$\s*([\s\S]{0,40})/g)]
    for (const b of bodies) expect(b[2].trim().startsWith('<<'), b[0].slice(0, 80)).toBe(true)
    for (const d of sql.matchAll(/do \$\$\s*([\s\S]{0,20})/g)) expect(d[1].trim().startsWith('<<')).toBe(true)
    // No bare CASE in an IF condition.
    for (const m of sql.matchAll(/\b(?:if|elsif)\b([^;]*?)\bthen\b/g)) {
      expect(/\bcase\b/.test(m[1]) && !/\(case\b/.test(m[1]), m[0].slice(0, 100)).toBe(false)
    }
  })

  it('never calls a writing function in an IF that reads its effects', () => {
    const writers = ['tmf_issue_token', 'tmf_log_call', 'tmf_bind_integration_user', 'raise_quote', 'send_quote',
                     'tmf_set_quote_ref', 'tmf_register_hub', 'tmf_dispatch_claim']
    for (const m of sql.matchAll(/\b(?:if|elsif)\b([^;]*?)\bthen\b/g)) {
      for (const w of writers) expect(m[1].includes(w + '('), `${w} inside: ${m[0].slice(0, 120)}`).toBe(false)
    }
  })

  it('makes security definers pin their search path and keeps service functions to the service role', () => {
    for (const m of sql.matchAll(/create or replace function ([\w.]+)\([^)]*\)[\s\S]*?as \$/g)) {
      if (/security definer/.test(m[0])) expect(m[0], m[1]).toMatch(/set search_path = public/)
    }
    for (const f of ['tmf_issue_token(text, text, text[])', 'tmf_resolve_token(text)', 'tmf_bind_integration_user(text, uuid, text)',
                     'tmf_dispatch_claim(integer)', 'tmf_dispatch_result(bigint, text, integer, text)', 'tmf_dispatch_purge()']) {
      expect(sql).toContain(`revoke all on function public.${f} from public, anon, authenticated;`)
      expect(sql).toContain(`grant execute on function public.${f} to service_role;`)
    }
    expect(sql).toContain('revoke all on public.tmf_access_tokens from public, anon, authenticated;')
  })

  it('raises 42501 for the wrong persona', () => {
    for (const f of ['register_account_application', 'register_operator_application', 'set_integration_can_raise', 'tmf_retry_outbox', 'tmf_set_quote_ref', 'tmf_register_hub']) {
      expect(fn(f), f).toContain("errcode = '42501'")
    }
  })
})

describe('the maps match the TypeScript', () => {
  it('tmf_lifecycle', () => {
    const body = fn('tmf_lifecycle')
    for (const [status, word] of Object.entries(LIFECYCLE)) expect(body).toContain(`when '${status}' then '${word.toLowerCase()}'`)
  })
  it('tmf_quote_state and the PATCH map', () => {
    const state = fn('tmf_quote_state')
    for (const [status, s] of Object.entries(QUOTE_STATE)) expect(state).toContain(`when '${status}' then '${s.toLowerCase()}'`)
    const patch = fn('tmf_quote_patch_status')
    for (const [s, status] of Object.entries(PATCH_STATUS)) expect(patch).toContain(`when '${s}' then '${status}'`)
  })
  it('the retry schedule', () => {
    expect(fn('tmf_dispatch_result')).toContain(`array[${RETRY_MINUTES.join(', ')}]`)
  })
  it('the hub filter whitelist', () => {
    const body = fn('tmf_hub_filters_allowed')
    for (const list of Object.values(HUB_FILTERS)) expect(body).toContain(list.map(f => `'${f.toLowerCase()}'`).join(', '))
  })
})

describe('replaced functions are copies of their latest definitions', () => {
  it('subscribe_application keeps the original body and adds the owners', () => {
    const was = previous('subscribe_application')
    expect(was.file).toBe('20260806360000_issuing_a_secret_you_can_only_read_once.sql')
    const now = fn('subscribe_application')
    for (const line of ['select array_agg(s) into bad from unnest(p_scopes) s where not (s = any(ver.api_scopes));', "raise exception 'choose at least one scope", "st := 'pending'",
                        "'sub-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10))"]) {
      expect(was.body.replace(/[ 	]+/g, ' ')).toContain(line)
      expect(now).toContain(line)
    }
    expect(now).toContain("ver.api_id not in ('ap-cat', 'ap-quo')")
    expect(now).toContain('set search_path = public, extensions')
  })
  it('api_spec changes only the servers and token URL', () => {
    const was = previous('api_spec')
    expect(was.body).toContain('https://api.aventa.com/oauth2/token')
    const now = fn('api_spec')
    expect(now).not.toContain('api.aventa.com')
    expect(now).toContain('public_base_url')
    for (const line of ["'openapi', '3.1.0'", "'x-tmf-standard', a.standard", "from api_endpoints where version_id = v.id"]) {
      expect(was.body).toContain(line)
      expect(now).toContain(line)
    }
  })
  it('guard_endpoint_topics keeps the catalogue check and refuses hub topics', () => {
    const was = previous('guard_endpoint_topics')
    const now = fn('guard_endpoint_topics')
    expect(was.body).toContain('the marketplace publishes no such event')
    expect(now).toContain('the marketplace publishes no such event')
    expect(now).toContain("t.transport = 'tmf_hub'")
  })
  it('event_subscribers keeps its columns and appends three', () => {
    const view = sql.slice(sql.indexOf('create or replace view event_subscribers'), sql.indexOf('grant select on event_subscribers'))
    expect(view).toContain('t.id as topic_id, t.name as topic, t.title, t.domain, t.required')
    expect(view).toContain("'endpoint'::text as source, null::text as application_id, null::text as account_id")
    expect(view).toContain('union all')
  })
})

describe('views and personal data', () => {
  const views = ['tmf620_catalog', 'tmf620_category', 'tmf620_product_offering', 'tmf620_product_specification',
                 'tmf620_product_offering_price', 'tmf648_quote', 'tmf668_partnership_specification', 'tmf668_partnership']
  const viewSql = (v: string) => {
    const start = sql.indexOf(`create or replace view public.${v} `)
    expect(start, v).toBeGreaterThan(-1)
    return sql.slice(start, sql.indexOf(';', sql.indexOf(' as resource', start)))
  }
  it('every view is security invoker, with a resource column, and granted to authenticated only', () => {
    for (const v of views) {
      expect(viewSql(v), v).toContain('with (security_invoker = on)')
      expect(viewSql(v)).toContain(' as resource')
    }
    expect(sql).toContain("execute format('revoke all on public.%i from public, anon, authenticated', v_view)")
  })
  it('partners and applications only through the protected views', () => {
    for (const v of views) {
      const body = viewSql(v)
      expect(body, v).not.toMatch(/public\.partners\s/)
      expect(body, v).not.toMatch(/public\.applications\s/)
    }
    expect(viewSql('tmf668_partnership')).toContain('from public.partners_protected pt')
    expect(viewSql('tmf668_partnership')).toContain('from public.applications_protected a')
  })
  it('no cost, floor, commission or names leave the catalogue and partnership views', () => {
    for (const v of views.filter(x => x.startsWith('tmf620'))) {
      expect(viewSql(v), v).not.toMatch(/p\.(cost|floor_price|comm|was_price|list_price|stock|rating|reviews|tags)\b/)
    }
    const p = viewSql('tmf668_partnership')
    for (const col of ['reviewed_by', 'submitted_by', 'contact', 'email', 'phone', 'accepted_by']) expect(p).not.toMatch(new RegExp(`\\.${col}\\b`))
  })
  it('only quotes are TMF648 quotes', () => {
    expect(viewSql('tmf648_quote')).toContain("where e.type = 'quote'")
  })
  it('tags the application contact and builds its protected view', () => {
    expect(sql).toContain("('api_applications', 'contact_name',  'pi', 'name',  'initials'")
    expect(sql).toContain("('api_applications', 'contact_email', 'pi', 'email', 'partial_email'")
    expect(sql).toContain("perform public.pii_build_view('api_applications');")
  })
})

describe('the self-check', () => {
  const sc = sql.slice(sql.indexOf('<<sc>>'))
  it('is rolled back with ZZ999 and covers the fourteen cases', () => {
    expect(sc).toContain("raise exception using errcode = 'zz999'")
    expect(sc).toContain("exception when sqlstate 'zz999' then")
    for (const n of ['1. tokens', '2. resolve', '3. rate', '4. binding', '5. lifecycle', '6. catalogue rls', '7. a quote',
                     '8. the quote maps', '9', '10. partnership', '11. personal data', '12. grants', '13.', '14. the spec']) {
      expect(raw.toLowerCase()).toContain(n)
    }
  })
  it('notices live-data gaps rather than failing on them', () => {
    for (const notice of ['no seller with an approved market and a live business listing', 'no published seller requirement version',
                          'products carry statuses outside the constraint', 'hold catalogue:write', 'name a tmf hub topic',
                          'public_base_url is not set yet']) {
      expect(sc).toContain(notice)
    }
  })
})

describe('fix round 1', () => {
  const replacedKeepingAnon = new Set(['api_spec', 'guard_endpoint_topics'])
  it('C1: every function this migration creates revokes anon', () => {
    const names = [...new Set([...sql.matchAll(/create or replace function (?:public\.)?(\w+)\(/g)].map(m => m[1]))]
    expect(names.length).toBeGreaterThan(30)
    for (const n of names) {
      if (replacedKeepingAnon.has(n)) continue
      const direct = [...sql.matchAll(new RegExp(`revoke all on function (?:public\\.)?${n}\\([^)]*\\) from ([^;]+);`, 'g'))].map(m => m[1])
      const looped = sql.includes(`'${n}'`) && sql.includes("revoke all on function public.%i() from public, anon, authenticated")
      expect(direct.some(r => /\banon\b/.test(r)) || looped, `${n} does not revoke anon`).toBe(true)
    }
  })
  it('C2: clients cannot write who an application is', () => {
    const g = fn('tmf_guard_application_identity')
    for (const col of ['integration_user_id', 'owner_kind', 'account_id', 'partner_id', 'integration_can_raise']) expect(g).toContain(`new.${col} is distinct from old.${col}`)
    expect(g).toContain("coalesce(current_persona(), '') <> 'operator'")
    expect(sql).toContain('create trigger z_tmf_guard_identity before insert or update on public.api_applications')
    for (const f of ['register_account_application', 'register_operator_application', 'set_integration_can_raise']) {
      expect(fn(f)).toContain('insert into public.tmf_identity_tokens')
      expect(fn(f)).toContain('delete from public.tmf_identity_tokens')
    }
    for (const f of ['tmf_resolve_token', 'tmf_dispatch_claim', 'tmf_my_application', 'tmf_issue_token']) expect(fn(f)).toContain('tmf_integration_user_ok(')
    const ok = fn('tmf_integration_user_ok')
    expect(ok).toContain("'@integrations.invalid'")
    expect(ok).toContain("eu.status = 'active'")
  })
  it('C3: rotate and revoke check the owner kind', () => {
    for (const f of ['rotate_credential', 'revoke_credential']) {
      expect(fn(f)).toContain('public.tmf_may_manage_application(')
      expect(fn(f)).toContain("errcode = '42501'")
      expect(fn(f)).not.toContain('is distinct from current_partner_id()')
    }
    expect(fn('tmf_may_manage_application')).toContain('public.tmf_is_procurement_lead()')
  })
  it('I2, I3, I4 and M1', () => {
    expect(fn('tmf_dispatch_claim')).toContain("ap.status = 'active'")
    expect(fn('tmf_register_hub')).toContain('public.tmf_callback_problem(p_callback)')
    expect(sql).toContain('where cp.retired_at is null')
    expect(raw).toContain('Applies after 20261221100000 (spec 33, escrow)')
  })
})

describe('fix round 2', () => {
  it('N1: only a login the admin API marked for the application is ever bound or trusted', () => {
    expect(fn('tmf_integration_user_ok')).toContain("(u.raw_app_meta_data ->> 'tmf_integration') is not distinct from a.id")
    expect(fn('tmf_bind_integration_user')).toContain("(u.raw_app_meta_data ->> 'tmf_integration') is not distinct from v_app.id")
    const edge = readFileSync(new URL('../../supabase/functions/tmf-api/index.ts', import.meta.url), 'utf8')
    expect(edge).toContain("app_metadata: { tmf_integration: applicationId }")
    expect(edge).toContain("raw_app_meta_data ->> 'tmf_integration' = ${applicationId}")
    expect(sql).toContain("perform public.tmf_bind_integration_user('app-zz34-n', v_un, 'partner');")
  })
  it('N3: the callback host is normalised before it is judged', () => {
    const f = fn('tmf_callback_problem')
    expect(f).toContain('public.tmf_ipv4_from_numeric(v_host)')
    expect(f).toContain('v_ip := v_host::inet;')
    expect(f).toContain("'::ffff:0:0/96'")
    expect(fn('tmf_ipv4_from_numeric')).toContain("'^0x[0-9a-f]{1,8}$'")
  })
  it('N4: a Vault secret that could not be deleted is kept for the desk and retried', () => {
    expect(fn('tmf_delete_hub')).toContain('insert into public.tmf_vault_leftovers')
    expect(fn('tmf_dispatch_purge')).toContain('from public.tmf_vault_leftovers')
    expect(sql).toContain('create policy operator_read_tmf_vault_leftovers on public.tmf_vault_leftovers')
  })
  it('N2: the help says a rotation keeps the old key for 7 days', () => {
    expect(raw).toContain('keeps working for 7 more days, then stops')
  })
})
