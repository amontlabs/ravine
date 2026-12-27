#!/usr/bin/env bash
# Builds a Developer ID signed Ravine.app release, packages it into a signed DMG, submits it to
# Apple notarization, staples the ticket and verifies Gatekeeper acceptance.
#
#   Scripts/release-dmg.sh [options]
#
# Defaults are set for one-command local releases once a Developer ID Application certificate
# and the `ravine-notary` notarytool Keychain profile exist on this Mac. For CI, set
# RAVINE_NOTARY_KEY, RAVINE_NOTARY_KEY_ID and RAVINE_NOTARY_ISSUER to authenticate with an
# App Store Connect API key instead of a Keychain profile.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: app/Scripts/release-dmg.sh [options]

Options:
  --version <X.Y.Z>        Override CFBundleShortVersionString (default: app/Resources/Info.plist).
                           It must be .version of engine/build.zig.zon, which the programs say
  --build-number <N>       Override CFBundleVersion (default: app/Resources/Info.plist)
  --out <path.dmg>         Output DMG path (default: app/.build/Ravine-<version>-arm64.dmg)
  --identity <id|auto>     Developer ID Application identity (default: $RAVINE_SIGN_IDENTITY or auto)
  --notary-profile <name>  notarytool Keychain profile (default: $RAVINE_NOTARY_PROFILE or ravine-notary)
  --skip-notarize          Sign and verify the DMG locally without submitting to Apple
  --skip-build             Package the existing app/.build/Ravine.app instead of rebuilding
  -h, --help               Show this help
EOF
}

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
app="$(cd "$here/.." && pwd)"

# shellcheck source=app/Scripts/signing-common.sh
source "$here/signing-common.sh"

version=""
build_number=""
out_dmg=""
requested_identity="${RAVINE_SIGN_IDENTITY:-auto}"
notary_profile="${RAVINE_NOTARY_PROFILE:-ravine-notary}"
skip_notarize=0
skip_build=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      [[ $# -ge 2 ]] || { echo "release-dmg.sh: --version needs a value" >&2; exit 2; }
      version="$2"
      shift 2
      ;;
    --build-number)
      [[ $# -ge 2 ]] || { echo "release-dmg.sh: --build-number needs a value" >&2; exit 2; }
      build_number="$2"
      shift 2
      ;;
    --out)
      [[ $# -ge 2 ]] || { echo "release-dmg.sh: --out needs a value" >&2; exit 2; }
      out_dmg="$2"
      shift 2
      ;;
    --identity)
      [[ $# -ge 2 ]] || { echo "release-dmg.sh: --identity needs a value" >&2; exit 2; }
      requested_identity="$2"
      shift 2
      ;;
    --notary-profile)
      [[ $# -ge 2 ]] || { echo "release-dmg.sh: --notary-profile needs a value" >&2; exit 2; }
      notary_profile="$2"
      shift 2
      ;;
    --skip-notarize)
      skip_notarize=1
      shift
      ;;
    --skip-build)
      skip_build=1
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "release-dmg.sh: unknown option $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

version_pat='^[A-Za-z0-9._+-]+$'
if [[ -n "$version" && ! "$version" =~ $version_pat ]]; then
  echo "release-dmg.sh: invalid --version: $version" >&2
  exit 2
fi
if [[ -n "$build_number" && ! "$build_number" =~ $version_pat ]]; then
  echo "release-dmg.sh: invalid --build-number: $build_number" >&2
  exit 2
fi

for var in RAVINE_BUNDLE_GVPROXY RAVINE_BUNDLE_LIBKRUN RAVINE_BUNDLE_KERNEL RAVINE_BUNDLE_BASE_DISK; do
  if [[ -n "${!var:-}" ]]; then
    echo "release-dmg.sh: $var is not allowed for release DMGs (stage VM runtime into app/.vm-out with vm/stage.sh)" >&2
    exit 2
  fi
done

if [[ -z "$requested_identity" || "$requested_identity" == "-" ]]; then
  echo "release-dmg.sh: ad-hoc signing ('-') is not allowed for release DMGs; pass a Developer ID Application identity or 'auto'" >&2
  exit 2
fi

resolve_sign_identity "$requested_identity" "release-dmg.sh"
sign_id="$RAVINE_RESOLVED_SIGN_ID"
sign_label="$RAVINE_RESOLVED_SIGN_LABEL"

# Determine notarization auth arguments and preflight credentials before compiling.
notary_auth=()
if [[ "$skip_notarize" -eq 0 ]]; then
  if [[ -n "${RAVINE_NOTARY_KEY:-}" || -n "${RAVINE_NOTARY_KEY_ID:-}" || -n "${RAVINE_NOTARY_ISSUER:-}" ]]; then
    if [[ -z "${RAVINE_NOTARY_KEY:-}" || -z "${RAVINE_NOTARY_KEY_ID:-}" || -z "${RAVINE_NOTARY_ISSUER:-}" ]]; then
      echo "release-dmg.sh: API key notarization requires RAVINE_NOTARY_KEY, RAVINE_NOTARY_KEY_ID and RAVINE_NOTARY_ISSUER" >&2
      exit 2
    fi
    if [[ ! -f "$RAVINE_NOTARY_KEY" ]]; then
      echo "release-dmg.sh: RAVINE_NOTARY_KEY file not found: $RAVINE_NOTARY_KEY" >&2
      exit 1
    fi
    notary_auth=(--key "$RAVINE_NOTARY_KEY" --key-id "$RAVINE_NOTARY_KEY_ID" --issuer "$RAVINE_NOTARY_ISSUER")
  else
    notary_auth=(--keychain-profile "$notary_profile")
  fi

  notary_err=""
  if ! notary_err="$(xcrun notarytool history "${notary_auth[@]}" 2>&1 >/dev/null)"; then
    echo "release-dmg.sh: notarization credentials failed preflight (${notary_auth[*]})." >&2
    [[ -n "$notary_err" ]] && echo "$notary_err" >&2
    if [[ "${notary_auth[0]}" == "--keychain-profile" ]]; then
      echo "release-dmg.sh: store credentials once with:" >&2
      echo "  xcrun notarytool store-credentials \"$notary_profile\" --apple-id <email> --team-id <TEAM_ID>" >&2
      echo "It asks for the app-specific password, which stays out of the shell's history." >&2
    fi
    exit 1
  fi
fi

bundle="$app/.build/Ravine.app"
if [[ "$skip_build" -eq 0 ]]; then
  RAVINE_SIGN_IDENTITY="$sign_id" \
  RAVINE_VERSION="$version" \
  RAVINE_BUILD_NUMBER="$build_number" \
    "$here/bundle-app.sh" release
else
  if [[ ! -d "$bundle" ]]; then
    echo "release-dmg.sh: --skip-build given, but $bundle does not exist" >&2
    exit 1
  fi
fi

# Only a release build is held to this tree's VM runtime, server payload and version: a debug
# bundle may lack any of them.
configuration="$(/usr/libexec/PlistBuddy -c "Print :RavineConfiguration" "$bundle/Contents/Info.plist" 2>/dev/null || true)"
if [[ "$configuration" != "release" ]]; then
  echo "release-dmg.sh: $bundle is a debug bundle, or was made before bundles said which they are: build it with app/Scripts/bundle-app.sh release, or without --skip-build" >&2
  exit 1
fi

verify_hardened_bundle "$bundle" "release-dmg.sh"

# A debug bundle may carry an offline base disk and the key that signs in to it
# (RAVINE_BUNDLE_BASE_DISK): neither is ever released.
for held in disk.raw id_ed25519; do
  if [[ -e "$bundle/Contents/Resources/$held" ]]; then
    echo "release-dmg.sh: $bundle holds Contents/Resources/$held, which a debug build bundled: build without --skip-build" >&2
    exit 1
  fi
done

# Release DMGs always ship the bundled Linux x86_64 server payload (`server-set-up-from-add-server`),
# even when `--skip-build` reuses a pre-built app bundle.
linux_res="$bundle/Contents/Resources/linux_x86_64"
if [[ ! -d "$linux_res" ]]; then
  echo "release-dmg.sh: $bundle is missing Contents/Resources/linux_x86_64 (run app/Scripts/stage-linux-server.sh and rebuild)" >&2
  exit 1
fi
"$here/stage-linux-server.sh" --check --out "$linux_res" >/dev/null

bundle_version="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$bundle/Contents/Info.plist")"
bundle_build="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$bundle/Contents/Info.plist")"
# A bundle that was not built here keeps its own numbers: others asked for are refused.
if [[ -n "$version" && "$version" != "$bundle_version" ]] ||
  [[ -n "$build_number" && "$build_number" != "$bundle_build" ]]; then
  echo "release-dmg.sh: $bundle is version $bundle_version ($bundle_build), not the one asked for: build it without --skip-build" >&2
  exit 1
fi
# A server is updated by the version its programs and these say, not by the one in Info.plist.
programs="$("$bundle/Contents/Helpers/ravine" --version)" || programs=""
if [[ "$programs" != "ravine $bundle_version, protocol "* ]]; then
  echo "release-dmg.sh: $bundle is version $bundle_version and its programs say \"$programs\": raise .version in engine/build.zig.zon and build it again" >&2
  exit 1
fi
arch="$(uname -m)"
if [[ -z "$out_dmg" ]]; then
  out_dmg="$app/.build/Ravine-${bundle_version}-${arch}.dmg"
fi
mkdir -p "$(dirname "$out_dmg")"

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/ravine-release-dmg.XXXXXX")"
cleanup() { rm -rf "$work_dir"; }
trap cleanup EXIT

stage="$work_dir/stage"
mkdir -p "$stage"
ditto "$bundle" "$stage/Ravine.app"
ln -s /Applications "$stage/Applications"

rm -f "$out_dmg" "$out_dmg.sha256"
hdiutil create \
  -volname "Ravine" \
  -srcfolder "$stage" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$out_dmg"

codesign --force --timestamp --sign "$sign_id" "$out_dmg"
codesign --verify --verbose=2 "$out_dmg"

notarized="skipped"
if [[ "$skip_notarize" -eq 0 ]]; then
  submit_json="$work_dir/notary-submit.json"
  echo "release-dmg.sh: submitting $out_dmg to Apple notarization..."
  submit_rc=0
  xcrun notarytool submit "$out_dmg" "${notary_auth[@]}" --wait --output-format json >"$submit_json" || submit_rc=$?

  sub_id="$(plutil -extract id raw "$submit_json" 2>/dev/null || true)"
  sub_status="$(plutil -extract status raw "$submit_json" 2>/dev/null || true)"
  if [[ "$submit_rc" -ne 0 || "$sub_status" != "Accepted" ]]; then
    echo "release-dmg.sh: notarization failed (exit=$submit_rc, status=${sub_status:-unknown}, id=${sub_id:-unknown})" >&2
    cat "$submit_json" >&2
    if [[ -n "$sub_id" ]]; then
      echo "release-dmg.sh: Apple notarization log:" >&2
      xcrun notarytool log "$sub_id" "${notary_auth[@]}" >&2 || true
    fi
    exit 1
  fi

  xcrun stapler staple "$out_dmg"
  xcrun stapler validate "$out_dmg"
  spctl -a -vvv -t open --context context:primary-signature "$out_dmg"
  notarized="yes"
fi

dmg_dir="$(cd "$(dirname "$out_dmg")" && pwd)"
dmg_name="$(basename "$out_dmg")"
(cd "$dmg_dir" && shasum -a 256 "$dmg_name") >"$out_dmg.sha256"

echo "dmg=$dmg_dir/$dmg_name"
echo "sha256_file=$dmg_dir/$dmg_name.sha256"
echo "identity=$sign_label"
echo "notarized=$notarized"
