// 20261214200000, checked without a database: the catalogue, one fill function,
// operator-only audited writes, and a self-check last that rolls back.
import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'

const dir = new URL('../../supabase/migrations/', import.meta.url)
const strip = (s: string) => s.replace(/\r\n/g, '\n').replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()
const code = strip(readFileSync(new URL('20261214200000_notification_placeholders.sql', dir), 'utf8'))

function fn(name: string): string {
  const at = code.indexOf(`create or replace function public.${name}(`)
  expect(at, `${name} is not defined here`).toBeGreaterThanOrEqual(0)
  const rest = code.slice(at)
  const m = /\$(\w*)\$/.exec(rest)
  const tag = m ? m[0] : '$$'
  const open = rest.indexOf(tag)
  return rest.slice(0, rest.indexOf(tag, open + tag.length) + tag.length)
}

describe('the seeded events cover the default templates', () => {
  const raw = (f: string) => readFileSync(new URL(f, dir), 'utf8').replace(/\r\n/g, '\n')
  const seed = raw('20261214200000_notification_placeholders.sql')
  const original = raw('20260731220000_notifications.sql')

  const provided = new Map<string, string[] | 'every'>()
  for (const m of seed.matchAll(/^\s+\('([a-z_]+)',[\s\S]*?\n\s+array\[([^\]]*)\]/gm)) {
    const ids = [...m[2].matchAll(/'([a-z._]+)'/g)].map(x => x[1])
    provided.set(m[1], ids.length === 0 ? 'every' : ids)
  }
  const eventOf = new Map([...original.matchAll(/\('(NR-[A-Z0-9]+)', '\w+', '([a-z._]+)'/g)].map(m => [m[1], m[2]]))

  it('reads the seed and the rules', () => {
    expect(provided.size).toBe(15)
    expect(eventOf.size).toBeGreaterThan(20)
  })

  it('every key a hand-written default template uses is provided by its rule\'s event', () => {
    let checked = 0
    for (const m of original.matchAll(/update notification_templates set([\s\S]*?)where rule_id = '(NR-[A-Z0-9]+)'/g)) {
      const event = eventOf.get(m[2])
      expect(event, m[2]).toBeTruthy()
      for (const k of new Set([...m[1].matchAll(/\{([a-z_]+)\}/g)].map(x => x[1]))) {
        const events = provided.get(k)
        expect(events, `${k} is not seeded`).toBeTruthy()
        expect(events === 'every' || events!.includes(event!), `{${k}} on ${m[2]} (${event}) would warn "not provided"`).toBe(true)
        checked++
      }
    }
    expect(checked).toBeGreaterThan(30)
  })
})

describe('notification placeholders, as a migration', () => {
  it('self-check: compares only the original keys, and a failing retire sub-check is a notice', () => {
    expect(code).toContain('v_skipped := v_skipped + 1')
    expect(code).toContain('position(v_tpl.name in v_txt) = 0')
    expect(code).not.toContain("not like '%' || v_tpl.name")
    expect(code).toContain('to_regprocedure(')
    expect(code).not.toContain('v_n <> 6')
  })

  it('is one transaction, idempotent, with the self-check last and rolled back', () => {
    const c = code.trim()
    expect(c.startsWith('begin;')).toBe(true)
    expect(c.endsWith('commit;')).toBe(true)
    expect(code).toContain('create table if not exists public.notification_placeholders')
    expect(code).toContain("errcode = 'zz999'")
    expect(code.lastIndexOf('do $$')).toBeGreaterThan(code.lastIndexOf('create or replace function'))
    expect(code.indexOf("notify pgrst, 'reload schema';")).toBeGreaterThan(code.lastIndexOf('do $$'))
    expect(code).toContain('where not exists (select 1 from public.notification_placeholders p where p.key = v.key)')
  })

  it('seeds the 13 keys in use and the two fixed support keys', () => {
    for (const k of ['recipient', 'order', 'listing', 'partner', 'buyer', 'amount', 'due', 'reason', 'link',
      'marketplace', 'anchor_date', 'days_left', 'items', 'support_email', 'support_phone']) {
      expect(code, k).toContain(`('${k}'`)
    }
    expect(code).toContain("'marketplace', 'marketplace name','the marketplace''s own name.', 'fixed', 'aventa'")
  })

  it('writes only through operator-only audited functions', () => {
    for (const name of ['save_notification_placeholder', 'retire_notification_placeholder']) {
      const body = fn(name)
      expect(body).toContain('security definer')
      expect(body).toContain('set search_path = public')
      expect(body).toContain("errcode = '42501'")
      expect(body).toContain('insert into public.operator_audit_log')
    }
    expect(code).toContain('revoke insert, update, delete, truncate, references, trigger on public.notification_placeholders from authenticated')
    expect(code).toContain('revoke all on function public.save_notification_placeholder(jsonb) from public, anon')
    expect(code).toContain('grant execute on function public.save_notification_placeholder(jsonb) to authenticated')
  })

  it('refuses retiring a key a live template uses, naming it, and a retired key in new wording', () => {
    expect(fn('retire_notification_placeholder')).toContain('is still used by')
    expect(fn('notification_placeholder_users')).toContain('r.enabled')
    expect(fn('guard_template_placeholders')).toContain("errcode = '23514'")
    expect(code).toContain('before insert or update on public.notification_templates')
    expect(code).toContain('before insert or update on public.notification_step_templates')
  })

  it('notification_fill: fixed, then recipient, then the sender wins; reminder_fill wraps it', () => {
    const body = fn('notification_fill')
    expect(body.indexOf("p.source = 'fixed'")).toBeLessThan(body.indexOf("p.source = 'recipient'"))
    expect(body.indexOf("p.source = 'recipient'")).toBeLessThan(body.indexOf('v_all := v_all || p_fields'))
    expect(fn('reminder_fill')).toContain('public.notification_fill(p_text, p_fields, null, null)')
  })

  it('run_reminders fills through notification_fill and no longer hard-codes the marketplace', () => {
    const body = fn('run_reminders')
    expect(body).not.toContain("'marketplace'")
    expect(body.match(/public\.notification_fill\(/g)?.length).toBe(2)
    expect(body).not.toContain('public.reminder_fill(')
    expect(body).toContain('only the schedule, or the marketplace, sends the reminders.')
  })

  it('has no label-qualified loop variable and no bare case inside if', () => {
    expect(code).not.toMatch(/for (nf|rr|chk|sp|rt|gt)\.\w+ in/)
    expect(code).not.toMatch(/\bif\s+case\b/)
  })
})
