#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
caffeinate -di -w $$ &
build_caffeinate_pid=$!
trap 'kill "$build_caffeinate_pid" 2>/dev/null || true' EXIT
if command -v go >/dev/null 2>&1; then go clean -cache; fi

pty_helper="node_modules/node-pty/prebuilds/darwin-arm64/spawn-helper"
if [[ -f "$pty_helper" ]]; then chmod u+x "$pty_helper"; fi

case "${1:-}" in
  "") npm run build ;;
  --test) npm run build && npm test ;;
  --package) npm run build && npm run package ;;
  *) print -u2 "Usage: $0 [--test|--package]"; exit 1 ;;
esac
