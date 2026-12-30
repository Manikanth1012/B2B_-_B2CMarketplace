#!/usr/bin/env node
// Fails if a build in dist/ carries the demo logins (spec 38 part 9, SEC-12).
//
// Looks for the name DEMO_CREDENTIALS, every demo e-mail domain, the demo
// addresses on the shared domains (example.com and aventa.com are also used for
// placeholders, so those are matched by address), and the demo passwords.
//
//   node scripts/check-no-demo.mjs [dir]     (default dist)

import { readdirSync, readFileSync, statSync, existsSync } from 'node:fs'
import { join, relative } from 'node:path'

const dir = process.argv[2] ?? 'dist'
if (!existsSync(dir)) {
  console.error(`check-no-demo: ${dir}/ does not exist; build first.`)
  process.exit(1)
}

export const NEEDLES = [
  'DEMO_CREDENTIALS',
  'DEMO_ACCOUNT_EMAILS',
  // Demo e-mail domains.
  '@nimbussensors.com',
  '@smartbuild.in',
  '@harbourpoint.co.ke',
  // Demo addresses on shared domains.
  'priya.raman@example.com',
  'wanjiru.kamau@example.com',
  'amara.okonkwo@example.com',
  'anika.sharma@aventa.com',
  // Demo passwords.
  'demo1234',
  'operator123',
  'partner123',
  'enterprise123',
  'telco1234',
]

const TEXT = /\.(js|mjs|cjs|css|html|json|map|txt|svg|webmanifest|xml)$/i

function* walk(d) {
  for (const name of readdirSync(d)) {
    const p = join(d, name)
    if (statSync(p).isDirectory()) yield* walk(p)
    else if (TEXT.test(name)) yield p
  }
}

const hits = []
for (const file of walk(dir)) {
  const text = readFileSync(file, 'utf8')
  for (const n of NEEDLES) if (text.includes(n)) hits.push(`${relative('.', file)}: ${n}`)
}

if (hits.length) {
  console.error('check-no-demo: the build contains demo logins:')
  for (const h of hits) console.error(`  ${h}`)
  process.exit(1)
}
console.log(`check-no-demo: ${dir}/ has no demo logins.`)
