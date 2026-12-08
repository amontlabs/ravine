#!/usr/bin/env bash
# Builds the engine's client library, its companion binaries (ravine-engine, ravine-helper, ravine)
# and the app, and puts them together as app/.build/Ravine.app, signed ad hoc so macOS opens it.
#
#   Scripts/bundle-app.sh [debug|release]    (default: debug)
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

# VM runtime assets (built from vm/ or staged via vm/stage.sh into app/.vm-out/).
# Fail fast before compiling engine or Swift when a release build (or RAVINE_REQUIRE_VM_RUNTIME=1)
# is missing any required VM runtime asset.
vm_out="$app/.vm-out"
opt_gvproxy="${RAVINE_BUNDLE_GVPROXY:-$vm_out/gvproxy}"
opt_libkrun="${RAVINE_BUNDLE_LIBKRUN:-$vm_out/libkrun.dylib}"
opt_kernel="${RAVINE_BUNDLE_KERNEL:-$vm_out/Image}"

require_vm="${RAVINE_REQUIRE_VM_RUNTIME:-0}"
if [[ "$config" == "release" ]]; then
  require_vm=1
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

cd "$app"
bin_dir="$(swift build -c "$config" --show-bin-path -Xswiftc -warnings-as-errors)"
# SwiftPM does not count the archive among the link's inputs: a program older than the archive
# is removed, so swift build links it again with the archive as it is now.
archive="$app/.zig-out/lib/libravine_client.a"
if [[ -f "$bin_dir/RavineApp" && "$archive" -nt "$bin_dir/RavineApp" ]]; then
  rm -f "$bin_dir/RavineApp"
fi
# Every warning is an error, as in tools/ci/check.sh: the same flags build each module once.
swift build -c "$config" --product RavineApp -Xswiftc -warnings-as-errors

bundle="$app/.build/Ravine.app"
rm -rf "$bundle"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Helpers" "$bundle/Contents/Resources"
cp "$bin_dir/RavineApp" "$bundle/Contents/MacOS/Ravine"
cp "$zig_bin/ravine-engine" "$bundle/Contents/MacOS/ravine-engine"
cp "$zig_bin/ravine-helper" "$bundle/Contents/MacOS/ravine-helper"
# Place the `ravine` CLI in `Contents/Helpers/ravine`, never `Contents/MacOS/ravine`: on default
# case-insensitive APFS, `Contents/MacOS/ravine` overwrites `Contents/MacOS/Ravine` (the Mac app).
cp "$zig_bin/ravine" "$bundle/Contents/Helpers/ravine"
if ! cmp -s "$bin_dir/RavineApp" "$bundle/Contents/MacOS/Ravine"; then
  echo "bundle-app.sh: Contents/MacOS/Ravine was overwritten (case-insensitive collision)" >&2
  exit 1
fi
cp "$app/Resources/Info.plist" "$bundle/Contents/Info.plist"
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
cp -R "$ui_bundle" "$bundle/Contents/Resources/"

if [[ -f "$opt_libkrun" ]]; then
  mkdir -p "$bundle/Contents/Frameworks"
  cp "$opt_libkrun" "$bundle/Contents/Frameworks/libkrun.dylib"
  chmod 0755 "$bundle/Contents/Frameworks/libkrun.dylib"
  install_name_tool -id @executable_path/../Frameworks/libkrun.dylib \
    "$bundle/Contents/Frameworks/libkrun.dylib"
  codesign --force --sign - "$bundle/Contents/Frameworks/libkrun.dylib"
fi
if [[ -x "$opt_gvproxy" ]]; then
  cp "$opt_gvproxy" "$bundle/Contents/MacOS/gvproxy"
  codesign --force --sign - "$bundle/Contents/MacOS/gvproxy"
fi
if [[ -f "$opt_kernel" ]]; then
  cp "$opt_kernel" "$bundle/Contents/Resources/Image"
fi
# Never bundle an ~800 MB Ubuntu disk.raw in release builds; ravine-engine downloads and prepares
# <data>/base/disk.raw on first Linux computer setup. Debug builds allow an explicit opt-in via
# RAVINE_BUNDLE_BASE_DISK for offline development.
if [[ "$config" == "debug" && -n "${RAVINE_BUNDLE_BASE_DISK:-}" && -f "${RAVINE_BUNDLE_BASE_DISK}" ]]; then
  cp -c "$RAVINE_BUNDLE_BASE_DISK" "$bundle/Contents/Resources/disk.raw" 2>/dev/null ||
    cp "$RAVINE_BUNDLE_BASE_DISK" "$bundle/Contents/Resources/disk.raw"
fi

# Sign companion binaries before sealing the outer bundle so ravine-helper keeps its hypervisor
# entitlement (`engine/entitlements/ravine-helper.plist`).
codesign --force --sign - "$bundle/Contents/Helpers/ravine"
codesign --force --sign - "$bundle/Contents/MacOS/ravine-engine"
codesign --force --sign - --entitlements "$engine/entitlements/ravine-helper.plist" \
  "$bundle/Contents/MacOS/ravine-helper"
codesign --force --sign - "$bundle"
echo "made $bundle"
