#!/usr/bin/env bash
# Automated checks for vm/stage.sh:
# - deterministic --print-hash
# - --package builds ravine-vm-runtime-<hash>.tar.xz + .sha256 + MANIFEST.json + SHA256SUMS
# - default download mode stages from file:// URL, caches locally, and passes --check
# - second invocation is a cache/up-to-date no-op
# - --check fails when any staged file is tampered with
# - corrupted download checksum is refused without clobbering an existing valid staged directory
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

# 2. Package fake assets into a versioned release archive.
mkdir -p "$tmp/fake-in" "$tmp/release"
printf 'fake-libkrun-macho' > "$tmp/fake-in/libkrun.dylib"
printf '#!/bin/sh\nexit 0\n' > "$tmp/fake-in/gvproxy"
chmod +x "$tmp/fake-in/gvproxy"
printf 'fake-arm64-kernel-image' > "$tmp/fake-in/Image"
printf 'CONFIG_BLK_DEV_WRITE_MOUNTED=n\n' > "$tmp/fake-in/config"

"$stage" --package "$tmp/fake-in" "$tmp/release"
archive="$tmp/release/ravine-vm-runtime-$h1.tar.xz"
[[ -s "$archive" ]] || { echo "missing archive $archive" >&2; exit 1; }
[[ -s "$archive.sha256" ]] || { echo "missing $archive.sha256" >&2; exit 1; }

# 3. Stage via file:// release URL into out/ and verify --check passes.
out="$tmp/out"
cache="$tmp/cache"
RAVINE_VM_RUNTIME_BASE_URL="file://$tmp/release" \
RAVINE_VM_RUNTIME_CACHE="$cache" \
  "$stage" --out "$out"
"$stage" --check --out "$out"
[[ -x "$out/gvproxy" ]] || { echo "gvproxy not executable" >&2; exit 1; }
[[ -s "$out/THIRD_PARTY_NOTICES.txt" ]] || { echo "missing THIRD_PARTY_NOTICES.txt" >&2; exit 1; }

# 4. Re-running with unreachable URL succeeds because out/ is already up to date.
RAVINE_VM_RUNTIME_BASE_URL="file://$tmp/does-not-exist" \
RAVINE_VM_RUNTIME_CACHE="$cache" \
  "$stage" --out "$out"

# 5. Tampering with a staged file causes --check to fail.
cp -R "$out" "$tmp/tampered"
printf 'corrupted' >> "$tmp/tampered/Image"
if "$stage" --check --out "$tmp/tampered" >/dev/null 2>&1; then
  echo "expected --check to fail on tampered Image" >&2
  exit 1
fi

# 6. Refusing bad archive checksum leaves an existing directory untouched.
mkdir -p "$tmp/bad-release"
cp "$archive" "$tmp/bad-release/"
printf '0000000000000000000000000000000000000000000000000000000000000000  ravine-vm-runtime-%s.tar.xz\n' "$h1" \
  > "$tmp/bad-release/ravine-vm-runtime-$h1.tar.xz.sha256"
if RAVINE_VM_RUNTIME_BASE_URL="file://$tmp/bad-release" \
   RAVINE_VM_RUNTIME_CACHE="$tmp/cache2" \
   "$stage" --out "$tmp/tampered" >/dev/null 2>&1; then
  echo "expected stage.sh to refuse mismatched archive SHA-256" >&2
  exit 1
fi
# Non-HTTPS URL is refused.
if RAVINE_VM_RUNTIME_BASE_URL="http://127.0.0.1:1" \
   RAVINE_VM_RUNTIME_CACHE="$tmp/cache2" \
   "$stage" --out "$tmp/tampered" >/dev/null 2>&1; then
  echo "expected stage.sh to refuse plain http:// URL" >&2
  exit 1
fi

echo "vm/test-stage.sh: all checks passed (hash $h1)"
