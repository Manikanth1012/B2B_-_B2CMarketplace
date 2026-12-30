#!/usr/bin/env node
// The production build (spec 38 part 9, SEC-12).
//
// Builds with VITE_DEMO_LOGINS forced off, whatever .env says (a variable in the
// process environment wins over Vite's .env files), then checks dist/ for the
// demo logins and the header files for placeholders. Fails if any step fails.
//
//   npm run build:prod

import { spawnSync } from 'node:child_process'

const env = { ...process.env, VITE_DEMO_LOGINS: 'false' }
const run = (cmd, args) => {
  const r = spawnSync(cmd, args, { stdio: 'inherit', env, shell: process.platform === 'win32' })
  if (r.status !== 0) process.exit(r.status ?? 1)
}

run('npx', ['vite', 'build', '--mode', 'production'])
run('node', ['scripts/check-no-demo.mjs'])
run('node', ['scripts/check-headers.mjs'])
