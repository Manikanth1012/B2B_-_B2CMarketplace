// Spec 38 part 9 (SEC-20): every Edge Function is declared with an explicit
// verify_jwt, and every import is an exact inline pin (fix round 1, I3).
import { describe, it, expect } from 'vitest'
import { readFileSync, readdirSync, statSync } from 'node:fs'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'

const root = fileURLToPath(new URL('../../supabase/', import.meta.url))
const config = readFileSync(join(root, 'config.toml'), 'utf8')
const fnDir = join(root, 'functions')
const functions = readdirSync(fnDir).filter(n => !n.startsWith('_') && statSync(join(fnDir, n)).isDirectory())

function* tsFiles(d: string): Generator<string> {
  for (const n of readdirSync(d)) {
    const p = join(d, n)
    if (statSync(p).isDirectory()) yield* tsFiles(p)
    else if (n.endsWith('.ts')) yield p
  }
}

const EXPECTED: Record<string, boolean> = {
  'tmf-api': false, 'tmf-hub-dispatch': false, 'payment-webhook': false,
  'financing-webhook': false, 'financing-dispatch': true,
  'notify-dispatch': true, 'notify-webhook': false,
  'erase-customer': true,
}

describe('supabase/config.toml', () => {
  it.each(functions)('declares %s with an explicit verify_jwt', (fn) => {
    const m = new RegExp(String.raw`\[functions\.${fn}\]\r?\nverify_jwt = (true|false)\r?\n`).exec(config)
    expect(m, `${fn} is not declared`).not.toBeNull()
    expect(m![1] === 'true').toBe(EXPECTED[fn])
  })
  it('names no import map, so no deploy depends on one', () => {
    expect(config).not.toMatch(/^import_map/m)
  })
})

/* A bare specifier resolves only through an import map, which not every
   deploy path carries. */
const PIN = /^(npm|jsr):(@[a-z0-9-]+\/)?[a-z0-9._-]+@\d+\.\d+\.\d+$/

describe('the imports', () => {
  const map = JSON.parse(readFileSync(join(fnDir, 'deno.json'), 'utf8')) as { imports: Record<string, string> }
  const pins = new Set(Object.values(map.imports))
  it('deno.json (local tooling) pins exact versions', () => {
    expect(map.imports).toEqual({
      '@supabase/supabase-js': 'npm:@supabase/supabase-js@2.110.9',
      postgres: 'npm:postgres@3.4.4',
    })
  })
  it('are relative or an exact npm:/jsr: pin that deno.json repeats, in either quote style', () => {
    let seen = 0
    for (const f of tsFiles(fnDir)) {
      const text = readFileSync(f, 'utf8')
      const specs = [
        ...text.matchAll(/^\s*import\b[^'"\n]*?['"]([^'"]+)['"]/gm),
        ...text.matchAll(/^\s*export\b[^'"\n]*\bfrom\s*['"]([^'"]+)['"]/gm),
        ...text.matchAll(/\bimport\(\s*['"]([^'"]+)['"]/g),
      ]
      for (const m of specs) {
        const spec = m[1]
        if (spec.startsWith('.')) continue
        seen++
        expect(PIN.test(spec), `${f}: ${spec} is not an exact pin`).toBe(true)
        expect(pins.has(spec), `${f}: ${spec} is not in deno.json`).toBe(true)
      }
    }
    expect(seen).toBeGreaterThan(0)
  })
})
