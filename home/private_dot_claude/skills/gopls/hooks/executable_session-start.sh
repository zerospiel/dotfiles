#!/usr/bin/env bash
set -euo pipefail

# gopls doesn't publish its MCP instructions on initialize, so hand them to the
# session here, but only when it starts inside a go module or workspace
command -v gopls >/dev/null 2>&1 || exit 0

dir="${CLAUDE_PROJECT_DIR:-$PWD}"
while :; do
  if [[ -f "$dir/go.mod" || -f "$dir/go.work" ]]; then
    exec gopls mcp -instructions
  fi
  [[ "$dir" == / ]] && exit 0
  dir="$(dirname "$dir")"
done
