// 20261229200000, checked without a database (spec 38 part 2): one
// transaction that checks itself last; the wrapper and the order insert
// policy are their latest copies with only the stated changes; attempts and
// saved cards are written only by functions; no grant to anon; the
// service-only functions; no ANY over a subquery; the init-plan rule;
// callees before callers; no spec 25 column read.
import { describe, it, expect } from 'vitest'
import { readFileSync, readdirSync } from 'node:fs'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const FILE = '20261229200000_payments_are_decided_by_the_server.sql'
const read = (name: string) => readFileSync(new URL(name, dir), 'utf8').replace(/\r\n/g, '\n')
const strip = (s: string) => s.replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()
const raw = read(FILE)
const sql = strip(raw)
const norm = (s: string) => strip(s).replace(/public\./g, '').replace(/\s+/g, ' ').trim()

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
const created = [...sql.matchAll(/create (?:or replace )?function (?!pg_temp\.)(?:public\.)?([a-z0-9_]+)\s*\(/g)].map(m => m[1])

describe('payments are decided by the server, as a migration', () => {
  it('sorts right after spec 38 part 1', () => {
    const files = readdirSync(dir).filter(f => f.endsWith('.sql')).sort()
    expect(files.indexOf(FILE)).toBe(files.indexOf('20261229100000_signed_out_runs_nothing_it_should_not.sql') + 1)
  })

  it('is one transaction that checks itself last, rolled back with ZZ999, and reloads the API', () => {
    expect(sql.trim().startsWith('begin;')).toBe(true)
    expect(sql.match(/^begin;$/gm)?.length).toBe(1)
    expect(sql.match(/^commit;$/gm)?.length).toBe(1)
    expect(sql).toMatch(/notify pgrst, 'reload schema';\s*commit;\s*$/)
    const last = sql.slice(sql.lastIndexOf('<<chk>>'))
    expect(last).toContain("raise exception using errcode = 'zz999'")
    expect(last).toContain("exception when sqlstate 'zz999' then")
    expect(sql.lastIndexOf('<<chk>>')).toBeGreaterThan(sql.lastIndexOf('create or replace function'))
  })

  it('checks what it needs first', () => {
    const pre = sql.slice(sql.indexOf('<<pre>>'), sql.indexOf('end pre $$;'))
    for (const need of ["public.has_capability(text,text)", 'public.settle_payment_attempt_core(text,text,text,text,text,integer,numeric,text)',
      'public.order_tax_basis(text)', "p.proname = 'create_secret'"]) expect(pre).toContain(need)
    expect(pre).toContain('apply 20261229100000')
  })

  it('the wrapper is the latest copy, refusing everything but cancelled with 42501', () => {
    const was = latestBefore('settle_payment_attempt', '$function$')
    expect(was.file).toBe('20261220200000_device_financing.sql')
    const now = fnIn(sql, 'settle_payment_attempt', '$function$')!
    const added = `if p_outcome is distinct from 'cancelled' then
    raise exception using errcode = '42501', message = 'a payment''s result comes from the provider, not the browser.';
  end if;`
    expect(norm(now)).toContain(norm(added))
    expect(norm(now).replace(norm(added), ' ').replace(/\s+/g, ' ')).toBe(norm(was.body).replace(/\s+/g, ' '))
    /* Before the attempt is read: a refused caller learns nothing about it. */
    expect(now.indexOf("p_outcome is distinct from 'cancelled'")).toBeLessThan(now.indexOf('select * into a from payment_attempts'))
    /* A null outcome is not cancelled (fix round 1, C1). */
    expect(now).not.toContain("p_outcome <> 'cancelled'")
    expect(raw).toContain('Latest copy: 20261220200000_device_financing.sql.')
    expect(sql).toContain('revoke all on function public.settle_payment_attempt(text,text,text,text,text,integer,numeric,text) from public, anon;')
  })

  it('the core is the latest copy, refusing a null outcome (fix round 1, C1)', () => {
    const was = latestBefore('settle_payment_attempt_core', '$function$')
    expect(was.file).toBe('20261220200000_device_financing.sql')
    const now = fnIn(sql, 'settle_payment_attempt_core', '$function$')!
    const before = `if p_outcome not in ('succeeded', 'failed', 'cancelled', 'expired') then
    raise exception 'a payment is not %.', p_outcome;
  end if;`
    const after = `if p_outcome is null or p_outcome not in ('succeeded', 'failed', 'cancelled', 'expired') then
    raise exception 'a payment is not %.', coalesce(p_outcome, 'without an outcome');
  end if;`
    expect(norm(now)).toContain(norm(after))
    expect(norm(now).replace(norm(after), norm(before))).toBe(norm(was.body))
    expect(sql).toContain('revoke all on function public.settle_payment_attempt_core(text,text,text,text,text,integer,numeric,text) from public, anon, authenticated;')
    expect(sql).not.toMatch(/grant execute on function public\.settle_payment_attempt_core/)
    const last = sql.slice(sql.lastIndexOf('<<chk>>'))
    expect(last).toContain("format('select public.settle_payment_attempt(%l, null)', v_att)")
    expect(last).toContain("format('select public.settle_payment_attempt(%l, null, null, null, null, 6, 100, ''zz999'')', v_att)")
    expect(last).toContain("'select public.settle_payment_attempt_core(''pa-zz999-i2'', null)'")
    expect(last).toContain("v_res := public.settle_payment_attempt(v_att, 'bogus');")
  })

  it('refuses a basket line of none or fewer, by trigger and by constraint (fix round 1, C2)', () => {
    const rp = fnIn(sql, 'reprice_order_item')!
    expect(rp).toContain('if new.quantity is null or new.quantity < 1 or new.quantity > 999 then')
    const pan = sql.slice(sql.indexOf('<<pan>>'), sql.indexOf('end pan $$;'))
    expect(pan).toContain('where i.quantity <= 0;')
    expect(pan).toContain('add constraint order_items_quantity_positive check (quantity > 0) not valid;')
    expect(pan).toContain('add constraint order_items_quantity_positive check (quantity > 0);')
    const last = sql.slice(sql.lastIndexOf('<<chk>>'))
    expect(last).toContain('foreach v_q in array array[-1, 0] loop')
  })

  it('never drops a late success: it is failed with a refund due, stamped and alerted (fix round 1, I1)', () => {
    const ing = fnIn(sql, 'ingest_payment_event')!
    const late = ing.indexOf("if v_outcome = 'succeeded' and a.state not in ('initiated', 'succeeded') then")
    expect(late).toBeGreaterThan(0)
    /* Before the stale refusal and the core's "already" answer. */
    expect(late).toBeLessThan(ing.indexOf('if a.decided_at is not null and v_at < a.decided_at then'))
    const branch = ing.slice(late, ing.indexOf('end if;', ing.indexOf("return jsonb_build_object('result', 'late_success'", late)))
    expect(branch).toContain('late_capture_at = now()')
    expect(branch).toContain("refund_due = (pa.purpose = 'order' and pa.refunded_at is null) or pa.refund_due")
    expect(branch).toContain('perform public.payment_alert(')
    expect(sql).toContain('alter table public.payment_attempts add column if not exists late_capture_at timestamptz;')
    const last = sql.slice(sql.lastIndexOf('<<chk>>'))
    expect(last).toContain("v_r5 ->> 'result' is distinct from 'late_success'")
  })

  it('reads a missing mode as live, refuses a truncate, and locks attempts before going live (M4, M5)', () => {
    expect(fnIn(sql, 'payment_mode_now')).toContain("where ps.id), 'live')")
    expect(sql).toContain('before truncate on public.payment_settings')
    expect(fnIn(sql, 'guard_payment_settings')).toContain('lock table public.payment_attempts in share mode;')
  })

  it('keeps PSP tokens where no client role reads them, and masks saved mobile numbers (M6, M7)', () => {
    expect(sql).not.toMatch(/consumer_payment_methods add column if not exists psp_token/)
    expect(sql).toContain('create table if not exists public.consumer_payment_tokens (')
    expect(sql).toContain('revoke all on table public.consumer_payment_tokens from public, anon, authenticated;')
    expect(sql).toContain('grant select on table public.consumer_payment_tokens to service_role;')
    expect(sql).not.toMatch(/create policy [^;]* on public\.consumer_payment_tokens/)
    expect(sql).toContain('set detail = public.payment_mask_msisdn(c.detail)')
  })

  it('answers a double start in words (M9)', () => {
    const sp = fnIn(sql, 'start_payment')!
    expect(sp).toContain('exception when unique_violation then')
  })

  it('the order insert policy is the latest copy with only the payment clause changed', () => {
    const was = read('20261127100000_orders_are_records_once_paid.sql')
    const old = `create policy "owner_insert_orders" on public.orders for insert to authenticated
  with check (user_id = auth.uid() and current_persona() = 'consumer'
              and status = 'awaiting_payment' and account_id is null
              and (payment_ref is null
                   or exists (select 1 from public.payment_attempts pa
                               where pa.reference = orders.payment_ref
                                 and pa.user_id = auth.uid()
                                 and pa.state = 'initiated')));`
    expect(was).toContain(old)
    const now = `create policy "owner_insert_orders" on public.orders for insert to authenticated
  with check (user_id = auth.uid() and current_persona() = 'consumer'
              and status = 'awaiting_payment' and account_id is null
              and (payment_ref is null or public.payment_ref_open(payment_ref)));`
    expect(raw).toContain(now)
    expect(raw).toContain('Latest copy: 20261127100000_orders_are_records_once_paid.sql.')
    const open = fnIn(sql, 'payment_ref_open')!
    expect(open).toContain("pa.user_id is distinct from auth.uid() or pa.state <> 'initiated'")
    /* Defined before the policy that calls it. */
    expect(sql.indexOf('function public.payment_ref_open(')).toBeLessThan(sql.indexOf('create policy "owner_insert_orders"'))
  })

  it('drops owner_start_payment_attempts and takes every write on attempts and saved cards off the client', () => {
    expect(sql).toContain('drop policy if exists owner_start_payment_attempts on public.payment_attempts;')
    expect(sql).toContain('revoke insert, update, delete on table public.payment_attempts from anon, authenticated;')
    for (const p of ['owner_insert', 'owner_update', 'owner_delete']) {
      expect(sql).toContain(`drop policy if exists "${p}_consumer_payment_methods" on public.consumer_payment_methods;`)
    }
    expect(sql).toContain('revoke insert, update, delete on table public.consumer_payment_methods from anon, authenticated;')
    expect(sql).not.toMatch(/create policy [^;]* on public\.(payment_attempts|consumer_payment_methods)/)
  })

  it('marks every existing attempt sandbox without an UPDATE, and starts in sandbox mode', () => {
    expect(sql).toContain('alter table public.payment_attempts add column if not exists sandbox boolean not null default true;')
    expect(sql.indexOf('alter table public.payment_attempts alter column sandbox set default false;'))
      .toBeGreaterThan(sql.indexOf('add column if not exists sandbox boolean not null default true'))
    expect(sql).toContain("insert into public.payment_settings (id, mode) values (true, 'sandbox') on conflict (id) do nothing;")
    expect(sql).not.toMatch(/update public\.payment_attempts[^;]*set sandbox/)
  })

  it('never goes from live back to sandbox, nor live with sandbox payments, whoever writes', () => {
    const guard = fnIn(sql, 'guard_payment_settings')!
    expect(guard).toContain("if old.mode = 'live' and new.mode = 'sandbox' then")
    expect(guard).toContain('from public.payment_attempts pa where pa.sandbox')
    expect(sql).toContain('before insert or update or delete on public.payment_settings')
    const save = fnIn(sql, 'save_payment_mode')!
    expect(save).toContain("perform public.require_capability('billing', 'full');")
    expect(save).toContain("pp.verified_at is not null and pp.psp <> 'sandbox'")
  })

  it('starts a payment at the server amount, refusing one the shopper did not see', () => {
    const sp = fnIn(sql, 'start_payment')!
    expect(sp).toContain("if abs(v_amount - p_expected_amount) > 0.005 then")
    expect(raw).toContain("'The price changed. Refresh the basket and check the new total.'")
    expect(sp).toContain('coalesce(sum(o.total), 0)')
    expect(sp).toContain("raise exception using errcode = '42501', message = 'that basket is not yours to pay for.';")
    expect(sp).toContain("raise exception using errcode = '42501', message = 'that wallet is not yours to top up.';")
    /* The owner, the amount, the money and the sandbox flag are the server's. */
    expect(sp).toContain('(v_id, v_ref, v_uid, v_wallet, v_order, v_purpose, round(v_amount, 2), v_currency,')
    expect(sp).not.toContain('p_user')
  })

  it('lets only the owner play a sandbox payment, only in sandbox mode, only on a sandbox attempt', () => {
    const sim = fnIn(sql, 'payment_sandbox_simulate')!
    expect(sim).toContain("if public.payment_mode_now() is distinct from 'sandbox' then")
    expect(sim).toContain('if not a.sandbox then')
    expect(sim).toContain('v_mine := a.user_id is not distinct from auth.uid();')
    expect(sim).toContain("p_outcome not in ('succeeded', 'failed')")
    expect(sim).toContain("'sandbox'")
    expect(raw).toContain("'Sandbox only: stands in for the payment provider. Refused in live mode.'")
  })

  it('ingests a provider event once, refuses a stale one and fails an amount mismatch', () => {
    const ing = fnIn(sql, 'ingest_payment_event')!
    expect(ing).toContain('on conflict (psp, event_id) do nothing')
    expect(ing).toContain("return jsonb_build_object('result', 'duplicate');")
    expect(ing).toContain('if a.decided_at is not null and v_at < a.decided_at then')
    expect(ing).toContain('if round(v_amount, 2) <> a.amount or v_curr <> a.currency then')
    expect(ing).toContain('(amount mismatch)')
    expect(ing).toContain('perform public.payment_alert(')
    expect(ing).toContain('if not public.financing_is_service() then')
  })

  it('grants nothing to anon, and the service-only functions to the service role alone', () => {
    expect(sql).not.toMatch(/grant [^;]* to [^;]*\banon\b/)
    for (const sig of ['ingest_payment_event(jsonb)', 'payment_secret(text)', 'save_payment_method(jsonb)']) {
      expect(sql).toContain(`revoke all on function public.${sig} from public, anon, authenticated;`)
      expect(sql).toContain(`grant execute on function public.${sig} to service_role;`)
      expect(sql).not.toContain(`grant execute on function public.${sig} to authenticated`)
    }
    for (const name of created) {
      expect(sql, name).toMatch(new RegExp(`revoke all on function public\\.${name}\\([^)]*\\) from public, anon`))
    }
    expect(created.length).toBeGreaterThan(20)
  })

  it('reads the Vault secret only by its name pattern', () => {
    const sec = fnIn(sql, 'payment_secret')!
    expect(sec).toContain("p_name !~ '^payment_webhook_[a-z][a-z0-9_]{1,31}$'")
    expect(sec).toContain("execute 'select decrypted_secret from vault.decrypted_secrets where name = $1 limit 1' into v_s using p_name;")
  })

  it('reprices basket lines and totals basket orders, leaving bundle lines to their own guard', () => {
    const rp = fnIn(sql, 'reprice_order_item')!
    expect(rp).toContain('if new.bundle_selection_id is not null then')
    expect(rp).toContain("raise exception 'this product has no price in %.'")
    expect(rp).toContain("v_o.account_id is not null or v_o.status is distinct from 'awaiting_payment'")
    expect(sql).toContain('create trigger zz_reprice_order_item\n  before insert or update of product_id, quantity, price, order_id on public.order_items')
    expect(sql).toContain('create trigger zz_total_order\n  after insert or delete or update of product_id, quantity, price, order_id on public.order_items')
    expect(sql).toContain('create trigger zz_zero_basket_order_totals\n  before insert on public.orders')
    expect(sql).toContain('public.order_tax_basis(v_ref)')
    /* A clean-up that empties an unpaid basket does not total it (the order goes next). */
    const tol = fnIn(sql, 'total_order_from_lines')!
    expect(tol).toContain('if exists (select 1 from public.order_items i where i.order_id = old.order_id) then')
  })

  it('has the PAN-shaped guards, validated first', () => {
    const pan = sql.slice(sql.indexOf('<<pan>>'), sql.indexOf('end pan $$;'))
    expect(pan).toContain("where pa.instrument ~ '[0-9]{12,}'")
    expect(pan).toContain('not valid;')
    expect(pan).toContain("raise notice 'spec 38 part 2: % payment attempts carry a pan-shaped instrument")
  })

  it('never writes = any ((select ...)), and calls no writing function inside an IF', () => {
    expect(sql).not.toMatch(/=\s*any\s*\(\s*\(\s*select/)
    for (const line of sql.split('\n')) {
      if (/^\s*(if|elsif)\b/.test(line)) {
        expect(line, line).not.toMatch(/start_payment\(|payment_sandbox_simulate\(|ingest_payment_event\(|save_payment_method\(|payment_sandbox_tokenise\(/)
      }
    }
  })

  it('defines each LANGUAGE sql callee before its caller', () => {
    expect(sql.indexOf('function public.payment_mask_upi(')).toBeLessThan(sql.indexOf('function public.payment_instrument_label('))
    expect(sql.indexOf('function public.payment_mask_msisdn(')).toBeLessThan(sql.indexOf('function public.payment_instrument_label('))
    expect(sql.indexOf('create table if not exists public.payment_settings')).toBeLessThan(sql.indexOf('function public.payment_mode_now('))
  })

  it('reads no spec 25 tagged column from a base table', () => {
    for (const col of ['buyer_name', 'buyer_email', 'shipping_address', '.holder', 'msisdn from', 'consumer_profile.name', 'cp.name', 'cp.email', 'cp.msisdn']) {
      expect(sql, col).not.toContain(col)
    }
    /* `holder` is written (empty) for a token card, never read. */
    expect(sql.match(/\bholder\b/g)?.length).toBe(1)
    expect(sql).not.toMatch(/select \* (into \w+ )?from public\.(orders|consumer_payment_methods|consumer_profile)\b/)
  })

  it('self-checks the cases the spec lists', () => {
    const last = sql.slice(sql.lastIndexOf('<<chk>>'))
    for (const s of [
      "format('select public.settle_payment_attempt(%l, ''succeeded''", // the wrapper refuses succeeded
      "public.start_payment('order', 'pay-zz999-p2', v_meth, v_t + 1)", // a wrong expected amount
      "values (gen_random_uuid(), v_oid, v_prod, 'zz999 self-check line', 1, 2,", // a line at price 1
      "update public.payment_settings ps set mode = 'live' where ps.id;", // live refused with sandbox payments
      "'evt_zz999_1'", "v_r2 ->> 'result' is distinct from 'duplicate'", // a duplicate event
      "'amount', 11", "like '%amount mismatch%'",                      // an amount mismatch
      "set local role anon;",                                           // anon
      "pr.persona = 'enterprise'",                                      // a wrong persona
      "json_build_object('sub', v_other",                               // another shopper
      'check_violation',                                                // the PAN guard
    ]) expect(last, s).toContain(s)
  })
})
