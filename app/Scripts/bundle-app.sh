#!/usr/bin/env bash
# Builds the engine's client library, its companion binaries (ravine-engine, ravine-helper, ravine)
# and the app, and puts them together as app/.build/Ravine.app.
#
#   Scripts/bundle-app.sh [debug|release]    (default: debug)
#
# Signing defaults to ad-hoc (`-`) for local development and CI. Set RAVINE_SIGN_IDENTITY to
# `auto` (picks the single Developer ID Application identity in Keychain) or an explicit identity
# name / SHA-1 hash to sign inside-out with Hardened Runtime (`--options runtime`) and a secure
# timestamp (`--timestamp`). Developer ID builds embed a matching provisioning profile for
# `com.amontlabs.ravine.engine` inside `Contents/Helpers/RavineEngine.app` so `ravine-engine` can
# access the macOS Data Protection Keychain (`secret-values-v2`). Set RAVINE_VERSION /
# RAVINE_BUILD_NUMBER to stamp Info.plist before signing without modifying tracked files; the
# version of a release must be the one in engine/build.zig.zon.
set -euo pipefail

config="${1:-debug}"
case "$config" in
  debug | release) ;;
  *)
    echo "bundle-app.sh: debug or release, not $config" >&2
    exit 2
    ;;
esac

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
app="$(cd "$here/.." && pwd)"
engine="$(cd "$app/../engine" && pwd)"

# shellcheck source=app/Scripts/signing-common.sh
source "$here/signing-common.sh"

# Validate optional version overrides and resolve signing identity + provisioning profile upfront.
version_pat='^[A-Za-z0-9._+-]+$'
if [[ -n "${RAVINE_VERSION:-}" && ! "$RAVINE_VERSION" =~ $version_pat ]]; then
  echo "bundle-app.sh: invalid RAVINE_VERSION: $RAVINE_VERSION" >&2
  exit 2
fi
if [[ -n "${RAVINE_BUILD_NUMBER:-}" && ! "$RAVINE_BUILD_NUMBER" =~ $version_pat ]]; then
  echo "bundle-app.sh: invalid RAVINE_BUILD_NUMBER: $RAVINE_BUILD_NUMBER" >&2
  exit 2
fi

# A release has one version, and its programs say it: they are built with `.version` of
# engine/build.zig.zon, and by what they say a Mac finds that a server holds an older release and
# updates it. Two releases that say the same are one release to it.
if [[ "$config" == "release" ]]; then
  programs_version="$(sed -n 's/^[[:space:]]*\.version = "\(.*\)",.*$/\1/p' "$engine/build.zig.zon" | sed -n 1p)"
  asked_version="${RAVINE_VERSION:-}"
  if [[ -z "$asked_version" ]]; then
    asked_version="$(sed -n '/<key>CFBundleShortVersionString<\/key>/{n;s/.*<string>\(.*\)<\/string>.*/\1/p;}' "$app/Resources/Info.plist")"
  fi
  if [[ -z "$programs_version" || "$asked_version" != "$programs_version" ]]; then
    echo "bundle-app.sh: this release is version ${asked_version:-unknown} and its programs would say ${programs_version:-unknown}: raise .version in engine/build.zig.zon, or ask for that version" >&2
    exit 1
  fi
  if released="$(git -C "$app" rev-parse -q --verify "refs/tags/v$asked_version^{commit}" 2>/dev/null)" &&
    [[ "$released" != "$(git -C "$app" rev-parse HEAD)" ]]; then
    echo "bundle-app.sh: version $asked_version was released from another commit (tag v$asked_version): raise .version in engine/build.zig.zon" >&2
    exit 1
  fi
fi

resolve_sign_identity "${RAVINE_SIGN_IDENTITY:--}" "bundle-app.sh"
sign_id="$RAVINE_RESOLVED_SIGN_ID"
sign_label="$RAVINE_RESOLVED_SIGN_LABEL"
sign_team="$RAVINE_RESOLVED_TEAM_ID"

engine_entitlements=""
cleanup_tmp() {
  if [[ -n "$engine_entitlements" ]]; then
    rm -f "$engine_entitlements"
  fi
}
trap cleanup_tmp EXIT

if [[ "$sign_id" != "-" ]]; then
  resolve_engine_provisionprofile "$sign_team" "bundle-app.sh"
fi

# VM runtime assets (built from vm/ or staged via vm/stage.sh into app/.vm-out/) and Linux x86_64
# server payload (staged via app/Scripts/stage-linux-server.sh into app/.linux-x86_64-out/).
# Fail fast before compiling engine or Swift when a release build (or explicit RAVINE_REQUIRE_*=1)
# is missing any required asset, or when a Linux server staging directory exists but is incomplete
# or fails ELF validation.
vm_out="$app/.vm-out"
if [[ "$config" == "release" ]]; then
  for var in RAVINE_BUNDLE_GVPROXY RAVINE_BUNDLE_LIBKRUN RAVINE_BUNDLE_KERNEL RAVINE_BUNDLE_BASE_DISK; do
    if [[ -n "${!var:-}" ]]; then
      echo "bundle-app.sh: $var is not allowed in release builds (stage VM runtime into app/.vm-out with vm/stage.sh)" >&2
      exit 1
    fi
  done
fi
opt_gvproxy="${RAVINE_BUNDLE_GVPROXY:-$vm_out/gvproxy}"
opt_libkrun="${RAVINE_BUNDLE_LIBKRUN:-$vm_out/libkrun.dylib}"
opt_kernel="${RAVINE_BUNDLE_KERNEL:-$vm_out/Image}"

require_vm="${RAVINE_REQUIRE_VM_RUNTIME:-0}"
if [[ "$config" == "release" ]]; then
  require_vm=1
fi
# vm/stage.sh --local-libkrun marks the runtime it leaves. A developer's own libkrun goes into a
# debug build, never into a release.
vm_manifest="$(dirname "$opt_libkrun")/MANIFEST.json"
if [[ "$config" == "release" && -f "$vm_manifest" ]] &&
   grep -Eq '"libkrun_source"[[:space:]]*:[[:space:]]*"local"' "$vm_manifest"; then
  echo "bundle-app.sh: $opt_libkrun is a local libkrun build ($vm_manifest)" >&2
  echo "bundle-app.sh: run vm/stage.sh to stage the pinned libkrun first" >&2
  exit 1
fi
if [[ "$require_vm" == "1" ]]; then
  missing=()
  [[ -f "$opt_libkrun" ]] || missing+=("$opt_libkrun")
  [[ -x "$opt_gvproxy" ]] || missing+=("$opt_gvproxy")
  [[ -f "$opt_kernel" ]] || missing+=("$opt_kernel")
  if [[ ${#missing[@]} -gt 0 ]]; then
    echo "bundle-app.sh: missing VM runtime asset(s): ${missing[*]}" >&2
    echo "bundle-app.sh: run vm/stage.sh (or vm/stage.sh --from-source) first" >&2
    exit 1
  fi
  # What app/.vm-out holds must be what this tree's vm/ builds: a directory staged before a
  # change to the kernel, libkrun or gvproxy is refused. Release builds always verify app/.vm-out
  # unconditionally (overrides are forbidden above); in debug with RAVINE_REQUIRE_VM_RUNTIME=1,
  # explicit RAVINE_BUNDLE_* overrides are the caller's own.
  if [[ "$config" == "release" || -z "${RAVINE_BUNDLE_GVPROXY:-}${RAVINE_BUNDLE_LIBKRUN:-}${RAVINE_BUNDLE_KERNEL:-}" ]]; then
    "$app/../vm/stage.sh" --target darwin-arm64 --check --out "$vm_out" >/dev/null
  fi
fi

linux_x86_64_out="${RAVINE_LINUX_BUNDLE_DIR:-$app/.linux-x86_64-out}"
linux_payload=(ravine ravine-engine ravine-helper libkrun.so gvproxy vmlinux)
require_linux="${RAVINE_REQUIRE_LINUX_BUNDLE:-0}"
if [[ "$config" == "release" ]]; then
  require_linux=1
fi
bundle_linux=0
if [[ -d "$linux_x86_64_out" ]]; then
  linux_missing=()
  for f in "${linux_payload[@]}"; do
    [[ -s "$linux_x86_64_out/$f" ]] || linux_missing+=("$f")
  done
  if [[ ${#linux_missing[@]} -gt 0 ]]; then
    echo "bundle-app.sh: incomplete Linux x86_64 server bundle in $linux_x86_64_out (missing: ${linux_missing[*]})" >&2
    echo "bundle-app.sh: run app/Scripts/stage-linux-server.sh first" >&2
    exit 1
  fi
  "$here/stage-linux-server.sh" --check --out "$linux_x86_64_out" >/dev/null
  # A payload staged before a change to the engine or the runtime is the server's old program.
  linux_source="$("$here/stage-linux-server.sh" --source-hash)"
  if [[ "$(cat "$linux_x86_64_out/.source" 2>/dev/null)" != "$linux_source" ]]; then
    echo "bundle-app.sh: $linux_x86_64_out was not staged from this source tree (run app/Scripts/stage-linux-server.sh)" >&2
    if [[ "$require_linux" == "1" ]]; then
      exit 1
    fi
    echo "bundle-app.sh: skipping stale Linux x86_64 server bundle in debug build" >&2
  else
    bundle_linux=1
  fi
elif [[ "$require_linux" == "1" ]]; then
  echo "bundle-app.sh: missing Linux x86_64 server bundle directory: $linux_x86_64_out" >&2
  echo "bundle-app.sh: run app/Scripts/stage-linux-server.sh first" >&2
  exit 1
else
  echo "bundle-app.sh: note: $linux_x86_64_out not staged (run app/Scripts/stage-linux-server.sh to bundle Linux server installs)" >&2
fi

if [[ "${RAVINE_SKIP_ENGINE_LIB:-0}" != "1" ]]; then
  "$here/build-engine-lib.sh" safe
fi

zig_bin="$app/.zig-out/bin"
for required in ravine-engine ravine-helper ravine; do
  if [[ ! -x "$zig_bin/$required" ]]; then
    echo "bundle-app.sh: missing $zig_bin/$required (run Scripts/build-engine-lib.sh)" >&2
    exit 1
  fi
done

copy_fast() {
  local src="$1" dst="$2"
  cp -c "$src" "$dst" 2>/dev/null || cp "$src" "$dst"
}

if [[ -n "${RAVINE_SWIFT_BIN_DIR:-}" ]]; then
  if [[ "${RAVINE_SKIP_SWIFT_BUILD:-0}" != "1" ]]; then
    echo "bundle-app.sh: RAVINE_SWIFT_BIN_DIR requires RAVINE_SKIP_SWIFT_BUILD=1" >&2
    exit 1
  fi
  if [[ ! -d "$RAVINE_SWIFT_BIN_DIR" ]]; then
    echo "bundle-app.sh: RAVINE_SWIFT_BIN_DIR is not a directory: $RAVINE_SWIFT_BIN_DIR" >&2
    exit 1
  fi
  bin_dir="$(cd "$RAVINE_SWIFT_BIN_DIR" && pwd)"
fi

cd "$app"
if [[ -z "${bin_dir:-}" ]]; then
  bin_dir="$(swift build -c "$config" --show-bin-path -Xswiftc -warnings-as-errors)"
fi
# SwiftPM does not count the archive among the link's inputs: a program older than the archive
# is removed, so swift build links it again with the archive as it is now.
archive="$app/.zig-out/lib/libravine_client.a"
if [[ "${RAVINE_SKIP_SWIFT_BUILD:-0}" == "1" ]]; then
  if [[ ! -x "$bin_dir/RavineApp" ]]; then
    echo "bundle-app.sh: missing prebuilt $bin_dir/RavineApp (RAVINE_SKIP_SWIFT_BUILD=1)" >&2
    exit 1
  fi
  if [[ "$archive" -nt "$bin_dir/RavineApp" ]]; then
    echo "bundle-app.sh: prebuilt $bin_dir/RavineApp is older than $archive" >&2
    exit 1
  fi
else
  if [[ -f "$bin_dir/RavineApp" && "$archive" -nt "$bin_dir/RavineApp" ]]; then
    rm -f "$bin_dir/RavineApp"
  fi
  # Every warning is an error, as in tools/ci/check.sh: the same flags build each module once.
  swift build -c "$config" --product RavineApp -Xswiftc -warnings-as-errors
fi

bundle="$app/.build/Ravine.app"
engine_bundle="$bundle/Contents/Helpers/RavineEngine.app"
rm -rf "$bundle"
mkdir -p \
  "$bundle/Contents/MacOS" \
  "$bundle/Contents/Helpers" \
  "$bundle/Contents/Resources" \
  "$engine_bundle/Contents/MacOS"

copy_fast "$bin_dir/RavineApp" "$bundle/Contents/MacOS/Ravine"
copy_fast "$zig_bin/ravine-helper" "$bundle/Contents/MacOS/ravine-helper"
# Place `ravine-engine` in its own app-like helper bundle so Developer ID builds can embed a
# provisioning profile authorizing the macOS Data Protection Keychain (`secret-values-v2`),
# whether started by `Ravine.app`, the CLI or `launchd`.
copy_fast "$zig_bin/ravine-engine" "$engine_bundle/Contents/MacOS/ravine-engine"
cp "$app/Resources/RavineEngine-Info.plist" "$engine_bundle/Contents/Info.plist"
# Place the `ravine` CLI in `Contents/Helpers/ravine`, never `Contents/MacOS/ravine`: on default
# case-insensitive APFS, `Contents/MacOS/ravine` overwrites `Contents/MacOS/Ravine` (the Mac app).
copy_fast "$zig_bin/ravine" "$bundle/Contents/Helpers/ravine"
if ! cmp -s "$bin_dir/RavineApp" "$bundle/Contents/MacOS/Ravine"; then
  echo "bundle-app.sh: Contents/MacOS/Ravine was overwritten (case-insensitive collision)" >&2
  exit 1
fi
cp "$app/Resources/Info.plist" "$bundle/Contents/Info.plist"
if [[ -n "${RAVINE_VERSION:-}" ]]; then
  plutil -replace CFBundleShortVersionString -string "$RAVINE_VERSION" \
    "$bundle/Contents/Info.plist"
  plutil -replace CFBundleShortVersionString -string "$RAVINE_VERSION" \
    "$engine_bundle/Contents/Info.plist"
fi
if [[ -n "${RAVINE_BUILD_NUMBER:-}" ]]; then
  plutil -replace CFBundleVersion -string "$RAVINE_BUILD_NUMBER" \
    "$bundle/Contents/Info.plist"
  plutil -replace CFBundleVersion -string "$RAVINE_BUILD_NUMBER" \
    "$engine_bundle/Contents/Info.plist"
fi
# What release-dmg.sh reads: the guards above on the runtime, the server payload and the version are
# asked of a release alone.
plutil -replace RavineConfiguration -string "$config" "$bundle/Contents/Info.plist"
cp "$app/Resources/AppIcon.icns" "$bundle/Contents/Resources/AppIcon.icns"
notices="$app/Resources/THIRD_PARTY_NOTICES.txt"
if [[ ! -f "$notices" ]]; then
  echo "bundle-app.sh: missing $notices" >&2
  exit 1
fi
cp "$notices" "$bundle/Contents/Resources/THIRD_PARTY_NOTICES.txt"
ui_bundle="$bin_dir/Ravine_RavineAppUI.bundle"
if [[ ! -d "$ui_bundle" ]]; then
  echo "bundle-app.sh: missing $ui_bundle" >&2
  exit 1
fi
cp -Rc "$ui_bundle" "$bundle/Contents/Resources/" 2>/dev/null || {
  rm -rf "$bundle/Contents/Resources/$(basename "$ui_bundle")"
  cp -R "$ui_bundle" "$bundle/Contents/Resources/"
}

if [[ -f "$opt_libkrun" ]]; then
  mkdir -p "$bundle/Contents/Frameworks"
  copy_fast "$opt_libkrun" "$bundle/Contents/Frameworks/libkrun.dylib"
  chmod 0755 "$bundle/Contents/Frameworks/libkrun.dylib"
  install_name_tool -id @executable_path/../Frameworks/libkrun.dylib \
    "$bundle/Contents/Frameworks/libkrun.dylib"
  sign_library "$sign_id" "com.amontlabs.ravine.libkrun" \
    "$bundle/Contents/Frameworks/libkrun.dylib"
fi
if [[ -x "$opt_gvproxy" ]]; then
  copy_fast "$opt_gvproxy" "$bundle/Contents/MacOS/gvproxy"
  sign_executable "$sign_id" "com.amontlabs.ravine.gvproxy" \
    "$bundle/Contents/MacOS/gvproxy"
fi
if [[ -f "$opt_kernel" ]]; then
  copy_fast "$opt_kernel" "$bundle/Contents/Resources/Image"
fi
# Linux x86_64 server payload (staged in app/.linux-x86_64-out/ via stage-linux-server.sh;
# required for release builds, optional in debug when the directory is absent). Copy as
# non-executable (0644) data resources so macOS codesigning and notarization seal them cleanly
# in Contents/Resources/linux_x86_64/.
if [[ "$bundle_linux" == "1" ]]; then
  mkdir -p "$bundle/Contents/Resources/linux_x86_64"
  for f in "${linux_payload[@]}"; do
    copy_fast "$linux_x86_64_out/$f" "$bundle/Contents/Resources/linux_x86_64/$f"
    chmod 0644 "$bundle/Contents/Resources/linux_x86_64/$f"
  done
fi
# Never bundle an ~800 MB Ubuntu disk.raw in release builds; ravine-engine downloads and prepares
# <data>/base/disk.raw on first Linux computer setup. Debug builds allow an explicit opt-in via
# RAVINE_BUNDLE_BASE_DISK for offline development, including sibling SSH base keys when present.
if [[ "$config" == "debug" && -n "${RAVINE_BUNDLE_BASE_DISK:-}" && -f "${RAVINE_BUNDLE_BASE_DISK}" ]]; then
  copy_fast "$RAVINE_BUNDLE_BASE_DISK" "$bundle/Contents/Resources/disk.raw"
  base_dir="$(dirname "$RAVINE_BUNDLE_BASE_DISK")"
  if [[ -f "$base_dir/id_ed25519" ]]; then
    cp "$base_dir/id_ed25519" "$bundle/Contents/Resources/id_ed25519"
    chmod 600 "$bundle/Contents/Resources/id_ed25519"
  fi
  if [[ -f "$base_dir/ssh_host_ed25519_key.pub" ]]; then
    cp "$base_dir/ssh_host_ed25519_key.pub" "$bundle/Contents/Resources/ssh_host_ed25519_key.pub"
  fi
fi

# Sign companion binaries and nested RavineEngine.app inside-out before sealing the outer bundle
# so ravine-helper keeps its hypervisor entitlement and RavineEngine.app keeps its Data Protection
# Keychain entitlements and embedded provisioning profile.
sign_executable "$sign_id" "com.amontlabs.ravine.cli" "$bundle/Contents/Helpers/ravine"
if [[ "$sign_id" != "-" ]]; then
  cp "$RAVINE_ENGINE_PROFILE_PATH" "$engine_bundle/Contents/embedded.provisionprofile"
  engine_entitlements="$(mktemp "${TMPDIR:-/tmp}/ravine-engine-entitlements.XXXXXX.plist")"
  write_engine_entitlements "$RAVINE_ENGINE_TEAM_ID" "$RAVINE_ENGINE_APP_ID" "$engine_entitlements"
  sign_bundle "$sign_id" "$engine_bundle" "$engine_entitlements"
else
  sign_bundle "$sign_id" "$engine_bundle"
fi
sign_executable "$sign_id" "com.amontlabs.ravine.helper" \
  "$bundle/Contents/MacOS/ravine-helper" \
  "$engine/entitlements/ravine-helper.plist"
sign_bundle "$sign_id" "$bundle"

if [[ "$sign_id" != "-" ]]; then
  verify_hardened_bundle "$bundle" "bundle-app.sh"
fi

echo "made $bundle (signed: $sign_label)"
