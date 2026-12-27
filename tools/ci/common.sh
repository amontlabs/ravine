# Sourced by check.sh. CI and the merge gate call check.sh, and it runs the same
# way on a developer machine.

set -uo pipefail

CI_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$CI_DIR/../.." && pwd)

failed=()

# A variable that narrows what a test runs, or has it write what it should compare, turns a check
# into a pass that checked less (`every-check-runs`): the checks run with none of them.
unset RAVINE_OOM_STEPS RAVINE_WRITE_FIXTURES RAVINE_WRITE_RECORD_FIXTURE

# step NAME COMMAND...: runs one check; a failure is recorded and the later
# checks still run.
step() {
  local name=$1
  shift
  local started=$SECONDS
  echo "== $name: $*"
  if "$@"; then
    echo "== $name: ok ($((SECONDS - started)) s)"
  else
    echo "== $name: FAILED ($((SECONDS - started)) s)" >&2
    failed+=("$name")
  fi
}

# finish: prints the failed checks and exits non-zero when there is one.
finish() {
  if [ "${#failed[@]}" -gt 0 ]; then
    echo "failed: ${failed[*]}" >&2
    exit 1
  fi
  echo "all checks passed"
}

die() {
  echo "error: $*" >&2
  exit 2
}

# apfs_clone_dir SRC DST: clones directory SRC to nonexistent path DST via APFS copy-on-write on
# macOS. Prefers the single-syscall clonefile(2) directory clone (~0.1s for node_modules) over
# `cp -Rc` (which walks every file in userspace), falling back to `cp -Rc` if python3 is absent.
apfs_clone_dir() {
  local src=$1 dst=$2
  if command -v python3 >/dev/null 2>&1 && python3 -c '
import ctypes, os, sys
libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
rc = libc.clonefile(os.fsencode(sys.argv[1]), os.fsencode(sys.argv[2]), 0x0002)
sys.exit(0 if rc == 0 else 1)
' "$src" "$dst" 2>/dev/null; then
    return 0
  fi
  rm -rf "$dst" 2>/dev/null || true
  cp -Rc "$src" "$dst" 2>/dev/null
}

# npm_hidden_lock_matches LOCK_FILE HIDDEN_LOCK_FILE: returns 0 iff HIDDEN_LOCK_FILE
# (`node_modules/.package-lock.json`) matches LOCK_FILE (`package-lock.json`). Checks byte equality
# first, then validates npm's v3 hidden lockfile semantics (matching root metadata, no extra or
# drifted installed packages, and every non-optional locked package present with identical version,
# resolved URL, integrity, and link flag).
npm_hidden_lock_matches() {
  local lock_file=$1 hidden_file=$2
  [ -s "$lock_file" ] && [ -s "$hidden_file" ] || return 1
  cmp -s "$lock_file" "$hidden_file" && return 0
  command -v node >/dev/null 2>&1 || return 1
  node -e '
    const fs = require("node:fs");
    const lock = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
    const hidden = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
    if (!lock || typeof lock !== "object" || !hidden || typeof hidden !== "object") process.exit(1);
    if (!lock.packages || typeof lock.packages !== "object" || !hidden.packages || typeof hidden.packages !== "object") process.exit(1);
    if (lock.name !== hidden.name || lock.version !== hidden.version || lock.lockfileVersion !== hidden.lockfileVersion) process.exit(1);
    const samePkg = (a, b) =>
      a && b &&
      a.version === b.version &&
      a.resolved === b.resolved &&
      a.integrity === b.integrity &&
      Boolean(a.link) === Boolean(b.link);
    for (const [k, v] of Object.entries(hidden.packages)) {
      if (k === "") continue;
      if (!Object.prototype.hasOwnProperty.call(lock.packages, k)) process.exit(1);
      if (!samePkg(lock.packages[k], v)) process.exit(1);
    }
    for (const [k, v] of Object.entries(lock.packages)) {
      if (k === "" || v.optional) continue;
      if (!Object.prototype.hasOwnProperty.call(hidden.packages, k)) process.exit(1);
      if (!samePkg(v, hidden.packages[k])) process.exit(1);
    }
  ' "$lock_file" "$hidden_file" 2>/dev/null
}

# npm_deps DIR: installs DIR's npm dependencies when they are missing or older
# than its package-lock.json. Serializes concurrent installs per DIR via a mkdir lock so
# node_modules can never be nested or corrupted. On macOS linked worktrees whose package.json and
# package-lock.json match the main checkout's verified up-to-date install, APFS copy-on-write
# clones node_modules into a temp dir and swaps it in (<0.5s), falling back seamlessly to `npm ci`
# on any mismatch or error.
npm_deps() {
  local dir=$1
  if [ -d "$dir/.npm_deps.lock" ] \
    || [ ! -s "$dir/node_modules/.package-lock.json" ] \
    || [ "$dir/package-lock.json" -nt "$dir/node_modules/.package-lock.json" ]; then
    [ -d "$dir" ] || return 1
    (
      trap - EXIT INT TERM
      local lock_dir="$dir/.npm_deps.lock" lock_dir_q tmp_nm="" tmp_nm_q=""
      local self_pid holder_pid stale_dir waited=0
      self_pid=$(sh -c 'echo $PPID')
      while ! mkdir "$lock_dir" 2>/dev/null; do
        holder_pid=""
        if [ -f "$lock_dir/pid" ]; then
          holder_pid=$(cat "$lock_dir/pid" 2>/dev/null || true)
        fi
        case "$holder_pid" in
          '' | *[!0-9]*)
            if perl -e 'my @st = lstat(shift); exit((@st && -d _ && (time - $st[9]) > 600) ? 0 : 1)' "$lock_dir" 2>/dev/null; then
              stale_dir="$lock_dir.stale.$$.$RANDOM"
              if [ ! -e "$stale_dir" ] && mv "$lock_dir" "$stale_dir" 2>/dev/null; then
                rm -rf "$stale_dir" 2>/dev/null || true
                continue
              fi
            fi
            ;;
          *)
            if ! ps -p "$holder_pid" >/dev/null 2>&1 \
              && perl -e 'my @st = lstat(shift); exit((@st && -d _ && (time - $st[9]) >= 2) ? 0 : 1)' "$lock_dir" 2>/dev/null; then
              stale_dir="$lock_dir.stale.$$.$RANDOM"
              if [ ! -e "$stale_dir" ] && mv "$lock_dir" "$stale_dir" 2>/dev/null; then
                rm -rf "$stale_dir" 2>/dev/null || true
                continue
              fi
            fi
            ;;
        esac
        sleep 0.1
        waited=$((waited + 1))
        if [ "$waited" -ge 6000 ]; then
          echo "npm_deps: timed out waiting for lock $lock_dir" >&2
          exit 1
        fi
      done
      printf '%s\n' "$self_pid" >"$lock_dir/pid" 2>/dev/null || true
      lock_dir_q=$(printf '%q' "$lock_dir")
      trap "rm -rf $lock_dir_q 2>/dev/null || true" EXIT
      trap "rm -rf $lock_dir_q 2>/dev/null || true; exit 130" INT
      trap "rm -rf $lock_dir_q 2>/dev/null || true; exit 143" TERM

      # Re-check freshness under the lock: a concurrent caller may have just completed install.
      if [ -s "$dir/node_modules/.package-lock.json" ] \
        && [ ! "$dir/package-lock.json" -nt "$dir/node_modules/.package-lock.json" ]; then
        exit 0
      fi

      if [ "$(uname -s)" = "Darwin" ] \
        && [ -s "$dir/package-lock.json" ] \
        && [ -s "$dir/package.json" ]; then
        local dir_abs worktree_top common_dir main_top rel main_dir
        dir_abs=$(cd "$dir" 2>/dev/null && pwd -P) || dir_abs=""
        worktree_top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null || true)
        common_dir=$(git -C "$dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)
        if [ -n "$dir_abs" ] && [ -n "$worktree_top" ] && [ -n "$common_dir" ] \
          && [ "$(basename "$common_dir")" = ".git" ]; then
          worktree_top=$(cd "$worktree_top" 2>/dev/null && pwd -P) || worktree_top=""
          main_top=$(dirname "$common_dir")
          main_top=$(cd "$main_top" 2>/dev/null && pwd -P) || main_top=""
          if [ -n "$worktree_top" ] && [ -n "$main_top" ] && [ "$worktree_top" != "$main_top" ]; then
            main_dir=""
            if [ "$dir_abs" = "$worktree_top" ]; then
              main_dir="$main_top"
            else
              case "$dir_abs" in
                "$worktree_top"/*)
                  rel=${dir_abs#"$worktree_top"/}
                  main_dir="$main_top/$rel"
                  ;;
              esac
            fi
            if [ -n "$main_dir" ] \
              && [ ! -L "$main_dir/node_modules" ] \
              && [ -d "$main_dir/node_modules" ] \
              && [ -s "$main_dir/node_modules/.package-lock.json" ] \
              && [ -s "$main_dir/package-lock.json" ] \
              && [ -s "$main_dir/package.json" ] \
              && [ ! "$main_dir/package-lock.json" -nt "$main_dir/node_modules/.package-lock.json" ] \
              && cmp -s "$dir/package.json" "$main_dir/package.json" \
              && cmp -s "$dir/package-lock.json" "$main_dir/package-lock.json" \
              && npm_hidden_lock_matches "$dir/package-lock.json" "$main_dir/node_modules/.package-lock.json"; then
              tmp_nm=$(mktemp -d "$dir/.node_modules.clone.XXXXXX" 2>/dev/null || true)
              if [ -n "$tmp_nm" ]; then
                tmp_nm_q=$(printf '%q' "$tmp_nm")
                trap "rm -rf $tmp_nm_q $lock_dir_q 2>/dev/null || true" EXIT
                trap "rm -rf $tmp_nm_q $lock_dir_q 2>/dev/null || true; exit 130" INT
                trap "rm -rf $tmp_nm_q $lock_dir_q 2>/dev/null || true; exit 143" TERM
                if apfs_clone_dir "$main_dir/node_modules" "$tmp_nm/node_modules" \
                  && [ -s "$tmp_nm/node_modules/.package-lock.json" ]; then
                  touch "$tmp_nm/node_modules/.package-lock.json" 2>/dev/null || true
                  if [ -e "$dir/node_modules" ] || [ -L "$dir/node_modules" ]; then
                    if ! mv "$dir/node_modules" "$tmp_nm/old_node_modules" 2>/dev/null; then
                      rm -rf "$dir/node_modules" 2>/dev/null || true
                    fi
                  fi
                  if [ ! -e "$dir/node_modules" ] && [ ! -L "$dir/node_modules" ] \
                    && mv "$tmp_nm/node_modules" "$dir/node_modules" 2>/dev/null; then
                    rm -rf "$tmp_nm" 2>/dev/null || true
                    exit 0
                  fi
                  if [ -e "$tmp_nm/old_node_modules" ] && [ ! -e "$dir/node_modules" ] && [ ! -L "$dir/node_modules" ]; then
                    mv "$tmp_nm/old_node_modules" "$dir/node_modules" 2>/dev/null || true
                  fi
                fi
                rm -rf "$tmp_nm" 2>/dev/null || true
              fi
            fi
          fi
        fi
      fi
      (cd "$dir" && npm ci)
    )
  fi
}

# Background jobs and temporary directories owned by the main gate shell, cleaned up on
# EXIT/INT/TERM before the RAM disk is unmounted.
RAVINE_BG_PIDS=()
RAVINE_TEMP_DIRS=()
RAVINE_READY_FILE=
RAVINE_IN_BG_WORKER=0
RAVINE_RAMDISK_DEV=
RAVINE_RAMDISK_CONTAINER=
RAVINE_RAMDISK_MNT=

# descendants_of PID: prints every descendant PID of PID from a single ps snapshot.
descendants_of() {
  local root=$1
  ps -axo pid=,ppid= 2>/dev/null | awk -v root="$root" '
    {
      p = $1 + 0; pp = $2 + 0
      children[pp] = children[pp] " " p
    }
    function walk(id,    arr, n, i, c) {
      n = split(children[id], arr, " ")
      for (i = 1; i <= n; i++) {
        c = arr[i]
        if (c != "") {
          walk(c)
          print c
        }
      }
    }
    END { walk(root + 0) }
  '
}

# stop_bg_jobs: terminates every tracked background job's process group and full descendant tree,
# waits for them to exit (escalating to SIGKILL after 2 s), and reaps direct children.
stop_bg_jobs() {
  [ "${#RAVINE_BG_PIDS[@]}" -gt 0 ] || return 0
  local pid d all_pids=() alive=() next_alive=() tries=0 any_alive use_pgid=1
  [ "${RAVINE_IN_BG_WORKER:-0}" = "1" ] && use_pgid=0
  for pid in "${RAVINE_BG_PIDS[@]}"; do
    all_pids+=("$pid")
    while IFS= read -r d; do
      [ -n "$d" ] && all_pids+=("$d")
    done < <(descendants_of "$pid")
    if [ "$use_pgid" -eq 1 ]; then
      kill -TERM -- "-$pid" 2>/dev/null || true
    fi
  done
  if [ "${#all_pids[@]}" -gt 0 ]; then
    kill -TERM "${all_pids[@]}" 2>/dev/null || true
    alive=("${all_pids[@]}")
  fi
  while [ "$tries" -lt 20 ]; do
    any_alive=0
    next_alive=()
    if [ "${#alive[@]}" -gt 0 ]; then
      for pid in "${alive[@]}"; do
        if kill -0 "$pid" 2>/dev/null; then
          next_alive+=("$pid")
          any_alive=1
        fi
      done
    fi
    if [ "${#next_alive[@]}" -gt 0 ]; then
      alive=("${next_alive[@]}")
    else
      alive=()
    fi
    if [ "$use_pgid" -eq 1 ]; then
      for pid in "${RAVINE_BG_PIDS[@]}"; do
        if kill -0 -- "-$pid" 2>/dev/null; then
          any_alive=1
          # If the leader exited while members of its process group remain (e.g. spawned inside a
          # TERM handler), signal the group again so late children exit promptly.
          if ! kill -0 "$pid" 2>/dev/null; then
            kill -TERM -- "-$pid" 2>/dev/null || true
          fi
        fi
      done
    fi
    [ "$any_alive" -eq 0 ] && break
    sleep 0.1
    tries=$((tries + 1))
  done
  for pid in "${RAVINE_BG_PIDS[@]}"; do
    if [ "$use_pgid" -eq 1 ] && kill -0 -- "-$pid" 2>/dev/null; then
      kill -KILL -- "-$pid" 2>/dev/null || true
    fi
    while IFS= read -r d; do
      [ -n "$d" ] && kill -0 "$d" 2>/dev/null && alive+=("$d")
    done < <(descendants_of "$pid")
  done
  if [ "${#alive[@]}" -gt 0 ]; then
    kill -KILL "${alive[@]}" 2>/dev/null || true
  fi
  for pid in "${RAVINE_BG_PIDS[@]}"; do
    wait "$pid" 2>/dev/null || true
  done
  RAVINE_BG_PIDS=()
}

# cleanup_temp_dirs: removes tracked temporary directories owned by the main gate shell.
cleanup_temp_dirs() {
  [ "${#RAVINE_TEMP_DIRS[@]}" -gt 0 ] || return 0
  local dir
  for dir in "${RAVINE_TEMP_DIRS[@]}"; do
    [ -n "$dir" ] && rm -rf "$dir" 2>/dev/null || true
  done
  RAVINE_TEMP_DIRS=()
}

# prefer_direct_git: on macOS, /usr/bin/git is an xcrun shim that adds process-launch overhead
# to every git call. When git resolves to /usr/bin/git, symlink only git into a temporary bin
# directory on PATH so no other Xcode toolchain binary is pulled ahead of the user's PATH.
prefer_direct_git() {
  [ "$(uname -s)" = "Darwin" ] || return 0
  [ "$(command -v git 2>/dev/null || true)" = "/usr/bin/git" ] || return 0
  command -v xcrun >/dev/null 2>&1 || return 0
  local real_git bin_dir
  real_git=$(xcrun -f git 2>/dev/null) || return 0
  [ -x "$real_git" ] || return 0
  bin_dir=$(mktemp -d "${TMPDIR:-/tmp}/ravine-git-bin.XXXXXX" 2>/dev/null) || return 0
  if ln -s "$real_git" "$bin_dir/git" 2>/dev/null; then
    RAVINE_TEMP_DIRS+=("$bin_dir")
    export PATH="$bin_dir:$PATH"
  else
    rmdir "$bin_dir" >/dev/null 2>&1 || true
  fi
}

# APFS RAM disk on macOS: keeps temporary test directories on a real APFS volume in RAM so
# F_FULLFSYNC and clonefile run without NVMe flush latency, while keeping a short /tmp mount path
# for Unix domain sockets. Falls back silently to the caller's TMPDIR/ATELIER_TMP on non-macOS,
# when RAVINE_NO_RAMDISK=1, or when hdiutil/diskutil is unavailable (e.g. inside a restricted sandbox).

# reclaim_stale_ramdisks: detaches leftover RavineRam-<pid> virtual disk images whose owning PID
# is no longer alive (e.g. after SIGKILL or a crashed terminal session). Only volumes that already
# carry the RavineRam-<pid> name are touched; unnamed RAM disks are intentionally left alone.
reclaim_stale_ramdisks() {
  diskutil list 2>/dev/null | grep -q 'RavineRam' || return 0
  local pid cdev pdev mnt
  while IFS=$'\t' read -r pid cdev pdev mnt; do
    [ -n "$pid" ] && [ -n "$pdev" ] || continue
    [ "$pid" = "$$" ] && continue
    # Skip any RAM disk whose owning process is still alive (concurrent runs).
    ps -p "$pid" >/dev/null 2>&1 && continue
    # Safety belt: only detach virtual Disk Image backing disks, never physical drives.
    diskutil info "/dev/$pdev" 2>/dev/null | grep -q 'Protocol:.*Disk Image' || continue
    case "$mnt" in
      /tmp/sr-* | /private/tmp/sr-*)
        diskutil unmount force "$mnt" >/dev/null 2>&1 || true
        ;;
    esac
    if hdiutil detach -force "/dev/$pdev" >/dev/null 2>&1 ||
      { [ -n "$cdev" ] && hdiutil detach -force "/dev/$cdev" >/dev/null 2>&1; }; then
      case "$mnt" in
        /tmp/sr-* | /private/tmp/sr-*)
          rmdir "$mnt" >/dev/null 2>&1 || true
          ;;
      esac
      echo "reclaimed stale RAM disk RavineRam-$pid (/dev/$pdev)" >&2
    else
      echo "warning: failed to reclaim stale RAM disk RavineRam-$pid (/dev/$pdev)" >&2
    fi
  done < <(
    diskutil apfs list 2>/dev/null | awk '
      function flush_vol() {
        if (vpid != "" && pdev ~ /^disk[0-9]+$/) {
          print vpid "\t" cdev "\t" pdev "\t" vmnt
        }
        vpid = ""; vmnt = ""
      }
      /APFS Container Reference:/ {
        flush_vol()
        cdev = $NF; pdev = ""
        next
      }
      /APFS Physical Store Disk:/ {
        pdev = $NF
        next
      }
      /APFS Volume Disk \(Role\):/ {
        flush_vol()
        next
      }
      /Name:/ {
        line = $0
        sub(/^.*Name:[[:space:]]*/, "", line)
        sub(/[[:space:]]*\(.*$/, "", line)
        if (line ~ /^RavineRam-?[0-9]+$/) {
          vpid = line
          sub(/^RavineRam-?/, "", vpid)
        }
        next
      }
      /Mount Point:/ {
        if (vpid != "") {
          line = $0
          sub(/^.*Mount Point:[[:space:]]*/, "", line)
          if (line != "Not Mounted") vmnt = line
        }
        next
      }
      END { flush_vol() }
    '
  )
}

# cleanup_ramdisk: unmounts, detaches, and removes the active RAM disk mount point.
# Leaves any resource whose teardown failed recorded in its variable, warns on stderr, and
# returns non-zero so a later exit trap can retry and callers see the failure.
cleanup_ramdisk() {
  local rc=0 unmount_ok=1
  if [ -n "$RAVINE_RAMDISK_MNT" ]; then
    if ! diskutil unmount force "$RAVINE_RAMDISK_MNT" >/dev/null 2>&1; then
      unmount_ok=0
    fi
  fi
  if [ -n "$RAVINE_RAMDISK_DEV" ]; then
    if hdiutil detach -force "$RAVINE_RAMDISK_DEV" >/dev/null 2>&1; then
      RAVINE_RAMDISK_DEV=
      if [ -n "$RAVINE_RAMDISK_CONTAINER" ] && [ ! -e "$RAVINE_RAMDISK_CONTAINER" ]; then
        RAVINE_RAMDISK_CONTAINER=
      fi
    elif [ -n "$RAVINE_RAMDISK_CONTAINER" ] && hdiutil detach -force "$RAVINE_RAMDISK_CONTAINER" >/dev/null 2>&1; then
      RAVINE_RAMDISK_CONTAINER=
      if [ ! -e "$RAVINE_RAMDISK_DEV" ] || hdiutil detach -force "$RAVINE_RAMDISK_DEV" >/dev/null 2>&1; then
        RAVINE_RAMDISK_DEV=
      fi
    fi
    if [ -n "$RAVINE_RAMDISK_DEV" ]; then
      echo "warning: failed to detach RAM disk $RAVINE_RAMDISK_DEV" >&2
      rc=1
    fi
  fi
  if [ -n "$RAVINE_RAMDISK_CONTAINER" ]; then
    if hdiutil detach -force "$RAVINE_RAMDISK_CONTAINER" >/dev/null 2>&1; then
      RAVINE_RAMDISK_CONTAINER=
    else
      echo "warning: failed to detach APFS container $RAVINE_RAMDISK_CONTAINER" >&2
      rc=1
    fi
  fi
  if [ -n "$RAVINE_RAMDISK_MNT" ]; then
    # Remove the mount directory only after unmount or detach succeeded, so a failed unmount
    # whose detach also failed keeps RAVINE_RAMDISK_MNT for an exit-trap retry.
    if [ "$unmount_ok" -eq 1 ] || { [ -z "$RAVINE_RAMDISK_DEV" ] && [ -z "$RAVINE_RAMDISK_CONTAINER" ]; }; then
      if [ ! -d "$RAVINE_RAMDISK_MNT" ] || rmdir "$RAVINE_RAMDISK_MNT" >/dev/null 2>&1; then
        RAVINE_RAMDISK_MNT=
      else
        echo "warning: failed to remove RAM disk mount $RAVINE_RAMDISK_MNT" >&2
        rc=1
      fi
    else
      echo "warning: failed to unmount RAM disk $RAVINE_RAMDISK_MNT" >&2
      rc=1
    fi
  fi
  return "$rc"
}

cleanup_all() {
  if [ -n "${RAVINE_READY_FILE:-}" ]; then
    touch "$RAVINE_READY_FILE" 2>/dev/null || true
    RAVINE_READY_FILE=
  fi
  stop_bg_jobs
  cleanup_temp_dirs
  if [ -n "$RAVINE_RAMDISK_MNT" ] || [ -n "$RAVINE_RAMDISK_CONTAINER" ] || [ -n "$RAVINE_RAMDISK_DEV" ]; then
    cleanup_ramdisk || true
  fi
}

if [ "${RAVINE_NO_TRAPS:-0}" != "1" ]; then
  trap 'cleanup_all' EXIT
  trap 'cleanup_all; exit 130' INT
  trap 'cleanup_all; exit 143' TERM
fi

# zig_target_flags: prints the unified -Dtarget=... flag on macOS so engine builds/tests,
# app/Scripts/build-engine-lib.sh, and e2e-engine all hit the exact same Zig object cache.
zig_target_flags() {
  [ "$(uname -s)" = "Darwin" ] || return 0
  case "$(uname -m)" in
    arm64) printf '%s\n' "-Dtarget=aarch64-macos.15.0" ;;
    x86_64) printf '%s\n' "-Dtarget=x86_64-macos.15.0" ;;
    *) die "unsupported macOS architecture: $(uname -m)" ;;
  esac
}

# zig_cache_dir [REPO_ROOT]: prints the shared local Zig build cache path when CI is unset and
# RAVINE_ISOLATED_ZIG_CACHE != 1, ensuring the directory exists and exporting RAVINE_ZIG_CACHE_DIR.
# All worktrees and .gate sharing the same git common dir resolve to the same cache directory.
zig_cache_dir() {
  [ -z "${CI:-}" ] || return 0
  [ "${RAVINE_ISOLATED_ZIG_CACHE:-0}" != "1" ] || return 0
  local root=${1:-$ROOT} common_dir repo_hash cache_base cache_dir
  common_dir=$(git -C "$root" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 0
  [ -n "$common_dir" ] || return 0
  if [ -d "$common_dir" ]; then
    common_dir=$(cd "$common_dir" 2>/dev/null && pwd -P) || return 0
  fi
  if command -v shasum >/dev/null 2>&1; then
    repo_hash=$(printf '%s' "$common_dir" | shasum -a 256 | awk '{print substr($1, 1, 16)}')
  elif command -v sha256sum >/dev/null 2>&1; then
    repo_hash=$(printf '%s' "$common_dir" | sha256sum | awk '{print substr($1, 1, 16)}')
  else
    return 0
  fi
  [ -n "$repo_hash" ] || return 0
  if [ -n "${XDG_CACHE_HOME:-}" ]; then
    cache_base="$XDG_CACHE_HOME"
  elif [ -n "${HOME:-}" ]; then
    cache_base="$HOME/.cache"
  else
    cache_base="${TMPDIR:-/tmp}"
  fi
  cache_base="${cache_base%/}"
  [ -n "$cache_base" ] || cache_base="/tmp"
  cache_dir="$cache_base/ravine/zig-local-cache/$repo_hash"
  mkdir -p "$cache_dir" 2>/dev/null && [ -w "$cache_dir" ] || return 0
  export RAVINE_ZIG_CACHE_DIR="$cache_dir"
  printf '%s\n' "$cache_dir"
}

# zig_cache_flags [REPO_ROOT]: prints `--cache-dir <dir>` (and exports RAVINE_ZIG_CACHE_DIR=<dir>)
# when running locally with the shared Zig cache enabled; prints nothing under CI or when
# RAVINE_ISOLATED_ZIG_CACHE=1 so CI keeps using engine/.zig-cache matching .github/workflows/ci.yml.
zig_cache_flags() {
  local cache_dir
  cache_dir=$(zig_cache_dir "${1:-$ROOT}") || return 0
  [ -n "$cache_dir" ] || return 0
  export RAVINE_ZIG_CACHE_DIR="$cache_dir"
  printf '%s %s\n' "--cache-dir" "$cache_dir"
}

# zig_process_running: returns 0 if any live zig process is currently running. `zig build` goes on as
# a program named `maker`, which is alone while the tests it built run.
zig_process_running() {
  command -v pgrep >/dev/null 2>&1 || return 1
  if pgrep -x zig >/dev/null 2>&1 || pgrep -x maker >/dev/null 2>&1; then
    return 0
  fi
  if [ -n "${ZIG:-}" ]; then
    local zig_name
    zig_name=$(basename "$ZIG")
    if [ -n "$zig_name" ] && [ "$zig_name" != "zig" ] && pgrep -x "$zig_name" >/dev/null 2>&1; then
      return 0
    fi
  fi
  return 1
}

# prune_zig_cache [CACHE_DIR]: keeps the local shared Zig cache bounded when it is active (CI unset
# and RAVINE_ISOLATED_ZIG_CACHE != 1) and no live zig compiler process is running. A manifest in h/
# names outputs under o/ that only Zig can tell, and Zig fails on a manifest whose output is gone,
# so no output is removed while a manifest stays. Manifests, z/, c/ and tmp/ entries untouched for
# more than 7 days are removed on their own. Once the total exceeds RAVINE_ZIG_CACHE_MAX_MB
# (default 6144 = 6 GiB), every manifest goes, then every output not touched in the last hour; a
# build that starts meanwhile ends the pruning before an output goes.
# Uses a non-blocking lock, skips symlinked subdir roots, and re-checks lstat/mtime before deleting.
prune_zig_cache() {
  [ -z "${CI:-}" ] || return 0
  [ "${RAVINE_ISOLATED_ZIG_CACHE:-0}" != "1" ] || return 0
  zig_process_running && return 0
  local cache_dir=${1:-${RAVINE_ZIG_CACHE_DIR:-}}
  if [ -z "$cache_dir" ]; then
    cache_dir=$(zig_cache_dir "$ROOT" 2>/dev/null || true)
  fi
  [ -n "$cache_dir" ] && [ -d "$cache_dir" ] || return 0
  local max_mb=${RAVINE_ZIG_CACHE_MAX_MB:-6144}
  case "$max_mb" in
    '' | *[!0-9]*) max_mb=6144 ;;
  esac
  local max_age_days=${RAVINE_ZIG_CACHE_MAX_AGE_DAYS:-7}
  case "$max_age_days" in
    '' | *[!0-9]*) max_age_days=7 ;;
  esac
  local lock_dir="$cache_dir/.prune.lock" stale_dir="$cache_dir/.prune.lock.stale.$$" lock_dir_q
  if ! mkdir "$lock_dir" 2>/dev/null; then
    if perl -e 'my @st = lstat(shift); exit((@st && -d _ && (time - $st[9]) > 600) ? 0 : 1)' "$lock_dir" 2>/dev/null \
      && [ ! -e "$stale_dir" ] \
      && mv "$lock_dir" "$stale_dir" 2>/dev/null; then
      rmdir "$stale_dir" 2>/dev/null || true
      mkdir "$lock_dir" 2>/dev/null || return 0
    else
      return 0
    fi
  fi
  lock_dir_q=$(printf '%q' "$lock_dir")
  (
    trap "rmdir $lock_dir_q 2>/dev/null || true" EXIT
    trap "rmdir $lock_dir_q 2>/dev/null || true; exit 130" INT
    trap "rmdir $lock_dir_q 2>/dev/null || true; exit 143" TERM
    zig_process_running && exit 0
    perl -MFile::Find -MFile::Path=remove_tree -e '
      use strict;
      use warnings;
      my ($root, $max_mb, $max_age_days, $zig) = @ARGV;
      # As zig_process_running does, whose answer from before the walk below is old by its end.
      my $building = sub {
        for my $name ("zig", "maker", $zig) {
          return 1 if $name ne "" && system("sh", "-c", "pgrep -x \"\$1\" >/dev/null 2>&1", "sh", $name) == 0;
        }
        return 0;
      };
      my $now = time();
      my $protect_cutoff = $now - 3600;
      my $age_cutoff = $now - ($max_age_days * 86400);
      my $max_bytes = $max_mb * 1024 * 1024;
      my @entries;
      my $total_bytes = 0;

      for my $sub (qw(o z h c tmp)) {
        my $d = "$root/$sub";
        next if -l $d || !-d $d;
        opendir(my $dh, $d) or next;
        while (defined(my $name = readdir($dh))) {
          next if $name eq "." || $name eq "..";
          my $path = "$d/$name";
          my @st = lstat($path);
          next unless @st;
          my $is_dir = (-d _) ? 1 : 0;
          my $size = 0;
          my $newest = $st[9];
          if ($is_dir) {
            find({
              no_chdir => 1,
              wanted => sub {
                my @s = lstat($File::Find::name);
                return unless @s;
                $size += $s[7] if -f _;
                $newest = $s[9] if $s[9] > $newest;
              },
            }, $path);
          } else {
            $size = $st[7];
          }
          $total_bytes += $size;
          push @entries, {
            sub    => $sub,
            path   => $path,
            size   => $size,
            mtime  => $newest,
            is_dir => $is_dir,
          };
        }
        closedir($dh);
      }

      my $delete_entry = sub {
        my ($e, $require_old) = @_;
        my $cur_now = time();
        my $cur_protect = $cur_now - 3600;
        my $cur_age = $cur_now - ($max_age_days * 86400);
        my @st = lstat($e->{path});
        return 0 unless @st;
        my $cur_is_dir = (-d _) ? 1 : 0;
        return 0 if $cur_is_dir != $e->{is_dir};
        my $cur_newest = $st[9];
        if ($cur_is_dir) {
          return 0 if $cur_newest > $cur_protect || $cur_newest > $e->{mtime};
          find({
            no_chdir => 1,
            wanted => sub {
              my @s = lstat($File::Find::name);
              return unless @s;
              $cur_newest = $s[9] if $s[9] > $cur_newest;
            },
          }, $e->{path});
        }
        return 0 if $cur_newest > $cur_protect || $cur_newest > $e->{mtime};
        return 0 if $require_old && $cur_newest >= $cur_age;
        if ($cur_is_dir) {
          my $err;
          remove_tree($e->{path}, { error => \$err });
          return 0 if ($err && @$err) || lstat($e->{path});
        } else {
          return 0 unless unlink($e->{path});
        }
        $total_bytes -= $e->{size};
        return 1;
      };

      my @kept;
      for my $e (@entries) {
        if ($e->{sub} ne "o" && $e->{mtime} < $age_cutoff && $e->{mtime} <= $protect_cutoff) {
          push @kept, $e unless $delete_entry->($e, 1);
        } else {
          push @kept, $e;
        }
      }

      if ($total_bytes > $max_bytes && !$building->()) {
        my $manifests = "$root/h";
        my $kept_manifests = 0;
        if (!-l $manifests && opendir(my $dh, $manifests)) {
          while (defined(my $name = readdir($dh))) {
            next if $name eq "." || $name eq "..";
            $kept_manifests = 1 unless unlink("$manifests/$name") || !lstat("$manifests/$name");
          }
          closedir($dh);
        } elsif (-l $manifests) {
          $kept_manifests = 1;
        }
        # A build that began before the last manifest went may have read one, and still needs what
        # it names; one that begins later reads none.
        if (!$kept_manifests && !$building->()) {
          for my $e (grep { $_->{sub} ne "h" && $_->{mtime} <= $protect_cutoff } @kept) {
            $delete_entry->($e, 0);
          }
        }
      }
    ' "$cache_dir" "$max_mb" "$max_age_days" "$(basename "${ZIG:-zig}")" 2>/dev/null || true
  )
}

# cpu_count: prints the host logical CPU count, defaulting to 2 if unavailable.
cpu_count() {
  local n=""
  if command -v nproc >/dev/null 2>&1; then
    n=$(nproc 2>/dev/null || true)
  elif command -v sysctl >/dev/null 2>&1; then
    n=$(sysctl -n hw.ncpu 2>/dev/null || true)
  fi
  case "$n" in
    '' | *[!0-9]*) printf '2\n' ;;
    0) printf '2\n' ;;
    *) printf '%s\n' "$n" ;;
  esac
}

setup_ramdisk() {
  [ "$(uname -s)" = "Darwin" ] || return 0
  [ "${RAVINE_NO_RAMDISK:-0}" != "1" ] || return 0
  [ -z "${RAVINE_RAMDISK_MNT:-}" ] || return 0
  if [ -n "${TMPDIR:-}" ] && [ -d "$TMPDIR" ] && [ -w "$TMPDIR" ] && command -v diskutil >/dev/null 2>&1; then
    local canon_tmp fs_dev vol_info vol_name vol_mnt vol_mounted canon_mnt owner_pid short_tmp
    canon_tmp=$(cd -P -- "$TMPDIR" 2>/dev/null && pwd -P) || canon_tmp=""
    case "$canon_tmp" in
      /tmp/sr-* | /private/tmp/sr-*)
        fs_dev=$(df -P -- "$canon_tmp" 2>/dev/null | awk 'NR == 2 { print $1 }')
        case "$fs_dev" in
          /dev/disk*)
            vol_info=$(diskutil info "$fs_dev" 2>/dev/null || true)
            vol_name=$(printf '%s\n' "$vol_info" | awk '/^[[:space:]]*Volume Name:/ { sub(/^[[:space:]]*Volume Name:[[:space:]]*/, ""); print; exit }')
            vol_mnt=$(printf '%s\n' "$vol_info" | awk '/^[[:space:]]*Mount Point:/ { sub(/^[[:space:]]*Mount Point:[[:space:]]*/, ""); print; exit }')
            vol_mounted=$(printf '%s\n' "$vol_info" | awk '/^[[:space:]]*Mounted:/ { sub(/^[[:space:]]*Mounted:[[:space:]]*/, ""); print; exit }')
            canon_mnt=""
            if [ -n "$vol_mnt" ] && [ -d "$vol_mnt" ]; then
              canon_mnt=$(cd -P -- "$vol_mnt" 2>/dev/null && pwd -P) || canon_mnt=""
            fi
            owner_pid=""
            case "$vol_name" in
              RavineRam-[0-9]*)
                owner_pid=${vol_name#RavineRam-}
                case "$owner_pid" in
                  *[!0-9]*) owner_pid="" ;;
                esac
                ;;
            esac
            if [ "$vol_mounted" = "Yes" ] \
              && [ -n "$owner_pid" ] \
              && ps -p "$owner_pid" >/dev/null 2>&1 \
              && [ -n "$canon_mnt" ] \
              && { [ "$canon_tmp" = "$canon_mnt" ] || case "$canon_tmp" in "$canon_mnt"/*) true ;; *) false ;; esac; }; then
              short_tmp="$canon_tmp"
              case "$canon_tmp" in
                /private/tmp/sr-*)
                  if [ -d "/tmp/${canon_tmp#/private/tmp/}" ]; then
                    short_tmp="/tmp/${canon_tmp#/private/tmp/}"
                  fi
                  ;;
              esac
              export TMPDIR="$short_tmp"
              export ATELIER_TMP="$short_tmp"
              return 0
            fi
            ;;
        esac
        ;;
    esac
  fi
  command -v hdiutil >/dev/null 2>&1 && command -v diskutil >/dev/null 2>&1 || return 0
  reclaim_stale_ramdisks
  local dev cdev_name cdev vol_name vdev_name vdev mnt
  # 1 GiB (2097152 * 512 B) APFS RAM disk.
  dev=$(hdiutil attach -nomount ram://2097152 2>/dev/null | awk '{print $1; exit}') || return 0
  [ -n "$dev" ] || return 0
  RAVINE_RAMDISK_DEV=$dev
  cdev_name=$(diskutil apfs createContainer "$dev" 2>/dev/null | awk '/^Disk from APFS operation:/ { print $NF }') || { cleanup_ramdisk || true; return 0; }
  [ -n "$cdev_name" ] || { cleanup_ramdisk || true; return 0; }
  cdev="/dev/$cdev_name"
  RAVINE_RAMDISK_CONTAINER=$cdev
  vol_name="RavineRam-$$"
  vdev_name=$(diskutil apfs addVolume "$cdev" APFS "$vol_name" -nomount 2>/dev/null | awk '/^Disk from APFS operation:/ { print $NF }') || { cleanup_ramdisk || true; return 0; }
  [ -n "$vdev_name" ] || { cleanup_ramdisk || true; return 0; }
  vdev="/dev/$vdev_name"
  mnt=$(mktemp -d /tmp/sr-XXXXXX 2>/dev/null) || { cleanup_ramdisk || true; return 0; }
  RAVINE_RAMDISK_MNT=$mnt
  if ! diskutil mount nobrowse -mountPoint "$mnt" "$vdev" >/dev/null 2>&1; then
    cleanup_ramdisk || true
    return 0
  fi
  export TMPDIR="$mnt"
  export ATELIER_TMP="$mnt"
}
