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
 *
 * Detected: a table named in '…', "…" or `…` (no interpolation); the whole
 * chain, however long, read by brackets to the end of the expression (blank
 * lines inside an insert object included); `.select()` with a string in any
 * of the three quotes, or with a constant or variable (refused outright on a
 * tagged base table, because what it names cannot be checked here); filters in
 * any quote; `.or(…)` / `.filter(…)` strings naming a tagged column.
 *
 * Not detected: a table name held in a variable or built by interpolation
 * (which is what `piiSource` returns, on purpose); a select string built by
 * concatenation inside the call; a chain assembled across statements
 * (`let q = supabase.from('x'); q = q.select(…)`); raw `rpc` bodies.
 */
import { describe, expect, it } from 'vitest'
import { readdirSync, readFileSync, statSync } from 'node:fs'
import { join, relative, resolve } from 'node:path'
import { PII_TAGGED, PII_TAGGED_LATER } from './pii'

const TAGGED: Record<string, readonly string[]> = { ...PII_TAGGED, ...PII_TAGGED_LATER }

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

/**
 * The rest of the expression a `from(…)` starts: read by brackets, skipping
 * strings and comments, until it closes the call it sits in, meets a `,` or
 * `;` at its own level, or a line at its own level that does not carry on
 * with `.method`.
 */
export function chainAfter(src: string, start: number): string {
  let depth = 0
  let i = start
  const limit = Math.min(src.length, start + 20000)
  while (i < limit) {
    const ch = src[i]
    if (ch === '/' && src[i + 1] === '/') { while (i < limit && src[i] !== '\n') i++; continue }
    if (ch === '/' && src[i + 1] === '*') { const e = src.indexOf('*/', i + 2); i = e < 0 ? limit : e + 2; continue }
    if (ch === '\'' || ch === '"' || ch === '`') {
      i++
      while (i < limit && src[i] !== ch) { if (src[i] === '\\') i++; i++ }
      i++
      continue
    }
    if (ch === '(' || ch === '[' || ch === '{') depth++
    else if (ch === ')' || ch === ']' || ch === '}') {
      if (depth === 0) return src.slice(start, i)
      depth--
    } else if (depth === 0 && (ch === ',' || ch === ';')) return src.slice(start, i)
    else if (depth === 0 && ch === '\n') {
      const next = src.slice(i + 1).match(/^\s*(\S)/)
      if (!next || next[1] !== '.') return src.slice(start, i)
    }
    i++
  }
  return src.slice(start, i)
}

const QUOTED = `(?:'([^']*)'|"([^"]*)"|\`([^\`]*)\`)`

export function problemsIn(src: string): string[] {
  const out: string[] = []
  const re = /from\(\s*(['"`])([a-z_]+)\1\s*\)/g
  let m: RegExpExecArray | null
  while ((m = re.exec(src))) {
    const table = m[2]
    const tagged = TAGGED[table]
    if (!tagged) continue
    const chain = chainAfter(src, m.index + m[0].length)
    const line = src.slice(0, m.index).split('\n').length
    const writes = /\.(insert|update|upsert)\(/.test(chain)
    for (const sel of chain.matchAll(new RegExp(`\\.select\\(\\s*(?:${QUOTED}|([A-Za-z_$][\\w$.]*))?\\s*[,)]`, 'g'))) {
      if (sel[4] !== undefined) {
        out.push(`line ${line}: ${table} select of ${sel[4]}, which this guard cannot check; read the protected view`)
        continue
      }
      const text = sel[1] ?? sel[2] ?? sel[3]
      if (text === undefined || text.trim() === '*') {
        out.push(`line ${line}: ${table} ${writes ? 'write returns every column' : 'select of every column'}`)
        continue
      }
      const named = selectedColumns(text).filter(c => tagged.includes(c))
      if (named.length) out.push(`line ${line}: ${table} ${writes ? 'write returns' : 'reads'} ${named.join(', ')}`)
    }
    for (const f of chain.matchAll(new RegExp(`\\.(${FILTERS.join('|')})\\(\\s*['"\`]([a-z_]+)['"\`]`, 'g'))) {
      if (tagged.includes(f[2])) out.push(`line ${line}: ${table} filters or sorts on ${f[2]}`)
    }
    for (const f of chain.matchAll(new RegExp(`\\.(or|filter)\\(\\s*${QUOTED}`, 'g'))) {
      const text = f[2] ?? f[3] ?? f[4] ?? ''
      const named = tagged.filter(c => new RegExp(`(^|[,(\\s])${c}\\.`).test(text) || (f[1] === 'filter' && text === c))
      if (named.length) out.push(`line ${line}: ${table} filters on ${named.join(', ')}`)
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
  it('holds the part 8 tags too: refunds, units and message bodies', () => {
    expect(problemsIn("supabase.from('refunds').select('*').eq('partner_id', p)")).toHaveLength(1)
    expect(problemsIn("supabase.from('stock_unit').select('serial,customer')")).toHaveLength(1)
    expect(problemsIn("supabase.from('notification_log').select('id,body')")).toHaveLength(1)
    expect(problemsIn("supabase.from('refunds').select('order_ref,product_id')")).toEqual([])
    expect(problemsIn("supabase.from('refunds').update({ state: 'approved' }).eq('id', id)")).toEqual([])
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

  it('catches the forms the first version missed (R11)', () => {
    expect(problemsIn('supabase.from(`orders`).select(ORDER_COLS)')).toHaveLength(1)
    expect(problemsIn('supabase.from("partner_users").select("id").or(\'email.eq.a@b.c,name.ilike.x\')')).toHaveLength(1)
    expect(problemsIn("supabase.from('partner_users').select(\"id\").eq(\"email\", e)")).toHaveLength(1)
    const blank = [
      "await supabase.from('orders').insert({",
      '  a: 1,',
      '',
      '  b: 2,',
      ...Array.from({ length: 200 }, (_, i) => `  // a long comment line ${i} that makes the chain longer than the old window`),
      '}).select()',
    ].join('\n')
    expect(problemsIn(blank)).toHaveLength(1)
  })

  it('stops at the end of the expression, not at the next one', () => {
    const two = "const a = await supabase.from('orders').select('id')\nconst b = rows.select('*')"
    expect(problemsIn(two)).toEqual([])
    const inAll = "Promise.all([\n  supabase.from('orders').select('id, total'),\n  other.select('*'),\n])"
    expect(problemsIn(inAll)).toEqual([])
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
