// 20261219100000, checked without a database: usage-based and tiered billing (spec 32).
import { describe, it, expect } from 'vitest'
import { readFileSync, readdirSync } from 'node:fs'
import { LADDER_CASES, SPEC_LINE } from './usageFixtures'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const FILE = '20261219100000_usage_billing.sql'
const read = (name: string) => readFileSync(new URL(name, dir), 'utf8').replace(/\r\n/g, '\n')
const strip = (s: string) => s.replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()
const raw = read(FILE)
const sql = strip(raw)

/** A function's text: from its header to the `$$;` that closes it. */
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

/** The newest migration before this one that defines a function. */
function previous(name: string): { file: string; body: string } {
  const files = readdirSync(dir).filter(f => f.endsWith('.sql') && f < FILE).sort().reverse()
  for (const f of files) {
    const body = fnIn(strip(read(f)), name)
    if (body) return { file: f, body }
  }
  throw new Error(`no earlier definition of ${name}`)
}

const norm = (s: string) => s.replace(/<<\w+>>/g, '').replace(/\bend \w+ \$\$;/g, 'end $$;').replace(/public\./g, '').replace(/\s+/g, ' ').trim()
const lines = (s: string) => s.split('\n').map(l => l.replace(/public\./g, '').replace(/\s+/g, ' ').trim()).filter(Boolean)

const replaceAll = (body: string, pairs: [string, string][]) =>
  pairs.reduce((b, [was, now]) => { expect(b, `expected "${was.slice(0, 60)}"`).toContain(was); return b.replace(was, now) }, body)

/** Every line of the old body is still in the new one, in order, except the ones named as changed. */
function keepsEveryLine(oldBody: string, newBody: string, changed: string[]) {
  const n = lines(newBody)
  let at = 0
  const missing: string[] = []
  for (const l of lines(oldBody)) {
    const i = n.indexOf(l, at)
    if (i < 0) missing.push(l)
    else at = i + 1
  }
  expect(missing.filter(l => !changed.some(c => l.includes(c.replace(/public./g, ''))))).toEqual([])
}

const selfCheck = sql.slice(sql.lastIndexOf('<<chk>>'))

describe('usage billing migration', () => {
  it('is one transaction, after spec 31, ending with the schema reload', () => {
    expect(sql.trimStart().startsWith('begin;')).toBe(true)
    expect(sql.trimEnd().endsWith('commit;')).toBe(true)
    expect(sql.match(/^begin;/gm)?.length).toBe(1)
    expect(sql.lastIndexOf("notify pgrst, 'reload schema';")).toBeGreaterThan(sql.lastIndexOf('<<chk>>'))
    const files = readdirSync(dir).filter(f => f.endsWith('.sql')).sort()
    expect(files.indexOf(FILE)).toBeGreaterThan(files.indexOf('20261218100000_business_units.sql'))
  })

  it('creates the five tables with their keys and checks', () => {
    for (const t of ['product_meters', 'subscription_meters', 'usage_records', 'usage_ingest_log', 'usage_charges']) {
      expect(sql).toContain(`create table if not exists public.${t} (`)
      expect(sql).toContain(`alter table public.${t} enable row level security;`)
    }
    expect(sql).toContain('constraint usage_records_ext_uq unique (subscription_id, external_id)')
    expect(sql).toContain('create unique index if not exists usage_records_corrects_uq on public.usage_records (corrects) where corrects is not null;')
    expect(sql).toContain("on public.usage_charges (subscription_id, meter, covers_month) where kind = 'usage';")
    expect(sql).toContain("check (state in ('pending', 'invoiced'))")
    expect(sql).toContain('quantity        numeric(18,6) not null')
    expect(sql).toContain("check (kind in ('subscription', 'oneoff', 'credit', 'usage'))")
    expect(sql).toContain('add column if not exists usage_charge_id uuid')
    expect(sql).toContain('enterprise_invoice_lines_usage_charge_uq')
    expect(fn('guard_usage_record')).toContain("current_setting('usage.purge', true)")
  })

  it('replaces each copied function with its latest definition, changing only what the spec says', () => {
    expect(previous('bill_account_subscriptions').file).toBe('20261128100000_followups_for_specs_13_14_17.sql')
    expect(previous('close_subscription_invoice').file).toBe('20261128100000_followups_for_specs_13_14_17.sql')
    expect(previous('subscription_billed_for').file).toBe('20261128100000_followups_for_specs_13_14_17.sql')
    expect(previous('write_subscription_settlement_line').file).toBe('20261216100000_sales_reach_settlement_and_ledger.sql')
    expect(previous('settle_subscription_line').file).toBe('20261216100000_sales_reach_settlement_and_ledger.sql')
    expect(previous('report_totals').file).toBe('20261216200000_reports_operations_and_consoles.sql')
    expect(previous('run_nightly').file).toBe('20261214300000_tax_authorities_the_operator_manages.sql')

    expect(norm(fn('run_nightly'))).toBe(norm(replaceAll(previous('run_nightly').body, [
      ["'tax-rules', 'invoices'", "'tax-rules', 'usage', 'invoices'"],
      ["when 'invoices'                 then public.run_invoicing(p_as_of)",
       "when 'usage'                    then public.rate_usage(p_as_of)\n        when 'invoices'                 then public.run_invoicing(p_as_of)"],
    ])))
    expect(norm(fn('report_totals'))).toBe(norm(replaceAll(previous('report_totals').body, [
      ["'spend_against_budget', 'requisition_approvals']", "'spend_against_budget', 'requisition_approvals', 'usage']"],
    ])))
    expect(norm(fn('subscription_billed_for'))).toBe(norm(replaceAll(previous('subscription_billed_for').body, [
      ['(l.covers_month = p_month\n', '((l.covers_month = p_month and l.usage_charge_id is null)\n'],
    ])))
    expect(norm(fn('settle_subscription_line'))).toBe(norm(replaceAll(previous('settle_subscription_line').body, [
      ["if new.kind = 'subscription' and new.partner_id",
       "if (new.kind in ('subscription', 'usage') or (new.kind = 'credit' and new.usage_charge_id is not null))\n     and new.partner_id"],
    ])))
    keepsEveryLine(previous('write_subscription_settlement_line').body, fn('write_subscription_settlement_line'), [
      "v_il.kind <> 'subscription'", 'v_prod.id, coalesce(v_sub.name, v_il.description), v_prod.category_id,',
    ])
    keepsEveryLine(previous('bill_account_subscriptions').body, fn('bill_account_subscriptions'), [
      /* (1) the loop's source; (2) the "already billed" skip; (4) the result. */
      'select s.account_id, coalesce(s.currency, ea.currency) as currency', 'group by s.account_id, coalesce(s.currency, ea.currency)',
      'order by s.account_id, coalesce(s.currency, ea.currency)', 'and not public.subscription_billed_for(s.id, bs.v_period)) then',
      "'supplementary', n_s2, 'part_months', n_part, 'skipped', skips);",
    ])
  })

  it('bills a flat subscription exactly as before: same lines, oneoff 0 when there is no usage', () => {
    const close = fn('close_subscription_invoice')
    expect(close).toContain("filter (where l.kind = 'subscription')")
    expect(close).toContain('set recurring = ci.v_rec, oneoff = ci.v_net - ci.v_rec')
    expect(close).toContain('tax = round(ci.v_net * p_rate / 100, 2), total = ci.v_net + round(ci.v_net * p_rate / 100, 2)')
    const bill = fn('bill_account_subscriptions')
    /* The flat lines' statement is the old one, unchanged. */
    const flat = (b: string) => b.slice(b.indexOf('/* one line per subscription'), b.indexOf('get diagnostics v_n = row_count;'))
    expect(norm(flat(bill))).toBe(norm(flat(previous('bill_account_subscriptions').body)))
    /* The skip for unrated usage applies only where a meter is in force. */
    expect(bill).toContain("v_unrated := exists (select 1 from public.usage_unrated(bs.v_period) ur")
    /* The self-check compares the old body with the new one, field for field. */
    expect(sql).toContain("'public.zz32_bill_before('")
    expect(selfCheck).toContain('v_res := public.zz32_bill_before(v_b);')
    expect(selfCheck).toContain('elsif v_new is distinct from v_old then')
    expect(sql).toContain('drop function if exists public.zz32_bill_before(date);')
  })

  it('holds an unrated account for two nights, then bills it flat, and carries usage on the -S only', () => {
    const bill = fn('bill_account_subscriptions')
    expect(bill).toContain("if v_unrated and p_as_of < (bs.v_period + interval '1 month' + interval '2 days')::date then")
    expect(bill).toContain("format('usage for %s is not rated yet.', to_char(v_period, 'mon yyyy'))")
    expect(bill).toContain("'usage_held', v_held")
    expect(bill).toContain("format('%s-u%s', v_id, v_k)")
    expect(bill).toContain("format('%s-c%s', v_id, v_k)")
    expect(bill).toContain('exit when v_net <= 0;')
    expect(bill).toContain('v_apply := least(-c.amount, v_net);')
    /* -S2: after the supplementary loop starts, no usage lines. */
    const s2 = bill.slice(bill.indexOf('for k in'), bill.lastIndexOf('return jsonb_build_object'))
    expect(s2.length).toBeGreaterThan(100)
    expect(s2).not.toContain("'usage'")
  })

  it('rates with a thirteenth job, usage between tax-rules and invoices', () => {
    const night = fn('run_nightly')
    const jobs = /array\[([^\]]*)\]/.exec(night)![1].split(',').map(s => s.trim().replace(/'/g, ''))
    expect(jobs).toHaveLength(13)
    expect(jobs[0]).toBe('reminders')
    expect(jobs.indexOf('usage')).toBe(jobs.indexOf('invoices') - 1)
    expect(jobs.indexOf('tax-rules')).toBe(jobs.indexOf('usage') - 1)
    const rate = fn('rate_usage')
    expect(rate).toMatch(/if public\.current_persona\(\) is distinct from 'operator' and not public\.is_scheduler\(\) then\s+raise exception using errcode = '42501'/)
    expect(rate).toContain("'adjustment', 'pending'")
    expect(rate).toContain("if c.state = 'pending' then")
  })

  it('takes usage idempotently, answering each record', () => {
    const rec = fn('record_usage')
    expect(rec).toContain("'this external id was already recorded with a different quantity. send a correction.'")
    expect(rec).toContain("'status', 'duplicate'")
    expect(rec).toContain("if jsonb_array_length(p_records) > 1000 then")
    expect(rec).toContain("if jsonb_array_length(v_refused) < 50 then")
    expect(rec).toContain("v_role = 'service_role'")
    expect(rec).toContain("errcode = '42501'")
    expect(rec).toContain("'billed_next_month', v_late")
  })

  it('grants and revokes as decision 12 says', () => {
    expect(sql).toContain('grant execute on function public.record_usage(jsonb) to authenticated, service_role;')
    for (const sig of ['save_product_meter(text, text, jsonb)', 'attach_subscription_meter(text, text, jsonb)', 'usage_to_date(text)', 'usage_ladder_problems(jsonb)']) {
      expect(sql).toContain(`grant execute on function public.${sig} to authenticated;`)
    }
    for (const sig of ['rate_usage(date)', 'copy_product_meters()', 'stamp_usage_record()', 'guard_usage_record()', 'guard_usage_charge()', 'settle_usage_credit(text)']) {
      expect(sql).toContain(`revoke all on function public.${sig} from public, anon, authenticated;`)
    }
    expect(sql).toMatch(/revoke insert, update, delete, truncate, references, trigger\s+on public\.product_meters, public\.subscription_meters, public\.usage_records,\s+public\.usage_ingest_log, public\.usage_charges from authenticated;/)
    expect(fn('usage_to_date')).toContain('security invoker')
    expect(fn('report_usage')).toContain('security invoker')
    for (const name of ['record_usage', 'rate_usage', 'save_product_meter', 'attach_subscription_meter', 'settle_usage_credit']) {
      expect(fn(name), name).toContain('security definer set search_path = public')
    }
  })

  it('reads no tagged column from a base table, and never calls the gated exposure', () => {
    expect(sql).not.toMatch(/from public\.(enterprise_users|partner_users)\b/)
    expect(sql).not.toMatch(/\bpt\.(email|contact)\b/)
    expect(sql).not.toContain('account_exposure(')
  })

  it('never calls a writer in the same IF as subqueries that read its effects', () => {
    const conds = [...sql.matchAll(/\b(?:if|elsif)\s+([\s\S]*?)\bthen\b/g)].map(m => m[1].replace(/'[^']*'/g, "''"))
    for (const c of conds) {
      if (/\b(record_usage|rate_usage|bill_account_subscriptions|attach_subscription_meter|zz32_bill_before)\(/.test(c)) {
        expect(c, c).not.toMatch(/\bselect\b/)
      }
    }
  })

  it('casts every any over a subquery, and qualifies no FOR loop variable with a label', () => {
    expect(sql).not.toMatch(/=\s*any\s*\(\(select[^)]*\)\)\)/)
    expect(sql).not.toMatch(/\b(bs|ru|rec|chk|demo)\.(g|k|c|u|s)\.\w+/)
  })

  it('checks itself last, inside a savepoint rolled back with ZZ999, and works the shared ladder cases', () => {
    expect(selfCheck).toContain("raise exception using errcode = 'zz999', message = 'rolling the usage billing checks back';")
    expect(selfCheck).toContain("exception when sqlstate 'zz999' then")
    expect(selfCheck).toContain('create or replace function public.usage_billing_from()')
    for (const c of LADDER_CASES) {
      expect(selfCheck, c.name).toMatch(new RegExp(`rate_ladder\\(${c.used}, ${c.included}, v_\\w+\\)`))
    }
    expect(raw).toContain(`is distinct from '${SPEC_LINE}'`)
    /* The cases the spec lists all run. */
    for (const n of ['1. the ladder', '2. idempotency', '3. corrections', '4. rating', '5. restating', '6. invoicing',
                     '7. not rated yet', '8. late usage', '9a.', '9b.', '10. flat subscriptions', '11. who reads what', '12. the night']) {
      expect(raw.slice(raw.lastIndexOf('<<chk>>')).toLowerCase(), n).toContain(n.toLowerCase())
    }
  })

  it('fix round 1: refuses bad records one at a time, pays a 0.00 usage invoice, spreads a credit, inserts valid fixtures', () => {
    const rec = fn('record_usage')
    expect(rec).toContain("v_qty = 'nan'::numeric or v_qty >= 1e12")
    expect(rec).toContain('char_length(v_ext) > 200')
    expect(rec).toMatch(/when unique_violation then[\s\S]*?when others then\s+v_why := format\('this record could not be written: %s', sqlerrm\);/)
    expect(rec).toContain("if v_source = 'integration' and cardinality(v_parts) = 1 then")
    const bill = fn('bill_account_subscriptions')
    expect(bill).toContain("set status = 'paid', paid_on = i.issued")
    expect(bill).toContain('if n_usage + n_credit > v_nuc then')
    const credit = fn('settle_usage_credit')
    expect(credit).toContain('v_room := greatest(v_line.net, 0);')
    expect(credit).toContain("'cr-' || p_line || '-' || v_n")
    expect(fn('attach_subscription_meter')).toContain("if v_sub.status = 'cancelled' then")
    expect(fn('save_product_meter')).toContain("> 60 or char_length(btrim(p_offer ->> 'unit')) > 20")
    /* The self-check's product fixture satisfies the listing checks, and its own fixtures raise. */
    expect(selfCheck).toContain("'monthly', 'retired', v_a, 'spec 32 self-check', v_cur)")
    expect(selfCheck).toContain('floor_price, list_price, model,')
    expect(selfCheck).toContain("raise exception 'spec 32 self-check: the self-check''s own fixtures could not be inserted: % (sqlstate %)', sqlerrm, sqlstate;")
  })

  it('attaches the two demo meters from December 2026 only', () => {
    expect(sql).toContain("where es.id in ('sub-7783', 'sub-7784')")
    expect(sql).toContain("date '2026-12-01'")
    expect(fn('usage_billing_from')).toContain("return date '2026-12-01';")
  })
})
