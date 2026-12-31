// 20261231100000, checked without a database (spec 38 part 4): one
// transaction that checks itself last; the blanket owner policies go and
// narrow ones replace them; UPDATE is granted by column from a pinned list at
// apply time; checkout's subscriptions are priced from the order; every
// function is new, granted by its own signature and to no anon; the
// operator functions require their capability; no ANY over a subquery; the
// init-plan rule; no spec 25 column read from a base table; and no client
// write in src/ sends a pinned column.
import { describe, it, expect } from 'vitest'
import { readFileSync, readdirSync, statSync } from 'node:fs'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const FILE = '20261231100000_owners_edit_only_their_own_fields.sql'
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

const TABLES = ['subscriptions', 'consumer_profile', 'consumer_bills', 'consumer_household',
  'consumer_notifications', 'cart_items', 'partners', 'api_applications']

/** The pinned list as the migration writes it: table -> columns. */
function pinned(): Record<string, string[]> {
  const block = sql.slice(sql.indexOf('insert into public.owner_pinned_columns'), sql.indexOf('on conflict (table_name, column_name)'))
  const out: Record<string, string[]> = {}
  for (const m of block.matchAll(/\('([a-z_]+)', '([a-z_*]+)', '/g)) (out[m[1]] ??= []).push(m[2])
  return out
}

describe('owners edit only their own fields, as a migration', () => {
  it("sorts after the applied December demo data, not at the spec's 20261229400000", () => {
    const files = readdirSync(dir).filter(f => f.endsWith('.sql')).sort()
    expect(files.indexOf(FILE)).toBeGreaterThan(files.indexOf('20261230100000_the_demo_catches_up_with_december.sql'))
    expect(files.indexOf('20261230100000_the_demo_catches_up_with_december.sql')).toBeGreaterThan(-1)
    expect(files.some(f => f.startsWith('20261229400000'))).toBe(false)
  })

  it('is one transaction that checks itself last, rolled back with ZZ999, and reloads the API', () => {
    expect(sql.trim().startsWith('begin;')).toBe(true)
    expect(sql.match(/^begin;$/gm)?.length).toBe(1)
    expect(sql.match(/^commit;$/gm)?.length).toBe(1)
    expect(sql).toMatch(/notify pgrst, 'reload schema';\s*commit;\s*$/)
    const chk = sql.lastIndexOf('<<chk>>')
    expect(chk).toBeGreaterThan(sql.lastIndexOf('create or replace function'))
    expect(sql.slice(chk)).toContain("raise exception using errcode = 'zz999'")
    expect(sql.slice(chk)).toContain("exception when sqlstate 'zz999' then")
    expect(sql.slice(sql.lastIndexOf('end chk $$;'))).not.toMatch(/create|grant|revoke|alter/)
  })

  it('checks what it needs first', () => {
    const pre = sql.slice(sql.indexOf('<<pre>>'), sql.indexOf('end pre $$;'))
    for (const s of ['public.has_capability(text,text)', 'public.reprice_order_item()', 'public.request_wallet_return(text,text,date)',
      'public.tmf_guard_application_identity()', 'public.tmf_may_manage_application(text)', "'bundle_price_until'", "'closure_effective'"]) {
      expect(pre).toContain(s)
    }
    expect(sql.indexOf('<<pre>>')).toBeLessThan(sql.indexOf('create table'))
  })

  it('drops the blanket owner policies and the partner and application ones the spec names', () => {
    for (const t of ['subscriptions', 'consumer_profile', 'consumer_bills', 'consumer_household', 'consumer_notifications', 'cart_items']) {
      expect(sql).toContain(`drop policy if exists "owner_update_${t}" on public.${t};`)
      expect(sql).toContain(`drop policy if exists "owner_delete_${t}" on public.${t};`)
      expect(sql).not.toMatch(new RegExp(`create policy "owner_(update|delete)_${t}"`))
    }
    expect(sql).toContain('drop policy if exists "owner_insert_consumer_bills" on public.consumer_bills;')
    expect(sql).toContain('drop policy if exists "owner_insert_consumer_profile" on public.consumer_profile;')
    expect(sql).toContain('drop policy if exists "partner_update_partners" on public.partners;')
    expect(sql).toContain('drop policy if exists "partner_own_applications" on public.api_applications;')
    expect(sql).not.toMatch(/create policy "partner_own_applications"/)
  })

  it('recreates owner delete only on the basket, the household and the notifications', () => {
    const deletes = [...sql.matchAll(/create policy "([a-z_]+)" on public\.([a-z_]+) for delete/g)].map(m => m[2]).sort()
    expect(deletes).toEqual(['cart_items', 'consumer_household', 'consumer_notifications'])
    expect(sql).toMatch(/owner_remove_consumer_household[^;]*not coalesce\(is_you, false\)/)
    expect(sql).toMatch(/owner_remove_consumer_notifications[^;]*not coalesce\(mandatory, false\)/)
    expect(sql).toMatch(/partner_register_own_applications[^;]*status = 'active'[^;]*suspended_at is null/)
  })

  it("pins the spec's columns (unit_price and monthly are price, renews is next_renewal)", () => {
    const p = pinned()
    for (const c of ['price', 'status', 'next_renewal', 'currency', 'ends_at', 'resumes_at', 'seller', 'ref', 'bundle_price_until']) {
      expect(p.subscriptions).toContain(c)
    }
    expect(p.subscriptions).not.toContain('auto_renew')
    expect(p.consumer_bills).toEqual(['*'])
    for (const c of ['market', 'currency', 'identity_source', 'verified_by', 'verified_at', 'mfa_enabled', 'active_sessions', 'closure_effective']) {
      expect(p.consumer_profile).toContain(c)
    }
    for (const c of ['plan_id', 'tier', 'tier_id', 'status', 'rating', 'market', 'requirement_version_id']) expect(p.partners).toContain(c)
    for (const t of ['consumer_household', 'consumer_notifications', 'cart_items']) {
      expect(p[t]).toContain('user_id')
      expect(p[t]).toContain('id')
    }
    for (const c of ['name', 'description', 'contact_name', 'contact_email']) expect(p.api_applications).not.toContain(c)
    for (const c of ['status', 'suspended_at', 'suspended_why', 'partner_id', 'integration_user_id']) expect(p.api_applications).toContain(c)
  })

  it('grants UPDATE by column from information_schema at apply time, after taking the table grant away', () => {
    const revoke = sql.indexOf('revoke update, truncate, references, trigger on table')
    const cols = sql.slice(sql.indexOf('<<cols>>'), sql.indexOf('end cols $$;'))
    expect(revoke).toBeGreaterThan(-1)
    expect(revoke).toBeLessThan(sql.indexOf('<<cols>>'))
    expect(cols).toContain('from information_schema.columns c')
    expect(cols).toContain('not exists (select 1 from public.owner_pinned_columns p')
    expect(cols).toContain("execute format('grant update (%s) on table public.%i to authenticated', v_cols, v_t);")
    expect(sql).toMatch(/revoke insert, update, delete, truncate, references, trigger on table[\s\S]*?from anon;/)
    expect(sql).toContain('revoke delete on table public.subscriptions, public.consumer_bills, public.consumer_profile from authenticated;')
    expect(sql).toContain('revoke insert on table public.consumer_bills, public.consumer_profile from authenticated;')
    /* The pinned list's own table: RLS and no client role. */
    expect(sql).toContain('alter table public.owner_pinned_columns enable row level security;')
    expect(sql).toContain('revoke all on table public.owner_pinned_columns from public, anon, authenticated;')
  })

  it('creates only new functions, so no latest copy is replaced', () => {
    const earlier = readdirSync(dir).filter(f => f.endsWith('.sql') && f < FILE).map(f => strip(read(f))).join('\n')
    const created = [...sql.matchAll(/create or replace function public\.([a-z_]+)\(/g)].map(m => m[1])
    expect(created.length).toBe(16)
    for (const n of created) expect(earlier, n).not.toMatch(new RegExp(`function (public\\.)?${n}\\(`))
  })

  it('grants nothing to anon, and each function by its own signature or as internal', () => {
    expect(sql).not.toMatch(/grant [^;]* to [^;]*\banon\b/)
    const client = ['cancel_my_subscription(uuid)', 'pause_my_subscription(uuid, date)', 'resume_my_subscription(uuid)',
      'discard_unpaid_subscriptions(text[])', 'change_my_market(text)', 'request_account_closure(text)', 'cancel_account_closure()',
      'set_partner_status(text, text, text)', 'set_application_status(text, text, text)']
    for (const f of client) {
      expect(sql).toContain(`revoke all on function public.${f} from public, anon;\ngrant execute on function public.${f} to authenticated;`)
    }
    for (const f of ['checkout_subscription_terms()', 'my_subscription_for_update(uuid)', 'dob_source_from_client()', 'guard_partner_commercials()',
      'subscriptions_follow_their_order()', 'guard_mandatory_notification()', 'guard_onboarding_gate_decision()']) {
      expect(raw.toLowerCase()).toContain(`revoke all on function public.${f} from public, anon, authenticated; -- internal: no client role`)
    }
  })

  it('every definer function pins its search_path', () => {
    for (const m of sql.matchAll(/create or replace function public\.([a-z_]+)\([^)]*\)\s*returns[^$]*?security definer([^$]*?)as \$\$/g)) {
      expect(m[0], m[1]).toContain('set search_path = public')
    }
  })

  it('the operator functions require their capability first', () => {
    expect(fnIn(sql, 'set_application_status')!).toMatch(/begin\s+perform public\.require_capability\('developer_portal', 'full'\);/)
    expect(fnIn(sql, 'set_partner_status')!).toMatch(/begin\s+perform public\.require_capability\('onboarding', 'full'\);/)
    /* The lifecycle's moves and the gates, on the server. */
    expect(fnIn(sql, 'set_partner_status')!).toContain("('live', 'suspended'), ('suspended', 'live'), ('rejected', 'onboarding')")
    expect(fnIn(sql, 'set_partner_status')!).toContain("count(*) filter (where g.status is distinct from 'cleared')")
  })

  it('the shopper functions check the persona and the owner', () => {
    expect(fnIn(sql, 'my_subscription_for_update')!).toContain("coalesce(public.current_persona(), '') <> 'consumer'")
    expect(fnIn(sql, 'my_subscription_for_update')!).toContain('v_s.user_id is distinct from auth.uid()')
    for (const f of ['cancel_my_subscription', 'pause_my_subscription', 'resume_my_subscription']) {
      expect(fnIn(sql, f)!).toContain('v_s := public.my_subscription_for_update(p_id);')
    }
    for (const f of ['discard_unpaid_subscriptions', 'change_my_market', 'request_account_closure', 'cancel_account_closure']) {
      expect(fnIn(sql, f)!).toContain("coalesce(public.current_persona(), '') <> 'consumer'")
    }
    expect(fnIn(sql, 'discard_unpaid_subscriptions')!).toContain('sb.user_id = auth.uid()')
    expect(fnIn(sql, 'discard_unpaid_subscriptions')!).toContain('not exists (select 1 from public.subscription_charge sc')
    expect(fnIn(sql, 'discard_unpaid_subscriptions')!).toMatch(/and exists \(select 1 from public\.orders o\s+where o\.order_ref = sb\.ref and o\.user_id = auth\.uid\(\)\s+and o\.account_id is null and o\.status = 'awaiting_payment'\)/)
    expect(sql.indexOf('function public.my_subscription_for_update(')).toBeLessThan(sql.indexOf('function public.cancel_my_subscription('))
  })

  it("prices checkout's subscription from its order line, in the order's currency", () => {
    const f = fnIn(sql, 'checkout_subscription_terms')!
    expect(f).toContain("o.order_ref = new.ref and o.user_id = v_uid")
    expect(f).toContain("o.account_id is null and o.status = 'awaiting_payment'")
    expect(f).toContain('new.price := v_line.price;')
    expect(f).toContain('new.currency := v_o.currency;')
    expect(f).toContain("new.status := 'pending';")
    expect(f).toContain("new.bundle_price_until := case when v_line.bundle_selection_id is not null")
    expect(f).toContain("errcode = '42501'")
    expect(f).toContain('if v_have >= v_lines then')
    /* First of the BEFORE INSERT triggers, so the guards check the server's values. */
    expect(sql).toContain('create trigger a_checkout_subscription_terms\n  before insert on public.subscriptions')
  })

  it("change_my_market keeps a currency the market takes, else the market's own, and refuses what is in the way", () => {
    const f = fnIn(sql, 'change_my_market')!
    expect(f).toContain('where mc.market_code = v_m.code and mc.currency = v_prof.currency')
    expect(f).toContain("s.status in ('active', 'paused') and s.currency is distinct from v_cur")
    expect(f).toContain("b.status is distinct from 'paid'")
    expect(f.indexOf('if v_bills > 0 then')).toBeLessThan(f.indexOf('update public.consumer_profile cp set market'))
  })

  it('guard_partner_commercials refuses a non-operator on any path, except the first accepted plan', () => {
    const f = fnIn(sql, 'guard_partner_commercials')!
    expect(f).toContain("coalesce(public.current_persona(), '') = 'operator'")
    expect(f).toContain("q.state = 'accepted'")
    for (const c of ['tier', 'tier_id', 'status', 'rating', 'market', 'requirement_version_id']) expect(f).toContain(`new.${c} is distinct from old.${c}`)
    expect(sql).toContain('create trigger guard_partner_commercials\n  before update on public.partners')
  })

  it('fix round 1: a subscription is pending until its order is paid, and goes with an unpaid order (I1)', () => {
    const f = fnIn(sql, 'subscriptions_follow_their_order')!
    expect(f).toContain("if old.status = 'awaiting_payment' and old.order_ref is not null and old.account_id is null then")
    expect(f).toContain("if new.status in ('failed', 'cancelled') then")
    expect(f).toContain("set status = 'active', started_at = now()")
    expect(f.match(/sb\.status = 'pending'/g)?.length).toBe(3)
    expect(f.match(/not exists \(select 1 from public\.subscription_charge sc/g)?.length).toBe(2)
    expect(sql).toContain('create trigger zz_subscriptions_follow_their_order\n  after update of status or delete on public.orders')
    expect(fnIn(sql, 'discard_unpaid_subscriptions')!).toContain("and sb.status = 'pending'")
    /* Existing subscriptions are not rewritten: no UPDATE outside functions and the self-check. */
    const outside = sql.slice(0, sql.indexOf('<<chk>>')).replace(/\$\$[\s\S]*?\$\$/g, '')
    expect(outside).not.toMatch(/update public\.subscriptions/)
  })

  it('fix round 1: a gate is cleared only by onboarding at full (I2)', () => {
    const f = fnIn(sql, 'guard_onboarding_gate_decision')!
    expect(f).toMatch(/begin\s+if auth\.uid\(\) is null or public\.has_capability\('onboarding', 'full'\) then/)
    expect(f).toContain("if tg_op = 'delete' then")
    expect(f).toContain("new.status = 'cleared' or new.reviewed_by is not null")
    expect(f).toContain('new.status is distinct from old.status or new.reviewed_by is distinct from old.reviewed_by')
    expect(sql).toContain('create trigger a_guard_onboarding_gate_decision\n  before insert or update or delete on public.onboarding_gates')
  })

  it('fix round 1: the minors', () => {
    const p = pinned()
    for (const c of ['is_you', 'status', 'spent']) expect(p.consumer_household).toContain(c)
    expect(p.partners).toContain('country')
    expect(fnIn(sql, 'guard_mandatory_notification')!).toContain('coalesce(old.mandatory, false)')
    expect(fnIn(sql, 'change_my_market')!).toContain("string_agg(distinct s.currency, ', ')")
    expect(fnIn(sql, 'change_my_market')!).toContain('you would be billed in %s')
    expect(fnIn(sql, 'set_application_status')!).toContain("case when v_a.status = 'suspended' then coalesce(v_a.suspended_at, now()) else now() end")
    const chk = sql.slice(sql.lastIndexOf('<<chk>>'))
    expect(chk).toContain('s.currency is distinct from v_land')
    /* Re-review N1, N2, N4. */
    const t = fnIn(sql, 'checkout_subscription_terms')!
    expect(t.indexOf('into v_p from public.products p')).toBeLessThan(t.indexOf('if v_dup.ref is not null then'))
    for (const c of ['dual_control', 'waivable', 'owner']) expect(fnIn(sql, 'guard_onboarding_gate_decision')!).toContain(`new.${c} is distinct from old.${c}`)
    expect(fnIn(sql, 'change_my_market')!).toContain("s.status = 'pending' and s.currency is distinct from v_cur")
    expect(chk).toContain('a move to %s went ahead while a subscription waited for payment in %s')
  })

  it('never writes ANY over a subquery', () => {
    expect(sql).not.toMatch(/=\s*any\s*\(\s*\(\s*select/)
  })

  it('keeps the init-plan rule: no IF calls a writing function', () => {
    const writers = 'cancel_my_subscription|pause_my_subscription|resume_my_subscription|discard_unpaid_subscriptions|change_my_market|request_account_closure|cancel_account_closure|set_partner_status|set_application_status'
    const ifs = [...sql.matchAll(/^\s*(?:if|elsif)\b([^;]*?)\bthen\b/gm)].map(m => m[1])
    expect(ifs.length).toBeGreaterThan(30)
    for (const cond of ifs.map(c => c.replace(/'(?:[^']|'')*'/g, "''"))) expect(cond).not.toMatch(new RegExp(`\\b(${writers})\\(`))
  })

  it('re-raises the schema errors before any handler that catches others', () => {
    for (const m of sql.matchAll(/exception\s*\n([\s\S]*?)when others then/g)) {
      expect(m[1]).toContain("when sqlstate '42703' or sqlstate '42883' or sqlstate '42p01' or sqlstate '42804' or sqlstate '42702' then raise;")
    }
    expect(sql).not.toMatch(/exception when others/)
  })

  it('reads no spec 25 column from a base table', () => {
    for (const col of ['buyer_name', 'buyer_email', 'shipping_address', 'msisdn', 'dob', 'contact', 'contact_email', 'contact_name', 'email']) {
      /* Code only: the self-check's messages and lists name columns in strings. */
      const code = sql.replace(/'(?:[^']|'')*'/g, "''")
      for (const m of code.matchAll(new RegExp(`\\b([a-z_]+)\\.${col}\\b`, 'g'))) {
        /* new. and old. are the trigger's row; p. is products, pt.name the seller's own name, written back. */
        const ok = ['new', 'old', 'p', 'm', 'pt', 'a', 'c', 'pol', 'ns'].includes(m[1])
        expect(ok, `${m[1]}.${col}`).toBe(true)
      }
    }
    /* The profile's alias reads no tagged column, its name included. */
    expect(sql.replace(/'(?:[^']|'')*'/g, "''")).not.toMatch(/\bcp\.(name|email|msisdn|dob)\b/)
    for (const t of ['consumer_profile', 'consumer_household', 'orders']) {
      expect(sql).not.toMatch(new RegExp(`select [^;]*\\b(name|email|msisdn|dob|buyer_name|buyer_email|shipping_address)\\b[^;]* from public\\.${t}\\b`))
    }
  })

  it("the self-check covers the spec's list and the negative cases", () => {
    const chk = sql.slice(sql.lastIndexOf('<<chk>>'))
    for (const s of ['set local role anon', "has_column_privilege('authenticated'", 'pinned, and authenticated can update it',
      'a self-service column is no longer updatable', 'the owner changed subscriptions.price directly',
      'the owner could not switch auto-renew on an active subscription', "another shopper''s subscription",
      "an operator cancelled a shopper''s subscription", 'a seller changed partners.plan_id directly',
      "guard_partner_commercials let a seller''s path change its plan", 'a seller set an application status',
      'an operator changed partners.status around set_partner_status', "checkout''s subscription carried",
      'a shopper wrote a subscription with no order', 'a shopper wrote two subscriptions for one order line', "a shopper wrote a subscription on another shopper''s order",
"a seller edited another seller''s row", "a deleted basket order left", 'a paid order left its subscription',
      "checkout''s subscription is %s before its order is paid", 'a seller cleared (or reopened) its own onboarding gate',
      'a seller removed its own onboarding gate', 'the owner switched off a mandatory notification', 'the owner marked a bill paid directly']) {
      expect(chk, s).toContain(s)
    }
  })
})

/* ---- the client: no write in src/ sends a pinned column ---- */

const SRC = fileURLToPath(new URL('../', import.meta.url))
function sources(d: string): string[] {
  const out: string[] = []
  for (const n of readdirSync(d)) {
    const p = join(d, n)
    if (statSync(p).isDirectory()) out.push(...sources(p))
    else if (/\.(ts|tsx)$/.test(n) && !/\.test\.tsx?$/.test(n)) out.push(p)
  }
  return out
}
/** The keys of an object literal's top level: `a, b: x, ...c` -> a, b, ...c. */
function keysOf(body: string): string[] {
  const parts: string[] = []
  let depth = 0, cur = ''
  for (const ch of body) {
    if ('({['.includes(ch)) depth++
    if (')}]'.includes(ch)) depth--
    if (ch === ',' && depth === 0) { parts.push(cur); cur = '' } else cur += ch
  }
  parts.push(cur)
  return parts.map(p => p.trim()).filter(Boolean).map(p => p.startsWith('...') ? p : p.split(':')[0].trim().replace(/^\[|\]$/g, ''))
}

describe('the client writes only self-service columns', () => {
  const p = pinned()
  const files = sources(SRC)

  it('finds the files it scans', () => {
    expect(files.some(f => f.endsWith('SubscriptionsView.tsx'))).toBe(true)
    expect(files.some(f => f.endsWith('AccountView.tsx'))).toBe(true)
  })

  it('no update or upsert on an owner table sends a pinned column, a spread or a whole row', () => {
    const bad: string[] = []
    for (const f of files) {
      const text = readFileSync(f, 'utf8')
      for (const m of text.matchAll(/from\(\s*'([a-z_]+)'\s*\)\s*\.(update|upsert)\(\s*(\{)?/g)) {
        const table = m[1]
        if (!TABLES.includes(table)) continue
        const where = `${f.slice(SRC.length)}: ${table}.${m[2]}`
        if (m[2] === 'upsert' || !m[3]) { bad.push(`${where} (not a literal object)`); continue }
        if (table === 'consumer_bills') { bad.push(`${where} (no client update on bills)`); continue }
        let i = m.index! + m[0].length, depth = 1
        const start = i
        while (i < text.length && depth > 0) { if (text[i] === '{') depth++; if (text[i] === '}') depth--; i++ }
        for (const k of keysOf(text.slice(start, i - 1))) {
          if (k.startsWith('...')) bad.push(`${where} spreads ${k}`)
          else if ((p[table] ?? []).includes(k)) bad.push(`${where} sends pinned ${k}`)
        }
      }
    }
    expect(bad).toEqual([])
  })

  it('no client deletes a subscription, a bill or a profile directly', () => {
    for (const f of files) {
      const text = readFileSync(f, 'utf8')
      expect(text, f).not.toMatch(/from\(\s*'(subscriptions|consumer_bills|consumer_profile)'\s*\)\s*\.delete\(/)
    }
  })

  it('the moved call sites use their functions', () => {
    const at = (n: string) => readFileSync(files.find(f => f.endsWith(n))!, 'utf8')
    expect(at('SubscriptionsView.tsx')).toContain('cancelMySubscription(s.id)')
    expect(at('SubscriptionsView.tsx')).toContain('resumeMySubscription(s.id)')
    expect(at('Checkout.tsx')).toContain('discardUnpaidSubscriptions(refs)')
    expect(at('PrivacyCard.tsx')).toContain('requestAccountClosure(reason)')
    expect(at('PrivacyCard.tsx')).toContain('cancelAccountClosure()')
    expect(at('partnerRepo.ts')).toContain('setPartnerStatus(partnerId, to, reason)')
    expect(at('onboardingRepo.ts')).toContain("setPartnerStatus(partnerId, 'live'")
    expect(at('devPortalRepo.ts')).toContain("supabase.rpc('set_application_status'")
    expect(at('AccountView.tsx')).toContain('signOutEverywhere()')
    expect(at('AccountView.tsx')).not.toMatch(/mfa_enabled:|active_sessions:|dob_source:/)
  })
})
