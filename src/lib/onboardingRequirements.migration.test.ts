// 20261201100000, checked without a database: onboarding requirements per
// audience and market, versioned and immutable once published, seeded from
// today's ladders, read by the application flow and the night.
import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const strip = (s: string) => s.replace(/\r\n/g, '\n').replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()
const read = (f: string) => strip(readFileSync(new URL(f, dir), 'utf8'))
const code = read('20261201100000_onboarding_requirements_by_region.sql')
const squash = (s: string) => s.replace(/\s+/g, ' ').trim()

function fn(src: string, name: string): string {
  const at = src.indexOf(`create or replace function public.${name}(`)
  expect(at, `${name} is not defined here`).toBeGreaterThanOrEqual(0)
  const rest = src.slice(at)
  const m = /\$(function)?\$/.exec(rest)!
  const tag = m[0]
  const open = m.index
  return rest.slice(0, rest.indexOf(tag, open + tag.length) + tag.length)
}

describe('onboarding requirements by region, as a migration', () => {
  it('grants table privileges explicitly', () => {
    const c = squash(code)
    expect(c).toContain('grant select on public.onboarding_requirement_sets, public.onboarding_requirement_versions, public.onboarding_requirement_steps, public.onboarding_requirement_documents to anon;')
    expect(c).toContain('grant select, insert, update, delete on public.onboarding_requirement_sets, public.onboarding_requirement_versions, public.onboarding_requirement_steps, public.onboarding_requirement_documents to authenticated;')
    expect(c).toContain('grant select, update on public.onboarding_followups to authenticated;')
    expect(c).toContain('grant all on public.onboarding_requirement_templates to authenticated;')
    expect(c).toContain('create policy "account_read_onboarding_followups"')
  })

  it('resolves a country to a market and backfills sellers without one', () => {
    const m = fn(code, 'market_code_of')
    expect(m).toContain("('uae', 'ae')")
    expect(m).toContain('lower(m.name) = lower(btrim(p_country))')
    expect(squash(code)).toContain('update public.partners p set market = public.market_code_of(p.country) where p.market is null')
  })

  it('shows drafts only to the operator, checks tasks type first, and keeps documents in their version', () => {
    expect(fn(code, 'requirement_documents_of')).toContain("public.current_persona() = 'operator'")
    expect(fn(code, 'requirement_repaper_keys')).toContain("public.current_persona() = 'operator'")
    expect(fn(code, 'requirement_tasks_valid')).toContain("select case when p_tasks is null or jsonb_typeof(p_tasks) <> 'array' then false")
    expect(fn(code, 'guard_requirement_document')).toContain('moves between steps of its own version only')
    expect(fn(code, 'guard_onboarding_followup')).toContain('pg_trigger_depth() <= 1')
  })

  it('is one transaction that checks itself last, as the schedule, rolled back with zz999', () => {
    const c = code.trim()
    expect(c.startsWith('begin;')).toBe(true)
    expect(c.endsWith('commit;')).toBe(true)
    expect(code.match(/^begin;$/gm)?.length).toBe(1)
    expect(code.match(/^commit;$/gm)?.length).toBe(1)
    const last = code.slice(code.lastIndexOf('do $$'))
    expect(last.indexOf('if not public.is_scheduler() then')).toBeGreaterThan(0)
    expect(last.indexOf('if not public.is_scheduler() then')).toBeLessThan(last.indexOf('to_regclass'))
    expect(last).toContain("raise exception using errcode = 'zz999', message = 'rolling the requirements check back'")
    expect(last).toContain("exception when sqlstate 'zz999' then")
    expect(last).toContain("perform set_config('request.jwt.claims', json_build_object('sub', v_cons, 'role', 'authenticated')::text, true);")
    expect(last).toContain('set local role authenticated;')
    expect(last).toContain('reset role;')
  })

  it('proves each case the spec names', () => {
    const last = code.slice(code.lastIndexOf('do $$'))
    for (const s of [
      'seller steps % are not the gates %', 'seller tasks % are not the task ladder %',
      'seller documents differ from application_document_kinds', 'business steps differ from business_onboarding_ladder',
      'business documents differ from application_document_kinds',
      'markets do not fall back to default for %', 'a published version was changed',
      'a document was added to a published version', 'publishing is not in the audit log',
      'apply-to-existing made % follow-ups', 'publishing moved an application in progress to the new version',
      'the accepted seller does not carry the version they applied on', 'a shopper made a requirement set',
      'a shopper changed a version', 'a shopper started a draft', 'the night did not mark a missed deadline overdue',
    ]) expect(last).toContain(s)
    /* Missing data is a notice, not an abort. */
    expect(last).toContain("raise notice 'requirements self-check skipped")
  })

  it('keeps one published and one draft per set, and numbers versions per set', () => {
    expect(squash(code)).toContain('create unique index if not exists onboarding_requirement_one_published on public.onboarding_requirement_versions (set_id) where state = \'published\';')
    expect(squash(code)).toContain('create unique index if not exists onboarding_requirement_one_draft on public.onboarding_requirement_versions (set_id) where state = \'draft\';')
    expect(code).toContain('constraint requirement_version_number_per_set unique (set_id, version)')
    expect(code).toContain('constraint requirement_document_key_per_version unique (version_id, key)')
    expect(code).toContain('check (validity_months is null or validity_months >= 1)')
    /* Only what the evidence bucket stores: its types, and 20 MB at most. */
    expect(code).toContain('constraint requirement_document_size_storable check (max_mb > 0 and max_mb <= 20)')
    expect(squash(code)).toContain("check (accepted_types <@ array['pdf', 'png', 'jpg', 'jpeg', 'txt', 'csv', 'xlsx']::text[])")
    expect(code.toLowerCase()).not.toContain("'heic'")
    /* No named constraint takes the name Postgres gives a column check. */
    expect(code).not.toMatch(/constraint \w+_(audience|state|owner|market|key)_check\b/)
  })

  it('guards published versions, and lets only the functions change a state', () => {
    const g = fn(code, 'guard_requirement_version')
    expect(g).toContain("coalesce(current_setting('aventa.requirement_publish', true), '') = 'on'")
    expect(g).toContain('cannot be changed. make a new version from it.')
    expect(g).toContain('a draft is published with publish_requirement_version')
    expect(g).not.toContain('security definer')
    expect(fn(code, 'guard_requirement_step')).toContain("v_state is distinct from 'draft'")
    expect(fn(code, 'guard_requirement_document')).toContain('new.version_id := v_version;')
    expect(fn(code, 'requirement_client_check')).toContain("public.current_persona() is distinct from 'operator'")
    for (const t of ['sets', 'versions', 'steps', 'documents']) {
      expect(code).toContain(`create trigger onboarding_requirement_${t}_audit after insert or update or delete on public.onboarding_requirement_${t}`)
      expect(code).toContain(`create policy "operator_all_requirement_${t}"`)
    }
  })

  it('publishes: retires the last, stamps who, audits, and asks the approved in scope', () => {
    const p = fn(code, 'publish_requirement_version')
    expect(p).toContain("if public.current_persona() is distinct from 'operator' then")
    expect(p.indexOf("set state = 'retired'")).toBeLessThan(p.indexOf("set state = 'published'"))
    expect(p).toContain('insert into public.operator_audit_log')
    expect(p).toContain("'onboarding requirements published'")
    expect(p).toContain('public.requirement_repaper_keys(v.id, v_cmp)')
    expect(p).toContain("p0.status = 'live'")
    expect(p).toContain("(a.market = any (v_scope) or (a.market is null and s.market = 'default'))")
    expect(p).toContain('current_date + p_deadline_days')
    expect(code).toContain('p_version uuid, p_note text, p_apply_to_existing boolean, p_deadline_days integer default 30')
    expect(fn(code, 'retire_requirement_version')).toContain("if s.market = 'default' then")
    /* Takes effect on publish; scheduled publishing is not supported yet. */
    expect(p).toContain('effective_from = current_date,')
    /* Null-market accounts: asked by a default set, reported either way. */
    expect(p).toContain("(p.mkt is null and s.market = 'default')")
    expect(p).toContain("(a.market is null and s.market = 'default')")
    expect(p).toContain("'unplaced', v_unplaced")
    /* One audit line per publish, not one per follow-up. */
    expect(p.indexOf("set_config('aventa.requirement_quiet', 'on', true)")).toBeLessThan(p.indexOf('insert into public.onboarding_followups'))
  })

  it('resolves a market to its own published version, else default’s', () => {
    const r = fn(code, 'resolve_requirement_version')
    expect(r).toContain("s.market = 'default' and v.state = 'published'")
    expect(fn(code, 'effective_requirement_version')).toContain('coalesce(p_version, public.legacy_requirement_version(p_audience))')
  })

  it('stamps new applications, partners, accounts and shoppers, and leaves existing rows null', () => {
    for (const t of ['applications', 'partners', 'enterprise_accounts', 'consumer_profile']) {
      expect(code).toContain(`alter table public.${t}`)
      expect(code).toContain(`create trigger ${t}_stamp_requirement_version before insert on public.${t}`)
    }
    expect(code).not.toMatch(/update public\.(applications|partners|enterprise_accounts|consumer_profile)\s+set requirement_version_id/)
  })

  it('seeds version 1 of default once, from today’s ladders, and makes no market set', () => {
    const seed = code.slice(code.indexOf('<<seed>>'), code.indexOf('onboarding_requirement_templates (id, audience, market, name, note, content)'))
    expect(seed).toContain('from public.onboarding_gate_ladder g')
    expect(seed).toContain('from public.onboarding_task_ladder t where t.gate_id = g.id')
    expect(seed).toContain("where k.kind_of = 'seller'")
    expect(seed).toContain('from public.business_onboarding_ladder l')
    expect(seed).toContain("where k.kind_of = 'business'")
    expect(seed.match(/if not exists \(select 1 from public\.onboarding_requirement_versions v where v\.set_id = v_set\) then/g)?.length).toBe(3)
    expect(seed).toContain("select a, 'default', seed.v_by")
    expect(seed).not.toMatch(/'(in|ae|ke)'/)
    /* The old ladders stay, read-only. */
    for (const p of ['operator_all_gate_ladder', 'operator_all_task_ladder', 'operator_all_document_kinds', 'operator_all_business_ladder']) {
      expect(code).toContain(`drop policy if exists ${p}`)
      expect(code).not.toContain(`create policy ${p}`)
    }
    expect(code).not.toMatch(/drop table[^;]*(onboarding_gate_ladder|onboarding_task_ladder|application_document_kinds|business_onboarding_ladder)/)
  })

  it('offers templates for in, ae and ke, each reference to be confirmed, never published', () => {
    for (const id of ['seller-in', 'seller-ae', 'seller-ke', 'business-in', 'business-ae', 'business-ke']) expect(code).toContain(`('${id}',`)
    for (const k of ['in-gstin', 'in-pan', 'in-cin', 'in-cheque', 'ae-trade-licence', 'ae-trn', 'ae-emirates-id', 'ke-kra-pin', 'ke-cr12']) {
      expect(code).toContain(`"key": "${k}"`)
    }
    const refs = code.match(/"regulatory_reference": "[^"]*"/g) ?? []
    expect(refs.length).toBeGreaterThan(0)
    for (const r of refs) expect(r).toContain('to be confirmed by the operator')
    expect(fn(code, 'create_requirement_draft')).not.toContain("'published'")
  })

  it('moves the application flow onto the stamped version, from the latest copies', () => {
    const accept = fn(code, 'accept_application')
    expect(accept).toContain('v_ver := public.effective_requirement_version(app.requirement_version_id, app.kind_of);')
    expect(accept).toContain("'on-hold', 0, app.country, v_ver")
    expect(accept).toContain("'bronze', 'bronze', v_ver,")
    expect(accept).toContain('public.market_code_of(app.country)')
    expect(accept).toContain('where f.gate_id = v_first and f.required')
    expect(accept).not.toContain("f.gate_id = 'apply'")
    expect(accept).toContain('case when l.is_gate then l.key end')
    expect(accept).not.toMatch(/from (application_document_kinds|business_onboarding_ladder|onboarding_task_ladder)\b/)
    expect(accept).not.toContain('join application_document_kinds')
    const journey = fn(code, 'open_partner_journey')
    expect(journey).toContain("public.effective_requirement_version(p.requirement_version_id, 'seller')")
    expect(journey).not.toContain('onboarding_gate_ladder')
    expect(fn(code, 'submit_application')).toContain('where k.required and k.condition is null')
    expect(fn(code, 'record_application_document')).toContain('where k.key = p_kind')
    expect(code).toContain("c.confrelid = 'public.application_document_kinds'::regclass")
  })

  it('lapses documents as before, then by the version’s validity, and marks missed deadlines overdue', () => {
    const before = read('20261112700000_the_demo_catches_up_with_the_calendar.sql')
    const old = fn(before, 'lapse_expired_documents')
    const now = fn(code, 'lapse_expired_documents')
    const cat = (s: string) => squash(s.slice(s.indexOf('with done as ('), s.indexOf('into lapsed from done;')))
    expect(cat(now)).toBe(cat(old))
    expect(now).toContain('k.validity_months is not null')
    expect(now).toContain("'doc-' || p.id || '-' || k.key")
    expect(now).toContain("set state = 'overdue'")
    expect(now).toContain("f.state = 'done'")
    expect(now).toContain('f.done_at > x.uploaded_at + make_interval(months => x.validity_months)')
    expect(now).toContain("if public.current_persona() is distinct from 'operator' and not public.is_scheduler() then")
  })

  it('names each step for the applicant, and keeps the operator note off the follow-ups', () => {
    const ard = squash(fn(code, 'application_requirement_documents'))
    expect(ard).toContain('sensitive boolean, sort_order integer, step_name text, step_purpose text, step_sort integer)')
    expect(ard).toContain('d.sensitive, d.sort_order, s.name, s.purpose, s.sort_order')
    const pub = squash(fn(code, 'publish_requirement_version'))
    const inserts = pub.match(/insert into public\.onboarding_followups \([^)]*\)/g) ?? []
    expect(inserts).toHaveLength(2)
    for (const i of inserts) expect(i).not.toMatch(/\bnote\b/)
  })
})
