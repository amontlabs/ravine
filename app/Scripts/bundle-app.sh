#!/usr/bin/env bash
# Builds the engine's client library and the app, and puts them together as app/.build/Ravine.app,
# signed ad hoc so macOS opens it.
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

if [[ "${RAVINE_SKIP_ENGINE_LIB:-0}" != "1" ]]; then
  "$here/build-engine-lib.sh" safe
fi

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
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp "$bin_dir/RavineApp" "$bundle/Contents/MacOS/Ravine"
cp "$app/Resources/Info.plist" "$bundle/Contents/Info.plist"
cp "$app/Resources/AppIcon.icns" "$bundle/Contents/Resources/AppIcon.icns"
ui_bundle="$bin_dir/Ravine_RavineAppUI.bundle"
if [[ ! -d "$ui_bundle" ]]; then
  echo "bundle-app.sh: missing $ui_bundle" >&2
  exit 1
fi
cp -R "$ui_bundle" "$bundle/Contents/Resources/"
codesign --force --sign - "$bundle"
echo "made $bundle"
