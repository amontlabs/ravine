#!/usr/bin/env bash
# Launches the Ravine Blood UI native hot-reload dev session (Node 26 FSEvents watcher +
# `--export-rt` host + `--dev --emit dylib` incremental rebuilds + live Metal shader swap +
# real-VM `--driver helper` default + `session.json` / `ctl.sock` agent control plane).
#
#   ui-blood/Scripts/dev-hot.sh [--engine local|mock|none] [--data <dir> | --live-data]
#                               [--keep-vms] [--keychain-in-memory] [--trace <mode>]
#                               [--seed | --empty] [--no-daemon] [--clean]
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
  echo "dev-hot.sh: Node.js 26 not found: put node on PATH or set NODE" >&2
  exit 1
}

node_ver="$("$node_bin" -p 'process.versions.node' 2>/dev/null || true)"
node_major="${node_ver%%.*}"
if [[ ! "$node_major" =~ ^[0-9]+$ || "$node_major" -lt 22 ]]; then
  echo "dev-hot.sh: Node.js >= 22 (recommended 26) required, found '${node_ver:-unknown}' at $node_bin" >&2
  exit 1
fi
if [[ "$node_major" -ne 26 ]]; then
  echo "dev-hot.sh: note: AGENTS.md targets Node.js 26 (running v${node_ver} at $node_bin)" >&2
fi

exec "$node_bin" "$here/dev-hot.mjs" "$@"
