#!/usr/bin/env bash
# Builds a Developer ID signed Blood-interface Ravine release bundle (RavineBlood.app or Ravine.app),
# packages it into a compressed UDZO signed DMG with /Applications symlink, submits it to Apple
# notarization, staples and validates the ticket, verifies Gatekeeper acceptance (spctl), and writes
# its SHA-256 file.
#
#   ui-blood/Scripts/release-dmg.sh [options]
#
# Defaults are set for one-command local releases once a Developer ID Application certificate,
# matching RavineEngine provisioning profile, and `ravine-notary` notarytool Keychain profile exist
# on this Mac. For CI, set RAVINE_NOTARY_KEY, RAVINE_NOTARY_KEY_ID and RAVINE_NOTARY_ISSUER to
# authenticate with an App Store Connect API key instead of a Keychain profile.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: ui-blood/Scripts/release-dmg.sh [options]

Options:
  --product-name <name>   Bundle product name (default: RavineBlood; Ravine -> com.amontlabs.ravine)
  --bundle-id <id>        Explicit CFBundleIdentifier override (passed to build-blood-app.sh)
  --app <path.app>        Package an existing release .app bundle (implies --skip-build)
  --version <X.Y.Z>       Override CFBundleShortVersionString (must match engine/build.zig.zon)
  --build-number <N>      Override CFBundleVersion (default: app/Resources/Info.plist)
  --out <path.dmg>        Output DMG path (default: ui-blood/dist/<product>-<version>-<arch>.dmg)
  --identity <id|auto>    Developer ID Application identity (default: $RAVINE_SIGN_IDENTITY or auto)
  --notary-profile <name> notarytool Keychain profile (default: $RAVINE_NOTARY_PROFILE or ravine-notary)
  --skip-notarize         Sign and verify the DMG locally without submitting to Apple
  --skip-build            Package the existing ui-blood/dist/<product>.app instead of rebuilding
  -h, --help              Show this help
EOF
}

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ui_blood="$(cd "$here/.." && pwd)"
repo="$(cd "$ui_blood/.." && pwd)"
app="$repo/app"

# shellcheck source=app/Scripts/signing-common.sh
source "$app/Scripts/signing-common.sh"

# Support both RAVINE_ENGINE_PROVISIONING_PROFILE and signing-common.sh's RAVINE_ENGINE_PROVISIONPROFILE.
if [[ -n "${RAVINE_ENGINE_PROVISIONING_PROFILE:-}" && -n "${RAVINE_ENGINE_PROVISIONPROFILE:-}" &&
      "${RAVINE_ENGINE_PROVISIONING_PROFILE}" != "${RAVINE_ENGINE_PROVISIONPROFILE}" ]]; then
  echo "release-dmg.sh: RAVINE_ENGINE_PROVISIONING_PROFILE and RAVINE_ENGINE_PROVISIONPROFILE disagree; set only one" >&2
  exit 2
fi
if [[ -z "${RAVINE_ENGINE_PROVISIONPROFILE:-}" && -n "${RAVINE_ENGINE_PROVISIONING_PROFILE:-}" ]]; then
  export RAVINE_ENGINE_PROVISIONPROFILE="$RAVINE_ENGINE_PROVISIONING_PROFILE"
fi

product_name="RavineBlood"
product_name_explicit=0
explicit_bundle_id=""
app_override=""
version="${RAVINE_VERSION:-}"
build_number="${RAVINE_BUILD_NUMBER:-}"
out_dmg=""
requested_identity="${RAVINE_SIGN_IDENTITY:-auto}"
notary_profile="${RAVINE_NOTARY_PROFILE:-ravine-notary}"
skip_notarize=0
skip_build=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --product-name)
      [[ $# -ge 2 && -n "$2" ]] || { echo "release-dmg.sh: --product-name needs a value" >&2; exit 2; }
      product_name="$2"
      product_name_explicit=1
      shift 2
      ;;
    --bundle-id)
      [[ $# -ge 2 && -n "$2" ]] || { echo "release-dmg.sh: --bundle-id needs a value" >&2; exit 2; }
      explicit_bundle_id="$2"
      shift 2
      ;;
    --app)
      [[ $# -ge 2 && -n "$2" ]] || { echo "release-dmg.sh: --app needs a value" >&2; exit 2; }
      app_override="$2"
      skip_build=1
      shift 2
      ;;
    --version)
      [[ $# -ge 2 && -n "$2" ]] || { echo "release-dmg.sh: --version needs a value" >&2; exit 2; }
      version="$2"
      shift 2
      ;;
    --build-number)
      [[ $# -ge 2 && -n "$2" ]] || { echo "release-dmg.sh: --build-number needs a value" >&2; exit 2; }
      build_number="$2"
      shift 2
      ;;
    --out)
      [[ $# -ge 2 && -n "$2" ]] || { echo "release-dmg.sh: --out needs a value" >&2; exit 2; }
      out_dmg="$2"
      shift 2
      ;;
    --identity)
      [[ $# -ge 2 && -n "$2" ]] || { echo "release-dmg.sh: --identity needs a value" >&2; exit 2; }
      requested_identity="$2"
      shift 2
      ;;
    --notary-profile)
      [[ $# -ge 2 && -n "$2" ]] || { echo "release-dmg.sh: --notary-profile needs a value" >&2; exit 2; }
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

product_pat='^[A-Za-z0-9][A-Za-z0-9 ._-]*$'
if [[ ! "$product_name" =~ $product_pat ]]; then
  echo "release-dmg.sh: invalid --product-name: $product_name" >&2
  exit 2
fi

if [[ -n "$explicit_bundle_id" ]]; then
  bundle_id_pat='^[A-Za-z0-9][A-Za-z0-9.-]*\.[A-Za-z0-9][A-Za-z0-9.-]*$'
  if [[ ! "$explicit_bundle_id" =~ $bundle_id_pat || "$explicit_bundle_id" == *..* || "$explicit_bundle_id" == *. ]]; then
    echo "release-dmg.sh: invalid --bundle-id: $explicit_bundle_id" >&2
    exit 2
  fi
fi

if [[ -n "$out_dmg" ]]; then
  while [[ "$out_dmg" == */ && "$out_dmg" != "/" ]]; do
    out_dmg="${out_dmg%/}"
  done
  if [[ -z "$out_dmg" || "$out_dmg" == "/" || "$out_dmg" == "." || "$out_dmg" == ".." || "$out_dmg" == -* ]]; then
    echo "release-dmg.sh: invalid --out path: $out_dmg" >&2
    exit 2
  fi
  out_dmg_base="$(basename -- "$out_dmg")"
  if [[ "$out_dmg_base" != *.dmg ]]; then
    echo "release-dmg.sh: --out must end in .dmg, not $out_dmg" >&2
    exit 2
  fi
  out_dmg_stem="${out_dmg_base%.dmg}"
  if [[ ! "$out_dmg_stem" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]]; then
    echo "release-dmg.sh: invalid .dmg filename: $out_dmg_base" >&2
    exit 2
  fi
  if [[ -d "$out_dmg" || -L "$out_dmg" ]]; then
    echo "release-dmg.sh: refusing to overwrite directory or symlink at --out: $out_dmg" >&2
    exit 2
  fi
fi

version_pat='^[A-Za-z0-9._+-]+$'
if [[ -n "$version" && ! "$version" =~ $version_pat ]]; then
  echo "release-dmg.sh: invalid --version: $version" >&2
  exit 2
fi
if [[ -n "$build_number" && ! "$build_number" =~ $version_pat ]]; then
  echo "release-dmg.sh: invalid --build-number: $build_number" >&2
  exit 2
fi

if [[ -n "$app_override" ]]; then
  bundle="$app_override"
  while [[ "$bundle" == */ && "$bundle" != "/" ]]; do
    bundle="${bundle%/}"
  done
  if [[ -z "$bundle" || "$bundle" == "/" || "$bundle" == "." || "$bundle" == ".." || "$bundle" == -* ]]; then
    echo "release-dmg.sh: invalid --app path: $app_override" >&2
    exit 2
  fi
  app_bundle_name="$(basename -- "$bundle")"
  if [[ "$app_bundle_name" != *.app ]]; then
    echo "release-dmg.sh: --app must name a .app bundle, not $bundle" >&2
    exit 2
  fi
  derived_name="${app_bundle_name%.app}"
  if [[ ! "$derived_name" =~ $product_pat ]]; then
    echo "release-dmg.sh: invalid .app bundle name: $app_bundle_name" >&2
    exit 2
  fi
  if [[ "$product_name_explicit" -eq 1 && "$derived_name" != "$product_name" ]]; then
    echo "release-dmg.sh: --app ($app_bundle_name) does not match --product-name $product_name" >&2
    exit 2
  fi
  product_name="$derived_name"
else
  bundle="$ui_blood/dist/${product_name}.app"
  app_bundle_name="${product_name}.app"
fi

if [[ -n "$explicit_bundle_id" ]]; then
  expected_bundle_id="$explicit_bundle_id"
else
  case "$product_name" in
    Ravine)
      expected_bundle_id="com.amontlabs.ravine"
      ;;
    RavineBlood)
      expected_bundle_id="com.amontlabs.ravine.blood"
      ;;
    *)
      slug="$(printf '%s' "$product_name" | LC_ALL=C tr 'A-Z' 'a-z' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//')"
      [[ -n "$slug" ]] || { echo "release-dmg.sh: cannot derive bundle identifier slug from product name: $product_name" >&2; exit 2; }
      expected_bundle_id="com.amontlabs.ravine.${slug}"
      ;;
  esac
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

resolve_sign_identity "$requested_identity" "release-dmg.sh" developer-id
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

if [[ "$skip_build" -eq 0 ]]; then
  build_args=(release --product-name "$product_name")
  if [[ -n "$explicit_bundle_id" ]]; then
    build_args+=(--bundle-id "$explicit_bundle_id")
  fi
  RAVINE_SIGN_IDENTITY="$sign_id" \
  RAVINE_VERSION="$version" \
  RAVINE_BUILD_NUMBER="$build_number" \
    "$here/build-blood-app.sh" "${build_args[@]}"
else
  if [[ ! -d "$bundle" ]]; then
    echo "release-dmg.sh: --skip-build/--app given, but $bundle does not exist" >&2
    exit 1
  fi
fi

# Only a release build is held to this tree's VM runtime, server payload, fork std-store and version.
configuration="$(/usr/libexec/PlistBuddy -c "Print :RavineConfiguration" "$bundle/Contents/Info.plist" 2>/dev/null || true)"
if [[ "$configuration" != "release" ]]; then
  echo "release-dmg.sh: $bundle is a debug bundle, or was made before bundles said which they are: build it with ui-blood/Scripts/build-blood-app.sh release, or without --skip-build" >&2
  exit 1
fi
engine_plist="$bundle/Contents/Helpers/RavineEngine.app/Contents/Info.plist"
engine_config="$(/usr/libexec/PlistBuddy -c "Print :RavineConfiguration" "$engine_plist" 2>/dev/null || true)"
if [[ "$engine_config" != "release" ]]; then
  echo "release-dmg.sh: $engine_plist RavineConfiguration is '${engine_config:-missing}', expected 'release'" >&2
  exit 1
fi

bundle_id="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$bundle/Contents/Info.plist" 2>/dev/null || true)"
if [[ "$bundle_id" != "$expected_bundle_id" ]]; then
  echo "release-dmg.sh: $bundle has CFBundleIdentifier '${bundle_id:-missing}', expected '$expected_bundle_id' (pass --bundle-id or rebuild with matching --product-name)" >&2
  exit 1
fi

verify_hardened_bundle "$bundle" "release-dmg.sh"
if [[ "$skip_build" -eq 1 ]] &&
   ! validate_engine_provisionprofile "${engine_plist%/*}/embedded.provisionprofile" "$RAVINE_RESOLVED_TEAM_ID"; then
  echo "release-dmg.sh: embedded engine provisioning profile expired or does not match the Developer ID certificate" >&2
  exit 1
fi

# Verify Blood-specific bundle resources and zero Swift/SwiftUI linkage even on --skip-build/--app.
for req_res in \
  Resources/ravine_materials.metallib \
  Resources/AppIcon.icns \
  Resources/THIRD_PARTY_NOTICES.txt \
  Resources/Fonts/OFL.txt \
  Resources/Fonts/ibm-plex-sans-400-normal.woff2 \
  Resources/Fonts/ibm-plex-mono-400-normal.woff2 \
  Resources/Fonts/ibm-plex-mono-500-normal.woff2 \
  Resources/Fonts/ibm-plex-mono-400-italic.woff2; do
  if [[ ! -s "$bundle/Contents/$req_res" ]]; then
    echo "release-dmg.sh: $bundle is missing required resource Contents/$req_res" >&2
    exit 1
  fi
done

linked="$(otool -L "$bundle/Contents/MacOS/Ravine")"
if printf '%s\n' "$linked" | tail -n +2 | grep -iE 'libswift|SwiftUI|/Swift\.framework|\bSwift\b' >&2; then
  echo "release-dmg.sh: $bundle links Swift/SwiftUI (0 Swift dylibs required)" >&2
  exit 1
fi
if printf '%s\n' "$linked" | tail -n +2 | grep -vE '^[[:space:]]+(/usr/lib/|/System/Library/)' >&2; then
  echo "release-dmg.sh: $bundle links a non-system library" >&2
  exit 1
fi

# A debug bundle may carry an offline base disk and the key that signs in to it
# (RAVINE_BUNDLE_BASE_DISK): neither is ever released.
for held in disk.raw id_ed25519; do
  if [[ -e "$bundle/Contents/Resources/$held" ]]; then
    echo "release-dmg.sh: $bundle holds Contents/Resources/$held, which a debug build bundled: build without --skip-build" >&2
    exit 1
  fi
done

# Release DMGs always ship the bundled Linux x86_64 server payload, even with --skip-build / --app.
linux_res="$bundle/Contents/Resources/linux_x86_64"
if [[ ! -d "$linux_res" ]]; then
  echo "release-dmg.sh: $bundle is missing Contents/Resources/linux_x86_64 (run app/Scripts/stage-linux-server.sh and rebuild)" >&2
  exit 1
fi
"$app/Scripts/stage-linux-server.sh" --check --out "$linux_res" >/dev/null

bundle_version="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$bundle/Contents/Info.plist")"
bundle_build="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$bundle/Contents/Info.plist")"
engine_version="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$engine_plist")"
engine_build="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$engine_plist")"
if [[ "$engine_version" != "$bundle_version" || "$engine_build" != "$bundle_build" ]]; then
  echo "release-dmg.sh: RavineEngine.app version $engine_version ($engine_build) does not match outer bundle $bundle_version ($bundle_build)" >&2
  exit 1
fi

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

programs_version="$(sed -n 's/^[[:space:]]*\.version = "\(.*\)",.*$/\1/p' "$repo/engine/build.zig.zon" | sed -n 1p)"
check_release_version "$repo" "$bundle_version" "$programs_version"
linux_source="$("$app/Scripts/stage-linux-server.sh" --source-hash)"
if [[ -z "$linux_source" || "$(cat "$linux_res/.source" 2>/dev/null)" != "$linux_source" ]]; then
  echo "release-dmg.sh: Linux payload was not staged from this source tree" >&2
  exit 1
fi

arch="$(lipo -archs "$bundle/Contents/MacOS/Ravine")"
case "$arch" in
  arm64|x86_64) ;;
  "arm64 x86_64"|"x86_64 arm64") arch=universal ;;
  *) echo "release-dmg.sh: unknown app architecture '$arch'" >&2; exit 1 ;;
esac
if [[ -z "$out_dmg" ]]; then
  out_dmg="$ui_blood/dist/${product_name}-${bundle_version}-${arch}.dmg"
fi
mkdir -p -- "$(dirname -- "$out_dmg")"

dmg_dir="$(cd "$(dirname -- "$out_dmg")" && pwd)"
dmg_name="$(basename -- "$out_dmg")"
for path in "$out_dmg" "$out_dmg.sha256"; do
  if [[ -d "$path" || -L "$path" ]]; then
    echo "release-dmg.sh: refusing to overwrite directory or symlink at $path" >&2
    exit 2
  fi
done
work_dir="$(mktemp -d "$dmg_dir/.ravine-dmg.XXXXXX")"
stage_dmg="$work_dir/$dmg_name"
cleanup() { rm -rf -- "$work_dir"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

stage="$work_dir/stage"
mkdir -p -- "$stage"
ditto -- "$bundle" "$stage/$app_bundle_name"
ln -s /Applications "$stage/Applications"

hdiutil create \
  -volname "$product_name" \
  -srcfolder "$stage" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$stage_dmg"

codesign --force --timestamp --sign "$sign_id" -- "$stage_dmg"
codesign --verify --verbose=2 -- "$stage_dmg"

notarized="skipped"
if [[ "$skip_notarize" -eq 0 ]]; then
  submit_json="$work_dir/notary-submit.json"
  echo "release-dmg.sh: submitting $stage_dmg to Apple notarization..."
  submit_rc=0
  xcrun notarytool submit "$stage_dmg" "${notary_auth[@]}" --wait --output-format json >"$submit_json" || submit_rc=$?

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

  xcrun stapler staple "$stage_dmg"
  xcrun stapler validate "$stage_dmg"
  spctl -a -vvv -t open --context context:primary-signature "$stage_dmg"
  notarized="yes"
fi

(cd "$work_dir" && shasum -a 256 -- "$dmg_name") >"$stage_dmg.sha256"
mv -f -- "$stage_dmg" "$out_dmg"
mv -f -- "$stage_dmg.sha256" "$out_dmg.sha256"

echo "dmg=$dmg_dir/$dmg_name"
echo "sha256_file=$dmg_dir/$dmg_name.sha256"
echo "identity=$sign_label"
echo "notarized=$notarized"
