// 20261229300000, checked without a database (spec 38 part 3): one
// transaction that checks itself last; the write policies the spec names are
// dropped and the client roles lose their writes; the replaced functions are
// their latest copies with only additions (and the stated changed lines);
// every function is granted by its own signature; no grant to anon; no ANY
// over a subquery; the init-plan rule; callees before callers; no spec 25
// column read from a base table.
import { describe, it, expect } from 'vitest'
import { readFileSync, readdirSync } from 'node:fs'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const FILE = '20261229300000_wallets_refunds_and_invoices_move_through_functions.sql'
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
const lines = (s: string) => s.replace(/public\./g, '').split('\n').map(l => l.replace(/\s+/g, ' ').trim()).filter(Boolean)

/** Every line of the old body is in the new one, in order, apart from the
    lines the spec changes (`changed`). What is left over is what was added. */
function keepsEveryLine(was: string, now: string, changed: string[] = []): string[] {
  const n = lines(now)
  const missing: string[] = []
  let at = 0
  for (const l of lines(was)) {
    if (changed.some(c => l.includes(c))) continue
    const i = n.indexOf(l, at)
    if (i < 0) missing.push(l)
    else at = i + 1
  }
  return missing
}

describe('wallets, refunds and invoices move through functions, as a migration', () => {
  it('sorts right after spec 38 part 2', () => {
    const files = readdirSync(dir).filter(f => f.endsWith('.sql')).sort()
    expect(files.indexOf(FILE)).toBe(files.indexOf('20261229200000_payments_are_decided_by_the_server.sql') + 1)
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
    for (const need of ['public.has_capability(text,text)', 'public.start_payment(text,text,text,numeric,numeric)',
      'late_capture_at', 'public.apply_refund_to_settlement(text)', 'public.dispute_from_invoice()',
      'public.collect_on_invoice_paid()']) expect(pre).toContain(need)
    expect(pre).toContain('apply 20261229100000')
    expect(pre).toContain('apply 20261229200000')
  })

  it('drops the policies the spec names, and the other client write policies on the same tables', () => {
    for (const [pol, table] of [
      ['owner_update_wallet', 'wallets'], ['owner_insert_wallet_ledger', 'wallet_ledger'],
      ['customer_raise_refund', 'refunds'], ['account_raise_refund', 'refunds'],
      ['account_settle_enterprise_invoices', 'enterprise_invoices'],
      ['operator_write_wallets', 'wallets'], ['operator_write_wallet_ledger', 'wallet_ledger'],
      ['owner_wallet_closures', 'wallet_closures'],
    ]) {
      expect(sql).toContain(`drop policy if exists "${pol}" on public.${table};`)
      expect(sql).not.toMatch(new RegExp(`create policy "?${pol}"?`))
    }
  })

  it('takes the writes away from the client roles and keeps SELECT', () => {
    for (const t of ['wallets', 'wallet_ledger', 'wallet_closures']) {
      expect(sql).toContain(`revoke insert, update, delete, truncate on table public.${t} from anon, authenticated;`)
    }
    expect(sql).toContain('revoke insert on table public.refunds from anon, authenticated;')
    expect(sql).not.toMatch(/revoke [^;]*select[^;]* on table public\.(wallets|wallet_ledger|refunds)/)
    for (const t of ['wallet_spends', 'wallet_redemption_credits']) {
      expect(sql).toContain(`alter table public.${t} enable row level security;`)
      expect(sql).toContain(`revoke all on table public.${t} from public, anon, authenticated;`)
    }
  })

  it('grants nothing to anon', () => {
    expect(sql).not.toMatch(/grant [^;]* to [^;]*\banon\b/)
    for (const m of sql.matchAll(/create (?:or replace )?function (?:public\.)?([a-z0-9_]+)\s*\(/g)) {
      expect(sql, m[1]).toMatch(new RegExp(`revoke all on function public\\.${m[1]}\\([^)]*\\) from public, anon`))
    }
  })

  it('locks the wallet before it spends, and refuses a short one in words', () => {
    const f = fnIn(sql, 'spend_from_wallet')!
    expect(f).toContain('select * into w from public.wallets x where x.id = p_wallet for update;')
    expect(f.indexOf('for update')).toBeLessThan(f.indexOf('insert into public.wallet_ledger'))
    expect(f).toContain("message = 'not enough in the wallet.'")
    expect(f).toContain('v_promo := least(w.promo, v_amount);')
    expect(f).toContain('from public.wallet_spends s where s.wallet_id = w.id and s.ref = p_ref')
    expect(f).toContain("public.account_member_may('pay')")
  })

  it('pay_with_wallet spends and settles in one transaction, and only it succeeds a wallet payment', () => {
    const f = fnIn(sql, 'pay_with_wallet')!
    expect(f.indexOf('v_spent := public.spend_from_wallet(')).toBeLessThan(f.indexOf('v_res := public.settle_payment_attempt_core('))
    expect(f).toContain("perform set_config('aventa.wallet_pay', a.id, true);")
    const core = fnIn(sql, 'settle_payment_attempt_core', '$function$')!
    expect(core).toContain("current_setting('aventa.wallet_pay', true) is distinct from a.id")
  })

  it('request_refund caps at what is left, takes the line from the server and routes by the policy', () => {
    const f = fnIn(sql, 'request_refund')!
    expect(f).toContain('v_cap := public.refund_line_cap(v_order_ref, v_product, null, v_gross);')
    expect(f).toContain('if v_amount > v_cap then')
    expect(f).toContain("case when v_auto then 'approved' else 'requested' end")
    expect(f).toContain('from public.orders_protected op')
    /* No state, decider, seller or currency parameter. */
    expect(f.slice(0, f.indexOf('returns'))).not.toMatch(/p_state|p_decider|p_seller|p_currency|p_partner/)
  })

  it('apply_refund_to_settlement is the latest copy, with the cap added', () => {
    const was = latestBefore('apply_refund_to_settlement')
    expect(was.file).toBe('20261216100000_sales_reach_settlement_and_ledger.sql')
    const now = fnIn(sql, 'apply_refund_to_settlement')!
    expect(keepsEveryLine(was.body, now)).toEqual([])
    /* Fix round 1 (I2): capped by what the other refunds applied, never
       taking back what this one applied. */
    expect(now).toContain('v_cap := round(v_gross - v_other, 2);')
    expect(now).toContain('v_want := greatest(greatest(v_cap, 0), least(v_want, v_has));')
    expect(now).not.toContain('refund_line_cap(')
    expect(raw).toContain('Latest copy: 20261216100000_sales_reach_settlement_and_ledger.sql.')
  })

  it('guard_refund is the latest copy, pinning who pays and the server auto-approval (fix round 1, I3)', () => {
    const was = latestBefore('guard_refund')
    expect(was.file).toBe('20260731190000_refunds.sql')
    const now = fnIn(sql, 'guard_refund')!
    expect(keepsEveryLine(was.body, now)).toEqual([])
    for (const col of ['first_party', 'seller', 'account_id', 'buyer_type', 'category_id']) {
      expect(now).toMatch(new RegExp(`new\.${col} +:= old\.${col};`))
    }
    expect(now).toContain("if not public.has_capability('billing', 'full') then")
    expect(now).toContain("old.decider = 'auto' and old.state = 'approved'")
    expect(sql).toContain('revoke all on function public.guard_refund() from public, anon, authenticated;')
  })

  it('start_payment is the latest copy, taking invoices and the wallet', () => {
    const was = latestBefore('start_payment')
    expect(was.file).toBe('20261229200000_payments_are_decided_by_the_server.sql')
    const now = fnIn(sql, 'start_payment')!
    expect(keepsEveryLine(was.body, now, [
      "a payment is for an order or a wallet top-up", "if p_purpose in ('bill', 'invoice') then",
      'bills and invoices are not paid on this page yet', '(id, reference, user_id, wallet_id, order_ref, purpose',
      '(v_id, v_ref, v_uid, v_wallet, v_order, v_purpose',
    ])).toEqual([])
    expect(now).toContain("elsif p_purpose = 'invoice' then")
    expect(now).toContain('v_amount := round(inv.total, 2);')
    expect(now).toContain("pa.invoice_id = inv.id and pa.state = 'initiated'")
    expect(now).toContain("public.account_member_may('pay')")
    expect(now).toContain("raise exception using errcode = '0a000', message = 'bills are not paid on this page yet.';")
  })

  it('the core is the latest copy, paying an invoice once', () => {
    const was = latestBefore('settle_payment_attempt_core', '$function$')
    expect(was.file).toBe('20261229200000_payments_are_decided_by_the_server.sql')
    const now = fnIn(sql, 'settle_payment_attempt_core', '$function$')!
    expect(keepsEveryLine(was.body, now)).toEqual([])
    expect(now).toContain("if a.purpose = 'invoice' then")
    expect(now).toContain("elsif inv.status = 'paid' then")
    expect(now).toContain("set status = 'paid', paid_on = current_date, paid_ref = a.reference, paid_by = 'payment'")
  })

  it('ingest_payment_event is the latest copy, with a refund due on any purpose (N1)', () => {
    const was = latestBefore('ingest_payment_event')
    expect(was.file).toBe('20261229200000_payments_are_decided_by_the_server.sql')
    const now = fnIn(sql, 'ingest_payment_event')!
    expect(keepsEveryLine(was.body, now, [
      "refund_due = (pa.purpose = 'order' and pa.refunded_at is null) or pa.refund_due,",
      "if v_outcome = 'succeeded' and a.purpose = 'order' then",
    ])).toEqual([])
    expect(now).toContain('refund_due = pa.refunded_at is null or pa.refund_due,')
    expect(now).not.toContain("a.purpose = 'order'")
    expect(sql).toMatch(/payment_attempts_refund_due_check\s+check \(not refund_due or \(state = 'failed' and purpose in \('order', 'wallet_topup', 'invoice'\)\)\)/)
  })

  it('an invoice is set paid only by its payment, billing or the service role', () => {
    const g = fnIn(sql, 'guard_invoice_paid')!
    expect(g).toContain("if current_user in ('authenticated', 'anon') then")
    expect(sql).toContain('create trigger guard_invoice_paid\n  before insert or update on public.enterprise_invoices')
    const m = fnIn(sql, 'mark_enterprise_invoice_paid')!
    expect(m).toContain("perform public.require_capability('billing', 'full');")
    expect(m).toContain('it is not paid twice')
    expect(sql).toContain('grant execute on function public.mark_enterprise_invoice_paid(text, text, date) to authenticated, service_role;')
    expect(sql).toContain('create unique index if not exists payment_attempts_invoice_once')
    expect(fnIn(sql, 'mark_wallet_return_paid')!).toContain("perform public.require_capability('billing', 'full');")
  })

  it('never writes ANY over a subquery', () => {
    expect(sql).not.toMatch(/=\s*any\s*\(\s*\(\s*select/)
  })

  it('keeps the init-plan rule: no IF calls a writing function', () => {
    const writers = 'start_payment|payment_sandbox_simulate|ingest_payment_event|spend_from_wallet|pay_with_wallet|request_refund|credit_wallet_from_redemption|mark_enterprise_invoice_paid|mark_wallet_return_paid|request_wallet_return'
    /* A plpgsql IF or ELSIF that starts a line ("if not exists" in DDL does not). */
    const ifs = [...sql.matchAll(/^\s*(?:if|elsif)\b([^;]*?)\bthen\b/gm)].map(m => m[1])
    expect(ifs.length).toBeGreaterThan(50)
    /* A name inside a string (the preflight's to_regprocedure) is not a call. */
    for (const cond of ifs.map(c => c.replace(/'(?:[^']|'')*'/g, "''"))) expect(cond).not.toMatch(new RegExp(`\\b(${writers})\\(`))
  })

  it('defines its LANGUAGE sql functions after what they call', () => {
    const at = (s: string) => sql.indexOf(s)
    expect(at('function public.account_member_may(')).toBeLessThan(at('function public.spend_from_wallet('))
    expect(at('function public.money_note_ok(')).toBeLessThan(at('function public.spend_from_wallet('))
    expect(at('function public.refund_line_cap(')).toBeLessThan(at('function public.request_refund('))
    expect(at('function public.refund_line_cap(')).toBeLessThan(at('function public.apply_refund_to_settlement('))
  })

  it('reads no spec 25 column from a base table', () => {
    for (const col of ['buyer_name', 'buyer_email', 'shipping_address', 'holder', 'msisdn', 'dob']) {
      for (const m of sql.matchAll(new RegExp(`\\b([a-z_]+)\\.${col}\\b`, 'g'))) expect(m[1], col).toBe('op')
    }
    expect(sql).toContain('select op.buyer_name into v_customer from public.orders_protected op')
    /* The self-check covers the spec's list and the negative cases. */
    const chk = sql.slice(sql.lastIndexOf('<<chk>>'))
    for (const s of ['set local role anon', 'not enough in the wallet', 'that is more than is left to refund',
      'the owner updated wallets.cash directly', 'a second payment started for an invoice',
      'a paid invoice was marked paid again', 'another shopper']) expect(chk).toContain(s)
  })
})
