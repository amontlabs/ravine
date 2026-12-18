#!/usr/bin/env bash
# Builds what the app links and runs from engine/: libravine_client.a, its header ravine_client.h,
# and the ravine-engine, ravine-helper and ravine programs, into app/.zig-out.
#
#   Scripts/build-engine-lib.sh [safe|debug]    (default: safe)
#
# Zig is $ZIG when set, else zig on PATH. The engine is built only with its runtime safety checks
# on: safe or debug, never fast or small. It is built for the macOS version the app's package
# names, so the linker finds no newer object, and installed apart from engine/zig-out, which the
# engine's own check builds for this Mac's version.
#
# ravine-helper runs a computer through Hypervisor.framework, which runs only a program signed with
# the hypervisor entitlement: it is signed ad hoc with engine/entitlements/ravine-helper.plist.
# Set RAVINE_SKIP_HELPER_CODESIGN=1 when the caller (e.g. tools/ci/check.sh) immediately bundles
# and signs ravine-helper via app/Scripts/bundle-app.sh.
#
# SwiftPM does not count the archive among a link's inputs, so a newer archive would not be
# linked again: when this build changes it, the app's linked programs are removed, and the next
# swift build links them again.
set -euo pipefail

optimize="${1:-safe}"
case "$optimize" in
  safe | debug) ;;
  *)
    echo "build-engine-lib.sh: the engine is built with safe or debug, not $optimize" >&2
    exit 2
    ;;
esac

zig="${ZIG:-zig}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
app="$(cd "$here/.." && pwd)"
repo="$(cd "$app/.." && pwd)"
engine="$repo/engine"
out="$app/.zig-out"
archive="$out/lib/libravine_client.a"

# Use the shared zig_target_flags() and zig_cache_flags() helpers from tools/ci/common.sh (matching
# `platforms` in app/Package.swift) so engine checks, build-engine-lib.sh, e2e-engine, linked
# worktrees, and .gate share one Zig cache.
RAVINE_NO_TRAPS=1 source "$repo/tools/ci/common.sh"
set -euo pipefail

target_flag="$(zig_target_flags)"
if [[ -z "$target_flag" ]]; then
  echo "build-engine-lib.sh: no macOS target for $(uname -s)/$(uname -m)" >&2
  exit 1
fi

cache_flags=()
if cache_flags_str="$(zig_cache_flags "$repo")" && [[ -n "$cache_flags_str" ]]; then
  export RAVINE_ZIG_CACHE_DIR="${cache_flags_str#--cache-dir }"
  cache_flags=(--cache-dir "$RAVINE_ZIG_CACHE_DIR")
fi

# `engine/build.zig` defaults shipped binaries to `.safe` while keeping `debug_optimize = .debug`
# for `gvguard` and test harnesses; passing `-Doptimize=safe` explicitly would flip `debug_optimize`
# to `.safe` and split the shared Zig cache against `engine-tests` / `engine`.
optimize_flags=()
if [[ "$optimize" == "debug" ]]; then
  optimize_flags=(-Doptimize=debug)
fi

before=""
if [[ -f "$archive" ]]; then before="$(shasum -a 256 "$archive")"; fi

(cd "$engine" && "$zig" build "$target_flag" ${cache_flags[@]+"${cache_flags[@]}"} ${optimize_flags[@]+"${optimize_flags[@]}"} --prefix "$out")

for made in lib/libravine_client.a include/ravine_client.h bin/ravine-engine bin/ravine-helper bin/ravine; do
  if [[ ! -f "$out/$made" ]]; then
    echo "build-engine-lib.sh: zig build made no app/.zig-out/$made" >&2
    exit 1
  fi
done

if [[ "${RAVINE_SKIP_HELPER_CODESIGN:-0}" != "1" ]]; then
  codesign --force --sign - --entitlements "$engine/entitlements/ravine-helper.plist" "$out/bin/ravine-helper"
fi

if [[ "$(shasum -a 256 "$archive")" != "$before" ]]; then
  for config in debug release; do
    rm -f "$app/.build/$config/RavineApp"
    rm -rf "$app/.build/$config/RavinePackageTests.xctest"
  done
  for config in Debug Release; do
    rm -f "$app/.build/out/Products/$config/RavineApp"
    rm -rf "$app/.build/out/Products/$config/"*Tests.xctest
  done
fi
echo "built $archive ($optimize, ${target_flag#-Dtarget=})"
