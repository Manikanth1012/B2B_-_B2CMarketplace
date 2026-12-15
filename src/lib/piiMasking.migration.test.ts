// 20261215100000, checked without a database: personal data tagged, masked
// in the database by role, unmasked with a reason (spec 25).
import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const raw = readFileSync(new URL('20261215100000_personal_data_masked_by_role.sql', dir), 'utf8').replace(/\r\n/g, '\n')
const sql = raw.replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()

function fn(name: string): string {
  const at = sql.indexOf(`create or replace function public.${name}(`)
  expect(at, `${name} is not defined here`).toBeGreaterThanOrEqual(0)
  const end = sql.indexOf('\nend $', at)
  return sql.slice(at, end > 0 ? end : undefined)
}

describe('personal data migration', () => {
  it('is one transaction, self-check rolled back, schema reloaded last', () => {
    expect(sql.trimStart().startsWith('begin;')).toBe(true)
    expect(sql.trimEnd().endsWith('commit;')).toBe(true)
    expect(sql.match(/^begin;/gm)?.length).toBe(1)
    expect(sql).toContain("errcode = 'zz999', message = 'rolling the personal data check back'")
    expect(sql.lastIndexOf("notify pgrst, 'reload schema';")).toBeGreaterThan(sql.lastIndexOf('<<chk>>'))
    expect(sql.indexOf('if not public.is_scheduler() then')).toBeGreaterThan(sql.indexOf('<<chk>>'))
  })

  it('never label-qualifies a loop variable', () => {
    expect(sql).not.toMatch(/\bfor\s+[a-z_]+\.[a-z_]+\s+in\b/)
  })

  it('adds the two capabilities as all-or-nothing, the audit category, and seeds roles by name without undoing edits', () => {
    expect(sql).toMatch(/\('pii\.view_pi',[\s\S]*?false, 75\)/)
    expect(sql).toMatch(/\('pii\.view_pii',[\s\S]*?false, 76\)/)
    expect(sql).toContain("('data protection', 'data protection',")
    expect(sql).toContain("where not (r.capabilities ? 'pii.view_pi')")
    expect(sql).toContain("where not (r.capabilities ? 'pii.view_pii')")
    expect(sql).toContain("in ('operator admin', 'compliance officer', 'support agent', 'finance auditor')")
    expect(sql).toContain("in ('operator admin', 'compliance officer')")
  })

  it('resolves the operator role by login id, never by email, for a live operator only', () => {
    const whole = fn('current_operator_role_id')
    const role = whole.slice(0, whole.indexOf('$$;', whole.indexOf('as $$') + 5))
    expect(role).toContain('where ou.user_id = auth.uid()')
    expect(role).not.toContain('email')
    expect(role).toContain("coalesce(ou.status, 'active') = 'active'")
    expect(role).toContain("public.current_persona(), '') = 'operator'")
    expect(sql).toContain('add column if not exists user_id uuid unique references auth.users(id) on delete set null')
    expect(sql).toContain('(select count(*) from auth.users a2 where lower(a2.email) = lower(ou.email)) = 1')
    expect(sql).toContain("create unique index if not exists operator_users_live_email_key on public.operator_users (lower(email))")
    const link = fn('link_operator_login')
    expect(link).toContain("errcode = '42501'")
    expect(link).toContain('if v_n <> 1 then')
    expect(sql).toContain("raise exception 'changing a login''s email moved it to role %")
    expect(sql).toContain("raise exception 'a new login using a staff email took that staff member''s role (%)'")
    expect(fn('operator_can')).toContain("'none') <> 'none'")
  })

  it('masks with the fixed set of rules and redacts anything else', () => {
    const mask = fn('pii_mask')
    for (const r of ['partial_email', 'partial_phone', 'initials', 'city_only', 'last4', 'hash']) {
      expect(mask).toContain(`p_rule = '${r}'`)
    }
    expect(mask.trimEnd().endsWith("return '[hidden]';")).toBe(true)
  })

  it('tags the personal columns, curated, with class, kind and rule', () => {
    for (const [t, c, cls] of [
      ['consumer_profile', 'email', 'pi'], ['consumer_profile', 'dob', 'pii'], ['orders', 'buyer_name', 'pi'],
      ['orders', 'shipping_address', 'pi'], ['partner_bank', 'iban', 'pii'], ['partner_bank', 'tax_id', 'pii'],
      ['enterprise_billing', 'account_number', 'pii'], ['applications', 'email', 'pi'],
      ['application_documents', 'path', 'pii'], ['support_tickets', 'opened_by', 'pi'],
    ]) {
      expect(sql).toMatch(new RegExp(`\\('${t}',\\s+'${c}',\\s+'${cls}'`))
    }
    expect(sql).toContain('join information_schema.columns ic')
  })

  it('builds a security-barrier view whose rows are the caller\'s own RLS, and narrows the base grants', () => {
    const build = sql.slice(sql.indexOf('create or replace function public.pii_build_view('), sql.indexOf('end $build$;'))
    expect(build).toContain('with (security_barrier = true)')
    expect(build).toContain('return exists (select 1 from public.%i x where x.%i = p_key);')
    expect(build).not.toMatch(/\$b\$\s*\n\s*language plpgsql stable security definer/)
    expect(build).toContain("revoke select on table public.%i from anon, authenticated")
    expect(build).toContain("grant select (%s) on table public.%i to anon, authenticated")
    expect(build).toContain("grant select on public.%i to authenticated")
  })

  it('resolves full, masked or hidden in the addendum\'s order, and logs pii reads under a grant once', () => {
    const rv = fn('pii_reveal')
    expect(rv).toContain('returns text')
    const order = [
      "'service_role'", 'if public.is_scheduler() then',
      "if v_persona = 'consumer' then", "if v_persona = 'enterprise' then", "if v_persona = 'partner' then",
      "if v_persona <> 'operator' or v_role = '' then",
      'from public.pii_unmask_grants g', "v_grid := v_vis ->> ('role:' || v_role);",
      "(v_class = 'pi' and v_pi) or (v_class = 'pii' and v_pii)",
    ].map(s => rv.indexOf(s))
    expect(order.every(i => i >= 0)).toBe(true)
    expect([...order].sort((a, b) => a - b)).toEqual(order)
    expect(rv).toContain("v_vis ->> 'seller_counterparty'")
    expect(rv).toContain("v_vis ->> 'business_colleague'")
    expect(rv).toContain("current_setting('transaction_read_only', true)")
    expect(rv).toContain('p_subject_kind = any (pt.subject_kinds)')
    expect(rv).toContain('on conflict do nothing')
    expect(sql).toContain('unique (grant_id, viewer, subject_kind, subject_id, table_name, column_name)')
  })

  it('keeps a visibility grid per field, seeds the safer seller defaults, and edits it with pii.view_pii, audited', () => {
    expect(sql).toContain("visibility  jsonb not null default '{}'::jsonb check (jsonb_typeof(visibility) = 'object')")
    const dv = fn('pii_default_visibility')
    expect(dv).toContain("p_audience = 'seller_counterparty' and p_class = 'pii' then 'hidden'")
    expect(dv).toContain("p_audience = 'seller_counterparty' and p_kind = 'email' then 'masked'")
    expect(dv).toContain("p_kind in ('name', 'phone', 'address') then 'full'")
    expect(dv).toContain("p_audience = 'business_colleague' then 'full'")
    expect(sql).toContain("where pc.visibility = '{}'::jsonb;")
    const sv = fn('set_pii_visibility')
    expect(sv).toContain("public.operator_can('pii.view_pii')")
    expect(sv).toContain("'visibility changed'")
    expect(sv).toContain('v_before::text, p_visibility::text')
    expect(sv).toContain("e.v not in ('full', 'masked', 'hidden')")
    const build = sql.slice(sql.indexOf('create or replace function public.pii_build_view('), sql.indexOf('end $build$;'))
    expect(build).toContain("when ''full'' then t.%i::text when ''masked'' then public.pii_mask(")
    expect(build).toContain('else null::text end')
    expect(sql).toContain("raise notice 'pii self-check: the demo operator does not see a shopper''s email in full")
    expect(sql).toContain("raise exception 'a seller no longer sees the shipping address on an order they supply'")
  })

  it('re-creates the five views only while they are the version it copied', () => {
    for (const v of ['market_consistency', 'notification_recipient', 'number_holder', 'customer_network_status', 'renewal_watch']) {
      expect(sql).toContain(`if not public.pii_view_is_expected('${v}',`)
    }
  })

  it('refuses non-operators and keeps dual control on pii', () => {
    for (const f of ['request_pii_unmask', 'approve_pii_unmask', 'refuse_pii_unmask', 'revoke_pii_unmask', 'open_pii_grant']) {
      expect(fn(f)).toContain("errcode = '42501'")
    }
    const ap = fn('approve_pii_unmask')
    expect(ap).toContain("public.operator_can('pii.view_pii')")
    expect(ap).toContain('v_row.requested_by = v_uid')
    expect(sql).toContain('check (char_length(btrim(reason)) >= 10)')
    expect(sql).toContain('check (minutes in (15, 60, 1440))')
    expect(fn('request_pii_unmask')).toContain("'pending'")
  })

  it('audits under data protection and re-points the invoker views at the protected ones', () => {
    expect(fn('pii_audit')).toContain("'data protection'")
    for (const v of ['market_consistency', 'notification_recipient', 'number_holder', 'customer_network_status', 'renewal_watch']) {
      const at = sql.indexOf(`view ${v === 'market_consistency' ? v : `public.${v}`}\nwith (security_invoker = on)`)
      expect(at, v).toBeGreaterThan(0)
      expect(sql.slice(at, sql.indexOf(';', at))).toContain('_protected')
    }
    expect(sql).toContain('alter view public.my_personal_data set (security_invoker = off, security_barrier = true);')
  })

  it('guards roles and operator rows: Roles/Access in full, pii.view_pii for pii, never your own row, one row per email', () => {
    const gr = fn('guard_operator_role_write')
    expect(gr).toContain("operator_capability_level('roles') <> 'full'")
    expect(gr).toContain("keys.k like 'pii.%'")
    expect(gr).toContain("public.operator_can('pii.view_pii')")
    const gu = fn('guard_operator_user_write')
    expect(gu).toContain("operator_capability_level('access') <> 'full'")
    expect(gu).toContain('old.user_id = auth.uid()')
    expect(gu).toContain('new.user_id = auth.uid()')
    expect(gu).toContain('new.user_id is distinct from old.user_id')
    /* R2: any access-deciding change to a row whose role sees personal data. */
    expect(gu).toContain("if v_sees and not public.operator_can('pii.view_pii') then")
    expect(gu).toContain("errcode = '23505'")
    /* R6: never the role you hold. */
    expect(gr).toContain('old.id = public.current_operator_role_id()')
    expect(sql).toContain('create trigger z_guard_operator_role_write before insert or update or delete on public.operator_roles')
    expect(sql).toContain('create trigger z_guard_operator_user_write before insert or update or delete on public.operator_users')
    /* R7, R8, R5. */
    expect(sql).toContain("raise exception 'an operator changed the role they hold'")
    expect(sql).toContain("raise exception 'an access holder re-emailed their own operator row'")
    expect(sql).toContain("values (v_op1, 'operator'), (v_op2, 'operator')\n    on conflict (id) do update set persona = 'operator';")
    expect(sql).not.toMatch(/insert into public\.profiles[^;]*on conflict do nothing/)
    expect(sql).toContain("execute format('select 1 from public.%i limit 0', v_t.v);")
    expect(sql).toContain("raise exception 'an analyst gave their own role pii.view_pii'")
    expect(sql).toContain("raise exception 'an analyst pointed their own operator row at another role'")
    expect(sql).toContain("raise exception 'an analyst added a second operator row for themselves'")
  })

  it('promotes a seller\'s pending bank change in SQL, never from what a screen read', () => {
    const cb = fn('confirm_partner_bank_change')
    expect(cb).toContain('account = b.pending_account')
    expect(cb).toContain("b.pending_status = 'submitted'")
    expect(cb).toContain("operator_capability_level('settlement') not in ('scoped', 'full')")
    expect(cb).toContain("errcode = '42501'")
    expect(cb).toContain("'bank.change.confirmed'")
  })

  it('names operators by their linked login only, links only confirmed operator logins, and holds one live row per email at commit (round 3)', () => {
    /* S1: no function names an operator by email. The one-off backfill, its
       notice and the bootstrap match by email on purpose, and are the only
       places, all before the role lookup is defined. */
    const byEmail = /lower\(\s*(au|u)\.email\s*\)\s*=\s*lower\(\s*ou\.email\s*\)/g
    expect((sql.match(byEmail) ?? []).length).toBeLessThanOrEqual(3)
    expect(sql.slice(sql.indexOf('create or replace function public.current_operator_role_id()')).match(byEmail)).toBeNull()
    expect(sql.slice(sql.indexOf('<<backfill>>'), sql.indexOf('create or replace function public.current_operator_role_id()')))
      .toMatch(byEmail)
    expect(fn('operator_actor_name')).toContain('ou.user_id = auth.uid()')
    for (const f of ['risk_operator_name', 'requirement_actor', 'guard_basket_settings', 'audit_basket_settings',
      'audit_invoice_section', 'save_bill_section', 'guard_bill_advert', 'notification_placeholder_actor']) {
      expect(fn(f), f).toContain('public.operator_actor_name()')
    }
    expect(sql).toContain("when 'operator' then coalesce(public.operator_actor_name(), 'enquiries desk')")
    expect(sql).toContain("raise exception 'after changing their login email to a colleague''s, an operator is named % in the audit'")
    /* S2. */
    expect(sql).toContain("join public.profiles pr on pr.id = au.id and pr.persona = 'operator'")
    expect(sql).toContain('and au.email_confirmed_at is not null')
    expect(fn('link_operator_login')).toContain('au.email_confirmed_at is not null')
    expect(sql).toContain("raise notice 'pii: operator rows linked to their login: %.'")
    /* S5. */
    expect(sql).toContain('create constraint trigger z_one_live_operator_per_email')
    expect(sql).toContain('deferrable initially deferred')
    /* N1: only when a row takes an email or becomes live. */
    expect(sql).toContain('when (lower(new.email) is distinct from lower(old.email) or new.status is distinct from old.status)')
    /* The bootstrap: one Roles and Access holder is linked so Link login can be used. */
    const boot = fn('pii_bootstrap_operator_link')
    expect(boot).toContain("coalesce(r.capabilities ->> 'roles', 'none') = 'full'")
    expect(boot).toContain("join public.profiles pr on pr.id = au.id and pr.persona = 'operator'")
    expect(boot).not.toContain('email_confirmed_at')
    expect(boot).toContain("raise notice 'bootstrap: linked % without a confirmed email so the console is not locked out")
    expect(sql).toContain('select public.pii_bootstrap_operator_link();')
    expect(sql).toContain("raise exception 'with nobody able to link logins, the bootstrap did not link")
    /* N2. */
    expect(sql).toContain("raise notice 'pii self-check: support_tickets.opened_by is no longer tagged")
    /* S4. */
    expect(sql).toContain('so the role that holds roles is changed only by another holder of roles, or by a migration')
  })

  it('has a help article for the screen', () => {
    expect(sql).toContain("'op-dataprotection'")
  })
})
