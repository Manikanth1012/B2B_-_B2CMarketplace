// Spec 38 part 9 (review I6): no dynamic href, window.open or location
// assignment in the app skips the URL guards. Every one must be a guard call,
// a blob URL, or a variable defined from one in the same file.
import { describe, it, expect } from 'vitest'
import { readFileSync, readdirSync, statSync } from 'node:fs'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'

const SRC = fileURLToPath(new URL('../', import.meta.url))
function* files(d: string): Generator<string> {
  for (const n of readdirSync(d)) {
    const p = join(d, n)
    if (statSync(p).isDirectory()) yield* files(p)
    else if (/\.(ts|tsx)$/.test(n) && !/\.test\.tsx?$/.test(n)) yield p
  }
}

const GUARD = /^(safe\w*|financierLink|authorityLink|manageLink|URL\.createObjectURL)\(/
const definedSafely = (text: string, id: string) =>
  new RegExp(String.raw`\b(?:const|let)\s+${id}\s*=\s*[^\n]*\b(?:safe\w*|financierLink|authorityLink|URL\.createObjectURL)\(`).test(text)

describe('dynamic links', () => {
  it('all go through a guard', () => {
    const bad: string[] = []
    for (const f of files(SRC)) {
      const text = readFileSync(f, 'utf8')
      const sinks = [
        ...text.matchAll(/href=\{([^}]+)\}/g),
        ...text.matchAll(/\.href\s*=\s*([^;\n]+)/g),
        ...text.matchAll(/window\.open\(\s*([^,)]+)/g),
        ...text.matchAll(/\blocation\.(?:assign|replace)\(\s*([^,)]+)/g),
        ...text.matchAll(/\b(?:window|document)\.location(?:\.href)?\s*=\s*([^;\n=][^;\n]*)/g),
      ]
      for (const m of sinks) {
        const expr = m[1].trim().replace(/\s*\?\?\s*undefined$/, '')
        if (GUARD.test(expr)) continue
        if (/^[A-Za-z_$][\w$]*$/.test(expr) && definedSafely(text, expr)) continue
        bad.push(`${f.slice(SRC.length)}: ${m[0].trim()}`)
      }
    }
    expect(bad).toEqual([])
  })
})
