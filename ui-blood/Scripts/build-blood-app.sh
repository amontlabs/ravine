#!/usr/bin/env bash
# Builds Ravine's interface in Blood and assembles a signed macOS app bundle (RavineBlood.app or
# Ravine.app) with full production release parity with app/Scripts/bundle-app.sh.
#
#   ui-blood/Scripts/build-blood-app.sh [debug|release] [options]
#
# Options:
#   --product-name <name>   Bundle product name (default: RavineBlood)
#                           Ravine      -> com.amontlabs.ravine (ui-blood/dist/Ravine.app)
#                           RavineBlood -> com.amontlabs.ravine.blood (ui-blood/dist/RavineBlood.app)
#                           <other>     -> com.amontlabs.ravine.<slug> unless --bundle-id is set
#   --bundle-id <id>        Explicit CFBundleIdentifier override
#   --out <path.app>        Override output bundle path (must end in .app)
#   --engine                Rebuild engine library and binaries first in every case
#   --stage-only            Stage ui-blood/lib/libravine_client.a and header only (debug)
#   -h, --help              Show this help
#
# Signing defaults to ad-hoc (`-`) for local development and CI. Set RAVINE_SIGN_IDENTITY to
# `auto` (picks the single Developer ID Application identity in Keychain) or an explicit identity
# name / SHA-1 hash to sign strictly inside-out with Hardened Runtime (`--options runtime`) and a
# secure timestamp (`--timestamp`), never `--deep`. Developer ID builds embed a matching
# provisioning profile for `com.amontlabs.ravine.engine` inside `Contents/Helpers/RavineEngine.app`
# (via RAVINE_ENGINE_PROVISIONING_PROFILE, RAVINE_ENGINE_PROVISIONPROFILE, or ~/.config/ravine/profiles/)
# so `ravine-engine` can access the macOS Data Protection Keychain (`secret-values-v2`).
#
# Release builds fail closed unless:
#   - RAVINE_VERSION (or Info.plist CFBundleShortVersionString) matches `.version` in engine/build.zig.zon
#     and has not already been tagged on an earlier commit;
#   - RAVINE_BUNDLE_* overrides are unset and app/.vm-out passes `vm/stage.sh --target darwin-arm64 --check`
#     with pinned libkrun (never local);
#   - app/.linux-x86_64-out passes `app/Scripts/stage-linux-server.sh --check` and matches `--source-hash`;
#   - engine binaries are rebuilt safe (unless RAVINE_SKIP_ENGINE_LIB=1) and `ravine --version`
#     matches the release version;
#   - BLOOD_FORK_COMMIT from ui-blood/PIN is verified and sealed into a fresh std-store (auto-fetching
#     BLOOD_FORK_REPO at BLOOD_FORK_COMMIT if absent, never silently falling back to upstream stdlib);
#   - otool -L Contents/MacOS/Ravine links zero libswift / SwiftUI frameworks.
set -euo pipefail
export BLOOD_DAEMON=0

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
repo="$(cd "$here/.." && pwd)"
app="$repo/app"
engine="$repo/engine"
zig_out="$app/.zig-out"

usage() {
  cat <<'EOF'
Usage: ui-blood/Scripts/build-blood-app.sh [debug|release] [options]

Options:
  --product-name <name>   Bundle product name (default: RavineBlood; Ravine -> com.amontlabs.ravine)
  --bundle-id <id>        Explicit CFBundleIdentifier override
  --out <path.app>        Override output .app path (default: ui-blood/dist/<product>.app)
  --engine                Rebuild engine library and binaries first in every case
  --stage-only            Stage ui-blood/lib/libravine_client.a and header only (debug)
  -h, --help              Show this help
EOF
}

die() {
  echo "build-blood-app.sh: $*" >&2
  exit 1
}

config=""
product_name="RavineBlood"
explicit_bundle_id=""
out_bundle=""
build_engine=0
stage_only=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    debug | release)
      if [[ -n "$config" ]]; then
        echo "build-blood-app.sh: configuration specified more than once ($config and $1)" >&2
        exit 2
      fi
      config="$1"
      shift
      ;;
    --product-name)
      [[ $# -ge 2 && -n "$2" ]] || { echo "build-blood-app.sh: --product-name needs a value" >&2; exit 2; }
      product_name="$2"
      shift 2
      ;;
    --bundle-id)
      [[ $# -ge 2 && -n "$2" ]] || { echo "build-blood-app.sh: --bundle-id needs a value" >&2; exit 2; }
      explicit_bundle_id="$2"
      shift 2
      ;;
    --out)
      [[ $# -ge 2 && -n "$2" ]] || { echo "build-blood-app.sh: --out needs a value" >&2; exit 2; }
      out_bundle="$2"
      shift 2
      ;;
    --engine)
      build_engine=1
      shift
      ;;
    --stage-only)
      stage_only=1
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "build-blood-app.sh: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

config="${config:-debug}"

product_pat='^[A-Za-z0-9][A-Za-z0-9 ._-]*$'
if [[ ! "$product_name" =~ $product_pat ]]; then
  echo "build-blood-app.sh: invalid --product-name: $product_name" >&2
  exit 2
fi

if [[ -n "$explicit_bundle_id" ]]; then
  bundle_id_pat='^[A-Za-z0-9][A-Za-z0-9.-]*\.[A-Za-z0-9][A-Za-z0-9.-]*$'
  if [[ ! "$explicit_bundle_id" =~ $bundle_id_pat || "$explicit_bundle_id" == *..* || "$explicit_bundle_id" == *. ]]; then
    echo "build-blood-app.sh: invalid --bundle-id: $explicit_bundle_id" >&2
    exit 2
  fi
  identifier="$explicit_bundle_id"
else
  case "$product_name" in
    Ravine)
      identifier="com.amontlabs.ravine"
      ;;
    RavineBlood)
      identifier="com.amontlabs.ravine.blood"
      ;;
    *)
      slug="$(printf '%s' "$product_name" | LC_ALL=C tr 'A-Z' 'a-z' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//')"
      [[ -n "$slug" ]] || { echo "build-blood-app.sh: cannot derive bundle identifier slug from --product-name: $product_name" >&2; exit 2; }
      identifier="com.amontlabs.ravine.${slug}"
      ;;
  esac
fi

if [[ $stage_only -eq 1 && "$config" == "release" ]]; then
  echo "build-blood-app.sh: --stage-only cannot be combined with release" >&2
  exit 2
fi

bundle="${out_bundle:-$here/dist/${product_name}.app}"
while [[ "$bundle" == */ && "$bundle" != "/" ]]; do
  bundle="${bundle%/}"
done

if [[ -z "$bundle" || "$bundle" == "/" || "$bundle" == "." || "$bundle" == ".." || "$bundle" == -* ]]; then
  echo "build-blood-app.sh: invalid --out bundle path: $bundle" >&2
  exit 2
fi
bundle_base="$(basename -- "$bundle")"
if [[ "$bundle_base" != *.app ]]; then
  echo "build-blood-app.sh: --out must end in .app, not $bundle" >&2
  exit 2
fi
bundle_stem="${bundle_base%.app}"
if [[ ! "$bundle_stem" =~ $product_pat ]]; then
  echo "build-blood-app.sh: invalid .app bundle name: $bundle_base" >&2
  exit 2
fi

validate_existing_bundle_target() {
  local target="$1"
  if [[ -L "$target" ]]; then
    die "refusing to replace symbolic link at $target"
  fi
  if [[ -e "$target" ]]; then
    if [[ ! -d "$target" || ! -d "$target/Contents" ]]; then
      die "refusing to remove existing path $target (not an existing .app bundle containing Contents/)"
    fi
  fi
}

# shellcheck source=app/Scripts/signing-common.sh
source "$app/Scripts/signing-common.sh"

# Support both RAVINE_ENGINE_PROVISIONING_PROFILE and signing-common.sh's RAVINE_ENGINE_PROVISIONPROFILE.
if [[ -n "${RAVINE_ENGINE_PROVISIONING_PROFILE:-}" && -n "${RAVINE_ENGINE_PROVISIONPROFILE:-}" &&
      "${RAVINE_ENGINE_PROVISIONING_PROFILE}" != "${RAVINE_ENGINE_PROVISIONPROFILE}" ]]; then
  die "RAVINE_ENGINE_PROVISIONING_PROFILE and RAVINE_ENGINE_PROVISIONPROFILE disagree; set only one"
fi
if [[ -z "${RAVINE_ENGINE_PROVISIONPROFILE:-}" && -n "${RAVINE_ENGINE_PROVISIONING_PROFILE:-}" ]]; then
  export RAVINE_ENGINE_PROVISIONPROFILE="$RAVINE_ENGINE_PROVISIONING_PROFILE"
fi

copy_fast() {
  cp -c -- "$1" "$2" 2>/dev/null || cp -- "$1" "$2"
}

work=""
cleanup_tmp() {
  if [[ -n "$work" ]]; then
    rm -rf -- "$work"
  fi
}
trap cleanup_tmp EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ---------------------------------------------------------------------------------------------
# Preflight guards (fail fast before compiling engine, Metal shaders, or Blood)
# ---------------------------------------------------------------------------------------------

programs_version="$(sed -n 's/^[[:space:]]*\.version = "\(.*\)",.*$/\1/p' "$engine/build.zig.zon" | sed -n 1p)"
plist_version="$(sed -n '/<key>CFBundleShortVersionString<\/key>/{n;s/.*<string>\(.*\)<\/string>.*/\1/p;}' "$app/Resources/Info.plist")"
plist_build="$(sed -n '/<key>CFBundleVersion<\/key>/{n;s/.*<string>\(.*\)<\/string>.*/\1/p;}' "$app/Resources/Info.plist")"

sign_id="-"
sign_label="ad-hoc (-)"
sign_team=""
vm_out="$app/.vm-out"
opt_gvproxy="${RAVINE_BUNDLE_GVPROXY:-$vm_out/gvproxy}"
opt_libkrun="${RAVINE_BUNDLE_LIBKRUN:-$vm_out/libkrun.dylib}"
opt_kernel="${RAVINE_BUNDLE_KERNEL:-$vm_out/Image}"
linux_x86_64_out="${RAVINE_LINUX_BUNDLE_DIR:-$app/.linux-x86_64-out}"
linux_payload=(ravine ravine-engine ravine-helper libkrun.so gvproxy vmlinux)
bundle_linux=0
stamp_version="${RAVINE_VERSION:-${programs_version:-$plist_version}}"
stamp_build="${RAVINE_BUILD_NUMBER:-${plist_build:-1}}"

if [[ $stage_only -eq 0 ]]; then
  validate_existing_bundle_target "$bundle"

  version_pat='^[A-Za-z0-9._+-]+$'
  if [[ -n "${RAVINE_VERSION:-}" && ! "$RAVINE_VERSION" =~ $version_pat ]]; then
    echo "build-blood-app.sh: invalid RAVINE_VERSION: $RAVINE_VERSION" >&2
    exit 2
  fi
  if [[ -n "${RAVINE_BUILD_NUMBER:-}" && ! "$RAVINE_BUILD_NUMBER" =~ $version_pat ]]; then
    echo "build-blood-app.sh: invalid RAVINE_BUILD_NUMBER: $RAVINE_BUILD_NUMBER" >&2
    exit 2
  fi

  # A release has one version, and its programs say it: they are built with `.version` of
  # engine/build.zig.zon, and by what they say a Mac finds that a server holds an older release and
  # updates it. Two releases that say the same are one release to it.
  if [[ "$config" == "release" ]]; then
    asked_version="${RAVINE_VERSION:-$plist_version}"
    if [[ -z "$programs_version" || "$asked_version" != "$programs_version" ]]; then
      die "this release is version ${asked_version:-unknown} and its programs would say ${programs_version:-unknown}: raise .version in engine/build.zig.zon, or ask for that version"
    fi
    if released="$(git -C "$repo" rev-parse -q --verify "refs/tags/v$asked_version^{commit}" 2>/dev/null)" &&
      [[ "$released" != "$(git -C "$repo" rev-parse HEAD)" ]]; then
      die "version $asked_version was released from another commit (tag v$asked_version): raise .version in engine/build.zig.zon"
    fi
    stamp_version="$asked_version"
  fi

  resolve_sign_identity "${RAVINE_SIGN_IDENTITY:--}" "build-blood-app.sh"
  sign_id="$RAVINE_RESOLVED_SIGN_ID"
  sign_label="$RAVINE_RESOLVED_SIGN_LABEL"
  sign_team="$RAVINE_RESOLVED_TEAM_ID"

  if [[ "$sign_id" != "-" ]]; then
    resolve_engine_provisionprofile "$sign_team" "build-blood-app.sh"
  fi

  if [[ "$config" == "release" ]]; then
    for var in RAVINE_BUNDLE_GVPROXY RAVINE_BUNDLE_LIBKRUN RAVINE_BUNDLE_KERNEL RAVINE_BUNDLE_BASE_DISK; do
      if [[ -n "${!var:-}" ]]; then
        die "$var is not allowed in release builds (stage VM runtime into app/.vm-out with vm/stage.sh)"
      fi
    done
    if [[ "${RAVINE_BUNDLE_LINUX:-}" == "0" ]]; then
      die "RAVINE_BUNDLE_LINUX=0 is not allowed in release builds"
    fi
  fi

  require_vm="${RAVINE_REQUIRE_VM_RUNTIME:-0}"
  if [[ "$config" == "release" ]]; then
    require_vm=1
  fi
  # vm/stage.sh --local-libkrun marks the runtime it leaves. A developer's own libkrun goes into a
  # debug build, never into a release.
  vm_manifest="$(dirname -- "$opt_libkrun")/MANIFEST.json"
  if [[ "$config" == "release" && -f "$vm_manifest" ]] &&
     grep -Eq '"libkrun_source"[[:space:]]*:[[:space:]]*"local"' "$vm_manifest"; then
    echo "build-blood-app.sh: $opt_libkrun is a local libkrun build ($vm_manifest)" >&2
    echo "build-blood-app.sh: run vm/stage.sh to stage the pinned libkrun first" >&2
    exit 1
  fi
  if [[ "$require_vm" == "1" ]]; then
    vm_missing=()
    [[ -f "$opt_libkrun" ]] || vm_missing+=("$opt_libkrun")
    [[ -x "$opt_gvproxy" ]] || vm_missing+=("$opt_gvproxy")
    [[ -f "$opt_kernel" ]] || vm_missing+=("$opt_kernel")
    if [[ ${#vm_missing[@]} -gt 0 ]]; then
      echo "build-blood-app.sh: missing VM runtime asset(s): ${vm_missing[*]}" >&2
      echo "build-blood-app.sh: run vm/stage.sh (or vm/stage.sh --from-source) first" >&2
      exit 1
    fi
    if [[ "$config" == "release" || -z "${RAVINE_BUNDLE_GVPROXY:-}${RAVINE_BUNDLE_LIBKRUN:-}${RAVINE_BUNDLE_KERNEL:-}" ]]; then
      "$repo/vm/stage.sh" --target darwin-arm64 --check --out "$vm_out" >/dev/null
    fi
  fi

  require_linux="${RAVINE_REQUIRE_LINUX_BUNDLE:-0}"
  if [[ "$config" == "release" || "${RAVINE_BUNDLE_LINUX:-0}" == "1" ]]; then
    require_linux=1
  fi
  if [[ "$config" == "debug" && "${RAVINE_BUNDLE_LINUX:-}" == "0" && "${RAVINE_REQUIRE_LINUX_BUNDLE:-0}" != "1" ]]; then
    bundle_linux=0
  elif [[ -d "$linux_x86_64_out" ]]; then
    linux_missing=()
    for file in "${linux_payload[@]}"; do
      [[ -s "$linux_x86_64_out/$file" ]] || linux_missing+=("$file")
    done
    if [[ ${#linux_missing[@]} -gt 0 ]]; then
      echo "build-blood-app.sh: incomplete Linux x86_64 server bundle in $linux_x86_64_out (missing: ${linux_missing[*]})" >&2
      echo "build-blood-app.sh: run app/Scripts/stage-linux-server.sh first" >&2
      exit 1
    fi
    "$app/Scripts/stage-linux-server.sh" --check --out "$linux_x86_64_out" >/dev/null
    # A payload staged before a change to the engine or the runtime is the server's old program.
    linux_source="$("$app/Scripts/stage-linux-server.sh" --source-hash)"
    if [[ "$(cat "$linux_x86_64_out/.source" 2>/dev/null)" != "$linux_source" ]]; then
      echo "build-blood-app.sh: $linux_x86_64_out was not staged from this source tree (run app/Scripts/stage-linux-server.sh)" >&2
      if [[ "$require_linux" == "1" ]]; then
        exit 1
      fi
      echo "build-blood-app.sh: skipping stale Linux x86_64 server bundle in debug build" >&2
    else
      bundle_linux=1
    fi
  elif [[ "$require_linux" == "1" ]]; then
    echo "build-blood-app.sh: missing Linux x86_64 server bundle directory: $linux_x86_64_out" >&2
    echo "build-blood-app.sh: run app/Scripts/stage-linux-server.sh first" >&2
    exit 1
  else
    echo "build-blood-app.sh: note: $linux_x86_64_out not staged (run app/Scripts/stage-linux-server.sh to bundle Linux server installs)" >&2
  fi
fi

# ---------------------------------------------------------------------------------------------
# Build / verify engine binaries and stage ui-blood/lib/libravine_client.a
# ---------------------------------------------------------------------------------------------

# Release builds always rebuild the engine in `safe` mode unless explicitly opted out via
# RAVINE_SKIP_ENGINE_LIB=1 (matching app/Scripts/bundle-app.sh) so stale or debug binaries in
# app/.zig-out are never shipped.
if [[ "$config" == "release" && "${RAVINE_SKIP_ENGINE_LIB:-0}" != "1" ]]; then
  build_engine=1
fi

engine_files=(lib/libravine_client.a include/ravine_client.h bin/ravine-engine bin/ravine-helper bin/ravine)
if [[ "${RAVINE_SKIP_ENGINE_LIB:-0}" == "1" && $build_engine -eq 0 ]]; then
  for file in "${engine_files[@]}"; do
    [[ -f "$zig_out/$file" ]] || die "missing $zig_out/$file (run app/Scripts/build-engine-lib.sh)"
  done
else
  for file in "${engine_files[@]}"; do
    [[ -f "$zig_out/$file" ]] || build_engine=1
  done
  if [[ $build_engine -eq 1 ]]; then
    "$app/Scripts/build-engine-lib.sh" safe
  fi
fi

for required in ravine-engine ravine-helper ravine; do
  [[ -x "$zig_out/bin/$required" ]] || die "missing executable $zig_out/bin/$required (run app/Scripts/build-engine-lib.sh)"
done

if [[ "$config" == "release" ]]; then
  engine_ver_out="$("$zig_out/bin/ravine" --version 2>/dev/null || true)"
  if [[ "$engine_ver_out" != "ravine $stamp_version, protocol "* ]]; then
    die "staged $zig_out/bin/ravine reports \"${engine_ver_out:-<empty>}\", expected \"ravine $stamp_version, protocol ...\": rebuild engine with app/Scripts/build-engine-lib.sh safe"
  fi
fi

# Blood keeps the results of tests that link no input over 16 MiB: with its debug symbols the library is larger.
library_max=$((16 * 1024 * 1024))
mkdir -p "$here/lib"
copy_fast "$zig_out/include/ravine_client.h" "$here/lib/ravine_client.h"
copy_fast "$zig_out/lib/libravine_client.a" "$here/lib/libravine_client.a.new"
strip -S "$here/lib/libravine_client.a.new"
mv -f -- "$here/lib/libravine_client.a.new" "$here/lib/libravine_client.a"
library_size="$(stat -f %z "$here/lib/libravine_client.a")"
[[ "$library_size" -lt "$library_max" ]] || die "ui-blood/lib/libravine_client.a is $library_size bytes, and Blood caches no test over $library_max"
echo "staged ui-blood/lib/libravine_client.a ($library_size bytes)"
[[ $stage_only -eq 0 ]] || exit 0

# ---------------------------------------------------------------------------------------------
# Verify PIN, Blood compiler, licenses, fonts, and fork std-store
# ---------------------------------------------------------------------------------------------

"$here/bump.sh" --check
pinned="$(sed -n 's/^BLOOD_TOOLCHAIN_VERSION=//p' "$here/PIN")"
fork_commit="$(sed -n 's/^BLOOD_FORK_COMMIT=//p' "$here/PIN")"
fork_repo="$(sed -n 's/^BLOOD_FORK_REPO=//p' "$here/PIN")"
fork_tag="$(sed -n 's/^BLOOD_FORK_TAG=//p' "$here/PIN")"

resolve_blood() {
  if [[ -n "${BLOOD:-}" ]]; then
    if [[ -x "$BLOOD" && ! -d "$BLOOD" ]]; then
      printf '%s\n' "$BLOOD"
      return 0
    fi
    if command -v "$BLOOD" >/dev/null 2>&1; then
      command -v "$BLOOD"
      return 0
    fi
    return 1
  fi
  local cache_bin="${RUNNER_TOOL_CACHE:-$HOME/.cache/ravine-tools}/blood-${pinned}/blood"
  if [[ -x "$cache_bin" && ! -d "$cache_bin" ]]; then
    printf '%s\n' "$cache_bin"
    return 0
  fi
  if command -v blood >/dev/null 2>&1; then
    command -v blood
    return 0
  fi
  local common_git main_root wt_blood
  common_git="$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
  if [[ -n "$common_git" ]]; then
    main_root="$(dirname -- "$common_git")"
    wt_blood="$main_root/.worktrees/toolchain/blood-${pinned}/blood"
    if [[ -x "$wt_blood" && ! -d "$wt_blood" ]]; then
      printf '%s\n' "$wt_blood"
      return 0
    fi
  fi
  return 1
}

blood_bin="$(resolve_blood)" || die "no Blood ${pinned} compiler found: put it on PATH or set BLOOD"
blood_ver="$("$blood_bin" --version 2>&1 || true)"
case "$blood_ver" in
  "blood ${pinned} "*) ;;
  *) die "Blood version mismatch at \`$blood_bin\`: expected prefix 'blood ${pinned} ', got '${blood_ver:-<empty>}'" ;;
esac

blood_dir="$(cd "$(dirname -- "$blood_bin")" && pwd -P)"
license="$blood_dir/LICENSE"
notices="$blood_dir/THIRD-PARTY-NOTICES.md"
unicode="$blood_dir/UNICODE-LICENSE.txt"
for file in "$license" "$notices" "$unicode"; do
  [[ -s "$file" ]] || die "$file is missing: the app must carry Blood's license, which its archive has beside the compiler"
done

blood_notices_src="$here/resources/BLOOD_NOTICES.txt"
[[ -s "$blood_notices_src" ]] || die "missing $blood_notices_src"
[[ -s "$app/Resources/THIRD_PARTY_NOTICES.txt" ]] || die "missing $app/Resources/THIRD_PARTY_NOTICES.txt"

required_fonts=(
  ibm-plex-sans-400-normal.woff2
  ibm-plex-mono-400-normal.woff2
  ibm-plex-mono-500-normal.woff2
  ibm-plex-mono-400-italic.woff2
  OFL.txt
)
for font_file in "${required_fonts[@]}"; do
  [[ -s "$here/resources/Fonts/$font_file" ]] || die "missing font asset: $here/resources/Fonts/$font_file"
done

work="$(mktemp -d "${TMPDIR:-/tmp}/ravine-blood-app.XXXXXX")"

# Precompile Ravine's 3 Metal fragment materials (`rv_raised`, `rv_recess`, `rv_ridge`) into
# `ravine_materials.metallib` so startup loads precompiled GPU bytecode with zero runtime LLVM compiles.
metal_bin="$(xcrun --find metal)" || die "metal compiler not found (xcrun --find metal)"
metallib_bin="$(xcrun --find metallib)" || die "metallib tool not found (xcrun --find metallib)"
macos_sdk="$(xcrun --sdk macosx --show-sdk-path)" || die "macOS SDK not found"
"$metal_bin" -isysroot "$macos_sdk" -std=metal3.2 -mmacosx-version-min=15.0 -fmetal-math-mode=safe \
  -Wall -Werror -c "$here/mac/materials.metal" -o "$work/ravine_materials.air"
"$metallib_bin" "$work/ravine_materials.air" -o "$work/ravine_materials.metallib"
"$metallib_bin" --app-store-validate "$work/ravine_materials.metallib"

# Resolve pinned Blood fork checkout (explicit BLOOD_FORK_SRC, cached tool dir, or in release mode
# auto-fetch BLOOD_FORK_REPO at BLOOD_FORK_COMMIT). In release mode, ALWAYS seal a fresh std-store
# directly from git archive of BLOOD_FORK_COMMIT — never silently fall back to upstream stdlib.
build_env=()
fork_remote="${BLOOD_FORK_URL:-https://github.com/${fork_repo}.git}"
[[ -n "$fork_remote" && "$fork_remote" != -* ]] || die "invalid BLOOD_FORK_URL: $fork_remote"
cache_root="${RUNNER_TOOL_CACHE:-$HOME/.cache/ravine-tools}"
cached_fork="${cache_root}/blood-fork-${fork_commit}"
fork_src=""

fetch_fork_fallback() {
  local dest="$1" remote="$2" got_head
  [[ -n "$remote" && "$remote" != -* ]] || die "invalid Blood fork remote: $remote"
  mkdir -p -- "$dest"
  git init -q -- "$dest"
  git -C "$dest" remote add -- origin "$remote"
  if GIT_TERMINAL_PROMPT=0 git -C "$dest" fetch -q --depth 1 --no-tags -- origin "$fork_commit" 2>/dev/null; then
    :
  elif GIT_TERMINAL_PROMPT=0 git -C "$dest" fetch -q --depth 1 -- origin "refs/tags/${fork_tag}:refs/tags/${fork_tag}" 2>/dev/null; then
    :
  elif [[ -d "$remote" ]] && GIT_TERMINAL_PROMPT=0 git -C "$dest" fetch -q --no-tags -- "$remote" "$fork_commit" 2>/dev/null; then
    :
  else
    die "failed to fetch pinned Blood fork commit $fork_commit ($fork_tag) from $remote"
  fi
  git -C "$dest" checkout -q --detach "$fork_commit" ||
    die "fetched remote $remote did not contain pinned Blood fork commit $fork_commit"
  got_head="$(git -C "$dest" rev-parse HEAD 2>/dev/null || true)"
  [[ "$got_head" == "$fork_commit" ]] ||
    die "fetched Blood fork HEAD mismatch: expected $fork_commit, got ${got_head:-<none>}"
}

if [[ -n "${BLOOD_FORK_SRC:-}" ]]; then
  fork_src="$BLOOD_FORK_SRC"
elif [[ -d "$cached_fork" ]]; then
  fork_src="$cached_fork"
elif [[ "$config" == "release" ]]; then
  echo "build-blood-app.sh: fetching pinned Blood fork $fork_repo @ $fork_commit..." >&2
  if [[ -x "$repo/tools/ci/install-blood.sh" ]]; then
    fork_src="$("$repo/tools/ci/install-blood.sh" --fork-only \
      --pin "$here/PIN" \
      --fork-remote "$fork_remote" \
      --cache-dir "$cache_root" \
      --print-fork)" || die "failed to fetch verified Blood fork $fork_repo @ $fork_commit"
  else
    fetch_fork_fallback "$work/blood-fork" "$fork_remote"
    fork_src="$work/blood-fork"
  fi
fi

if [[ "$config" == "release" && -z "$fork_src" ]]; then
  die "release build requires verified Blood fork checkout at $fork_commit ($fork_repo)"
fi

if [[ -n "$fork_src" ]]; then
  [[ "$fork_src" != -* && -d "$fork_src" ]] || die "BLOOD_FORK_SRC directory does not exist: $fork_src"
  [[ -f "$fork_src/std/package.blood" ]] || die "Blood fork checkout $fork_src is missing std/package.blood"
  git -C "$fork_src" rev-parse --verify --quiet "${fork_commit}^{commit}" >/dev/null ||
    die "Blood fork checkout $fork_src does not contain pinned commit $fork_commit"
  if [[ "$config" == "release" || -z "${BLOOD_STD_STORE:-}" || "${BLOOD_STD_STORE:-}" == "0" ]]; then
    mkdir -p "$work/std-src"
    git -C "$fork_src" archive "$fork_commit" std package.blood | tar -x -C "$work/std-src"
    printf 'Workspace { members: ["std"] }\n' > "$work/std-src/workspace.blood"
    (cd "$work/std-src" && BLOOD_DAEMON=0 BLOOD_STD_STORE=0 "$blood_bin" --db "$work/std-db" build --std-store "$work/std-store")
    [[ -s "$work/std-store/sysroot.k2" ]] || die "failed to seal std-store from $fork_src ($fork_commit)"
    build_env+=("BLOOD_STD_STORE=$work/std-store")
  fi
  if [[ -z "${BLOOD_PKG_CACHE:-}" && "$fork_repo" == "amontlabs/blood" ]]; then
    mirror="$work/pkg-cache/git/eaaefa0061e05090a4a10290019013a1621ffbc69f98b12605c83dfe35514186.git"
    mkdir -p "$work/pkg-cache/git"
    git clone --bare --quiet -- "$fork_src" "$mirror"
    git -C "$mirror" remote set-url -- origin "https://github.com/$fork_repo.git"
    (cd "$here" && BLOOD_DAEMON=0 BLOOD_PKG_CACHE="$work/pkg-cache" "$blood_bin" pkg fetch --offline >/dev/null)
    build_env+=("BLOOD_PKG_CACHE=$work/pkg-cache")
  fi
fi

# From the package's folder: Blood looks for its manifest there and above, not where the entry is.
(cd "$here" && env ${build_env[@]+"${build_env[@]}"} "$blood_bin" --db "${BLOOD_DB:-$work/db}" build ravine.main --release -o "$work/Ravine")

# ---------------------------------------------------------------------------------------------
# Assemble macOS bundle payload
# ---------------------------------------------------------------------------------------------

validate_existing_bundle_target "$bundle"
engine_bundle="$bundle/Contents/Helpers/RavineEngine.app"
rm -rf -- "$bundle"
mkdir -p -- \
  "$bundle/Contents/MacOS" \
  "$bundle/Contents/Helpers" \
  "$bundle/Contents/Resources/Fonts" \
  "$engine_bundle/Contents/MacOS"

copy_fast "$work/Ravine" "$bundle/Contents/MacOS/Ravine"
copy_fast "$work/ravine_materials.metallib" "$bundle/Contents/Resources/ravine_materials.metallib"
copy_fast "$zig_out/bin/ravine-helper" "$bundle/Contents/MacOS/ravine-helper"
# Place `ravine-engine` in its own app-like helper bundle so Developer ID builds can embed a
# provisioning profile authorizing the macOS Data Protection Keychain (`secret-values-v2`),
# whether started by the Mac app, the CLI, or launchd.
copy_fast "$zig_out/bin/ravine-engine" "$engine_bundle/Contents/MacOS/ravine-engine"
cp -- "$app/Resources/RavineEngine-Info.plist" "$engine_bundle/Contents/Info.plist"
# Never in Contents/MacOS: on case-insensitive APFS, `Contents/MacOS/ravine` overwrites `Contents/MacOS/Ravine`.
copy_fast "$zig_out/bin/ravine" "$bundle/Contents/Helpers/ravine"
cmp -s -- "$work/Ravine" "$bundle/Contents/MacOS/Ravine" || die "Contents/MacOS/Ravine was overwritten (case-insensitive collision)"

plist="$bundle/Contents/Info.plist"
engine_plist="$engine_bundle/Contents/Info.plist"
cp -- "$app/Resources/Info.plist" "$plist"

plutil -replace CFBundleIdentifier -string "$identifier" "$plist"
plutil -replace CFBundleName -string "$product_name" "$plist"
plutil -replace CFBundleDisplayName -string "$product_name" "$plist"
plutil -replace CFBundleShortVersionString -string "$stamp_version" "$plist"
plutil -replace CFBundleVersion -string "$stamp_build" "$plist"
plutil -replace RavineConfiguration -string "$config" "$plist"

plutil -replace CFBundleShortVersionString -string "$stamp_version" "$engine_plist"
plutil -replace CFBundleVersion -string "$stamp_build" "$engine_plist"
plutil -replace RavineConfiguration -string "$config" "$engine_plist"

cp -- "$app/Resources/AppIcon.icns" "$bundle/Contents/Resources/AppIcon.icns"

# Source all 4 IBM Plex fonts + OFL.txt exclusively from ui-blood/resources/Fonts/.
for font_file in "${required_fonts[@]}"; do
  copy_fast "$here/resources/Fonts/$font_file" "$bundle/Contents/Resources/Fonts/$font_file"
done

# Leave app/Resources/THIRD_PARTY_NOTICES.txt untouched (hashed by vm/stage.sh) and concatenate
# ui-blood/resources/BLOOD_NOTICES.txt plus the Blood toolchain's component notices at bundle time.
{
  cat "$app/Resources/THIRD_PARTY_NOTICES.txt"
  printf '\n'
  cat "$blood_notices_src"
  printf '\n%s\n' '--------------------------------------------------------------------------------'
  printf '%s\n' 'Blood Toolchain Component Notices (THIRD-PARTY-NOTICES.md)'
  printf '%s\n\n' '--------------------------------------------------------------------------------'
  cat "$notices"
  printf '\n%s\n' '--------------------------------------------------------------------------------'
  printf '%s\n' 'Unicode License V3 (UNICODE-LICENSE.txt)'
  printf '%s\n\n' '--------------------------------------------------------------------------------'
  cat "$unicode"
} > "$bundle/Contents/Resources/THIRD_PARTY_NOTICES.txt"

# VM runtime assets (required in release; optional in debug when app/.vm-out is not staged).
if [[ -f "$opt_libkrun" ]]; then
  mkdir -p -- "$bundle/Contents/Frameworks"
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
if [[ ! -f "$opt_libkrun" || ! -x "$opt_gvproxy" || ! -f "$opt_kernel" ]]; then
  echo "build-blood-app.sh: note: no VM runtime in $vm_out (vm/stage.sh stages one): this app sets up no computer" >&2
fi

# Linux x86_64 server payload (required in release or RAVINE_BUNDLE_LINUX=1; non-executable 0644 data).
if [[ $bundle_linux -eq 1 ]]; then
  mkdir -p -- "$bundle/Contents/Resources/linux_x86_64"
  for file in "${linux_payload[@]}"; do
    copy_fast "$linux_x86_64_out/$file" "$bundle/Contents/Resources/linux_x86_64/$file"
    chmod 0644 "$bundle/Contents/Resources/linux_x86_64/$file"
  done
fi

# Offline base disk opt-in for debug builds only (forbidden in release above).
if [[ "$config" == "debug" && -n "${RAVINE_BUNDLE_BASE_DISK:-}" && -f "${RAVINE_BUNDLE_BASE_DISK}" ]]; then
  copy_fast "$RAVINE_BUNDLE_BASE_DISK" "$bundle/Contents/Resources/disk.raw"
  base_dir="$(dirname -- "$RAVINE_BUNDLE_BASE_DISK")"
  if [[ -f "$base_dir/id_ed25519" ]]; then
    cp -- "$base_dir/id_ed25519" "$bundle/Contents/Resources/id_ed25519"
    chmod 600 "$bundle/Contents/Resources/id_ed25519"
  fi
  if [[ -f "$base_dir/ssh_host_ed25519_key.pub" ]]; then
    cp -- "$base_dir/ssh_host_ed25519_key.pub" "$bundle/Contents/Resources/ssh_host_ed25519_key.pub"
  fi
fi

# ---------------------------------------------------------------------------------------------
# Strict inside-out signing (never --deep) & verification
# ---------------------------------------------------------------------------------------------

sign_executable "$sign_id" "com.amontlabs.ravine.cli" "$bundle/Contents/Helpers/ravine"
if [[ "$sign_id" != "-" ]]; then
  cp -- "$RAVINE_ENGINE_PROFILE_PATH" "$engine_bundle/Contents/embedded.provisionprofile"
  engine_entitlements="$work/ravine-engine-entitlements.plist"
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
  verify_hardened_bundle "$bundle" "build-blood-app.sh"
else
  codesign --verify --deep --strict "$engine_bundle"
  codesign --verify --deep --strict "$bundle"
  [[ "$(codesign -d --entitlements - --xml "$bundle/Contents/MacOS/ravine-helper" 2>/dev/null)" == *com.apple.security.hypervisor* ]] ||
    die "ravine-helper lost its hypervisor entitlement, and could run no computer"
fi

linked="$(otool -L "$bundle/Contents/MacOS/Ravine")"
if printf '%s\n' "$linked" | tail -n +2 | grep -iE 'libswift|SwiftUI|/Swift\.framework|\bSwift\b' >&2; then
  die "Contents/MacOS/Ravine links Swift/SwiftUI, and Blood's interface must link none"
fi
if printf '%s\n' "$linked" | tail -n +2 | grep -vE '^[[:space:]]+(/usr/lib/|/System/Library/)' >&2; then
  die "Contents/MacOS/Ravine links a non-system library"
fi

for file in \
  Info.plist \
  MacOS/Ravine \
  MacOS/ravine-helper \
  Helpers/ravine \
  Helpers/RavineEngine.app/Contents/Info.plist \
  Helpers/RavineEngine.app/Contents/MacOS/ravine-engine \
  Resources/AppIcon.icns \
  Resources/ravine_materials.metallib \
  Resources/Fonts/OFL.txt \
  Resources/Fonts/ibm-plex-sans-400-normal.woff2 \
  Resources/Fonts/ibm-plex-mono-400-normal.woff2 \
  Resources/Fonts/ibm-plex-mono-500-normal.woff2 \
  Resources/Fonts/ibm-plex-mono-400-italic.woff2 \
  Resources/THIRD_PARTY_NOTICES.txt; do
  [[ -e "$bundle/Contents/$file" ]] || die "$bundle is missing Contents/$file"
done

echo "made $bundle (config: $config, id: $identifier, version: $stamp_version ($stamp_build), $(stat -f %z "$bundle/Contents/MacOS/Ravine") bytes, signed: $sign_label)"
