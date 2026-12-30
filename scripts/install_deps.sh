#!/bin/bash
# Install dependencies at session start.
#
# This deliberately lives in a SessionStart hook rather than a cloud
# environment's setup script: that script runs before the repository is
# cloned, so npm finds no package.json and the session fails to start with
# ENOENT on /home/user/package.json.
#
# Always exits 0. A session that cannot install dependencies is still a
# session worth having — Claude can run npm install itself and say so.

set -u

cd "${CLAUDE_PROJECT_DIR:-.}" || exit 0

# Already installed. Nothing to do, and this runs on every resume.
if [ -d node_modules ]; then
  exit 0
fi

# From the lockfile, with lifecycle scripts off (spec 38 part 9, SEC-31): a
# dependency's install script never runs at session start. Only the two
# packages with native binaries are rebuilt. Audit stays on.
npm ci --ignore-scripts --no-fund && npm rebuild esbuild sharp || true
exit 0
