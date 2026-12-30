// Spec 38 part 9 (SEC-20): every Edge Function is declared with an explicit
// verify_jwt, and every import is pinned through the import map.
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
}

describe('supabase/config.toml', () => {
  it.each(functions)('declares %s with an explicit verify_jwt and the import map', (fn) => {
    const m = new RegExp(String.raw`\[functions\.${fn}\]\r?\nverify_jwt = (true|false)\r?\nimport_map = "\./functions/deno\.json"`).exec(config)
    expect(m, `${fn} is not declared`).not.toBeNull()
    expect(m![1] === 'true').toBe(EXPECTED[fn])
  })
})

describe('the import map', () => {
  const map = JSON.parse(readFileSync(join(fnDir, 'deno.json'), 'utf8')) as { imports: Record<string, string> }
  it('pins exact versions', () => {
    expect(map.imports).toEqual({
      '@supabase/supabase-js': 'npm:@supabase/supabase-js@2.110.9',
      postgres: 'npm:postgres@3.4.4',
    })
  })
  it('is the only place a package is named: no URL, npm: or jsr: import in the functions', () => {
    for (const f of tsFiles(fnDir)) {
      const text = readFileSync(f, 'utf8')
      /* Static imports and re-exports at the start of a line, and dynamic import(). */
      const specs = [
        ...text.matchAll(/^\s*import\b[^'\n]*?'([^']+)'/gm),
        ...text.matchAll(/^\s*export\b[^'\n]*\bfrom\s*'([^']+)'/gm),
        ...text.matchAll(/\bimport\(\s*'([^']+)'/g),
      ]
      for (const m of specs) {
        const spec = m[1]
        expect(spec.startsWith('.') || spec in map.imports, `${f}: ${spec}`).toBe(true)
      }
    }
  })
})
