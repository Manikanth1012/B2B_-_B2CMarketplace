/**
 * Guardrail (spec 25): nothing in src/ reads a tagged column from its base
 * table.
 *
 * After 20261215100000 the API refuses a tagged column on the base table, so
 * each of these fails for every user, and none of them shows up until somebody
 * presses the button (checkout and content feedback both did):
 *   - `.insert(…)`, `.update(…)` or `.upsert(…)` on a tagged table followed
 *     by `.select()` or `.select('*')` (RETURNING every column);
 *   - `.select('*')`, or a select naming a tagged column, on the base table;
 *   - a filter or sort (`eq`, `neq`, `in`, `like`, `ilike`, `order`, …) on a
 *     tagged column of the base table.
 * Read through `piiSource(table)` (the protected view) instead, and write
 * returning `.select('id')`.
 *
 * The tagged list is PII_TAGGED, which pii.test.ts holds to the migration seed.
 * Component and DOM tests are skipped (their supabase is a mock); integration
 * tests are checked, because they run against the real database.
 */
import { describe, expect, it } from 'vitest'
import { readdirSync, readFileSync, statSync } from 'node:fs'
import { join, relative, resolve } from 'node:path'
import { PII_TAGGED } from './pii'

const ROOT = resolve(__dirname, '..')

function files(dir: string): string[] {
  return readdirSync(dir).flatMap(name => {
    const p = join(dir, name)
    if (statSync(p).isDirectory()) return files(p)
    if (!/\.(ts|tsx)$/.test(name)) return []
    if (/\.test\.(ts|tsx)$/.test(name) && !/\.integration\.test\.ts$/.test(name)) return []
    return [p]
  })
}

const FILTERS = ['eq', 'neq', 'in', 'like', 'ilike', 'gt', 'gte', 'lt', 'lte', 'is', 'order', 'contains', 'match', 'not']

/** The columns a select string names at the top level: embeds and aliases dropped. */
export function selectedColumns(sel: string): string[] {
  let s = sel
  let prev = ''
  while (prev !== s) { prev = s; s = s.replace(/[a-z_!]+(:[a-z_!]+)?\([^()]*\)/gi, '') }
  return s.split(',').map(x => x.trim().replace(/^[a-z_]+:/i, '').replace(/::.*$/, '')).filter(Boolean)
}

export function problemsIn(src: string): string[] {
  const out: string[] = []
  const re = /from\('([a-z_]+)'\)/g
  let m: RegExpExecArray | null
  while ((m = re.exec(src))) {
    const table = m[1]
    const tagged = PII_TAGGED[table]
    if (!tagged) continue
    /* The chain: up to the next statement or the next table. */
    const rest = src.slice(m.index + m[0].length, m.index + m[0].length + 2500)
    const stop = rest.search(/\n[ \t]*\n|\bsupabase\b|\bfrom\(|;[ \t]*(\/\/[^\n]*)?\n|\)\s*,\s*\n\s*(supabase|loadMy|load[A-Z])/)
    const chain = stop >= 0 ? rest.slice(0, stop) : rest
    const line = src.slice(0, m.index).split('\n').length
    const writes = /\.(insert|update|upsert)\(/.test(chain)
    for (const sel of chain.matchAll(/\.select\(\s*(?:'([^']*)'|"([^"]*)"|`([^`]*)`)?\s*[,)]/g)) {
      const text = sel[1] ?? sel[2] ?? sel[3]
      if (text === undefined || text.trim() === '*') {
        out.push(`line ${line}: ${table} ${writes ? 'write returns every column' : 'select of every column'}`)
        continue
      }
      const named = selectedColumns(text).filter(c => tagged.includes(c))
      if (named.length) out.push(`line ${line}: ${table} ${writes ? 'write returns' : 'reads'} ${named.join(', ')}`)
    }
    for (const f of chain.matchAll(new RegExp(`\\.(${FILTERS.join('|')})\\(\\s*'([a-z_]+)'`, 'g'))) {
      if (tagged.includes(f[2])) out.push(`line ${line}: ${table} filters or sorts on ${f[2]}`)
    }
  }
  return out
}

describe('the guard itself', () => {
  it('catches a write returning every column, a star read, a tagged read and a tagged filter', () => {
    expect(problemsIn("supabase.from('orders').insert({ a: 1 }).select().single()")).toHaveLength(1)
    expect(problemsIn("supabase.from('support_tickets').insert(x).select('*')")).toHaveLength(1)
    expect(problemsIn("supabase.from('consumer_profile').select('id, name')")).toHaveLength(1)
    expect(problemsIn("supabase.from('partner_users').select('id').eq('email', e)")).toHaveLength(1)
    expect(problemsIn("supabase.from('consumer_profile').select('id').order('name')")).toHaveLength(1)
  })
  it('follows a write over many lines, as checkout wrote its order', () => {
    const checkout = [
      "const { data: order } = await supabase.from('orders').insert({",
      ...Array.from({ length: 30 }, (_, i) => `  field_${i}: value_${i},`),
      "  shipping_address: { address, city, country },",
      '}).select().single()',
      '',
    ].join('\n')
    expect(problemsIn(checkout)).toHaveLength(1)
  })

  it('lets untagged reads, id-returning writes, embeds and the protected view through', () => {
    expect(problemsIn("supabase.from('orders').insert({ a: 1 }).select('id').single()")).toEqual([])
    expect(problemsIn("supabase.from('partners').select('id,name,status')")).toEqual([])
    expect(problemsIn("supabase.from('partner_bank').select('partner_id, currency, partner:partners(name)')")).toEqual([])
    expect(problemsIn("supabase.from(src).select('*')")).toEqual([])
    expect(problemsIn("supabase.from('orders').update({ status: 'x' }).eq('id', id)")).toEqual([])
  })
})

describe('src reads no tagged column from a base table', () => {
  it('has no such read, write-back or filter anywhere', () => {
    const found: string[] = []
    for (const f of files(ROOT)) {
      for (const p of problemsIn(readFileSync(f, 'utf8'))) found.push(`${relative(ROOT, f)} ${p}`)
    }
    expect(found).toEqual([])
  })
})
