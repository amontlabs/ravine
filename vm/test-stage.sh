#!/usr/bin/env bash
# Automated checks for vm/stage.sh, run for each target (darwin-arm64 and linux-x86_64) with fake
# assets, on any machine:
# - deterministic --print-hash, the same for every target
# - --package builds the target's archive + .sha256 + MANIFEST.json + SHA256SUMS
#   (ravine-vm-runtime-<hash>.tar.xz for darwin-arm64, ravine-vm-runtime-linux-x86_64-<hash>.tar.xz
#   for linux-x86_64)
# - default download mode stages from file:// URL, caches locally, and passes --check
# - second invocation is a cache/up-to-date no-op
# - --check fails when any staged file is tampered with
# - corrupted download checksum is refused without clobbering an existing valid staged directory
# - a directory staged for one target does not pass --check for the other
# - without --target, the target is this machine's
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
stage="$here/stage.sh"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/ravine-stage-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# 1. Deterministic 16-hex hash.
h1="$("$stage" --print-hash)"
h2="$("$stage" --print-hash)"
[[ "$h1" =~ ^[0-9a-f]{16}$ ]] || { echo "bad hash: $h1" >&2; exit 1; }
[[ "$h1" == "$h2" ]] || { echo "non-deterministic hash: $h1 != $h2" >&2; exit 1; }

# The checks of one target: its libkrun, its kernel and the name of its archive.
check_target() {
  local target="$1" lib="$2" kernel="$3" archive_name="$4"
  local t="$tmp/$target"

  # 2. Package fake assets into a versioned release archive.
  mkdir -p "$t/fake-in" "$t/release"
  printf 'fake-libkrun-%s' "$target" > "$t/fake-in/$lib"
  printf '#!/bin/sh\nexit 0\n' > "$t/fake-in/gvproxy"
  chmod +x "$t/fake-in/gvproxy"
  printf 'fake-kernel-%s' "$target" > "$t/fake-in/$kernel"
  printf 'CONFIG_BLK_DEV_WRITE_MOUNTED=n\n' > "$t/fake-in/config"

  "$stage" --target "$target" --package "$t/fake-in" "$t/release"
  local archive="$t/release/$archive_name"
  [[ -s "$archive" ]] || { echo "missing archive $archive" >&2; exit 1; }
  [[ -s "$archive.sha256" ]] || { echo "missing $archive.sha256" >&2; exit 1; }
  grep -q "\"target\": \"$target\"" "$t/release/MANIFEST.json" ||
    { echo "MANIFEST.json does not name $target" >&2; exit 1; }

  # 3. Stage via file:// release URL into out/ and verify --check passes.
  local out="$t/out"
  local cache="$t/cache"
  RAVINE_VM_RUNTIME_BASE_URL="file://$t/release" \
  RAVINE_VM_RUNTIME_CACHE="$cache" \
    "$stage" --target "$target" --out "$out"
  "$stage" --target "$target" --check --out "$out"
  [[ -x "$out/gvproxy" ]] || { echo "gvproxy not executable" >&2; exit 1; }
  [[ -s "$out/$lib" && -s "$out/$kernel" ]] || { echo "missing $lib or $kernel" >&2; exit 1; }
  [[ -s "$out/THIRD_PARTY_NOTICES.txt" ]] || { echo "missing THIRD_PARTY_NOTICES.txt" >&2; exit 1; }

  # 4. Re-running with unreachable URL succeeds because out/ is already up to date.
  RAVINE_VM_RUNTIME_BASE_URL="file://$t/does-not-exist" \
  RAVINE_VM_RUNTIME_CACHE="$cache" \
    "$stage" --target "$target" --out "$out"

  # 5. Tampering with a staged file causes --check to fail.
  cp -R "$out" "$t/tampered"
  printf 'corrupted' >> "$t/tampered/$kernel"
  if "$stage" --target "$target" --check --out "$t/tampered" >/dev/null 2>&1; then
    echo "expected --check to fail on tampered $kernel" >&2
    exit 1
  fi

  # 6. Refusing bad archive checksum leaves an existing directory untouched.
  mkdir -p "$t/bad-release"
  cp "$archive" "$t/bad-release/"
  printf '0000000000000000000000000000000000000000000000000000000000000000  %s\n' "$archive_name" \
    > "$t/bad-release/$archive_name.sha256"
  if RAVINE_VM_RUNTIME_BASE_URL="file://$t/bad-release" \
     RAVINE_VM_RUNTIME_CACHE="$t/cache2" \
     "$stage" --target "$target" --out "$t/tampered" >/dev/null 2>&1; then
    echo "expected stage.sh to refuse mismatched archive SHA-256" >&2
    exit 1
  fi
  [[ -d "$t/tampered" ]] || { echo "refused download removed the existing directory" >&2; exit 1; }
  # A directory that holds anything staging did not put there is refused, never replaced.
  mkdir -p "$t/mine"
  printf 'keep' > "$t/mine/notes.txt"
  if RAVINE_VM_RUNTIME_BASE_URL="file://$t/release" \
     RAVINE_VM_RUNTIME_CACHE="$cache" \
     "$stage" --target "$target" --out "$t/mine" >/dev/null 2>&1; then
    echo "expected stage.sh to refuse an --out directory that holds other files" >&2
    exit 1
  fi
  [[ "$(cat "$t/mine/notes.txt" 2>/dev/null)" == keep ]] ||
    { echo "stage.sh removed a file it did not stage" >&2; exit 1; }
  # Non-HTTPS URL is refused.
  if RAVINE_VM_RUNTIME_BASE_URL="http://127.0.0.1:1" \
     RAVINE_VM_RUNTIME_CACHE="$t/cache2" \
     "$stage" --target "$target" --out "$t/tampered" >/dev/null 2>&1; then
    echo "expected stage.sh to refuse plain http:// URL" >&2
    exit 1
  fi
}

check_target darwin-arm64 libkrun.dylib Image "ravine-vm-runtime-$h1.tar.xz"
check_target linux-x86_64 libkrun.so vmlinux "ravine-vm-runtime-linux-x86_64-$h1.tar.xz"

# 7. A directory staged for one target is not the other's.
if "$stage" --target linux-x86_64 --check --out "$tmp/darwin-arm64/out" >/dev/null 2>&1; then
  echo "expected the darwin-arm64 directory to fail --check for linux-x86_64" >&2
  exit 1
fi
if "$stage" --target darwin-arm64 --check --out "$tmp/linux-x86_64/out" >/dev/null 2>&1; then
  echo "expected the linux-x86_64 directory to fail --check for darwin-arm64" >&2
  exit 1
fi

# 8. Without --target, the target is this machine's: linux-x86_64 on x86_64 Linux, darwin-arm64
# anywhere else.
if [[ "$(uname -s)" == "Linux" && "$(uname -m)" == "x86_64" ]]; then
  host=linux-x86_64 other=darwin-arm64
else
  host=darwin-arm64 other=linux-x86_64
fi
"$stage" --check --out "$tmp/$host/out"
if "$stage" --check --out "$tmp/$other/out" >/dev/null 2>&1; then
  echo "expected --check without --target to refuse the $other directory" >&2
  exit 1
fi
# An unknown target is refused.
if "$stage" --target linux-riscv64 --check --out "$tmp/$host/out" >/dev/null 2>&1; then
  echo "expected stage.sh to refuse an unknown target" >&2
  exit 1
fi

echo "vm/test-stage.sh: all checks passed (hash $h1, targets darwin-arm64 and linux-x86_64)"
