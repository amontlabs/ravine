#!/usr/bin/env bash
# Builds Ravine's interface in Blood and puts it together with the engine as ui-blood/dist/RavineBlood.app, laid
# out as app/Scripts/bundle-app.sh lays out Ravine.app. The two have bundle identifiers of their own, so each keeps
# its own settings; they share the engine's data directory.
#
#   ui-blood/Scripts/build-blood-app.sh                builds the engine first when app/.zig-out has none
#   ui-blood/Scripts/build-blood-app.sh --engine       builds the engine first in every case
#   ui-blood/Scripts/build-blood-app.sh --stage-only   puts the engine's client library in ui-blood/lib, and no more
#
# BLOOD names the compiler; the default is `blood` on PATH. It must be the version ui-blood/PIN names. BLOOD_DB names
# the store to build in; the default is one that is made for this build and removed after it. The app is signed ad hoc:
# it is for this Mac, and is not a release.
set -euo pipefail
export BLOOD_DAEMON=0

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
app="$(cd "$here/../app" && pwd)"
engine="$(cd "$here/../engine" && pwd)"
zig_out="$app/.zig-out"
bundle="$here/dist/RavineBlood.app"
identifier="com.ravine.RavineBlood"
blood="${BLOOD:-blood}"

die() {
  echo "build-blood-app.sh: $*" >&2
  exit 1
}

build_engine=0
stage_only=0
case "${1:-}" in
  "") ;;
  --engine) build_engine=1 ;;
  --stage-only) stage_only=1 ;;
  *)
    echo "usage: ui-blood/Scripts/build-blood-app.sh [--engine | --stage-only]" >&2
    exit 64
    ;;
esac
[[ $# -le 1 ]] || die "one option at most"

# shellcheck source=app/Scripts/signing-common.sh
source "$app/Scripts/signing-common.sh"

copy_fast() {
  cp -c "$1" "$2" 2>/dev/null || cp "$1" "$2"
}

# Fail fast before compiling engine or Blood when RAVINE_REQUIRE_VM_RUNTIME=1 or
# RAVINE_REQUIRE_LINUX_BUNDLE=1 is set and required assets are missing or stale (matching
# app/Scripts/bundle-app.sh).
vm_out="$app/.vm-out"
opt_gvproxy="${RAVINE_BUNDLE_GVPROXY:-$vm_out/gvproxy}"
opt_libkrun="${RAVINE_BUNDLE_LIBKRUN:-$vm_out/libkrun.dylib}"
opt_kernel="${RAVINE_BUNDLE_KERNEL:-$vm_out/Image}"

linux_x86_64_out="${RAVINE_LINUX_BUNDLE_DIR:-$app/.linux-x86_64-out}"
linux_payload=(ravine ravine-engine ravine-helper libkrun.so gvproxy vmlinux)
bundle_linux=0
if [[ $stage_only -eq 0 ]]; then
  if [[ "${RAVINE_REQUIRE_VM_RUNTIME:-0}" == "1" ]]; then
    vm_missing=()
    [[ -f "$opt_libkrun" ]] || vm_missing+=("$opt_libkrun")
    [[ -x "$opt_gvproxy" ]] || vm_missing+=("$opt_gvproxy")
    [[ -f "$opt_kernel" ]] || vm_missing+=("$opt_kernel")
    [[ ${#vm_missing[@]} -eq 0 ]] ||
      die "missing VM runtime asset(s): ${vm_missing[*]} (run vm/stage.sh or vm/stage.sh --from-source first)"
    if [[ -z "${RAVINE_BUNDLE_GVPROXY:-}${RAVINE_BUNDLE_LIBKRUN:-}${RAVINE_BUNDLE_KERNEL:-}" ]]; then
      "$app/../vm/stage.sh" --target darwin-arm64 --check --out "$vm_out" >/dev/null
    fi
  fi

  require_linux="${RAVINE_REQUIRE_LINUX_BUNDLE:-0}"
  if [[ -d "$linux_x86_64_out" ]]; then
    linux_missing=()
    for file in "${linux_payload[@]}"; do
      [[ -s "$linux_x86_64_out/$file" ]] || linux_missing+=("$file")
    done
    [[ ${#linux_missing[@]} -eq 0 ]] ||
      die "incomplete Linux x86_64 server bundle in $linux_x86_64_out (missing: ${linux_missing[*]}): run app/Scripts/stage-linux-server.sh"
    "$app/Scripts/stage-linux-server.sh" --check --out "$linux_x86_64_out" >/dev/null
    # A payload staged before a change to the engine or the runtime is the server's old program.
    linux_source="$("$app/Scripts/stage-linux-server.sh" --source-hash)"
    if [[ "$(cat "$linux_x86_64_out/.source" 2>/dev/null)" != "$linux_source" ]]; then
      if [[ "$require_linux" == "1" ]]; then
        die "$linux_x86_64_out was not staged from this source tree (run app/Scripts/stage-linux-server.sh)"
      fi
      echo "build-blood-app.sh: $linux_x86_64_out was not staged from this source tree (run app/Scripts/stage-linux-server.sh)" >&2
    fi
    bundle_linux=1
  elif [[ "$require_linux" == "1" ]]; then
    die "missing Linux x86_64 server bundle directory: $linux_x86_64_out (run app/Scripts/stage-linux-server.sh first)"
  else
    echo "build-blood-app.sh: note: $linux_x86_64_out not staged (run app/Scripts/stage-linux-server.sh to bundle Linux server installs)" >&2
  fi
fi

# What the engine's build leaves: the client library, its header and the three programs.
engine_files=(lib/libravine_client.a include/ravine_client.h bin/ravine-engine bin/ravine-helper bin/ravine)
for file in "${engine_files[@]}"; do
  [[ -f "$zig_out/$file" ]] || build_engine=1
done
if [[ $build_engine -eq 1 ]]; then
  "$app/Scripts/build-engine-lib.sh" safe
fi

# Blood keeps the results of tests that link no input over 16 MiB: with its debug symbols the library is larger.
library_max=$((16 * 1024 * 1024))
mkdir -p "$here/lib"
copy_fast "$zig_out/include/ravine_client.h" "$here/lib/ravine_client.h"
copy_fast "$zig_out/lib/libravine_client.a" "$here/lib/libravine_client.a.new"
strip -S "$here/lib/libravine_client.a.new"
mv "$here/lib/libravine_client.a.new" "$here/lib/libravine_client.a"
library_size="$(stat -f %z "$here/lib/libravine_client.a")"
[[ "$library_size" -lt "$library_max" ]] || die "ui-blood/lib/libravine_client.a is $library_size bytes, and Blood caches no test over $library_max"
echo "staged ui-blood/lib/libravine_client.a ($library_size bytes)"
[[ $stage_only -eq 0 ]] || exit 0

command -v "$blood" >/dev/null || die "no Blood compiler at \`$blood\`: put it on PATH or name it with BLOOD"
"$here/bump.sh" --check
pinned="$(sed -n 's/^BLOOD_TOOLCHAIN_VERSION=//p' "$here/PIN")"
license="$(dirname "$(command -v "$blood")")/LICENSE"
notices="$(dirname "$license")/THIRD-PARTY-NOTICES.md"
unicode="$(dirname "$license")/UNICODE-LICENSE.txt"
for file in "$license" "$notices" "$unicode"; do
  [[ -f "$file" ]] || die "$file is missing: the app must carry Blood's license, which its archive has beside the compiler"
done

work="$(mktemp -d "${TMPDIR:-/tmp}/ravine-blood-app.XXXXXX")"
trap 'rm -rf "$work"' EXIT

# Precompile Ravine's 3 Metal fragment materials (`rv_raised`, `rv_recess`, `rv_ridge`) into
# `ravine_materials.metallib` so startup loads precompiled GPU bytecode with zero runtime LLVM compiles.
metal_bin="$(xcrun --find metal)" || die "metal compiler not found (xcrun --find metal)"
metallib_bin="$(xcrun --find metallib)" || die "metallib tool not found (xcrun --find metallib)"
macos_sdk="$(xcrun --sdk macosx --show-sdk-path)" || die "macOS SDK not found"
"$metal_bin" -isysroot "$macos_sdk" -std=metal3.2 -mmacosx-version-min=15.0 -fmetal-math-mode=safe \
  -Wall -Werror -c "$here/mac/materials.metal" -o "$work/ravine_materials.air"
"$metallib_bin" "$work/ravine_materials.air" -o "$work/ravine_materials.metallib"
"$metallib_bin" --app-store-validate "$work/ravine_materials.metallib"

# Resolve pinned Blood fork checkout (explicit BLOOD_FORK_SRC or cached tool dir), seal its std/
# into a temporary std-store (unless BLOOD_STD_STORE already names an existing sealed store) so the
# built app uses the fork's std/rt/buf.blood, and seed an offline package mirror if BLOOD_PKG_CACHE
# is unset. Fail closed whenever an explicitly supplied or cached fork lacks std/ or BLOOD_FORK_COMMIT.
build_env=()
fork_commit="$(sed -n 's/^BLOOD_FORK_COMMIT=//p' "$here/PIN")"
fork_repo="$(sed -n 's/^BLOOD_FORK_REPO=//p' "$here/PIN")"
fork_src=""
if [[ -n "${BLOOD_FORK_SRC:-}" ]]; then
  fork_src="$BLOOD_FORK_SRC"
else
  cached_fork="${RUNNER_TOOL_CACHE:-$HOME/.cache/ravine-tools}/blood-fork-${fork_commit}"
  if [[ -d "$cached_fork" ]]; then
    fork_src="$cached_fork"
  fi
fi
if [[ -n "$fork_src" ]]; then
  [[ -d "$fork_src" ]] || die "BLOOD_FORK_SRC directory does not exist: $fork_src"
  [[ -f "$fork_src/std/package.blood" ]] || die "Blood fork checkout $fork_src is missing std/package.blood"
  git -C "$fork_src" rev-parse --verify --quiet "${fork_commit}^{commit}" >/dev/null ||
    die "Blood fork checkout $fork_src does not contain pinned commit $fork_commit"
  if [[ -z "${BLOOD_STD_STORE:-}" || "${BLOOD_STD_STORE:-}" == "0" ]]; then
    mkdir -p "$work/std-src"
    git -C "$fork_src" archive "$fork_commit" std package.blood | tar -x -C "$work/std-src"
    printf 'Workspace { members: ["std"] }\n' > "$work/std-src/workspace.blood"
    (cd "$work/std-src" && BLOOD_DAEMON=0 BLOOD_STD_STORE=0 "$blood" --db "$work/std-db" build --std-store "$work/std-store")
    [[ -s "$work/std-store/sysroot.k2" ]] || die "failed to seal std-store from $fork_src ($fork_commit)"
    build_env+=("BLOOD_STD_STORE=$work/std-store")
  fi
  if [[ -z "${BLOOD_PKG_CACHE:-}" && "$fork_repo" == "amontlabs/blood" ]]; then
    mirror="$work/pkg-cache/git/eaaefa0061e05090a4a10290019013a1621ffbc69f98b12605c83dfe35514186.git"
    mkdir -p "$work/pkg-cache/git"
    git clone --bare --quiet "$fork_src" "$mirror"
    git -C "$mirror" remote set-url origin "https://github.com/$fork_repo.git"
    (cd "$here" && BLOOD_DAEMON=0 BLOOD_PKG_CACHE="$work/pkg-cache" "$blood" pkg fetch --offline >/dev/null)
    build_env+=("BLOOD_PKG_CACHE=$work/pkg-cache")
  fi
fi

# From the package's folder: Blood looks for its manifest there and above, not where the entry is.
(cd "$here" && env ${build_env[@]+"${build_env[@]}"} "$blood" --db "${BLOOD_DB:-$work/db}" build ravine.main --release -o "$work/Ravine")

engine_bundle="$bundle/Contents/Helpers/RavineEngine.app"
rm -rf "$bundle"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Helpers" "$bundle/Contents/Resources/Fonts" "$engine_bundle/Contents/MacOS"
copy_fast "$work/Ravine" "$bundle/Contents/MacOS/Ravine"
copy_fast "$work/ravine_materials.metallib" "$bundle/Contents/Resources/ravine_materials.metallib"
copy_fast "$zig_out/bin/ravine-helper" "$bundle/Contents/MacOS/ravine-helper"
copy_fast "$zig_out/bin/ravine-engine" "$engine_bundle/Contents/MacOS/ravine-engine"
cp "$app/Resources/RavineEngine-Info.plist" "$engine_bundle/Contents/Info.plist"
# Never in Contents/MacOS: on a disk that takes `ravine` and `Ravine` for one name, it would replace the app.
copy_fast "$zig_out/bin/ravine" "$bundle/Contents/Helpers/ravine"
cmp -s "$work/Ravine" "$bundle/Contents/MacOS/Ravine" || die "Contents/MacOS/Ravine was overwritten"

plist="$bundle/Contents/Info.plist"
cp "$app/Resources/Info.plist" "$plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $identifier" -c "Set :CFBundleName RavineBlood" \
  -c "Set :CFBundleDisplayName RavineBlood" "$plist"
cp "$app/Resources/AppIcon.icns" "$bundle/Contents/Resources/AppIcon.icns"
fonts="$app/Sources/RavineAppUI/Resources/Fonts"
cp "$fonts"/*.woff2 "$fonts/OFL.txt" "$here/resources/Fonts"/*.woff2 "$bundle/Contents/Resources/Fonts/"

# app/Resources/THIRD_PARTY_NOTICES.txt has no entry for Blood yet, as README.md says: this app carries its own.
{
  cat "$app/Resources/THIRD_PARTY_NOTICES.txt"
  printf '\n================================================================================\n'
  printf 'Blood %s\n' "$pinned"
  printf 'Upstream: https://github.com/anomalyco/blood\n'
  printf 'Fork:     https://github.com/%s, %s (%s)\n\n' \
    "$(sed -n 's/^BLOOD_FORK_REPO=//p' "$here/PIN")" "$(sed -n 's/^BLOOD_FORK_TAG=//p' "$here/PIN")" \
    "$(sed -n 's/^BLOOD_FORK_COMMIT=//p' "$here/PIN")"
  cat "$license"
  printf '\nParts of Blood that others made\n\n'
  cat "$notices"
  printf '\n'
  cat "$unicode"
} > "$bundle/Contents/Resources/THIRD_PARTY_NOTICES.txt"

# What a computer runs on, when vm/stage.sh staged it: without it the app opens and sets up no computer.
if [[ -f "$opt_libkrun" && -x "$opt_gvproxy" && -f "$opt_kernel" ]]; then
  mkdir -p "$bundle/Contents/Frameworks"
  copy_fast "$opt_libkrun" "$bundle/Contents/Frameworks/libkrun.dylib"
  chmod 0755 "$bundle/Contents/Frameworks/libkrun.dylib"
  install_name_tool -id @executable_path/../Frameworks/libkrun.dylib "$bundle/Contents/Frameworks/libkrun.dylib"
  copy_fast "$opt_gvproxy" "$bundle/Contents/MacOS/gvproxy"
  copy_fast "$opt_kernel" "$bundle/Contents/Resources/Image"
else
  echo "build-blood-app.sh: note: no VM runtime in $vm_out (vm/stage.sh stages one): this app sets up no computer" >&2
fi

# Data, not programs of this Mac: with no execute bit, codesign seals them as resources.
if [[ $bundle_linux -eq 1 ]]; then
  mkdir -p "$bundle/Contents/Resources/linux_x86_64"
  for file in "${linux_payload[@]}"; do
    copy_fast "$linux_x86_64_out/$file" "$bundle/Contents/Resources/linux_x86_64/$file"
    chmod 0644 "$bundle/Contents/Resources/linux_x86_64/$file"
  done
fi

# The whole bundle first, then what must keep an entitlement or an identifier of its own, then the seal over them.
codesign --force --deep --sign - "$bundle"
sign_executable - "com.amontlabs.ravine.cli" "$bundle/Contents/Helpers/ravine"
sign_bundle - "$engine_bundle"
sign_executable - "com.amontlabs.ravine.helper" "$bundle/Contents/MacOS/ravine-helper" "$engine/entitlements/ravine-helper.plist"
sign_bundle - "$bundle"

codesign --verify --deep --strict "$bundle"
[[ "$(codesign -d --entitlements - --xml "$bundle/Contents/MacOS/ravine-helper" 2>/dev/null)" == *com.apple.security.hypervisor* ]] ||
  die "ravine-helper lost its hypervisor entitlement, and could run no computer"
linked="$(otool -L "$bundle/Contents/MacOS/Ravine")"
if grep -E 'libswift|SwiftUI' <<<"$linked" >&2; then die "the app links Swift, and Blood's interface needs none"; fi
if tail -n +2 <<<"$linked" | grep -vE '^[[:space:]]+(/usr/lib/|/System/Library/)' >&2; then die "the app links a library that is not the Mac's own"; fi
for file in MacOS/Ravine MacOS/ravine-helper Helpers/ravine Helpers/RavineEngine.app/Contents/MacOS/ravine-engine \
  Resources/ravine_materials.metallib Resources/Fonts/OFL.txt Resources/Fonts/ibm-plex-mono-400-italic.woff2 Resources/THIRD_PARTY_NOTICES.txt; do
  [[ -e "$bundle/Contents/$file" ]] || die "$bundle has no Contents/$file"
done

echo "made $bundle ($(stat -f %z "$bundle/Contents/MacOS/Ravine") bytes, signed ad hoc)"
