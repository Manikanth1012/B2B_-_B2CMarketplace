// 20261216300000, checked without a database: reorder lists belong to the
// account, are written only through functions that check membership and role,
// and "Add to requisition" goes through the existing basket call.
import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'

const sql = readFileSync(
  new URL('../../supabase/migrations/20261216300000_reorder_lists.sql', import.meta.url), 'utf8',
).replace(/\r\n/g, '\n')
const code = sql.replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '').toLowerCase()

function fn(name: string): string {
  const at = code.indexOf(`create or replace function public.${name}(`)
  expect(at, `${name} is not defined here`).toBeGreaterThanOrEqual(0)
  const rest = code.slice(at)
  const open = rest.indexOf('$$')
  const close = rest.indexOf('$$', open + 2)
  return rest.slice(0, close + 2)
}

describe('reorder lists, as a migration', () => {
  it('is one transaction, idempotent, with the self-check last and rolled back', () => {
    expect(code.trim().startsWith('begin;')).toBe(true)
    expect(code.trim().endsWith('commit;')).toBe(true)
    expect(code.match(/^begin;$/gm)?.length).toBe(1)
    expect(code.match(/^commit;$/gm)?.length).toBe(1)
    expect(code).toContain('create table if not exists public.reorder_lists')
    expect(code).toContain('create table if not exists public.reorder_list_lines')
    expect(code).toContain('create unique index if not exists reorder_lists_name_uq')
    expect(code).not.toMatch(/\bcreate (table|index) (?!if not exists)/)
    expect(code).toContain("notify pgrst, 'reload schema';")
    const last = code.slice(code.lastIndexOf('do $$'))
    expect(last.indexOf('public.is_scheduler()')).toBeGreaterThan(0)
    expect(last).toContain("raise exception using errcode = 'zz999'")
    expect(last).toContain("exception when sqlstate 'zz999' then")
    expect(code.lastIndexOf('notify pgrst')).toBeGreaterThan(code.lastIndexOf('do $$'))
  })

  it('has RLS on both tables: members and operators read, nobody writes directly, anon nothing', () => {
    expect(code).toContain('alter table public.reorder_lists enable row level security;')
    expect(code).toContain('alter table public.reorder_list_lines enable row level security;')
    expect(code).toContain("current_persona() = 'enterprise' and account_id = public.current_account_id()")
    expect(code).toContain("current_persona() = 'operator'")
    expect(code).not.toMatch(/create policy[^;]*for (insert|update|delete|all)/)
    expect(code).toContain('revoke all on public.reorder_lists from public, anon;')
    expect(code).toContain('grant select on public.reorder_list_lines to authenticated;')
    expect(code).toMatch(/revoke insert, update, delete[^;]*on public\.reorder_lists from authenticated;/)
  })

  it('keeps the name unique per account and the quantity above zero', () => {
    expect(code).toContain('(account_id, lower(btrim(name)))')
    expect(code).toContain('quantity    integer not null check (quantity > 0)')
  })

  it('writes through definer functions that check the caller first, with fixed grants', () => {
    for (const name of ['save_reorder_list', 'delete_reorder_list', 'add_list_to_requisition']) {
      const body = fn(name)
      expect(body, name).toContain('security definer set search_path = public')
      expect(body, name).toContain('public.reorder_caller(true)')
    }
    const caller = fn('reorder_caller')
    expect(caller).toContain("errcode = '42501'")
    expect(caller).toContain("current_persona() is distinct from 'enterprise'")
    expect(caller).toContain('u.can_raise')
    expect(code).toContain('revoke all on function public.reorder_caller(boolean) from public, anon, authenticated;')
    expect(code).toContain('revoke all on function public.save_reorder_list(text, text, jsonb) from public, anon;')
    expect(code).toContain('grant execute on function public.add_list_to_requisition(text) to authenticated;')
    expect(fn('save_reorder_list')).toContain('belongs to another account')
    expect(fn('delete_reorder_list')).toContain('belongs to another account')
  })

  it('adds to the requisition through save_requisition_basket, and names what it skips', () => {
    const body = fn('add_list_to_requisition')
    expect(body).toContain('public.save_requisition_basket(v_cur, v_lines)')
    expect(body).toContain('public.requisition_basket_json(v_basket)')
    for (const why of ['it is retired.', 'your account cannot buy it.', 'it is not sold in your market.', 'it has no price in']) {
      expect(body).toContain(why)
    }
    /* The price the requisition's own guard accepts. */
    expect(body).toContain('least(v_book, greatest(v_ap, coalesce(v_floor, 0)))')
    /* The call's result is held before anything reads its effects. */
    expect(body).toMatch(/v_saved := public\.save_requisition_basket/)
    expect(body).not.toMatch(/if(?:(?!then)[^;])*save_requisition_basket/)
  })

  it('stores the actor as text, and never reads personal columns of enterprise_users by name', () => {
    expect(fn('save_reorder_list')).toContain('public.enquiry_actor_name()')
    expect(code).not.toMatch(/u\.(name|email|phone)\b/)
  })

  it('avoids the PL/pgSQL traps: no bare CASE in an IF, no label-qualified loop variable', () => {
    const ifs = code.match(/\bif\b[^;]*?\bthen\b/g) ?? []
    for (const c of ifs) expect(c, c).not.toMatch(/\bcase\b/)
    expect(code).not.toMatch(/\bfor\s+\w+\.\w+\s+in\b/)
  })

  it('checks itself: a list from an order, add to requisition, a retired skip, another account, a read-only user', () => {
    const last = code.slice(code.lastIndexOf('do $$'))
    expect(last).toContain('from public.order_items oi')
    expect(last).toContain('public.add_list_to_requisition(v_list)')
    expect(last).toContain('the retired product was not skipped and named')
    expect(last).toContain("another account changed this account''s list")
    expect(last).toContain('a user who cannot raise requisitions saved a list')
    expect(last).toContain('raise notice')
  })
})
