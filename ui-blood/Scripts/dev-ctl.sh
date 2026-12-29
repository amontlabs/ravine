#!/usr/bin/env bash
# Control-plane CLI for an active or post-mortem Ravine Blood UI dev session.
# Prints ONE clean JSON object to stdout; human errors/usage go to stderr.
#
#   ui-blood/Scripts/dev-ctl.sh [--traced] [--timeout <ms>] <command> [args...]
set -euo pipefail
unset CDPATH

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

resolve_node() {
  if [[ -n "${NODE:-}" ]]; then
    if [[ -x "$NODE" && ! -d "$NODE" ]]; then
      printf '%s\n' "$NODE"
      return 0
    fi
    if command -v "$NODE" >/dev/null 2>&1; then
      command -v "$NODE"
      return 0
    fi
    return 1
  fi
  if command -v node >/dev/null 2>&1; then
    command -v node
    return 0
  fi
  local candidate
  for candidate in "$HOME/.local/bin/node" /opt/homebrew/bin/node /usr/local/bin/node; do
    if [[ -x "$candidate" && ! -d "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

node_bin="$(resolve_node)" || {
  echo "dev-ctl.sh: Node.js 26 not found: put node on PATH or set NODE" >&2
  exit 1
}

node_ver="$("$node_bin" -p 'process.versions.node' 2>/dev/null || true)"
node_major="${node_ver%%.*}"
if [[ ! "$node_major" =~ ^[0-9]+$ || "$node_major" -lt 22 ]]; then
  echo "dev-ctl.sh: Node.js >= 22 (recommended 26) required, found '${node_ver:-unknown}' at $node_bin" >&2
  exit 1
fi

exec "$node_bin" "$here/dev-ctl.mjs" "$@"
