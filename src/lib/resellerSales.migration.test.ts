// 20261225100000, checked without a database: channel and reseller sales (spec 35).
import { describe, it, expect } from 'vitest'
import { readFileSync, readdirSync } from 'node:fs'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const FILE = '20261225100000_channel_reseller_sales.sql'
const read = (name: string) => readFileSync(new URL(name, dir), 'utf8').replace(/\r\n/g, '\n')
const strip = (s: string) => s.replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()
const raw = read(FILE)
const sql = strip(raw)

function fnIn(text: string, name: string): string | null {
  const m = new RegExp(`create (or replace )?function (public\\.)?${name}\\(`).exec(text)
  if (!m) return null
  const open = text.indexOf('$$', m.index)
  const close = text.indexOf('$$;', open + 2)
  return text.slice(m.index, close + 3)
}
const fn = (name: string) => {
  const f = fnIn(sql, name)
  expect(f, `${name} is not defined`).not.toBeNull()
  return f!
}
function previous(name: string): { file: string; body: string } {
  const files = readdirSync(dir).filter(f => f.endsWith('.sql') && f < FILE).sort().reverse()
  for (const f of files) {
    const body = fnIn(strip(read(f)), name)
    if (body) return { file: f, body }
  }
  throw new Error(`no earlier definition of ${name}`)
}
const lines = (s: string) => s.split('\n').map(l => l.replace(/public\./g, '').replace(/\s+/g, ' ').trim()).filter(Boolean)

/** Every line of the old body is still in the new one, in order, except the ones named as changed. */
function keepsEveryLine(oldBody: string, newBody: string, changed: string[] = []) {
  const n = lines(newBody)
  let at = 0
  const missing: string[] = []
  for (const l of lines(oldBody)) {
    const i = n.indexOf(l, at)
    if (i < 0) missing.push(l)
    else at = i + 1
  }
  expect(missing.filter(l => !changed.some(c => l.includes(c)))).toEqual([])
}

const selfCheck = sql.slice(sql.lastIndexOf('<<chk>>'))

describe('the channel and reseller sales migration', () => {
  it('is one transaction ending with the schema reload', () => {
    expect(sql.trimStart().startsWith('begin;')).toBe(true)
    expect(sql.trimEnd().endsWith('commit;')).toBe(true)
    expect(sql).toContain("notify pgrst, 'reload schema'")
  })

  it('copies each replaced function from its latest source, changed only as the spec says', () => {
    const cases: [string, string, string[]][] = [
      ['post_settlement_line', '20261220100000', ["('order.gross', 'g', case when v_acc", "('order.refund', 'r', case when v_acc", "('order.collected', 'k', v_coll)) as x"]],
      ['settlement_line_unbalanced', '20261220100000', ["('order.gross', case when v_acc", "('order.refund', case when v_acc", "('order.collected', v_coll)) as x", 'elsif v_mov <> v_l.gross - v_l.refunds then', "against %s collected.', v_clr, v_mov, v_l.gross - v_l.refunds"]],
      ['settlement_write_items', '20261221100000', ['and l.occurred_on > (wi.v_on - interval']],
      ['apply_category_plan_rates', '20261221100000', ['and l.occurred_on > (p_to - interval']],
      ['write_subscription_settlement_line', '20261220100000', ['and l.occurred_on > (wss.v_on - interval']],
      ['retry_settlement_holds', '20261216100000', ['v_n := settlement_try(v_f.kind, v_f.ref);']],
      ['save_commission_plan', '20261213100000', ['payment_fee_pct, payment_fee_flat)', 'v_fpct, v_fflat);', 'v_fpct, v_fflat, v_old.id);',
        'payment_fee_pct, payment_fee_flat, supersedes)', 'and v_old.payment_fee_pct = v_fpct and v_old.payment_fee_flat = v_fflat then',
        'v_moves := v_old.model <> v_model', 'fees = v_fees, cycle = v_cycle, hold = v_hold, payment_fee_pct = v_fpct, payment_fee_flat = v_fflat',
        'payment_fee_pct, payment_fee_flat)']],
      ['commission_plan_used', '20261213100000', []],
      ['create_requirement_draft', '20261201100000', ["if p_audience not in ('seller', 'business', 'shopper') then"]],
      ['report_totals', '20261219100000', ["'spend_against_budget', 'requisition_approvals', 'usage'])) then"]],
      ['report_sales_by_category', '20261216200000', ['create function']],
      ['report_revenue_by_market', '20261215200000', ['create function']],
      ['report_commission_by_seller', '20261215200000', ['create function']],
    ]
    for (const [name, source, changed] of cases) {
      const prev = previous(name)
      expect(prev.file.startsWith(source), `${name} was copied from ${source}, but the latest is ${prev.file}`).toBe(true)
      keepsEveryLine(prev.body, fn(name), changed)
    }
  })

  it('keeps the earlier changes: tax basis, relief, protection, financing untouched', () => {
    expect(fn('settlement_write_items')).toContain('commission_relief')
    expect(fn('settlement_write_items')).toContain('protection_hold_reason')
    expect(fn('settlement_write_items')).toContain('order_tax_basis')
    expect(fn('apply_category_plan_rates')).toContain('commission_relief')
    expect(fn('post_settlement_line')).toContain("'order.gross.account'")
    expect(sql).not.toMatch(/function (public\.)?(settle_payment_attempt|run_nightly|run_settlements_core|settlement_payout_leg)\(/)
  })

  it('leaves reseller lines out of every seller volume and sales sum', () => {
    for (const f of ['settlement_write_items', 'apply_category_plan_rates', 'write_subscription_settlement_line',
      'report_sales_by_category', 'report_revenue_by_market', 'report_commission_by_seller']) {
      expect(fn(f), f).toContain("l.source is distinct from 'reseller_commission'")
    }
  })

  it('posts a reseller line through 5040 and refuses commission or fees on it', () => {
    expect(sql).toMatch(/\('reseller\.commission', '5040', '2010'/)
    expect(sql).toMatch(/\('reseller\.clawback', '2010', '5040'/)
    expect(fn('post_settlement_line')).toContain("('reseller.commission', 'rc', case when v_rs then v_l.gross else 0 end)")
    expect(fn('post_settlement_line')).toContain('a reseller line carries no commission or fee')
    expect(sql).toContain('settlement_lines_reseller_ck')
  })

  it('rebuilds the protected orders view and reads no tagged column', () => {
    expect(sql).toContain("select public.pii_build_view('orders')")
    const mine = (raw.match(/create or replace function public\.([a-z_]+)/g) ?? []).map(m => m.split('.')[1])
    const copied = new Set(['settlement_write_items', 'post_settlement_line', 'settlement_line_unbalanced', 'apply_category_plan_rates',
      'write_subscription_settlement_line', 'retry_settlement_holds', 'save_commission_plan', 'create_requirement_draft', 'report_totals',
      'commission_plan_used'])
    for (const name of mine.filter(n => !copied.has(n))) {
      expect(fn(name), name).not.toMatch(/buyer_name|buyer_email|shipping_address|consumer_profile|enterprise_users/)
    }
    expect(sql).not.toMatch(/select \* from (public\.)?(orders|partners|partner_bank|applications)\b/)
  })

  it('follows the house rules', () => {
    expect(sql).not.toContain('any ((select')
    expect(sql).not.toContain('consumer_tickets')
    expect(raw).not.toMatch(/mcp__/)
    /* Every write the API can reach is a definer with its search path. */
    for (const m of raw.matchAll(/create or replace function public\.([a-z_]+)\([^$]*?\$\$/g)) {
      expect(m[0], m[1]).toMatch(/set search_path/)
    }
  })

  it('keeps the self-check to its own rules', () => {
    expect(selfCheck).toContain("errcode = 'zz999'")
    expect(selfCheck).toContain("exception when sqlstate 'zz999'")
    /* Live-data gaps are said and skipped; its own defects raise. */
    expect(selfCheck).toMatch(/raise notice 'spec 35 self-check: [^']*skipped/)
    expect(selfCheck).not.toContain('self-check failed')
    /* The init-plan rule: no writing call inside an if. */
    for (const w of ['record_referral(', 'assign_reseller_customer(', 'decide_attribution_dispute(', 'raise_attribution_dispute(',
      'accept_reseller_plan(', 'save_commission_plan(', 'activate_partner_role(', 'apply_refund_to_reseller(']) {
      const ifs = selfCheck.match(/\bif\b[^;]*?\bthen\b/g) ?? []
      for (const cond of ifs) expect(cond, `${w} inside an if`).not.toContain(w)
    }
  })

  it('fix round 1: guards, the re-clamp, paid-only conversion and dispute eligibility', () => {
    /* C2: who brought a sale is not rewritten by a client, on either table. */
    for (const t of ['orders', 'enterprise_subscriptions']) {
      expect(sql).toMatch(new RegExp(String.raw`create trigger a_guard_reseller_attribution\s+before update on public\.${t}\s`))
    }
    expect(fn('guard_reseller_attribution')).toContain("errcode = '42501'")
    expect(sql).not.toContain('reseller_attribution_tokens')
    /* N1: a retax correcting line re-clamps its original; N2: the earned-on index. */
    expect(sql).toMatch(/create trigger zzz_reseller_reclamp\s+after insert or update of commission/)
    expect(fn('reseller_reclamp')).toContain("t.refund_of = p_line and t.source = 'tax_basis'")
    expect(sql).toContain('reseller_commission_lines_earned_idx')
    /* I1: a repriced seller line re-clamps its reseller lines. */
    expect(sql).toMatch(/create trigger zzz_reseller_reclamp\s+after insert or update of commission, commission_relief, commission_rate, gross on public\.settlement_lines/)
    expect(fn('reseller_reclamp')).toContain('reseller_claw(v_c.line_id, v_want - v_has, null, null, current_date, p_line)')
    /* I3: conversion only once paid. */
    expect(sql).toMatch(/create trigger zzz_reseller_order_attributed\s+after insert or update of status on public\.orders/)
    expect(fn('reseller_order_attributed')).toContain("not in ('awaiting_payment', 'cancelled', 'failed')")
    expect(sql).toMatch(/create trigger zzz_reseller_invoice_paid\s+after update of status on public\.enterprise_invoices/)
    expect(sql).not.toMatch(/after insert on public\.enterprise_subscriptions\s+for each row execute function public\.reseller_order_attributed/)
    /* I4: only an active reseller with terms disputes; upheld needs a payable claimant. */
    expect(fn('raise_attribution_dispute')).toContain('public.reseller_is_active(v_me)')
    expect(fn('decide_attribution_dispute')).toContain('has no settlement terms, so nothing could pay it')
    /* I5: the dispute line holds its share. */
    expect(fn('reseller_write_line')).toContain('v_value := round(p_sale_value * coalesce(p_scale, 1), 2)')
    /* C1: the self-check proposes no plan its reseller already holds, and builds its own ZZ partners. */
    expect(selfCheck).not.toMatch(/propose_reseller_plan\(v_r, null, 'cp-chan-std'/)
    expect(selfCheck).not.toContain("'ptr-1009'")
    expect(selfCheck).toContain("'ptr-zz35r'")
    expect(selfCheck).toContain("'ptr-zz35s'")
  })

  it('seeds the plans, Beacon and its links, and marks the channel signal available', () => {
    expect(sql).toContain("'cp-chan-std'")
    expect(sql).toContain("'cp-chan-device'")
    expect(sql).toContain("'cp-chan-saas'")
    expect(sql).toContain("'carried over from the reseller agreement on file (demo)'")
    expect(sql).toContain("'beacon-ke'")
    expect(sql).toContain("'beacon-iot'")
    expect(sql).toMatch(/update public\.risk_signals s\s+set available = true, hint = 'direct, reseller'/)
  })
})
