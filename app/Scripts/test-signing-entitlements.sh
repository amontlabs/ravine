#!/usr/bin/env bash
# Checks that verify_hardened_bundle (signing-common.sh) refuses a program signed with an entitlement that
# loosens the Hardened Runtime, on a small bundle that codesign signs for real. macOS only.
#
# An ad-hoc signature is described with one more flag than a Developer ID one and carries no secure timestamp, so
# the `codesign` below describes it as one made with a Developer ID. It changes no other answer.
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "test-signing-entitlements: skipped on $(uname -s) (macOS only)"
  exit 0
fi

source "$(dirname "${BASH_SOURCE[0]}")/signing-common.sh"

work="$(mktemp -d "${TMPDIR:-/tmp}/ravine-signing-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT

codesign() {
  if [[ "$1" != "-dvv" ]]; then
    /usr/bin/codesign "$@"
    return
  fi
  { /usr/bin/codesign "$@" 2>&1 || return; } | sed 's/(adhoc,runtime)/(runtime)/' >&2
  echo "Timestamp=stand-in" >&2
}

fail() {
  echo "test-signing-entitlements: $1" >&2
  exit 1
}

# entitlements OUT KEY...: writes a property list that holds each KEY. A key a string or an array belongs to
# gets one, as in write_engine_entitlements; every other is true.
entitlements() {
  local out="$1" key value
  shift
  {
    echo '<?xml version="1.0" encoding="UTF-8"?>'
    echo '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
    echo '<plist version="1.0"><dict>'
    for key in "$@"; do
      case "$key" in
        com.apple.application-identifier) value='<string>TEAM.test</string>' ;;
        keychain-access-groups) value='<array><string>TEAM.test</string></array>' ;;
        *) value='<true/>' ;;
      esac
      echo "<key>$key</key>$value"
    done
    echo '</dict></plist>'
  } >"$out"
}

info_plist() {
  printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' '<plist version="1.0"><dict>' \
    "<key>CFBundleExecutable</key><string>$2</string>" \
    "<key>CFBundleIdentifier</key><string>test.$2</string>" \
    '<key>CFBundlePackageType</key><string>APPL</string>' '</dict></plist>' >"$1"
}

bundle="$work/Ravine.app"
engine="$bundle/Contents/Helpers/RavineEngine.app"
mkdir -p "$bundle/Contents/"{MacOS,Frameworks,Resources} "$engine/Contents/MacOS"
echo 'int main(void) { return 0; }' >"$work/main.c"
echo 'int krun(void) { return 0; }' >"$work/lib.c"
cc "$work/main.c" -o "$work/main"
cc -dynamiclib "$work/lib.c" -o "$bundle/Contents/Frameworks/libkrun.dylib"
programs=("$bundle/Contents/MacOS/Ravine" "$bundle/Contents/MacOS/ravine-helper" "$bundle/Contents/MacOS/gvproxy"
  "$bundle/Contents/Helpers/ravine" "$engine/Contents/MacOS/ravine-engine")
for program in "${programs[@]}"; do cp "$work/main" "$program"; done
echo kernel >"$bundle/Contents/Resources/Image"
echo profile >"$engine/Contents/embedded.provisionprofile"
info_plist "$bundle/Contents/Info.plist" Ravine
info_plist "$engine/Contents/Info.plist" ravine-engine

# sign_with PROGRAM KEY: signs the bundle from the inside out, PROGRAM with the entitlement KEY besides its own.
# With no KEY every program has only its own.
sign_with() {
  local planted="$1" extra="$2" program keys plist="$work/entitlements.plist"
  local sign=(/usr/bin/codesign --force --options runtime --sign -)
  /usr/bin/codesign --force --sign - "$bundle/Contents/Frameworks/libkrun.dylib" 2>/dev/null
  for program in gvproxy ravine-helper ravine ravine-engine Ravine; do
    case "$program" in
      ravine-helper) keys=(com.apple.security.hypervisor) ;;
      ravine-engine) keys=(com.apple.application-identifier keychain-access-groups) ;;
      *) keys=() ;;
    esac
    if [[ -n "$extra" && "$program" == "$planted" ]]; then keys+=("$extra"); fi
    entitlements "$plist" ${keys[@]+"${keys[@]}"}
    case "$program" in
      ravine) "${sign[@]}" --entitlements "$plist" "$bundle/Contents/Helpers/ravine" ;;
      ravine-engine) "${sign[@]}" --entitlements "$plist" "$engine" ;;
      Ravine) "${sign[@]}" --entitlements "$plist" "$bundle" ;;
      *) "${sign[@]}" --entitlements "$plist" "$bundle/Contents/MacOS/$program" ;;
    esac 2>/dev/null
  done
}

sign_with Ravine ""
verify_hardened_bundle "$bundle" clean >"$work/log" 2>&1 || { cat "$work/log" >&2; fail "refused a bundle with no forbidden entitlement"; }

refused=0
refuses() {
  sign_with "$1" "$2"
  if verify_hardened_bundle "$bundle" planted >"$work/log" 2>&1; then fail "took $1 with $2"; fi
  grep -Fq "planted: forbidden entitlement $2 present on" "$work/log" || { cat "$work/log" >&2; fail "refused $1 with $2 for another reason"; }
  refused=$((refused + 1))
}
for program in Ravine ravine-engine ravine-helper; do refuses "$program" com.apple.security.cs.allow-jit; done
for key in \
  com.apple.security.get-task-allow \
  com.apple.security.cs.allow-dyld-environment-variables \
  com.apple.security.cs.disable-library-validation \
  com.apple.security.cs.disable-executable-page-protection \
  com.apple.security.cs.allow-unsigned-executable-memory \
  com.apple.security.cs.debugger; do
  refuses Ravine "$key"
done
echo "test-signing-entitlements: a clean bundle passed and $refused planted entitlements were refused"
