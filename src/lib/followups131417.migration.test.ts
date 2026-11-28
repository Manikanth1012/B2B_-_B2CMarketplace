// 20261128100000, checked without a database: the follow-ups to specs 13, 14
// and 17. Each replaced function is the latest copy with only its change.
import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const strip = (s: string) => s.replace(/\r\n/g, '\n').replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()
const read = (name: string) => strip(readFileSync(new URL(name, dir), 'utf8'))

const fu = read('20261128100000_followups_for_specs_13_14_17.sql')
const risk = read('20261113600000_orders_and_accounts_are_scored_for_risk.sql')
const records = read('20261127100000_orders_are_records_once_paid.sql')
const billing = read('20261126100000_subscriptions_billed_monthly_and_invoices_go_overdue.sql')
const parts = read('20260810000000_one_order_is_one_state_however_many_parts_it_has.sql')

function fn(src: string, name: string): string {
  const re = new RegExp(`create or replace function (public\\.)?${name}\\(`)
  const m = re.exec(src)
  expect(m, `${name} is not defined here`).not.toBeNull()
  const rest = src.slice(m!.index)
  const tag = /as (\$[a-z_]*\$)/.exec(rest)
  expect(tag, `${name} has no dollar-quoted body`).not.toBeNull()
  const open = rest.indexOf(tag![1])
  const close = rest.indexOf(tag![1], open + tag![1].length)
  return rest.slice(0, close + tag![1].length)
}
const squash = (s: string) => s.replace(/\s+/g, ' ').trim()
function cut(s: string, from: string, to: string): string {
  const i = s.indexOf(from)
  expect(i, `no "${from}"`).toBeGreaterThanOrEqual(0)
  const j = s.indexOf(to, i)
  expect(j, `no "${to}" after "${from}"`).toBeGreaterThan(i)
  return s.slice(0, i) + s.slice(j + to.length)
}

describe('the follow-ups to specs 13, 14 and 17, as a migration', () => {
  it('is one transaction that checks itself last, as the scheduler, rolled back', () => {
    expect(fu.trim().startsWith('begin;')).toBe(true)
    expect(fu.trim().endsWith('commit;')).toBe(true)
    expect(fu.match(/^begin;$/gm)?.length).toBe(1)
    expect(fu.match(/^commit;$/gm)?.length).toBe(1)
    const last = fu.slice(fu.lastIndexOf('do $$'))
    expect(last).toContain('if not public.is_scheduler() then')
    expect(last).toContain("raise exception using errcode = 'zz999'")
    expect(last).toContain("exception when sqlstate 'zz999' then")
    expect(last).toContain('set local role authenticated;')
    expect(last).toContain("set_config('request.jwt.claims'")
  })

  it('leaves the night and the baskets to 20261127400000', () => {
    expect(fu).not.toMatch(/create or replace function (public\.)?run_nightly\(/)
    expect(fu).not.toMatch(/create or replace function (public\.)?run_baskets/)
    expect(fu).not.toMatch(/create or replace function (public\.)?run_invoicing\(/)
  })

  it('1 and 6: settle is the latest copy plus the total check and the fault trace', () => {
    const now = fn(fu, 'settle_payment_attempt')
    const was = fn(risk, 'settle_payment_attempt')
    expect(now).toContain('abs(v_owed - a.amount) > 0.01')
    expect(now).toContain("differs from the orders'' total")
    expect(now).toContain('refund_due = true')
    expect(now).toContain("'score_failed'")
    let back = cut(now, '  v_owed     numeric;', '  v_short    text;\n')
    back = cut(back, '    select coalesce(sum(o.total), 0), count(*)', "'refund_due', true);\n    end if;\n")
    back = cut(back, '          <<trace>>', '          end trace;\n')
    /* A provider retry of a refund-due payment is told so again. */
    expect(now).toContain("'note', a.failure_reason, 'reason', a.failure_reason, 'refund_due', true);")
    back = cut(back, '    if a.refund_due then', "'refund_due', true);\n    end if;\n")
    expect(squash(back)).toBe(squash(was))
  })

  it('1: the operator marks a refund done at the provider, with a note, audited', () => {
    const f = fn(fu, 'mark_provider_refund_done')
    expect(f).toContain("if public.current_persona() is distinct from 'operator' then")
    expect(f).toContain('if v_note is null then')
    expect(f).toContain('if not a.refund_due then')
    expect(f).toContain('set refund_due = false, refunded_at = mr.v_at, refunded_by = mr.v_by, refund_note = mr.v_note')
    expect(f).toContain('insert into public.operator_audit_log')
    for (const c of ['refunded_at timestamptz', 'refunded_by text', 'refund_note text']) {
      expect(fu).toContain(`alter table public.payment_attempts add column if not exists ${c};`)
    }
    expect(fu).toContain('alter table public.payment_attempts drop constraint if exists payment_attempts_refunded_check;')
    expect(fu).toContain('revoke all on function public.mark_provider_refund_done(text, text) from public, anon;')
  })

  it('6: order_risk has a status and a fault, with named checks', () => {
    expect(fu).toContain("alter table public.order_risk add column if not exists status text not null default 'scored';")
    expect(fu).toContain('alter table public.order_risk add column if not exists fault text;')
    expect(fu).toContain('alter table public.order_risk drop constraint if exists order_risk_status_check;')
    expect(fu).toContain('alter table public.order_risk drop constraint if exists order_risk_scored_check;')
  })

  it('2: restate_order runs as definer, for a seller only on their own part and only the status', () => {
    const now = fn(fu, 'restate_order')
    expect(fn(parts, 'restate_order')).not.toContain('security definer')
    expect(now).toContain('security definer')
    expect(now).toContain("v_partner is distinct from public.current_partner_id()")
    expect(now).toContain("v_status in ('awaiting_payment', 'held', 'cancelled')")
    expect(now).toContain("set_config('aventa.restate_order', 'on', true)")
    expect(now).toContain("set_config('aventa.restate_order', 'off', true)")
    expect(now).toContain('update public.orders o set status = ro.v_derived where o.id = ro.v_order;')
    expect(now).toContain('or new.order_id is distinct from old.order_id')
  })

  it('2: a part stays on its order, and a seller changes only its state and carriage', () => {
    const g = fn(fu, 'guard_order_part_edit')
    expect(g).toContain("v_moves   text[] := array['state', 'carrier', 'tracking_ref', 'despatched_on', 'delivered_on'];")
    expect(g).toContain('if new.order_id is distinct from old.order_id or new.partner_id is distinct from old.partner_id then')
    expect(g).toContain("if v_persona is null or v_persona = 'operator' then")
    expect(squash(fu)).toContain(squash(`create trigger a_guard_order_part_edit
      before update on public.order_part
      for each row execute function public.guard_order_part_edit();`))
  })

  it('1: a refused payment is marked for a refund at the provider', () => {
    expect(fu).toContain('alter table public.payment_attempts add column if not exists refund_due boolean not null default false;')
    expect(fu).toContain('alter table public.payment_attempts drop constraint if exists payment_attempts_refund_due_check;')
  })

  it('2: the two guards are the latest copies, passing the restatement only for the status', () => {
    const pass = "coalesce(current_setting('aventa.restate_order', true), '') = 'on'"
    const same = "(to_jsonb(new) - 'status') = (to_jsonb(old) - 'status')"
    for (const [name, src] of [['guard_order_fulfilment', risk], ['guard_order_currency', records]] as const) {
      const now = fn(fu, name)
      expect(now).toContain(pass)
      expect(now).toContain(same)
      expect(now).toContain('new.status is not distinct from public.order_state_from_parts(new.id)')
      expect(now).toContain("raise exception 'an order''s header is restated from its parts: only its status, to what the parts say.';")
      const back = name === 'guard_order_fulfilment'
        ? cut(now, "  if coalesce(current_setting('aventa.restate_order'", "to what the parts say.';\n  end if;\n")
        : cut(now, "  if tg_op = 'update' and coalesce(current_setting('aventa.restate_order'", "to what the parts say.';\n  end if;\n")
      expect(squash(back)).toBe(squash(fn(src, name)))
    }
  })

  it('8: the seller policies hide an order cancelled after a fraud review', () => {
    expect(fu).toContain('using (partner_supplies_order(id) and status <> \'held\' and not public.order_fraud_cancelled(id));')
    expect(fu).toContain('using (partner_id = current_partner_id() and not public.order_ref_fraud_cancelled(order_ref));')
    expect(squash(fu)).toContain(squash(`create policy partner_read_order_part on order_part for select
      using (public.partner_supplies_order(order_id) and not public.order_is_held(order_id)
             and not public.order_fraud_cancelled(order_id));`))
  })

  it('4 and 5: billing keeps its header and totals, adds part months and -S2', () => {
    const was = fn(billing, 'bill_account_subscriptions')
    const now = fn(fu, 'bill_account_subscriptions')
    /* The header and totals moved out, unchanged. */
    expect(squash(fn(fu, 'open_subscription_invoice'))).toContain(squash(`
      insert into public.enterprise_invoices
        (id, account_id, period, kind, issued, due, recurring, oneoff, tax_rate, tax, total,
         status, paid_on, po_ref, note, sort_order, market, currency, fx_rate, fx_as_of)`))
    expect(was).toContain("v_note := format('subscriptions for %s, billed monthly.', to_char(v_period, 'mon yyyy'));")
    expect(fn(fu, 'open_subscription_invoice')).toContain("v_note := format('subscriptions for %s, billed monthly.', to_char(p_period, 'mon yyyy'));")
    expect(now).toContain("format('inv-%s-%s-%s-s', replace(g.account_id, 'ent-', ''), to_char(v_period, 'yyyymm'), g.currency)")
    expect(now).toContain("format('inv-%s-%s-%s-s2', replace(k.account_id, 'ent-', ''), to_char(k.month, 'yyyymm'), k.currency)")
    expect(now).toContain('part month %s–%s %s')
    expect(now).toContain('not public.subscription_billed_for(z.id, z.month)')
    expect(now).toContain("'supplementary', n_s2, 'part_months', n_part")
    /* One month of catch-up at most, in both places. */
    expect(squash(now).split(squash(`greatest(date_trunc('month', s.started)::date, date '2026-08-01',
      (bs.v_period - interval '1 month')::date)::timestamp`)).length).toBe(3)
    /* Not -S on top of -S2, and nothing billed twice. */
    expect(now).toContain("where i.id = v_id || '2'")
    expect(now).toContain('and not public.subscription_billed_for(s.id, bs.v_period)')
    /* The line maths exact: the rounded unit price times the quantity. */
    expect(now).toContain('round(y.unit_price * y.days / y.dim, 2) * y.quantity')
    expect(fu).toContain('alter table public.enterprise_invoice_lines add column if not exists covers_month date;')
    /* Nothing updates a raised invoice but its own totals as it is raised. */
    expect(now).not.toMatch(/update public\.enterprise_invoices/)
    for (const f of ['bill_account_subscriptions(date)', 'open_subscription_invoice(text, text, date, date, text, boolean)',
      'close_subscription_invoice(text, numeric)', 'subscription_billed_for(text, date)']) {
      expect(fu).toContain(`revoke all on function public.${f} from public, anon, authenticated;`)
    }
  })

  it('tells the Scheduled jobs article which missed months are caught up', () => {
    expect(fu).toContain("where view = 'op-jobs'")
    expect(fu).toContain('is not billed automatically')
  })

  it('says so loudly when the billing self-check is skipped', () => {
    expect(fu).toContain("raise notice 'billing self-check skipped:")
  })

  it('tells the Risk help article about the seller and the window', () => {
    expect(fu).toContain("where view = 'op-risk'")
    expect(fu).toContain("and body::text not like '%counted from the decision%';")
  })
})
