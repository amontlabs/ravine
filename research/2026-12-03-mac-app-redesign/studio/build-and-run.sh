#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
CONFIG="${1:-debug}"
APP="$HERE/.build/SiloStudio.app"

(cd "$HERE" && swift build -c "$CONFIG")

BIN="$HERE/.build/$CONFIG/SiloStudio"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$HERE/Info.plist" "$APP/Contents/Info.plist"
cp "$BIN" "$APP/Contents/MacOS/SiloStudio"
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true

echo "Built $APP"
