#!/usr/bin/env bash
# Verifies and stages the pinned Blood compiler and Ravine Blood fork checkout named in ui-blood/PIN.
#
#   tools/ci/install-blood.sh                       verify compiler + fetch/verify pinned fork into tool cache
#   tools/ci/install-blood.sh --verify              verify pinned compiler (and fork if given) without fetching
#   tools/ci/install-blood.sh --fork-only           fetch/verify pinned BLOOD_FORK_COMMIT only
#   tools/ci/install-blood.sh --compiler-only       verify/install pinned Blood compiler only
#   tools/ci/install-blood.sh --self-test           run hermetic pin, license, version & fork mismatch self-tests
#
# Options:
#   --prepare <dir>         seal std-store and populate pkg-cache in a fresh working directory
#   --pin <path>            path to ui-blood/PIN (default: <repo>/ui-blood/PIN)
#   --blood <path>          Blood compiler binary (default: $BLOOD, cached tool dir, or `blood` on PATH)
#   --fork-dir <dir>        Blood fork checkout dir (default: $BLOOD_FORK_SRC or cached tool dir)
#   --fork-remote <url>     fork git remote URL or local repo (default: https://github.com/$BLOOD_FORK_REPO.git)
#   --cache-dir <dir>       tool cache root (default: ${RUNNER_TOOL_CACHE:-$HOME/.cache/ravine-tools})
#   By default, also look for missing tools under the main checkout's .worktrees/ directory.
#   An explicit --cache-dir restricts lookup to the requested cache, overrides and PATH.
#   --require-fork          with --verify, require the fork checkout to exist and match BLOOD_FORK_COMMIT
#   --print-blood           print resolved verified compiler path to stdout (suppressing status chatter)
#   --print-fork            print resolved verified fork checkout path to stdout (suppressing status chatter)
#
# Environment:
#   RUNNER_TOOL_CACHE       overrides default tool cache root ($HOME/.cache/ravine-tools)
#   BLOOD                   Blood compiler path override
#   BLOOD_FORK_SRC          Blood fork checkout path override
#   BLOOD_FORK_URL          Blood fork git remote override
#   BLOOD_ARCHIVE_URL       optional https:// archive URL to install compiler when absent (requires SHA-256)
#   BLOOD_ARCHIVE_SHA256    expected 64-hex SHA-256 digest of BLOOD_ARCHIVE_URL
#   BLOOD_ARCHIVE_CACHE     directory for CI to keep verified archives between jobs
#   GITHUB_PATH / GITHUB_ENV  updated on GitHub runners when set (outside --self-test / --print-*)
set -euo pipefail
unset CDPATH

SCRIPT_PATH="${BASH_SOURCE[0]}"
CI_DIR="$(cd "$(dirname "$SCRIPT_PATH")" && pwd -P)"
ROOT="$(cd "$CI_DIR/../.." && pwd -P)"

REQUIRED_LICENSES=(LICENSE THIRD-PARTY-NOTICES.md UNICODE-LICENSE.txt)
REQUIRED_FORK_FILES=(
  pkg/ui/ui_clips.h
  pkg/ui/mac/ui_abi.h
  pkg/ui/mac/shell_mac.m
  pkg/ui/mac/metal_mac.m
  pkg/ui/mac/a11y_mac.m
)

die() {
  echo "install-blood.sh: $*" >&2
  exit 1
}

usage() {
  cat >&2 <<'EOF'
usage: tools/ci/install-blood.sh [options]
  --verify              verify pinned compiler (and fork if provided) without fetching
  --fork-only           fetch/verify pinned BLOOD_FORK_COMMIT only
  --compiler-only       verify/install pinned Blood compiler only
  --require-fork        with --verify, require fork checkout to exist and match BLOOD_FORK_COMMIT
  --if-installed        with --verify --compiler-only, allow an absent compiler but reject an invalid one
  --prepare <dir>       seal std-store and populate pkg-cache under <dir> from the pinned commit
  --pin <path>          override path to ui-blood/PIN
  --blood <path>        override Blood compiler path
  --fork-dir <dir>      override Blood fork checkout directory
  --fork-remote <url>   override fork git remote
  --cache-dir <dir>     override tool cache root (${RUNNER_TOOL_CACHE:-$HOME/.cache/ravine-tools})
  --print-blood         print verified Blood binary path
  --print-fork          print verified Blood fork path
  --self-test           run hermetic pin parsing & mismatch rejection self-tests
  -h, --help            show this help
EOF
  exit 2
}

# read_pin_file PIN_PATH: validates PIN_PATH strictly and populates PIN_* globals.
PIN_TOOLCHAIN_VERSION=""
PIN_FORK_REPO=""
PIN_UPSTREAM_TAG=""
PIN_FORK_TAG=""
PIN_FORK_COMMIT=""

read_pin_value() {
  local pin_file=$1 key=$2 count val
  count=$(awk -v k="${key}=" 'index($0, k) == 1 { n++ } END { print n + 0 }' "$pin_file")
  if [ "$count" -ne 1 ]; then
    die "$pin_file must define $key exactly once (found $count)"
  fi
  val=$(awk -v k="${key}=" 'index($0, k) == 1 { print substr($0, length(k) + 1); exit }' "$pin_file")
  val=${val%$'\r'}
  printf '%s' "$val"
}

read_pin_file() {
  local pin_file=$1
  [ -f "$pin_file" ] || die "PIN file not found: $pin_file"
  PIN_TOOLCHAIN_VERSION="$(read_pin_value "$pin_file" BLOOD_TOOLCHAIN_VERSION)"
  PIN_FORK_REPO="$(read_pin_value "$pin_file" BLOOD_FORK_REPO)"
  PIN_UPSTREAM_TAG="$(read_pin_value "$pin_file" BLOOD_UPSTREAM_TAG)"
  PIN_FORK_TAG="$(read_pin_value "$pin_file" BLOOD_FORK_TAG)"
  PIN_FORK_COMMIT="$(read_pin_value "$pin_file" BLOOD_FORK_COMMIT)"

  [[ "$PIN_TOOLCHAIN_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
    die "$pin_file has invalid BLOOD_TOOLCHAIN_VERSION: '$PIN_TOOLCHAIN_VERSION'"
  [[ "$PIN_FORK_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] ||
    die "$pin_file has invalid BLOOD_FORK_REPO: '$PIN_FORK_REPO'"
  [[ "$PIN_UPSTREAM_TAG" == "v${PIN_TOOLCHAIN_VERSION}" ]] ||
    die "$pin_file: BLOOD_UPSTREAM_TAG ('$PIN_UPSTREAM_TAG') does not match v${PIN_TOOLCHAIN_VERSION}"
  [[ "$PIN_FORK_TAG" =~ ^ravine-(v[0-9]+\.[0-9]+\.[0-9]+)-r[0-9]+$ && "${BASH_REMATCH[1]}" == "$PIN_UPSTREAM_TAG" ]] ||
    die "$pin_file: BLOOD_FORK_TAG ('$PIN_FORK_TAG') does not match ravine-${PIN_UPSTREAM_TAG}-r<N>"
  [[ "$PIN_FORK_COMMIT" =~ ^[0-9a-f]{40}$ ]] ||
    die "$pin_file has invalid BLOOD_FORK_COMMIT: '$PIN_FORK_COMMIT'"
}

sha256_verify() {
  local expected=$1 file=$2
  [[ "$expected" =~ ^[0-9a-fA-F]{64}$ ]] || die "invalid SHA-256 digest: '$expected'"
  if command -v shasum >/dev/null 2>&1; then
    printf '%s  %s\n' "$expected" "$file" | shasum -a 256 --check --strict - >/dev/null
  elif command -v sha256sum >/dev/null 2>&1; then
    printf '%s  %s\n' "$expected" "$file" | sha256sum --check --strict - >/dev/null
  else
    die "neither shasum nor sha256sum is available to verify SHA-256"
  fi
}

# resolve_binary_path SPEC: resolves SPEC to an absolute executable path, or returns 1.
resolve_binary_path() {
  local spec=$1 found
  [ -n "$spec" ] || return 1
  case "$spec" in
    */*) found=$spec ;;
    *) found="$(command -v "$spec" 2>/dev/null)" || return 1 ;;
  esac
  [ -f "$found" ] && [ -x "$found" ] || return 1
  perl -MCwd=abs_path -e 'my $p = abs_path(shift) // exit 1; print "$p\n"' -- "$found"
}

# verify_blood_binary BIN_PATH: verifies executable, exact pinned version prefix, and sibling license files.
verify_blood_binary() {
  local bin_path=$1 version bin_dir lic
  [ -x "$bin_path" ] && [ ! -d "$bin_path" ] ||
    die "Blood compiler is not executable: $bin_path"
  bin_path="$(resolve_binary_path "$bin_path")" || die "cannot resolve compiler $bin_path"
  version="$("$bin_path" --version 2>&1)" || die "failed to run $bin_path --version"
  case "$version" in
    "blood ${PIN_TOOLCHAIN_VERSION} "*) ;;
    *)
      die "Blood version mismatch at $bin_path: expected prefix 'blood ${PIN_TOOLCHAIN_VERSION} ', got '${version:-<empty>}'"
      ;;
  esac
  bin_dir="$(cd "$(dirname "$bin_path")" && pwd -P)"
  for lic in "${REQUIRED_LICENSES[@]}"; do
    if [ ! -f "$bin_dir/$lic" ] || [ ! -s "$bin_dir/$lic" ]; then
      die "missing or empty Blood license file beside $bin_path: $bin_dir/$lic"
    fi
  done
}

# canonicalize_path PATH: resolves PATH (existing or not) to an absolute physical path without creating it.
canonicalize_path() {
  local p=$1 tail="" base parent
  [ -n "$p" ] || return 1
  case "$p" in
    /*) ;;
    *) p="$PWD/$p" ;;
  esac
  while [ "$p" != "/" ] && [ "${p%/}" != "$p" ]; do
    p=${p%/}
  done
  while [ ! -d "$p" ]; do
    base=$(basename "$p")
    parent=$(dirname "$p")
    if [ "$parent" = "$p" ]; then
      break
    fi
    if [ "$base" = "." ]; then
      p="$parent"
      continue
    fi
    if [ -n "$tail" ]; then
      tail="$base/$tail"
    else
      tail="$base"
    fi
    p="$parent"
  done
  if [ -d "$p" ]; then
    p="$(cd "$p" && pwd -P)"
  fi
  if [ -n "$tail" ]; then
    if [ "$p" = "/" ]; then
      printf '/%s\n' "$tail"
    else
      printf '%s/%s\n' "$p" "$tail"
    fi
  else
    printf '%s\n' "$p"
  fi
}

# acquire_dir_lock LOCK_DIR: acquires an atomic sibling mkdir lock with dead-holder stale recovery.
acquire_dir_lock() {
  local lock_dir=$1 self_pid holder_pid stale_dir waited=0
  self_pid=$$
  [ -w "$(dirname "$lock_dir")" ] || die "cannot write cache directory for $lock_dir"
  while ! mkdir "$lock_dir" 2>/dev/null; do
    if [ ! -d "$lock_dir" ] || [ -L "$lock_dir" ]; then
      # The previous owner may just have removed its lock.
      mkdir "$lock_dir" 2>/dev/null && break
      [ -d "$lock_dir" ] && [ ! -L "$lock_dir" ] || die "cannot create lock $lock_dir"
    fi
    holder_pid=""
    if [ -f "$lock_dir/pid" ]; then
      holder_pid=$(cat "$lock_dir/pid" 2>/dev/null || true)
    fi
    # Give a new writer time to publish its PID. An interrupted mkdir must
    # not block other installers for the full busy-lock timeout.
    if { [[ ! "$holder_pid" =~ ^[1-9][0-9]*$ ]] || ! ps -p "$holder_pid" >/dev/null 2>&1; } &&
        perl -e 'my @st = lstat(shift); exit((@st && -d _ && time - $st[9] >= 2) ? 0 : 1)' "$lock_dir"; then
      stale_dir="${lock_dir}.stale.${self_pid}.${RANDOM}"
      if [ ! -e "$stale_dir" ] && mv "$lock_dir" "$stale_dir" 2>/dev/null; then
        rm -rf "$stale_dir" || die "cannot remove stale lock $stale_dir"
        continue
      fi
    fi
    sleep 0.1
    waited=$((waited + 1))
    if [ "$waited" -ge 1200 ]; then
      die "timed out waiting for lock $lock_dir"
    fi
  done
  if ! printf '%s\n' "$self_pid" >"$lock_dir/pid"; then
    rm -rf "$lock_dir"
    die "cannot record lock owner in $lock_dir"
  fi
}

# Bash 3.2 unwinds function locals before an explicit exit in a subshell.
cleanup_install_on_exit() {
  local quoted
  printf -v quoted ' %q' "$@"
  trap "rm -rf --$quoted" EXIT
}

# place_dir_locked SRC_DIR TARGET_DIR: MUST be called while holding `${TARGET_DIR}.lock`.
# Moves any pre-existing invalid/corrupt TARGET_DIR aside, asserts TARGET_DIR is absent so POSIX
# `mv` can never nest SRC_DIR inside TARGET_DIR, then atomically renames SRC_DIR into TARGET_DIR.
place_dir_locked() {
  local src_dir=$1 target_dir=$2 parent base old_dir=""
  parent="$(dirname "$target_dir")"
  base="$(basename "$target_dir")"
  if [ -e "$target_dir" ] || [ -L "$target_dir" ]; then
    old_dir="$parent/.${base}.old.$$.${RANDOM}"
    mv "$target_dir" "$old_dir" || die "failed to displace invalid cache directory $target_dir"
  fi
  if [ -e "$target_dir" ] || [ -L "$target_dir" ]; then
    [ -n "$old_dir" ] && rm -rf "$old_dir" 2>/dev/null || true
    die "refusing to mv into already-existing directory $target_dir"
  fi
  if ! mv "$src_dir" "$target_dir"; then
    [ -n "$old_dir" ] && rm -rf "$old_dir" 2>/dev/null || true
    die "failed to atomically move $src_dir into $target_dir"
  fi
  if [ -n "$old_dir" ]; then
    rm -rf "$old_dir" 2>/dev/null || true
  fi
}

# install_blood_from_archive CACHE_TARGET: downloads, verifies SHA-256, extracts, and installs
# atomically under a sibling lock without disrupting concurrent readers or nesting directories.
install_blood_from_archive() {
  local target_dir=$1 url=${BLOOD_ARCHIVE_URL:-} sha=${BLOOD_ARCHIVE_SHA256:-}
  local parent lock_dir tmp_root="" archive extract_dir found_blood found_dir cached_archive=""
  [[ "$url" =~ ^https:// ]] || die "BLOOD_ARCHIVE_URL must use https:// (got: '$url')"
  [[ "$sha" =~ ^[0-9a-fA-F]{64}$ ]] || die "BLOOD_ARCHIVE_SHA256 must be a 64-char hex digest"

  parent="$(dirname "$target_dir")"
  mkdir -p "$parent" || die "cannot create cache directory $parent"
  lock_dir="${target_dir}.lock"
  (
    acquire_dir_lock "$lock_dir"
    cleanup_install_on_exit "$lock_dir"
    trap 'exit 130' INT
    trap 'exit 143' TERM

    # Another writer may have completed installation before we acquired the lock; reuse untouched.
    if [ -x "$target_dir/blood" ] && (verify_blood_binary "$target_dir/blood") >/dev/null 2>&1; then
      exit 0
    fi

    tmp_root="$(mktemp -d "$parent/.blood-install.XXXXXX")" || die "cannot create temporary directory under $parent"
    [ -n "$tmp_root" ] && [ -d "$tmp_root" ] || die "invalid temporary directory under $parent"
    cleanup_install_on_exit "$lock_dir" "$tmp_root"
    archive="$tmp_root/blood.archive"
    extract_dir="$tmp_root/extract"
    mkdir -p "$extract_dir" || die "cannot create $extract_dir"

    # Cache the archive, never a previously unpacked executable. Check its digest on every restore.
    if [ -n "${BLOOD_ARCHIVE_CACHE:-}" ]; then
      cached_archive="$BLOOD_ARCHIVE_CACHE/$sha"
    fi
    if [ -f "$cached_archive" ] && [ ! -L "$cached_archive" ] && sha256_verify "$sha" "$cached_archive" 2>/dev/null; then
      archive="$cached_archive"
    else
      curl --fail --silent --show-error --location --globoff --proto '=https' \
        --connect-timeout 15 --max-time 300 -o "$archive" -- "$url" ||
        die "failed to download Blood archive from $url"
      sha256_verify "$sha" "$archive" || die "SHA-256 mismatch for Blood archive $url"
      if [ -n "$cached_archive" ]; then
        mkdir -p "$BLOOD_ARCHIVE_CACHE" || die "cannot create $BLOOD_ARCHIVE_CACHE"
        mv -f "$archive" "$cached_archive" || die "cannot cache Blood archive"
        archive="$cached_archive"
      fi
    fi

    case "$url" in
      *.tar.gz | *.tgz) tar -xzf "$archive" -C "$extract_dir" ;;
      *.tar.xz | *.txz) tar -xJf "$archive" -C "$extract_dir" ;;
      *.zip) unzip -q "$archive" -d "$extract_dir" ;;
      *)
        tar -xf "$archive" -C "$extract_dir" 2>/dev/null ||
          die "unsupported archive format for $url"
        ;;
    esac || die "failed to extract Blood archive from $url"

    found_blood="$(find "$extract_dir" -type f -name blood | head -n 1 || true)"
    [ -n "$found_blood" ] || die "archive from $url contained no 'blood' binary"
    chmod +x "$found_blood" || die "cannot make $found_blood executable"
    verify_blood_binary "$found_blood"
    found_dir="$(cd "$(dirname "$found_blood")" && pwd -P)" || die "cannot resolve compiler directory"

    place_dir_locked "$found_dir" "$target_dir"
    verify_blood_binary "$target_dir/blood"
  )
}

# verify_fork_checkout FORK_DIR: strictly verifies HEAD == PIN_FORK_COMMIT and required UI C/ObjC files.
verify_fork_checkout() {
  local fork_dir=$1 got_head rel changes
  [ -d "$fork_dir" ] || die "Blood fork checkout directory does not exist: $fork_dir"
  git -C "$fork_dir" rev-parse --git-dir >/dev/null 2>&1 ||
    die "Blood fork path is not a git checkout: $fork_dir"
  got_head="$(git -C "$fork_dir" rev-parse HEAD 2>/dev/null || true)"
  if [ "$got_head" != "$PIN_FORK_COMMIT" ]; then
    die "Blood fork commit mismatch in $fork_dir: expected $PIN_FORK_COMMIT ($PIN_FORK_TAG), got ${got_head:-<none>}"
  fi
  changes="$(git -C "$fork_dir" status --porcelain --untracked-files=no)" || die "cannot check Blood fork status in $fork_dir"
  [ -z "$changes" ] || die "Blood fork has tracked changes in $fork_dir"
  for rel in "${REQUIRED_FORK_FILES[@]}"; do
    [ -f "$fork_dir/$rel" ] || die "Blood fork checkout $fork_dir is missing required file: $rel"
  done
}

# fetch_pinned_fork TARGET_DIR REMOTE: shallow-fetches exact PIN_FORK_COMMIT into TARGET_DIR
# atomically under a sibling lock without disrupting concurrent readers or nesting directories.
fetch_pinned_fork() {
  local target_dir=$1 remote=$2 parent lock_dir tmp_dir="" got_head
  parent="$(dirname "$target_dir")"
  mkdir -p "$parent" || die "cannot create cache directory $parent"
  lock_dir="${target_dir}.lock"
  (
    acquire_dir_lock "$lock_dir"
    cleanup_install_on_exit "$lock_dir"
    trap 'exit 130' INT
    trap 'exit 143' TERM

    # Another writer may already have installed a valid checkout; leave it completely untouched.
    if [ -d "$target_dir" ] && (verify_fork_checkout "$target_dir") >/dev/null 2>&1; then
      exit 0
    fi

    tmp_dir="$(mktemp -d "$parent/.blood-fork-fetch.XXXXXX")" || die "cannot create temporary directory under $parent"
    [ -n "$tmp_dir" ] && [ -d "$tmp_dir" ] || die "invalid temporary directory under $parent"
    cleanup_install_on_exit "$lock_dir" "$tmp_dir"

    git init -q "$tmp_dir" || die "failed to initialize temporary checkout"
    git -C "$tmp_dir" remote add origin "$remote" || die "failed to configure fork remote"

    if git -C "$tmp_dir" fetch -q --depth 1 --no-tags origin "$PIN_FORK_COMMIT" 2>/dev/null; then
      :
    elif git -C "$tmp_dir" fetch -q --depth 1 origin "refs/tags/${PIN_FORK_TAG}:refs/tags/${PIN_FORK_TAG}" 2>/dev/null; then
      :
    elif [ -d "$remote" ] && git -C "$tmp_dir" fetch -q --no-tags "$remote" "$PIN_FORK_COMMIT" 2>/dev/null; then
      :
    else
      die "failed to fetch pinned commit $PIN_FORK_COMMIT ($PIN_FORK_TAG) from $remote"
    fi

    git -C "$tmp_dir" checkout -q --detach "$PIN_FORK_COMMIT" ||
      die "fetched remote $remote did not contain commit $PIN_FORK_COMMIT"
    got_head="$(git -C "$tmp_dir" rev-parse HEAD 2>/dev/null || true)"
    [ "$got_head" = "$PIN_FORK_COMMIT" ] ||
      die "fetched fork HEAD mismatch: expected $PIN_FORK_COMMIT, got ${got_head:-<none>}"
    verify_fork_checkout "$tmp_dir"

    place_dir_locked "$tmp_dir" "$target_dir"
    verify_fork_checkout "$target_dir"
  )
}

# ensure_compiler VERIFY_ONLY EXPLICIT_BLOOD CACHE_ROOT: resolves & verifies Blood compiler, printing its canonical path.
ensure_compiler() {
  local verify_only=$1 explicit_blood=$2 cache_root=$3
  local cached_dir="$cache_root/blood-${PIN_TOOLCHAIN_VERSION}"
  local cached_bin="$cached_dir/blood"
  local resolved=""

  if [ -n "$explicit_blood" ]; then
    resolved="$(resolve_binary_path "$explicit_blood")" ||
      die "Blood compiler not found or not executable at '$explicit_blood' (expected Blood ${PIN_TOOLCHAIN_VERSION})"
    verify_blood_binary "$resolved"
    printf '%s\n' "$resolved"
    return 0
  fi

  if [ -e "$cached_dir" ] || [ -L "$cached_dir" ]; then
    if [ "$verify_only" -eq 1 ] || (verify_blood_binary "$cached_bin") >/dev/null 2>&1; then
      if [ "$verify_only" -eq 1 ]; then verify_blood_binary "$cached_bin"; fi
      resolve_binary_path "$cached_bin" || return 1
      return 0
    fi
    if [ -n "${BLOOD_ARCHIVE_URL:-}" ]; then
      install_blood_from_archive "$cached_dir" || return 1
      resolve_binary_path "$cached_bin" || return 1
      return 0
    fi
  fi

  if resolved="$(resolve_binary_path blood)"; then
    verify_blood_binary "$resolved"
    printf '%s\n' "$resolved"
    return 0
  fi

  if [ -n "$worktrees" ] && resolved="$(resolve_binary_path "$worktrees/toolchain/blood-$PIN_TOOLCHAIN_VERSION/blood")"; then
    verify_blood_binary "$resolved"
    printf '%s\n' "$resolved"
    return 0
  fi

  if [ "$verify_only" -eq 0 ] && [ -n "${BLOOD_ARCHIVE_URL:-}" ]; then
    install_blood_from_archive "$cached_dir" || return 1
    resolved="$(resolve_binary_path "$cached_bin")" ||
      die "Blood compiler missing after archive install: $cached_bin"
    printf '%s\n' "$resolved"
    return 0
  fi

  if [ "$if_installed" -eq 1 ]; then return 0; fi
  die "Blood ${PIN_TOOLCHAIN_VERSION} compiler not found; set BLOOD=/path/to/blood, put blood ${PIN_TOOLCHAIN_VERSION} on PATH, populate $cached_dir, or set BLOOD_ARCHIVE_URL + BLOOD_ARCHIVE_SHA256"
}

# ensure_fork VERIFY_ONLY EXPLICIT_FORK_DIR FORK_REMOTE CACHE_ROOT: verifies or fetches pinned fork checkout.
ensure_fork() {
  local verify_only=$1 explicit_fork_dir=$2 fork_remote=$3 cache_root=$4
  local cached_fork="$cache_root/blood-fork-${PIN_FORK_COMMIT}"

  if [ -n "$explicit_fork_dir" ]; then
    explicit_fork_dir="$(canonicalize_path "$explicit_fork_dir")"
    if [ "$verify_only" -eq 1 ] || [ -e "$explicit_fork_dir" ] || [ -L "$explicit_fork_dir" ]; then
      verify_fork_checkout "$explicit_fork_dir"
      printf '%s\n' "$(cd "$explicit_fork_dir" && pwd -P)"
      return 0
    fi
    fetch_pinned_fork "$explicit_fork_dir" "$fork_remote" || return 1
    printf '%s\n' "$(cd "$explicit_fork_dir" && pwd -P)"
    return 0
  fi

  if [ -e "$cached_fork" ] || [ -L "$cached_fork" ]; then
    if [ "$verify_only" -eq 1 ]; then
      verify_fork_checkout "$cached_fork"
      printf '%s\n' "$(cd "$cached_fork" && pwd -P)"
      return 0
    fi
    if (verify_fork_checkout "$cached_fork") >/dev/null 2>&1; then
      printf '%s\n' "$(cd "$cached_fork" && pwd -P)"
      return 0
    fi
  elif [ -n "$worktrees" ] && [ -d "$worktrees/blood-fork" ]; then
    local checkout="$worktrees/blood-fork"
    if [ "$verify_only" -eq 1 ] || (verify_fork_checkout "$checkout") >/dev/null 2>&1; then
      verify_fork_checkout "$checkout"
      (cd "$checkout" && pwd -P)
      return 0
    fi
    # A developer may be working ahead of the pin. Fetch that object into a separate checkout
    # so native shims also see the pinned headers, without changing the developer's worktree.
    if git -C "$checkout" cat-file -e "$PIN_FORK_COMMIT^{commit}" 2>/dev/null; then
      fork_remote="$checkout"
    fi
  elif [ "$verify_only" -eq 1 ]; then
    die "Blood fork checkout missing at $cached_fork (run tools/ci/install-blood.sh --fork-only or set BLOOD_FORK_SRC)"
  fi

  fetch_pinned_fork "$cached_fork" "$fork_remote" || return 1
  printf '%s\n' "$(cd "$cached_fork" && pwd -P)"
}

# Both the standard library and the locked packages come from Git objects at the pin.
# Never reuse a caller's store or package receipts from another checkout.
prepare_packages() (
  local work=$1 blood=$2 fork=$3 mirror
  export BLOOD_DAEMON=0 BLOOD_STD_STORE=0 BLOOD_PKG_CACHE="$work/pkg-cache"
  unset BLOOD_DB
  mkdir "$work/std-src" "$work/pkg-cache"
  git -C "$fork" archive "$PIN_FORK_COMMIT" std package.blood | tar -x -C "$work/std-src"
  printf 'Workspace { members: ["std"] }\n' >"$work/std-src/workspace.blood"
  (cd "$work/std-src" && "$blood" --db "$work/std-db" build --std-store "$work/std-store")
  [ -s "$work/std-store/sysroot.k2" ] || die "failed to seal std-store from $fork ($PIN_FORK_COMMIT)"
  export BLOOD_STD_STORE="$work/std-store"

  # Blood keys the bare mirror by the repository URL in package.lock.
  [ "$PIN_FORK_REPO" = "amontlabs/blood" ] || die "unknown Blood package mirror key for $PIN_FORK_REPO"
  mirror="$BLOOD_PKG_CACHE/git/eaaefa0061e05090a4a10290019013a1621ffbc69f98b12605c83dfe35514186.git"
  mkdir -p "$BLOOD_PKG_CACHE/git"
  git clone --bare --quiet -- "$fork" "$mirror"
  git -C "$mirror" remote set-url origin "https://github.com/$PIN_FORK_REPO.git"
  (cd "$ROOT/ui-blood" && "$blood" pkg fetch --offline >/dev/null)
)

# run_self_test: hermetic verification of PIN parsing, compiler version/license checks, and fork pin checks.
run_self_test() {
  (
    unset BLOOD BLOOD_FORK_SRC BLOOD_FORK_URL BLOOD_ARCHIVE_URL BLOOD_ARCHIVE_SHA256 BLOOD_ARCHIVE_CACHE RUNNER_TOOL_CACHE GITHUB_PATH GITHUB_ENV
    local tmp_root tmp_q repo_dir good_commit bad_commit pin_good cache_dir
    tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/ravine-install-blood-selftest.XXXXXX")"
    tmp_root="$(cd "$tmp_root" && pwd -P)"
    tmp_q="$(printf '%q' "$tmp_root")"
    trap "rm -rf $tmp_q" EXIT
    trap "rm -rf $tmp_q; exit 130" INT
    trap "rm -rf $tmp_q; exit 143" TERM

  assert_fail() {
    local label=$1
    shift
    if "$@" >/dev/null 2>&1; then
      echo "self-test FAIL: expected failure for: $label" >&2
      exit 1
    fi
  }

  # 1. Create a local fake Blood fork repository with two commits and a tag on the first.
  repo_dir="$tmp_root/remote-fork"
  mkdir -p "$repo_dir/pkg/ui/mac"
  for rel in "${REQUIRED_FORK_FILES[@]}"; do
    printf '// stub %s\n' "$rel" >"$repo_dir/$rel"
  done
  git -C "$repo_dir" init -q -b main
  git -C "$repo_dir" config user.name "Test"
  git -C "$repo_dir" config user.email "test@example.com"
  git -C "$repo_dir" add -A
  git -C "$repo_dir" commit -q -m "feat: pinned fork commit"
  good_commit="$(git -C "$repo_dir" rev-parse HEAD)"
  git -C "$repo_dir" tag -a "ravine-v0.0.22-r9" -m "pinned"
  printf '// second commit\n' >>"$repo_dir/pkg/ui/ui_clips.h"
  git -C "$repo_dir" add -A
  git -C "$repo_dir" commit -q -m "feat: newer unpinned commit"
  bad_commit="$(git -C "$repo_dir" rev-parse HEAD)"

  pin_good="$tmp_root/PIN.good"
  cat >"$pin_good" <<EOF
BLOOD_TOOLCHAIN_VERSION=0.0.22
BLOOD_FORK_REPO=amontlabs/blood
BLOOD_UPSTREAM_TAG=v0.0.22
BLOOD_FORK_TAG=ravine-v0.0.22-r9
BLOOD_FORK_COMMIT=$good_commit
EOF

  # 2. Fake Blood compiler binaries (good, wrong version, prefix-collision version, missing license).
  make_fake_blood() {
    local dir=$1 ver=$2 skip_lic=${3:-} lic
    mkdir -p "$dir"
    cat >"$dir/blood" <<EOF
#!/usr/bin/env sh
if [ "\${1:-}" = "--version" ]; then
  printf '%s\n' "$ver"
  exit 0
fi
exit 0
EOF
    chmod +x "$dir/blood"
    for lic in "${REQUIRED_LICENSES[@]}"; do
      [ "$lic" = "$skip_lic" ] && continue
      printf 'license %s\n' "$lic" >"$dir/$lic"
    done
  }

  make_fake_blood "$tmp_root/tc-good" "blood 0.0.22 (#deadbeef, store vintage #cafebabe)"
  make_fake_blood "$tmp_root/tc-wrong-ver" "blood 0.0.21 (#deadbeef, store vintage #cafebabe)"
  make_fake_blood "$tmp_root/tc-prefix-collide" "blood 0.0.220 (#deadbeef, store vintage #cafebabe)"
  make_fake_blood "$tmp_root/tc-no-license" "blood 0.0.22 (#deadbeef, store vintage #cafebabe)" "LICENSE"
  make_fake_blood "$tmp_root/tc-no-notices" "blood 0.0.22 (#deadbeef, store vintage #cafebabe)" "THIRD-PARTY-NOTICES.md"
  make_fake_blood "$tmp_root/tc-no-unicode" "blood 0.0.22 (#deadbeef, store vintage #cafebabe)" "UNICODE-LICENSE.txt"

  cache_dir="$tmp_root/cache"

  # 3. Malformed PIN rejections.
  sed 's/0.0.22/not-semver/' "$pin_good" >"$tmp_root/PIN.bad-ver"
  assert_fail "bad BLOOD_TOOLCHAIN_VERSION" bash "$SCRIPT_PATH" --verify --pin "$tmp_root/PIN.bad-ver" --blood "$tmp_root/tc-good/blood"

  sed 's/BLOOD_FORK_COMMIT=.*/BLOOD_FORK_COMMIT=1234/' "$pin_good" >"$tmp_root/PIN.bad-commit"
  assert_fail "short BLOOD_FORK_COMMIT" bash "$SCRIPT_PATH" --verify --pin "$tmp_root/PIN.bad-commit" --blood "$tmp_root/tc-good/blood"

  sed 's/ravine-v0.0.22-r9/ravine-v0.0.21-r9/' "$pin_good" >"$tmp_root/PIN.bad-tag"
  assert_fail "mismatched BLOOD_FORK_TAG" bash "$SCRIPT_PATH" --verify --pin "$tmp_root/PIN.bad-tag" --blood "$tmp_root/tc-good/blood"

  { cat "$pin_good"; echo "BLOOD_FORK_COMMIT=$good_commit"; } >"$tmp_root/PIN.dup"
  assert_fail "duplicate BLOOD_FORK_COMMIT key" bash "$SCRIPT_PATH" --verify --pin "$tmp_root/PIN.dup" --blood "$tmp_root/tc-good/blood"

  # 4. Compiler version & sibling license checks.
  bash "$SCRIPT_PATH" --verify --pin "$pin_good" --blood "$tmp_root/tc-good/blood" --cache-dir "$cache_dir" >/dev/null
  assert_fail "wrong Blood version" bash "$SCRIPT_PATH" --verify --pin "$pin_good" --blood "$tmp_root/tc-wrong-ver/blood" --cache-dir "$cache_dir"
  assert_fail "prefix-colliding Blood version 0.0.220" bash "$SCRIPT_PATH" --verify --pin "$pin_good" --blood "$tmp_root/tc-prefix-collide/blood" --cache-dir "$cache_dir"
  assert_fail "missing LICENSE" bash "$SCRIPT_PATH" --verify --pin "$pin_good" --blood "$tmp_root/tc-no-license/blood" --cache-dir "$cache_dir"
  assert_fail "missing THIRD-PARTY-NOTICES.md" bash "$SCRIPT_PATH" --verify --pin "$pin_good" --blood "$tmp_root/tc-no-notices/blood" --cache-dir "$cache_dir"
  assert_fail "missing UNICODE-LICENSE.txt" bash "$SCRIPT_PATH" --verify --pin "$pin_good" --blood "$tmp_root/tc-no-unicode/blood" --cache-dir "$cache_dir"
  assert_fail "missing compiler path" bash "$SCRIPT_PATH" --verify --pin "$pin_good" --blood "$tmp_root/nope/blood" --cache-dir "$cache_dir"

  # 5. Fork shallow fetch + deterministic cache + mismatch rejection.
  local fetched_fork
  fetched_fork="$(bash "$SCRIPT_PATH" --fork-only --pin "$pin_good" --fork-remote "$repo_dir" --cache-dir "$cache_dir" --print-fork)"
  [ "$fetched_fork" = "$cache_dir/blood-fork-${good_commit}" ] || {
    echo "self-test FAIL: unexpected fork path '$fetched_fork'" >&2
    exit 1
  }
  [ "$(git -C "$fetched_fork" rev-parse HEAD)" = "$good_commit" ] || {
    echo "self-test FAIL: fetched fork HEAD did not equal $good_commit" >&2
    exit 1
  }
  # Second call hits cache without remote even existing.
  bash "$SCRIPT_PATH" --verify --fork-only --pin "$pin_good" --cache-dir "$cache_dir" >/dev/null
  # Remote checkout sitting on newer unpinned commit MUST be rejected.
  assert_fail "fork commit mismatch ($bad_commit != $good_commit)" \
    bash "$SCRIPT_PATH" --verify --fork-only --pin "$pin_good" --fork-dir "$repo_dir" --cache-dir "$cache_dir"
  # Full verify with good compiler + good cached fork passes.
  bash "$SCRIPT_PATH" --verify --require-fork --pin "$pin_good" --blood "$tmp_root/tc-good/blood" --fork-dir "$fetched_fork" --cache-dir "$cache_dir" >/dev/null

  echo "install-blood.sh --self-test: ok (pin parsing, version boundary, 3 sibling licenses, shallow fork fetch & mismatch rejection)"
  )
}

main() {
  local verify_only=0 fork_only=0 compiler_only=0 require_fork=0 self_test=0
  local print_blood=0 print_fork=0 explicit_cache=0 if_installed=0
  local common_dir worktrees="" prepare_dir=""
  local pin_path="$ROOT/ui-blood/PIN"
  local blood_opt="${BLOOD:-}"
  local fork_dir_opt="${BLOOD_FORK_SRC:-}"
  local fork_remote_opt="${BLOOD_FORK_URL:-}"
  local cache_root="${RUNNER_TOOL_CACHE:-$HOME/.cache/ravine-tools}"

  while [ $# -gt 0 ]; do
    case "$1" in
      --verify) verify_only=1; shift ;;
      --fork-only) fork_only=1; shift ;;
      --compiler-only) compiler_only=1; shift ;;
      --require-fork) require_fork=1; shift ;;
      --if-installed) if_installed=1; shift ;;
      --self-test) self_test=1; shift ;;
      --print-blood) print_blood=1; shift ;;
      --print-fork) print_fork=1; shift ;;
      --prepare)
        [ $# -ge 2 ] && [ -n "$2" ] || usage
        prepare_dir=$2; require_fork=1; shift 2 ;;
      --pin)
        [ $# -ge 2 ] || usage
        pin_path=$2; shift 2 ;;
      --blood)
        [ $# -ge 2 ] || usage
        blood_opt=$2; shift 2 ;;
      --fork-dir)
        [ $# -ge 2 ] || usage
        fork_dir_opt=$2; shift 2 ;;
      --fork-remote)
        [ $# -ge 2 ] || usage
        fork_remote_opt=$2; shift 2 ;;
      --cache-dir)
        [ $# -ge 2 ] || usage
        cache_root=$2; explicit_cache=1; shift 2 ;;
      -h | --help) usage ;;
      *) echo "install-blood.sh: unknown option: $1" >&2; usage ;;
    esac
  done

  if [ "$self_test" -eq 1 ]; then
    run_self_test
    return 0
  fi

  if [ "$fork_only" -eq 1 ] && [ "$compiler_only" -eq 1 ]; then
    die "--fork-only and --compiler-only cannot be combined"
  fi
  if [ "$print_blood" -eq 1 ] && [ "$print_fork" -eq 1 ]; then
    die "--print-blood and --print-fork cannot be combined"
  fi

  if [ "$if_installed" -eq 1 ] && { [ "$verify_only" -ne 1 ] || [ "$compiler_only" -ne 1 ]; }; then
    die "--if-installed requires --verify --compiler-only"
  fi
  if [ -n "$prepare_dir" ] && [ "$((fork_only + compiler_only))" -ne 0 ]; then
    die "--prepare requires both the compiler and fork"
  fi
  read_pin_file "$pin_path"
  if [ "$explicit_cache" -eq 0 ] && [ "$pin_path" = "$ROOT/ui-blood/PIN" ] &&
      common_dir=$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null); then
    worktrees="$(dirname "$common_dir")/.worktrees"
  fi
  cache_root="$(canonicalize_path "$cache_root")"
  if [ -z "$fork_remote_opt" ]; then
    fork_remote_opt="https://github.com/${PIN_FORK_REPO}.git"
  fi

  local resolved_blood="" resolved_fork=""
  if [ "$fork_only" -eq 0 ]; then
    resolved_blood="$(ensure_compiler "$verify_only" "$blood_opt" "$cache_root")"
    if [ "$if_installed" -eq 1 ] && [ -z "$resolved_blood" ]; then return 0; fi
  fi

  if [ "$compiler_only" -eq 0 ]; then
    if [ "$verify_only" -eq 1 ] && [ "$fork_only" -eq 0 ] && [ "$require_fork" -eq 0 ] && [ "$print_fork" -eq 0 ] && [ -z "$fork_dir_opt" ]; then
      # In `--verify` without explicit fork request, still validate cached fork if present so corruption never slips by.
      if [ -e "$cache_root/blood-fork-${PIN_FORK_COMMIT}" ] || [ -L "$cache_root/blood-fork-${PIN_FORK_COMMIT}" ] || { [ -n "$worktrees" ] && [ -d "$worktrees/blood-fork" ]; }; then
        resolved_fork="$(ensure_fork 1 "" "$fork_remote_opt" "$cache_root")"
      fi
    else
      resolved_fork="$(ensure_fork "$verify_only" "$fork_dir_opt" "$fork_remote_opt" "$cache_root")"
    fi
  fi

  if [ -n "$prepare_dir" ]; then
    prepare_packages "$(canonicalize_path "$prepare_dir")" "$resolved_blood" "$resolved_fork" >&2
  fi

  if [ "$print_blood" -eq 1 ]; then
    [ -n "$resolved_blood" ] || die "--print-blood requires compiler verification"
    printf '%s\n' "$resolved_blood"
    return 0
  fi
  if [ "$print_fork" -eq 1 ]; then
    [ -n "$resolved_fork" ] || die "--print-fork requires fork verification or fetch"
    printf '%s\n' "$resolved_fork"
    return 0
  fi

  if [ -n "${GITHUB_PATH:-}" ] && [ -n "$resolved_blood" ]; then
    dirname "$resolved_blood" >> "$GITHUB_PATH"
  fi
  if [ -n "${GITHUB_ENV:-}" ]; then
    [ -n "$resolved_blood" ] && printf 'BLOOD=%s\n' "$resolved_blood" >> "$GITHUB_ENV"
    [ -n "$resolved_fork" ] && printf 'BLOOD_FORK_SRC=%s\n' "$resolved_fork" >> "$GITHUB_ENV"
  fi

  if [ -n "$resolved_blood" ]; then
    echo "blood compiler: ok ($resolved_blood, Blood ${PIN_TOOLCHAIN_VERSION})"
  fi
  if [ -n "$resolved_fork" ]; then
    echo "blood fork: ok ($resolved_fork, ${PIN_FORK_TAG} @ ${PIN_FORK_COMMIT})"
  fi
}

main "$@"
