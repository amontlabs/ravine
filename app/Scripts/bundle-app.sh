#!/usr/bin/env bash
# Builds the engine's client library and the app, and puts them together as app/.build/Skerne.app,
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

if [[ "${SKERNE_SKIP_ENGINE_LIB:-0}" != "1" ]]; then
  "$here/build-engine-lib.sh" safe
fi

cd "$app"
bin_dir="$(swift build -c "$config" --show-bin-path -Xswiftc -warnings-as-errors)"
# SwiftPM does not count the archive among the link's inputs: a program older than the archive
# is removed, so swift build links it again with the archive as it is now.
archive="$app/.zig-out/lib/libskerne_client.a"
if [[ -f "$bin_dir/SkerneApp" && "$archive" -nt "$bin_dir/SkerneApp" ]]; then
  rm -f "$bin_dir/SkerneApp"
fi
# Every warning is an error, as in tools/ci/check.sh: the same flags build each module once.
swift build -c "$config" --product SkerneApp -Xswiftc -warnings-as-errors

bundle="$app/.build/Skerne.app"
rm -rf "$bundle"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp "$bin_dir/SkerneApp" "$bundle/Contents/MacOS/Skerne"
cp "$app/Resources/Info.plist" "$bundle/Contents/Info.plist"
cp "$app/Resources/AppIcon.icns" "$bundle/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$bundle"
echo "made $bundle"
