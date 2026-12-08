#!/bin/bash
# Startup smoke gate: both entry points a user's Neovim takes (the plugin/
# file's auto-setup, then a plugin manager's `config` setup()) must coexist.
# This is the path unit specs miss: they stub blink and never source plugin/.
set -e
cd "$(dirname "$0")/.."

export XDG_CACHE_HOME="${XDG_CACHE_HOME:-/tmp/poste-db-test-cache}"
export XDG_STATE_HOME="${XDG_STATE_HOME:-/tmp/poste-db-test-state}"

if command -v timeout >/dev/null 2>&1; then
  TIMEOUT=(timeout 60)
else
  # macOS has no coreutils timeout by default; perl's alarm is enough here.
  TIMEOUT=(perl -e 'alarm 60; exec @ARGV')
fi

"${TIMEOUT[@]}" nvim --headless --noplugin \
  -u tests/minimal_init.lua \
  -c "set rtp+=." \
  -c "luafile tests/startup_smoke.lua"
