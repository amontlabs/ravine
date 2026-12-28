#!/usr/bin/env bash
# The whole check of this repository. CI and the merge gate both run it.
#
#   check.sh          every part, in parallel waves with content-addressed caching
#   check.sh PART     one part: all, parallel, fast-gate, deps, typecheck, tests, build,
#                     engine, engine-tests, engine-sims, app, blood-pin, blood-check,
#                     blood-refusals, blood-shim-tests, blood-linux-shim-tests, blood-tests,
#                     blood-app-bundle, plan, commits, links or acceptance
#
# Set RAVINE_NO_CACHE=1 to bypass the content-addressed verdict cache (tools/ci/cache.mjs).
# Set RAVINE_FAIL_FAST=0 to wait for remaining parallel siblings after a failure (default: 1).
# Set RAVINE_SIM_THREADS=<n> to override the per-simulator worker thread cap.
# Set BLOOD_TEST_SHARD=k/n to run shard k of n in blood-tests (1 <= k <= n).
# The links part needs lychee 0.24.2: $LYCHEE when set, otherwise lychee on PATH.
# The engine, app and blood-{shim-tests,linux-shim-tests,tests,app-bundle} parts need zig 0.17.1: $ZIG when set, otherwise zig on PATH.
# The app part checks the Swift boundary everywhere; the rest of it runs on macOS only, with swift
# on PATH, and elsewhere it says it is skipped.
# The blood-pin part runs in all/fast-gate without `blood` or network. The blood-linux-shim-tests
# part runs only when explicitly requested and needs only `cc` ($CC) and `zig` ($ZIG). The other
# blood-* parts run only when explicitly requested and fail loudly if the pinned Blood compiler
# ($BLOOD) or fork ($BLOOD_FORK_SRC) is missing or mismatched.
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
source "$CI_DIR/lib/swift-tests.sh"

LYCHEE_VERSION=0.24.2
ZIG_VERSION=0.17.1
WEBSITE=$ROOT/website
ENGINE=$ROOT/engine

RAVINE_CACHE_KEY=
unset RAVINE_BATCH_CACHE_DIR RAVINE_ENGINE_PLAN_FILE

# batch_cache_prepare OUT_DIR SCOPE...: runs one memoized `cache.mjs batch-get --materialize-dir`
# lookup for all SCOPES, writing `<safe_scope>.hit` or `<safe_scope>.miss` in OUT_DIR.
batch_cache_prepare() {
  local out_dir=$1
  shift
  [ "${RAVINE_NO_CACHE:-0}" != "1" ] || return 1
  [ $# -gt 0 ] || return 0
  node "$ROOT/tools/ci/cache.mjs" batch-get "$@" --root "$ROOT" --materialize-dir "$out_dir" >/dev/null 2>&1
}

cache_get() {
  local scope=$1 out rc safe_scope
  RAVINE_CACHE_KEY=
  [ "${RAVINE_NO_CACHE:-0}" != "1" ] || return 1
  if [ -n "${RAVINE_BATCH_CACHE_DIR:-}" ]; then
    safe_scope=${scope//:/__}
    if [ -f "$RAVINE_BATCH_CACHE_DIR/$safe_scope.hit" ]; then
      cat "$RAVINE_BATCH_CACHE_DIR/$safe_scope.hit"
      return 0
    fi
    if [ -f "$RAVINE_BATCH_CACHE_DIR/$safe_scope.miss" ]; then
      out=$(cat "$RAVINE_BATCH_CACHE_DIR/$safe_scope.miss" 2>/dev/null || true)
      if [ "${#out}" -eq 64 ] && [[ "$out" =~ ^[0-9a-f]{64}$ ]]; then
        RAVINE_CACHE_KEY=$out
      fi
      return 1
    fi
  fi
  out=$(node "$ROOT/tools/ci/cache.mjs" get "$scope" --print-key 2>/dev/null)
  rc=$?
  if [ "$rc" -eq 0 ]; then
    printf '%s\n' "$out"
    return 0
  fi
  if [ "${#out}" -eq 64 ] && [[ "$out" =~ ^[0-9a-f]{64}$ ]]; then
    RAVINE_CACHE_KEY=$out
  fi
  return 1
}

cache_put() {
  local scope=$1 verdict=$2 count=$3 expected_key=${4:-}
  [ "${RAVINE_NO_CACHE:-0}" != "1" ] || return 0
  if [ -z "$expected_key" ]; then
    return 0
  fi
  node "$ROOT/tools/ci/cache.mjs" put "$scope" --expected-key "$expected_key" --verdict "$verdict" --count "$count" >/dev/null || true
}

# website_needs_deps: exits 0 if any website npm-backed check needs to run (cache miss or RAVINE_NO_CACHE=1).
website_needs_deps() {
  [ "${RAVINE_NO_CACHE:-0}" != "1" ] || return 0
  if [ -n "${RAVINE_BATCH_CACHE_DIR:-}" ]; then
    if [ -f "$RAVINE_BATCH_CACHE_DIR/website-typecheck.hit" ] \
      && [ -f "$RAVINE_BATCH_CACHE_DIR/website-tests.hit" ] \
      && [ -f "$RAVINE_BATCH_CACHE_DIR/website-build.hit" ]; then
      return 1
    fi
    return 0
  fi
  local out hits
  out=$(node "$ROOT/tools/ci/cache.mjs" batch-get website-typecheck website-tests website-build --root "$ROOT" 2>/dev/null) || return 0
  hits=$(printf '%s\n' "$out" | awk -F'\t' '$2 == "hit" { n++ } END { print n + 0 }')
  [ "$hits" -eq 3 ] && return 1
  return 0
}

deps() { step website-deps npm_deps "$WEBSITE"; }

typecheck_check() {
  local key_before=""
  if cache_get website-typecheck; then
    return 0
  fi
  key_before=$RAVINE_CACHE_KEY
  npm --prefix "$WEBSITE" run typecheck || return 1
  cache_put website-typecheck "tsc --noEmit && tsc -p tsconfig.tools.json --noEmit: ok" 2 "$key_before"
}

typecheck() { step website-typecheck typecheck_check; }

# remove_bg_pid PID: drops PID from RAVINE_BG_PIDS safely under Bash 3.2 `set -u`.
remove_bg_pid() {
  local target=$1 p next=()
  if [ "${#RAVINE_BG_PIDS[@]}" -gt 0 ]; then
    for p in "${RAVINE_BG_PIDS[@]}"; do
      if [ "$p" != "$target" ]; then
        next+=("$p")
      fi
    done
  fi
  if [ "${#next[@]}" -gt 0 ]; then
    RAVINE_BG_PIDS=("${next[@]}")
  else
    RAVINE_BG_PIDS=()
  fi
}

# pid_has_exited PID: returns 0 if PID is gone or a zombie (ready to reap without blocking).
pid_has_exited() {
  local pid=$1 stat
  if ! kill -0 "$pid" 2>/dev/null; then
    return 0
  fi
  stat=$(ps -o stat= -p "$pid" 2>/dev/null || true)
  case "$stat" in
    "" | *Z*) return 0 ;;
  esac
  return 1
}

# pgid_has_live_members PGID: returns 0 if any non-zombie process belongs to process group PGID.
pgid_has_live_members() {
  local pgid=$1
  kill -0 -- "-$pgid" 2>/dev/null || return 1
  ps -axo pgid=,stat= 2>/dev/null | awk -v g="$pgid" '
    $1 == g && $2 !~ /Z/ { found = 1; exit }
    END { exit(found ? 0 : 1) }
  '
}

# drain_worker_pgid PID RC_FILE: top-level helper called BEFORE `wait "$pid"` and
# `remove_bg_pid "$pid"` once a worker is detected finished. When the worker died without writing
# RC_FILE (e.g. SIGKILL) or exited with non-zero rc, confirms PID itself has exited and signals
# and drains any surviving members of process group `-$pid` (TERM -> wait -> KILL) before
# `wait "$pid"` reaps the zombie. Never signals `-$pid` when RAVINE_IN_BG_WORKER=1.
drain_worker_pgid() {
  local pid=$1 rc_file=$2 file_rc="" tries=0
  [ "${RAVINE_IN_BG_WORKER:-0}" != "1" ] || return 0
  if [ -f "$rc_file" ]; then
    file_rc=$(cat "$rc_file" 2>/dev/null || true)
    if [ "$file_rc" = "0" ]; then
      return 0
    fi
    while ! pid_has_exited "$pid" && [ "$tries" -lt 50 ]; do
      sleep 0.1
      tries=$((tries + 1))
    done
  fi
  pid_has_exited "$pid" || return 0
  pgid_has_live_members "$pid" || return 0
  kill -TERM -- "-$pid" 2>/dev/null || true
  tries=0
  while [ "$tries" -lt 20 ]; do
    pgid_has_live_members "$pid" || return 0
    sleep 0.1
    tries=$((tries + 1))
  done
  if pgid_has_live_members "$pid"; then
    kill -KILL -- "-$pid" 2>/dev/null || true
    tries=0
    while [ "$tries" -lt 10 ]; do
      pgid_has_live_members "$pid" || return 0
      sleep 0.05
      tries=$((tries + 1))
    done
  fi
}

# run_step_bg NAME LOG COMMAND...: runs one check in its own process group (when top-level) in the
# background, capturing its output in LOG, writing its exit status atomically to LOG.rc before exit,
# and recording its PID in RAVINE_LAST_BG_PID.
# Worker subshells never mount RAM disks (callers manage RAM disk setup in the parent) and clean up
# only their own child jobs, temporary files, and (as defense-in-depth) any worker-owned RAM disk.
run_step_bg() {
  local name=$1 log=$2 rc_file="${2}.rc" use_pgid=1
  shift 2
  [ "${RAVINE_IN_BG_WORKER:-0}" = "1" ] && use_pgid=0
  rm -f "$rc_file" "${rc_file}.tmp"
  [ "$use_pgid" -eq 1 ] && set -m
  (
    RAVINE_IN_BG_WORKER=1
    RAVINE_BG_PIDS=()
    RAVINE_TEMP_DIRS=()
    RAVINE_READY_FILE=
    RAVINE_DONE_FILE=
    RAVINE_RAMDISK_DEV=
    RAVINE_RAMDISK_CONTAINER=
    RAVINE_RAMDISK_MNT=
    RAVINE_RC_FILE=$rc_file
    worker_rc=1
    export RAVINE_NO_RAMDISK=1
    worker_cleanup() {
      local rc_out=${worker_rc:-1}
      stop_bg_jobs
      cleanup_temp_dirs
      if [ -n "${RAVINE_RAMDISK_MNT:-}" ] || [ -n "${RAVINE_RAMDISK_CONTAINER:-}" ] || [ -n "${RAVINE_RAMDISK_DEV:-}" ]; then
        cleanup_ramdisk || true
      fi
      if [ -n "${RAVINE_RC_FILE:-}" ] && [ ! -f "$RAVINE_RC_FILE" ]; then
        printf '%s\n' "$rc_out" >"${RAVINE_RC_FILE}.tmp" 2>/dev/null &&
          mv "${RAVINE_RC_FILE}.tmp" "$RAVINE_RC_FILE" 2>/dev/null || true
      fi
      if [ "$rc_out" -eq 0 ] || [ "${RAVINE_FAIL_FAST:-1}" = "0" ]; then
        if [ -n "${RAVINE_READY_FILE:-}" ]; then
          touch "$RAVINE_READY_FILE" 2>/dev/null || true
          RAVINE_READY_FILE=
        fi
        if [ -n "${RAVINE_DONE_FILE:-}" ]; then
          touch "$RAVINE_DONE_FILE" 2>/dev/null || true
          RAVINE_DONE_FILE=
        fi
      fi
    }
    trap 'worker_cleanup' EXIT
    trap 'worker_rc=130; worker_cleanup; exit 130' INT
    trap 'worker_rc=143; worker_cleanup; exit 143' TERM
    local started=$SECONDS
    echo "== $name: $*"
    if "$@"; then
      worker_rc=0
      echo "== $name: ok ($((SECONDS - started)) s)"
    else
      worker_rc=$?
      [ "$worker_rc" -eq 0 ] && worker_rc=1
      echo "== $name: FAILED ($((SECONDS - started)) s)" >&2
    fi
    exit "$worker_rc"
  ) </dev/null >"$log" 2>&1 &
  RAVINE_LAST_BG_PID=$!
  [ "$use_pgid" -eq 1 ] && set +m
}

# wait_job_group RECORD_FAILED NAME1 PID1 LOG1 [NAME2 PID2 LOG2 ...]:
# Bash 3.2-safe fail-fast waiter over concurrent background jobs started via `run_step_bg`.
# Polls at 0.1s intervals, captures exact exit codes, prints each log as it finishes, and when
# `RAVINE_FAIL_FAST` != 0 (default 1) immediately stops remaining siblings via `stop_bg_jobs` on
# the first failure. When RECORD_FAILED=1, appends failed job names to `failed[]`.
wait_job_group() {
  local record_failed=$1 fail_fast=${RAVINE_FAIL_FAST:-1}
  shift
  local names=() pids=() logs=() done_flags=()
  while [ $# -ge 3 ]; do
    names+=("$1")
    pids+=("$2")
    logs+=("$3")
    done_flags+=(0)
    shift 3
  done
  local count=${#pids[@]} remaining=${#pids[@]} any_failed=0 ticks=0 i pid rc rc_file check_proc progressed
  while [ "$remaining" -gt 0 ]; do
    progressed=0
    check_proc=0
    if [ $((ticks % 10)) -eq 9 ]; then
      check_proc=1
    fi
    i=0
    while [ "$i" -lt "$count" ]; do
      if [ "${done_flags[$i]}" -eq 0 ]; then
        pid=${pids[$i]}
        rc_file="${logs[$i]}.rc"
        if [ -f "$rc_file" ] || { [ "$check_proc" -eq 1 ] && pid_has_exited "$pid"; }; then
          drain_worker_pgid "$pid" "$rc_file"
          rc=0
          wait "$pid" || rc=$?
          done_flags[$i]=1
          remaining=$((remaining - 1))
          progressed=1
          remove_bg_pid "$pid"
          if [ "$rc" -eq 0 ]; then
            cat "${logs[$i]}"
          else
            cat "${logs[$i]}" >&2
            any_failed=1
            if [ "$record_failed" -eq 1 ]; then
              failed+=("${names[$i]}")
            fi
            if [ "$fail_fast" != "0" ]; then
              stop_bg_jobs
              return 1
            fi
          fi
        fi
      fi
      i=$((i + 1))
    done
    if [ "$remaining" -gt 0 ] && [ "$progressed" -eq 0 ]; then
      sleep 0.1
      ticks=$((ticks + 1))
    fi
  done
  return "$any_failed"
}

vitest_worker_flags() {
  local cpus workers
  cpus=$(cpu_count)
  if [ "$cpus" -le 2 ]; then
    workers=2
  elif [ "$cpus" -gt 8 ]; then
    workers=8
  else
    workers=$cpus
  fi
  printf '%s\n' "--maxWorkers=$workers"
}

# Every test suite, run concurrently and reported with fail-fast: the verdict check, the website's
# (node --test, then vitest), the plan tool's, the Workshop tool's, the CI checks verifier's, and
# the VM runtime staging's.
tests() {
  prefer_direct_git
  local coord_dir batch_dir batch_ok=0 need_ramdisk=0 dir vw
  local p0 p1 p2 p3 p4 p5
  coord_dir=$(mktemp -d "${TMPDIR:-/tmp}/ravine-tests-coord.XXXXXX") || { failed+=(tests); return 1; }
  RAVINE_TEMP_DIRS+=("$coord_dir")
  batch_dir="$coord_dir/batch"
  if batch_cache_prepare "$batch_dir" website-tests plan-tests workshop-tests ci-checks-tests vm-stage-tests; then
    batch_ok=1
    export RAVINE_BATCH_CACHE_DIR="$batch_dir"
    if [ ! -f "$batch_dir/website-tests.hit" ] \
      || [ ! -f "$batch_dir/plan-tests.hit" ] \
      || [ ! -f "$batch_dir/workshop-tests.hit" ] \
      || [ ! -f "$batch_dir/ci-checks-tests.hit" ]; then
      need_ramdisk=1
    fi
  else
    need_ramdisk=1
  fi
  if [ "$need_ramdisk" -eq 1 ]; then
    setup_ramdisk
  fi
  vw=$(vitest_worker_flags)
  dir=$(mktemp -d "${TMPDIR:-/tmp}/ravine-tests-par.XXXXXX") || {
    [ "$batch_ok" -eq 1 ] && unset RAVINE_BATCH_CACHE_DIR
    rm -rf "$coord_dir"
    failed+=(tests)
    return 1
  }
  RAVINE_TEMP_DIRS+=("$dir")
  run_step_bg tests-verdict "$dir/0.log" node_tests_selfcheck
  p0=$RAVINE_LAST_BG_PID; RAVINE_BG_PIDS+=("$p0")
  run_step_bg website-tests "$dir/1.log" cached_node_suite website-tests 2 "$WEBSITE" -- "$vw"
  p1=$RAVINE_LAST_BG_PID; RAVINE_BG_PIDS+=("$p1")
  run_step_bg plan-tests "$dir/2.log" cached_node_suite plan-tests 1 "$ROOT/tools/plan"
  p2=$RAVINE_LAST_BG_PID; RAVINE_BG_PIDS+=("$p2")
  run_step_bg workshop-tests "$dir/3.log" cached_node_suite workshop-tests 1 "$ROOT/tools/workshop"
  p3=$RAVINE_LAST_BG_PID; RAVINE_BG_PIDS+=("$p3")
  run_step_bg ci-checks-tests "$dir/4.log" ci_checks_suite
  p4=$RAVINE_LAST_BG_PID; RAVINE_BG_PIDS+=("$p4")
  run_step_bg vm-stage-tests "$dir/5.log" vm_stage_tests
  p5=$RAVINE_LAST_BG_PID; RAVINE_BG_PIDS+=("$p5")
  wait_job_group 1 \
    tests-verdict "$p0" "$dir/0.log" \
    website-tests "$p1" "$dir/1.log" \
    plan-tests "$p2" "$dir/2.log" \
    workshop-tests "$p3" "$dir/3.log" \
    ci-checks-tests "$p4" "$dir/4.log" \
    vm-stage-tests "$p5" "$dir/5.log" || true
  RAVINE_BG_PIDS=()
  [ "$batch_ok" -eq 1 ] && unset RAVINE_BATCH_CACHE_DIR
  rm -rf "$dir" "$coord_dir"
}

ci_checks_suite() {
  local key_before=""
  if cache_get ci-checks-tests; then
    return 0
  fi
  key_before=$RAVINE_CACHE_KEY
  (
    local log log_q status verdict count
    log=$(mktemp "${TMPDIR:-/tmp}/ravine-ci-checks-tests.XXXXXX") || exit 1
    log_q=$(printf '%q' "$log")
    trap "rm -f $log_q" EXIT
    trap "rm -f $log_q; exit 130" INT
    trap "rm -f $log_q; exit 143" TERM
    node --test "$ROOT/tools/ci/verify-checks.test.mjs" "$ROOT/tools/ci/cache.test.mjs" "$ROOT/tools/ci/ci-router.test.mjs" "$ROOT/tools/ci/install-zig.test.mjs" "$ROOT/tools/ci/install-blood.test.mjs" "$ROOT/tools/ci/common.test.mjs" 2>&1 | tee "$log"
    status=${PIPESTATUS[0]}
    if [ "$status" -eq 0 ]; then
      if verdict=$(node_tests_verdict "$log" 1); then
        printf 'tools/ci: %s\n' "$verdict"
        count=$(node_tests_count "$log")
        cache_put ci-checks-tests "tools/ci: $verdict" "$count" "$key_before"
      else
        status=1
      fi
    fi
    exit "$status"
  )
}

# vm/stage.sh's tests, for both targets, on fake assets and file:// releases: no network.
vm_stage_tests() {
  local key_before=""
  if cache_get vm-stage-tests; then
    return 0
  fi
  key_before=$RAVINE_CACHE_KEY
  "$ROOT/vm/test-stage.sh" || return 1
  cache_put vm-stage-tests "vm/test-stage.sh: darwin-arm64 and linux-x86_64 ok" 2 "$key_before"
}

# strip_colors FILE: FILE without the terminal's color codes, which runners print when told to.
strip_colors() {
  sed "s/$(printf '\033')\[[0-9;]*m//g" "$1"
}

# node_tests_runs LOG: one line per run of node --test or vitest in LOG, from the summary each
# prints last: `<runner> <tests> <passed> <cancelled> <skipped and todo> <expected failures>`.
# An expected failure is a test that threw and passes because it is marked so (node's
# `expectFailure`, vitest's `it.fails`): node marks each one `# EXPECTED FAILURE` after its time,
# and vitest counts them in its summary.
node_tests_runs() {
  strip_colors "$1" | awk '
    /^ *✔ .* \([0-9.]+m?s\) # EXPECTED FAILURE$/ { expected += 1; next }
    /^ℹ tests [0-9]+$/ { tests = $3; pass = 0; cancelled = 0; left = 0; on = 1; next }
    on && /^ℹ pass [0-9]+$/ { pass = $3; next }
    on && /^ℹ cancelled [0-9]+$/ { cancelled = $3; next }
    on && /^ℹ skipped [0-9]+$/ { left += $3; next }
    on && /^ℹ todo [0-9]+$/ { left += $3; print "node", tests, pass, cancelled, left, expected + 0; on = 0; expected = 0; next }
    /^ +Tests +no tests$/ { print "vitest", 0, 0, 0, 0, 0; next }
    /^ +Tests +.* \([0-9]+\)$/ {
      total = $NF; gsub(/[()]/, "", total); passed = 0; left = 0; failing = 0
      if (match($0, /[0-9]+ passed/)) passed = substr($0, RSTART, RLENGTH - 7) + 0
      if (match($0, /[0-9]+ skipped/)) left += substr($0, RSTART, RLENGTH - 8) + 0
      if (match($0, /[0-9]+ todo/)) left += substr($0, RSTART, RLENGTH - 5) + 0
      if (match($0, /[0-9]+ expected fail/)) failing = substr($0, RSTART, RLENGTH - 14) + 0
      print "vitest", total, passed, 0, left, failing; next
    }
  '
}

node_tests_count() {
  node_tests_runs "$1" | awk '{ sum += $3 } END { print sum + 0 }'
}

# node_tests_verdict LOG RUNS: fails unless LOG holds RUNS runs of node --test or vitest, each of
# which ran tests, passed at least one, cancelled none and had no expected failure, and no test
# file of node --test held no test (`every-check-runs`). node --test exits 0 with no test file,
# and with only skipped and todo tests, and it reports a file that holds no test as one passing
# test named by its path. A test skipped or left todo beside tests that ran is the suite's own,
# with its reason; the count says it. An expected failure is a red test counted as passed, so it is
# refused, as a known issue is in the Swift verdict.
node_tests_verdict() {
  local log=$1 expected=$2 runs count bad empty
  runs=$(node_tests_runs "$log")
  count=$(printf '%s' "$runs" | grep -c .)
  bad=$(printf '%s\n' "$runs" | awk 'NF == 6 && ($2 == 0 || $3 == 0 || $4 != 0 || $6 != 0)')
  empty=$(strip_colors "$log" | grep -E '^✔ [^ ]+\.test\.[cm]?[jt]sx? \([0-9.]+m?s\)$')
  if [ "$count" -ne "$expected" ]; then
    echo "$count test runs reported a summary, $expected expected" >&2
    return 1
  elif [ -n "$bad" ]; then
    echo "a run ran no test, passed none, cancelled some or had a failure its test expected (runner, tests, passed, cancelled, skipped and todo, expected failures):" >&2
    printf '%s\n' "$bad" >&2
    return 1
  elif [ -n "$empty" ]; then
    echo "a test file holds no test:" >&2
    printf '%s\n' "$empty" >&2
    return 1
  fi
  printf '%s\n' "$runs" | awk '{ printf "%s%s: %s tests, %s passed, %s skipped or todo", (NR > 1 ? "; " : ""), $1, $2, $3, $5 } END { print "" }'
}

# node_tests_selfcheck: the verdict on the Node suites catches what it must
# (`check-must-catch-a-fault`). It runs node --test on small suites, and takes one whose test
# passed beside a skipped and a todo test, in color too. It refuses one with no test file, one with
# a file that holds no test, one with only skipped and todo tests, one with a cancelled test, one
# with a failure its test expected, and a log that lacks a run. It takes vitest's summary of a run
# that passed tests, and refuses one whose tests were all skipped or todo, one that found none and
# one with an expected failure. The vitest lines are those vitest 5 prints.
node_tests_selfcheck() {
  (
    local dir dir_q status=0 head="import { test } from 'node:test';"
    dir=$(mktemp -d "${TMPDIR:-/tmp}/ravine-node-selfcheck.XXXXXX") || exit 1
    dir_q=$(printf '%q' "$dir")
    trap "rm -rf $dir_q" EXIT
    trap "rm -rf $dir_q; exit 130" INT
    trap "rm -rf $dir_q; exit 143" TERM
    # suite NAME [TEXT...]: creates test files synchronously and runs node --test in the background.
    suite() {
      local name=$1 text i=0
      shift
      mkdir -p "$dir/$name/test"
      for text in "$@"; do
        i=$((i + 1))
        printf '%s\n' "$text" >"$dir/$name/test/t$i.test.mjs"
      done
      (cd "$dir/$name" && node --test test/ >"$dir/$name.log" 2>&1 || true) &
    }
    taken() { node_tests_verdict "$dir/$1.log" "${2:-1}" >/dev/null 2>&1; }
    vitest_tests() { printf ' Test Files  1 passed (1)\n      Tests  %s\n' "$1" >>"$dir/$2.log"; }
    suite passed "$head test('a', () => {}); test('s', { skip: 'off' }, () => {}); test.todo('t');"
    (cd "$dir/passed" && FORCE_COLOR=1 node --test test/ >"$dir/colored.log" 2>&1 || true) &
    suite empty
    suite none '// no test here' "$head test('a', () => {});"
    suite skipped "$head test('s', { skip: 'off' }, () => {}); test.todo('t', () => { throw new Error('t'); });"
    suite expected "$head test('a', () => {}); test('k', { expectFailure: true }, () => { throw new Error('k'); });"
    wait
    taken passed || { echo "check.sh: a suite whose test passed was refused" >&2; status=1; }
    taken colored || { echo "check.sh: a suite whose test passed, in color, was refused" >&2; status=1; }
    taken empty && { echo "check.sh: a suite with no test file was taken" >&2; status=1; }
    taken none && { echo "check.sh: a suite with a file that holds no test was taken" >&2; status=1; }
    taken skipped && { echo "check.sh: a suite with only skipped and todo tests was taken" >&2; status=1; }
    sed 's/^ℹ cancelled 0$/ℹ cancelled 1/' "$dir/passed.log" >"$dir/cancelled.log"
    taken cancelled && { echo "check.sh: a suite with a cancelled test was taken" >&2; status=1; }
    taken passed 2 && { echo "check.sh: a log that lacks a run was taken" >&2; status=1; }
    cp "$dir/passed.log" "$dir/both.log" && vitest_tests '55 passed | 3 skipped (58)' both
    taken both 2 || { echo "check.sh: a node --test run and a vitest run that passed tests were refused" >&2; status=1; }
    cp "$dir/passed.log" "$dir/vskipped.log" && vitest_tests '1 skipped | 1 todo (2)' vskipped
    taken vskipped 2 && { echo "check.sh: a vitest run with only skipped and todo tests was taken" >&2; status=1; }
    cp "$dir/passed.log" "$dir/vnone.log" && vitest_tests 'no tests' vnone
    taken vnone 2 && { echo "check.sh: a vitest run with no test was taken" >&2; status=1; }
    taken expected && { echo "check.sh: a suite with a failure its test expected was taken" >&2; status=1; }
    cp "$dir/passed.log" "$dir/vexpected.log" && vitest_tests '1 passed | 1 expected fail (2)' vexpected
    taken vexpected 2 && { echo "check.sh: a vitest run with a failure its test expected was taken" >&2; status=1; }
    exit "$status"
  )
}

# node_suite RUNS DIR [ARG...]: runs DIR's npm test with ARGs and prints what it printed. It fails
# unless the run passed and its RUNS runs of node --test and vitest each ran tests
# (`node_tests_verdict`). When RAVINE_NODE_VERDICT_FILE is set, writes `<count>\t<verdict>` to it.
node_suite() {
  (
    local runs=$1 dir=$2 log log_q status verdict count
    shift 2
    log=$(mktemp "${TMPDIR:-/tmp}/ravine-node-tests.XXXXXX") || exit 1
    log_q=$(printf '%q' "$log")
    trap "rm -f $log_q" EXIT
    trap "rm -f $log_q; exit 130" INT
    trap "rm -f $log_q; exit 143" TERM
    npm --prefix "$dir" test "$@" 2>&1 | tee "$log"
    status=${PIPESTATUS[0]}
    if [ "$status" -eq 0 ]; then
      if verdict=$(node_tests_verdict "$log" "$runs"); then
        printf '%s: %s\n' "${dir#"$ROOT"/}" "$verdict"
        if [ -n "${RAVINE_NODE_VERDICT_FILE:-}" ]; then
          count=$(node_tests_count "$log")
          printf '%s\t%s\n' "$count" "${dir#"$ROOT"/}: $verdict" >"$RAVINE_NODE_VERDICT_FILE"
        fi
      else
        status=1
      fi
    fi
    exit "$status"
  )
}

# node_suite_receipt SCOPE KEY_BEFORE PREFIX RUNS DIR [ARG...]: runs node_suite and, when it passes,
# records its verdict after PREFIX as the receipt of SCOPE.
node_suite_receipt() {
  local scope=$1 key_before=$2 prefix=$3 verdict_file line status=0
  shift 3
  verdict_file=$(mktemp "${TMPDIR:-/tmp}/ravine-node-verdict.XXXXXX") || return 1
  RAVINE_TEMP_DIRS+=("$verdict_file")
  if RAVINE_NODE_VERDICT_FILE=$verdict_file node_suite "$@"; then
    line=$(cat "$verdict_file")
    cache_put "$scope" "$prefix${line#*$'\t'}" "${line%%$'\t'*}" "$key_before"
  else
    status=1
  fi
  rm -f "$verdict_file"
  return "$status"
}

# cached_node_suite SCOPE RUNS DIR [ARG...]: cache-aware wrapper around node_suite.
cached_node_suite() {
  local scope=$1
  shift
  if cache_get "$scope"; then
    return 0
  fi
  node_suite_receipt "$scope" "$RAVINE_CACHE_KEY" "" "$@"
}

build_check() {
  local key_before=""
  if cache_get website-build; then
    return 0
  fi
  key_before=$RAVINE_CACHE_KEY
  npm --prefix "$WEBSITE" run build || return 1
  cache_put website-build "vite build && prerender: ok" 1 "$key_before"
}

build() { step website-build build_check; }

# zig_present ZIG: fails unless ZIG is installed at ZIG_VERSION.
zig_present() {
  local zig=$1 version
  if ! command -v "$zig" >/dev/null 2>&1; then
    echo "zig $ZIG_VERSION is not installed; put it on PATH or set ZIG" >&2
    return 1
  fi
  version=$("$zig" version 2>&1)
  if [ "$version" != "$ZIG_VERSION" ]; then
    echo "zig $ZIG_VERSION is required, found: $version" >&2
    return 1
  fi
}

# zig_build ZIG [ARG...]: runs `ZIG build` inside `$ENGINE` with unified target flags and shared
# local Zig cache flags (`zig_cache_flags`) when enabled (omitted cleanly under CI=1 or
# RAVINE_ISOLATED_ZIG_CACHE=1). Safe under Bash 3.2 `set -u` and cache paths with spaces.
zig_build() {
  local zig=$1 target_flag cache_str cache_dir
  shift
  local args=()
  target_flag=$(zig_target_flags)
  if [ -n "$target_flag" ]; then
    args+=("$target_flag")
  fi
  if cache_str=$(zig_cache_flags "$ROOT") && [ -n "$cache_str" ]; then
    cache_dir=${cache_str#--cache-dir }
    export RAVINE_ZIG_CACHE_DIR="$cache_dir"
    args+=(--cache-dir "$cache_dir")
  fi
  (cd "$ENGINE" && "$zig" build ${1+"$@"} ${args[@]+"${args[@]}"})
}

# zig_engine_preflight ZIG: checks C header, then builds default artifacts (`install`), runs
# `check-source`, and runs `check-bitrot` (compiling non-tested harness executables that
# `-Droots=...` does not wire) in a single Zig build graph.
zig_engine_preflight() {
  local zig=$1
  (cd "$ENGINE" && "${CC:-cc}" -std=c11 -Wall -Wextra -Werror -fsyntax-only include/ravine_client.h) || return 1
  zig_build "$zig" install check-source check-bitrot || return 1
}

# default_sim_threads CONTENDED SIM_COUNT: prints the per-simulator worker thread cap.
# Honors caller's `RAVINE_SIM_THREADS` verbatim; caps cleanly under CI or parallel contention
# without underutilizing solo simulator runs.
default_sim_threads() {
  local contended=$1 sim_count=$2 cpus t
  if [ -n "${RAVINE_SIM_THREADS:-}" ]; then
    printf '%s\n' "$RAVINE_SIM_THREADS"
    return 0
  fi
  cpus=$(cpu_count)
  if [ -n "${CI:-}" ]; then
    if [ "$sim_count" -le 1 ]; then
      printf '%s\n' "$cpus"
    else
      t=$((cpus / 2))
      [ "$t" -lt 1 ] && t=1
      printf '%s\n' "$t"
    fi
  elif [ "$contended" -eq 1 ]; then
    t=$((cpus / 3))
    [ "$t" -lt 2 ] && t=2
    [ "$t" -gt "$cpus" ] && t=$cpus
    printf '%s\n' "$t"
  else
    if [ "$sim_count" -le 1 ]; then
      return 0
    fi
    t=$((cpus / 2))
    [ "$t" -lt 2 ] && t=2
    [ "$t" -gt "$cpus" ] && t=$cpus
    printf '%s\n' "$t"
  fi
}

# engine_plan_inspect PLAN_FILE...: validates one or more `cache.mjs engine-plan --json` files and
# emits newline-separated `key=value` summary fields on stdout. Exits non-zero if any plan file is
# invalid, has `!graphOk`, has `total === 0`, or contains any unrecognized scope `kind`.
engine_plan_inspect() {
  node -e '
    const fs = require("node:fs");
    const files = process.argv.slice(1);
    if (!files.length) process.exit(1);
    let hits = 0, misses = 0, total = 0, preTotal = 0, preMiss = 0, prodTotal = 0, tinyTotal = 0, simsTotal = 0;
    const prodMiss = [], tinyMiss = [], simsMiss = [];
    for (const file of files) {
      const p = JSON.parse(fs.readFileSync(file, "utf8"));
      if (!p || typeof p !== "object" || p.graphOk !== true || !Number.isInteger(p.total) || p.total <= 0) process.exit(1);
      if (!Array.isArray(p.hits) || !Array.isArray(p.misses) || p.hits.length + p.misses.length !== p.total) process.exit(1);
      hits += p.hits.length; misses += p.misses.length; total += p.total;
      for (const h of p.hits) {
        if (!h || typeof h !== "object") process.exit(1);
        if (h.kind === "preflight") preTotal++;
        else if (h.kind === "test-prod") prodTotal++;
        else if (h.kind === "test-tiny") tinyTotal++;
        else if (h.kind === "sim") simsTotal++;
        else process.exit(1);
      }
      for (const m of p.misses) {
        if (!m || typeof m !== "object") process.exit(1);
        if (m.kind === "preflight") { preTotal++; preMiss = 1; }
        else if (m.kind === "test-prod") { prodTotal++; prodMiss.push(m.name); }
        else if (m.kind === "test-tiny") { tinyTotal++; tinyMiss.push(m.name); }
        else if (m.kind === "sim") { simsTotal++; simsMiss.push(m.name); }
        else process.exit(1);
      }
    }
    process.stdout.write([
      `hits_count=${hits}`, `misses_count=${misses}`, `total_count=${total}`,
      `preflight_total=${preTotal}`, `preflight_miss=${preMiss}`,
      `prod_total=${prodTotal}`, `prod_miss_count=${prodMiss.length}`, `prod_miss_csv=${prodMiss.join(",")}`,
      `tiny_total=${tinyTotal}`, `tiny_miss_count=${tinyMiss.length}`, `tiny_miss_csv=${tinyMiss.join(",")}`,
      `sims_total=${simsTotal}`, `sims_miss_count=${simsMiss.length}`, `sims_miss_csv=${simsMiss.join(",")}`,
    ].join("\n") + "\n");
  ' "$@"
}

# load_engine_plan_vars PLAN_FILE...: runs engine_plan_inspect and populates EP_* variables.
load_engine_plan_vars() {
  EP_hits_count=0; EP_misses_count=0; EP_total_count=0
  EP_preflight_total=0; EP_preflight_miss=1
  EP_prod_total=0; EP_prod_miss_count=0; EP_prod_miss_csv=""
  EP_tiny_total=0; EP_tiny_miss_count=0; EP_tiny_miss_csv=""
  EP_sims_total=0; EP_sims_miss_count=0; EP_sims_miss_csv=""
  local out k v
  out=$(engine_plan_inspect "$@" 2>/dev/null) || return 1
  while IFS='=' read -r k v; do
    case "$k" in
      hits_count) EP_hits_count=$v ;;
      misses_count) EP_misses_count=$v ;;
      total_count) EP_total_count=$v ;;
      preflight_total) EP_preflight_total=$v ;;
      preflight_miss) EP_preflight_miss=$v ;;
      prod_total) EP_prod_total=$v ;;
      prod_miss_count) EP_prod_miss_count=$v ;;
      prod_miss_csv) EP_prod_miss_csv=$v ;;
      tiny_total) EP_tiny_total=$v ;;
      tiny_miss_count) EP_tiny_miss_count=$v ;;
      tiny_miss_csv) EP_tiny_miss_csv=$v ;;
      sims_total) EP_sims_total=$v ;;
      sims_miss_count) EP_sims_miss_count=$v ;;
      sims_miss_csv) EP_sims_miss_csv=$v ;;
    esac
  done <<< "$out"
}

# engine_plan_batch_put PROD_COUNTS_FILE TINY_COUNTS_FILE PLAN_FILE...: builds the batch-put
# payload from ONLY the newly-passed cacheable missed items in PLAN_FILE... (with their pre-computed
# expectedKey) and records them atomically via `cache.mjs batch-put`.
engine_plan_batch_put() {
  local prod_counts_file=$1 tiny_counts_file=$2 put_json put_count=""
  shift 2
  [ "${RAVINE_NO_CACHE:-0}" != "1" ] || return 0
  put_json=$(mktemp "${TMPDIR:-/tmp}/ravine-engine-batch-put.XXXXXX") || return 0
  RAVINE_TEMP_DIRS+=("$put_json")
  put_count=$(node -e '
    const fs = require("node:fs");
    const [prodFile, tinyFile, outFile, ...planFiles] = process.argv.slice(1);
    const readCounts = (f) => {
      if (!f || !fs.existsSync(f)) return [];
      const nums = fs.readFileSync(f, "utf8").split(/\r?\n/).map((s) => s.trim()).filter(Boolean).map(Number);
      if (nums.some((n) => !Number.isInteger(n) || n < 1)) throw new Error(`invalid test count in ${f}`);
      return nums;
    };
    const prodCounts = readCounts(prodFile), tinyCounts = readCounts(tinyFile);
    const pre = [], prod = [], tiny = [], sims = [];
    for (const pf of planFiles) {
      const p = JSON.parse(fs.readFileSync(pf, "utf8"));
      if (!p || p.graphOk !== true || !Array.isArray(p.misses)) process.exit(1);
      for (const m of p.misses) {
        if (m.kind === "preflight") pre.push(m);
        else if (m.kind === "test-prod") prod.push(m);
        else if (m.kind === "test-tiny") tiny.push(m);
        else if (m.kind === "sim") sims.push(m);
      }
    }
    const entries = [];
    const ok = (m) => Boolean(m && m.cacheable === true && typeof m.key === "string" && /^[0-9a-f]{64}$/.test(m.key));
    for (const m of pre) if (ok(m)) entries.push({ scope: m.scope, verdict: "engine-preflight: C header, zig build, check-source, check-bitrot ok", testCount: 4, expectedKey: m.key });
    if (prod.length > 0 && prodCounts.length === prod.length) {
      prod.forEach((m, i) => { if (ok(m)) entries.push({ scope: m.scope, verdict: `${m.scope}: ${prodCounts[i]} passed (prod)`, testCount: prodCounts[i], expectedKey: m.key }); });
    }
    if (tiny.length > 0 && tinyCounts.length === tiny.length) {
      tiny.forEach((m, i) => { if (ok(m)) entries.push({ scope: m.scope, verdict: `${m.scope}: ${tinyCounts[i]} passed (tiny)`, testCount: tinyCounts[i], expectedKey: m.key }); });
    }
    for (const m of sims) if (ok(m)) entries.push({ scope: m.scope, verdict: `${m.scope}: ok`, testCount: 1, expectedKey: m.key });
    fs.writeFileSync(outFile, JSON.stringify(entries), "utf8");
    process.stdout.write(String(entries.length));
  ' "$prod_counts_file" "$tiny_counts_file" "$put_json" "$@" 2>/dev/null || true)
  case "$put_count" in
    '' | *[!0-9]* | 0) ;;
    *)
      node "$ROOT/tools/ci/cache.mjs" batch-put --root "$ROOT" --input "$put_json" >/dev/null || true
      ;;
  esac
  rm -f "$put_json"
}

# zig_run_profile_tests ZIG PROFILE TOTAL MISS_COUNT MISS_CSV COUNTS_FILE: runs either full or
# partial `-Droots=...` tests for PROFILE (`prod` or `tiny`), recording per-step pass counts into
# COUNTS_FILE when provided.
zig_run_profile_tests() {
  local zig=$1 profile=$2 total=$3 miss_count=$4 miss_csv=$5 counts_file=${6:-}
  local opts=()
  if [ "$profile" = "tiny" ]; then
    opts+=(-Dlimits_profile=tiny)
  fi
  if [ "$miss_count" -lt "$total" ] && [ -n "$miss_csv" ]; then
    opts+=("-Droots=$miss_csv")
  fi
  RAVINE_ZIG_COUNTS_FILE="$counts_file" zig_tests "$zig" ${opts[@]+"${opts[@]}"}
}

# zig_run_sims ZIG CONTENDED TOTAL MISS_COUNT MISS_CSV: builds and runs all 6 simulators (or only
# the missed subset via `-Dsims=...`) honoring `RAVINE_SIM_THREADS` or `default_sim_threads`.
zig_run_sims() {
  local zig=$1 contended=$2 total=$3 miss_count=$4 miss_csv=$5 sim_threads
  local opts=(sims)
  if [ -n "${CI:-}" ]; then
    opts+=(--summary all)
  fi
  if [ "$miss_count" -lt "$total" ] && [ -n "$miss_csv" ]; then
    opts+=("-Dsims=$miss_csv")
  fi
  sim_threads=$(default_sim_threads "$contended" "$miss_count")
  if [ -n "$sim_threads" ]; then
    RAVINE_SIM_THREADS="$sim_threads" zig_build "$zig" "${opts[@]}"
  else
    zig_build "$zig" "${opts[@]}"
  fi
}

# zig_engine_tests_chain ZIG PROD_TOTAL PROD_MISS_COUNT PROD_MISS_CSV PROD_COUNTS_FILE
# TINY_TOTAL TINY_MISS_COUNT TINY_MISS_CSV TINY_COUNTS_FILE: runs missed prod then tiny tests.
zig_engine_tests_chain() {
  local zig=$1 prod_total=$2 prod_miss_count=$3 prod_miss_csv=$4 prod_counts=$5
  local tiny_total=$6 tiny_miss_count=$7 tiny_miss_csv=$8 tiny_counts=$9
  if [ "$prod_miss_count" -gt 0 ]; then
    zig_run_profile_tests "$zig" prod "$prod_total" "$prod_miss_count" "$prod_miss_csv" "$prod_counts" || return 1
  fi
  if [ "$tiny_miss_count" -gt 0 ]; then
    zig_run_profile_tests "$zig" tiny "$tiny_total" "$tiny_miss_count" "$tiny_miss_csv" "$tiny_counts" || return 1
  fi
}

# zig_engine_profiles_parallel WORK_DIR then the zig_engine_tests_chain arguments: runs the missed
# prod and tiny tests side by side, buffering each one's output until it ends.
zig_engine_profiles_parallel() {
  local work_dir=$1 zig=$2 prod_total=$3 prod_miss_count=$4 prod_miss_csv=$5 prod_counts=$6
  local tiny_total=$7 tiny_miss_count=$8 tiny_miss_csv=$9 tiny_counts=${10} p1 p2 status=0
  run_step_bg engine-prod "$work_dir/prod.log" zig_run_profile_tests "$zig" prod "$prod_total" "$prod_miss_count" "$prod_miss_csv" "$prod_counts"
  p1=$RAVINE_LAST_BG_PID; RAVINE_BG_PIDS+=("$p1")
  run_step_bg engine-tiny "$work_dir/tiny.log" zig_run_profile_tests "$zig" tiny "$tiny_total" "$tiny_miss_count" "$tiny_miss_csv" "$tiny_counts"
  p2=$RAVINE_LAST_BG_PID; RAVINE_BG_PIDS+=("$p2")
  wait_job_group 0 engine-prod "$p1" "$work_dir/prod.log" engine-tiny "$p2" "$work_dir/tiny.log" || status=1
  RAVINE_BG_PIDS=()
  return "$status"
}

# zig_engine_tests: C header, build, source check, bitrot check, prod tests, and tiny tests
# (`test_c_api` runs in `.debug` inside `zig build test`), using granular per-module receipts
# shared with `zig_engine` (`engine-preflight`, `engine-test-prod:*`, `engine-test-tiny:*`).
zig_engine_tests() {
  local zig=${ZIG:-zig} expected_prod expected_tiny work_dir plan_tests
  local use_plan=0 hits_count=0 total_count=0 preflight_miss=1
  local prod_total=0 prod_miss_count=0 prod_miss_csv=""
  local tiny_total=0 tiny_miss_count=0 tiny_miss_csv=""
  local prod_counts tiny_counts
  prefer_direct_git
  zig_present "$zig" || return 1
  expected_prod=$(tested_roots prod) || return 1
  expected_tiny=$(tested_roots tiny) || return 1

  work_dir=$(mktemp -d "${TMPDIR:-/tmp}/ravine-engine-tests.XXXXXX") || return 1
  RAVINE_TEMP_DIRS+=("$work_dir")
  plan_tests="$work_dir/plan-tests.json"
  prod_counts="$work_dir/prod.counts"
  tiny_counts="$work_dir/tiny.counts"

  if [ "${RAVINE_NO_CACHE:-0}" != "1" ]; then
    if node "$ROOT/tools/ci/cache.mjs" engine-plan tests --root "$ROOT" --json >"$plan_tests" 2>/dev/null \
      && load_engine_plan_vars "$plan_tests"; then
      hits_count=$EP_hits_count; total_count=$EP_total_count; preflight_miss=$EP_preflight_miss
      prod_total=$EP_prod_total; prod_miss_count=$EP_prod_miss_count; prod_miss_csv=$EP_prod_miss_csv
      tiny_total=$EP_tiny_total; tiny_miss_count=$EP_tiny_miss_count; tiny_miss_csv=$EP_tiny_miss_csv
      if [ "$EP_preflight_total" -eq 1 ] && [ "$prod_total" -eq "$expected_prod" ] && [ "$tiny_total" -eq "$expected_tiny" ] && [ "$EP_sims_total" -eq 0 ]; then
        use_plan=1
      else
        echo "engine-tests: engine-plan root counts (preflight=$EP_preflight_total, prod=$prod_total, tiny=$tiny_total, sims=$EP_sims_total) differed from build.zig (preflight=1, prod=$expected_prod, tiny=$expected_tiny, sims=0); running full uncached suite" >&2
      fi
    else
      echo "engine-tests: engine-plan unavailable; falling back to full uncached suite" >&2
    fi
  fi

  if [ "$use_plan" -eq 0 ]; then
    preflight_miss=1
    prod_total=$expected_prod; prod_miss_count=$expected_prod; prod_miss_csv=""
    tiny_total=$expected_tiny; tiny_miss_count=$expected_tiny; tiny_miss_csv=""
  elif [ "$preflight_miss" -eq 0 ] && [ "$prod_miss_count" -eq 0 ] && [ "$tiny_miss_count" -eq 0 ]; then
    echo "cached (engine-tests): $hits_count/$total_count granular scopes hit (preflight + $prod_total prod + $tiny_total tiny)"
    rm -rf "$work_dir"
    return 0
  else
    echo "engine-tests plan: $hits_count/$total_count hit (preflight_miss=$preflight_miss, prod_miss=$prod_miss_count/$prod_total, tiny_miss=$tiny_miss_count/$tiny_total)"
  fi

  zig_tests_selfcheck || { rm -rf "$work_dir"; return 1; }

  if [ "$prod_miss_count" -gt 0 ] || [ "$tiny_miss_count" -gt 0 ]; then
    setup_ramdisk
  fi

  if [ "$preflight_miss" -eq 1 ]; then
    [ -n "${CI:-}" ] && echo "== engine-tests: preflight"
    if ! zig_engine_preflight "$zig"; then
      rm -rf "$work_dir"
      return 1
    fi
  fi

  if [ -n "${CI:-}" ]; then
    if [ "$prod_miss_count" -gt 0 ]; then
      echo "== engine-tests: prod tests ($prod_miss_count/$prod_total)"
      if ! zig_run_profile_tests "$zig" prod "$prod_total" "$prod_miss_count" "$prod_miss_csv" "$prod_counts"; then
        rm -rf "$work_dir"
        return 1
      fi
    fi
    if [ "$tiny_miss_count" -gt 0 ]; then
      echo "== engine-tests: tiny tests ($tiny_miss_count/$tiny_total)"
      if ! zig_run_profile_tests "$zig" tiny "$tiny_total" "$tiny_miss_count" "$tiny_miss_csv" "$tiny_counts"; then
        rm -rf "$work_dir"
        return 1
      fi
    fi
  else
    local run_profiles=(zig_engine_tests_chain)
    if [ "$prod_miss_count" -gt 0 ] && [ "$tiny_miss_count" -gt 0 ]; then
      run_profiles=(zig_engine_profiles_parallel "$work_dir")
    fi
    if ! "${run_profiles[@]}" "$zig" "$prod_total" "$prod_miss_count" "$prod_miss_csv" "$prod_counts" \
      "$tiny_total" "$tiny_miss_count" "$tiny_miss_csv" "$tiny_counts"; then
      rm -rf "$work_dir"
      return 1
    fi
  fi

  if [ "$use_plan" -eq 1 ]; then
    engine_plan_batch_put "$prod_counts" "$tiny_counts" "$plan_tests"
  fi
  rm -rf "$work_dir"
  if [ "${RAVINE_IN_BG_WORKER:-0}" != "1" ]; then
    prune_zig_cache
  fi
}

# zig_engine_sims: builds and runs missed deterministic simulators concurrently via granular
# `engine-sim:*` receipts shared with `zig_engine`. Needs no RAM disk.
zig_engine_sims() {
  local zig=${ZIG:-zig} work_dir plan_sims
  local use_plan=0 hits_count=0 total_count=0 sims_total=6 sims_miss_count=6 sims_miss_csv=""
  prefer_direct_git
  zig_present "$zig" || return 1

  work_dir=$(mktemp -d "${TMPDIR:-/tmp}/ravine-engine-sims.XXXXXX") || return 1
  RAVINE_TEMP_DIRS+=("$work_dir")
  plan_sims="$work_dir/plan-sims.json"

  if [ "${RAVINE_NO_CACHE:-0}" != "1" ]; then
    if node "$ROOT/tools/ci/cache.mjs" engine-plan sims --root "$ROOT" --json >"$plan_sims" 2>/dev/null \
      && load_engine_plan_vars "$plan_sims"; then
      hits_count=$EP_hits_count; total_count=$EP_total_count
      sims_total=$EP_sims_total; sims_miss_count=$EP_sims_miss_count; sims_miss_csv=$EP_sims_miss_csv
      if [ "$sims_total" -eq 6 ] && [ "$total_count" -eq 6 ]; then
        use_plan=1
      else
        echo "engine-sims: unexpected simulator count (sims=$sims_total, total=$total_count) from engine-plan; running all 6 uncached" >&2
      fi
    else
      echo "engine-sims: engine-plan unavailable; falling back to running all 6 simulators uncached" >&2
    fi
  fi

  if [ "$use_plan" -eq 0 ]; then
    sims_total=6
    sims_miss_count=6
    sims_miss_csv=""
  elif [ "$sims_miss_count" -eq 0 ]; then
    echo "cached (engine-sims): $hits_count/$total_count simulators hit"
    rm -rf "$work_dir"
    return 0
  else
    echo "engine-sims plan: $hits_count/$total_count hit; running $sims_miss_count missed: $sims_miss_csv"
  fi

  if [ -n "${CI:-}" ]; then
    if [ "$sims_miss_count" -lt "$sims_total" ] && [ -n "$sims_miss_csv" ]; then
      echo "== engine-sims: running $sims_miss_csv"
    else
      echo "== engine-sims: running sim, sim-tiny, loop-sim, matcher-sim, storage-sim, helper-sim"
    fi
  fi
  if ! zig_run_sims "$zig" 0 "$sims_total" "$sims_miss_count" "$sims_miss_csv"; then
    rm -rf "$work_dir"
    return 1
  fi

  if [ "$use_plan" -eq 1 ]; then
    engine_plan_batch_put "" "" "$plan_sims"
  fi
  rm -rf "$work_dir"
  if [ "${RAVINE_IN_BG_WORKER:-0}" != "1" ]; then
    prune_zig_cache
  fi
}

# zig_engine [READY_FILE [DONE_FILE [FAST_DONE_FILE [PARENT_PID [APP_DONE_FILE [APP_PID]]]]]]:
# full engine suite sharing exact granular scopes (`engine-preflight`, `engine-test-prod:*`,
# `engine-test-tiny:*`, `engine-sim:*`) with `zig_engine_tests` and `zig_engine_sims`.
# When READY_FILE is supplied, touches READY_FILE once preflight finishes (or on cache hit / early
# failure / exit trap) so `app` can compile against the warm unified Zig object cache immediately.
# When FAST_DONE_FILE / APP_DONE_FILE are supplied, waits for the fast wave and `app`'s Swift
# tests (which run right after the fast wave with uncontended CPUs for ~6s fail-fast) before
# launching multi-core test+sim storms.
zig_engine() {
  local ready_file=${1:-} done_file=${2:-} fast_done_file=${3:-} parent_pid=${4:-} app_done_file=${5:-} app_pid=${6:-}
  local zig=${ZIG:-zig} expected_prod expected_tiny work_dir plan_all
  local use_plan=0 hits_count=0 total_count=0 preflight_miss=1
  local prod_total=0 prod_miss_count=0 prod_miss_csv=""
  local tiny_total=0 tiny_miss_count=0 tiny_miss_csv=""
  local sims_total=6 sims_miss_count=6 sims_miss_csv=""
  local prod_counts tiny_counts p1 p2
  if [ -n "$ready_file" ]; then
    RAVINE_READY_FILE=$ready_file
  fi
  if [ -n "$done_file" ]; then
    RAVINE_DONE_FILE=$done_file
  fi
  signal_ready() {
    if [ -n "$ready_file" ]; then
      touch "$ready_file" 2>/dev/null || true
      RAVINE_READY_FILE=
    fi
  }
  signal_ready_on_failure() {
    if [ "${RAVINE_FAIL_FAST:-1}" = "0" ] && [ "${RAVINE_IN_BG_WORKER:-0}" != "1" ]; then
      signal_ready
    fi
  }
  prefer_direct_git
  if ! zig_present "$zig"; then
    signal_ready_on_failure
    return 1
  fi
  expected_prod=$(tested_roots prod) || { signal_ready_on_failure; return 1; }
  expected_tiny=$(tested_roots tiny) || { signal_ready_on_failure; return 1; }

  work_dir=$(mktemp -d "${TMPDIR:-/tmp}/ravine-engine-par.XXXXXX") || { signal_ready_on_failure; return 1; }
  RAVINE_TEMP_DIRS+=("$work_dir")
  plan_all="$work_dir/plan-all.json"
  prod_counts="$work_dir/prod.counts"
  tiny_counts="$work_dir/tiny.counts"

  if [ "${RAVINE_NO_CACHE:-0}" != "1" ]; then
    if [ -n "${RAVINE_ENGINE_PLAN_FILE:-}" ] && [ -s "$RAVINE_ENGINE_PLAN_FILE" ]; then
      cp "$RAVINE_ENGINE_PLAN_FILE" "$plan_all" 2>/dev/null || true
    else
      node "$ROOT/tools/ci/cache.mjs" engine-plan all --root "$ROOT" --json >"$plan_all" 2>/dev/null || rm -f "$plan_all"
    fi
    if [ -s "$plan_all" ] && load_engine_plan_vars "$plan_all"; then
      hits_count=$EP_hits_count; total_count=$EP_total_count; preflight_miss=$EP_preflight_miss
      prod_total=$EP_prod_total; prod_miss_count=$EP_prod_miss_count; prod_miss_csv=$EP_prod_miss_csv
      tiny_total=$EP_tiny_total; tiny_miss_count=$EP_tiny_miss_count; tiny_miss_csv=$EP_tiny_miss_csv
      sims_total=$EP_sims_total; sims_miss_count=$EP_sims_miss_count; sims_miss_csv=$EP_sims_miss_csv
      if [ "$EP_preflight_total" -eq 1 ] && [ "$prod_total" -eq "$expected_prod" ] && [ "$tiny_total" -eq "$expected_tiny" ] && [ "$sims_total" -eq 6 ]; then
        use_plan=1
      else
        echo "engine: engine-plan counts (preflight=$EP_preflight_total, prod=$prod_total, tiny=$tiny_total, sims=$sims_total) differed from build.zig; running full uncached suite" >&2
      fi
    else
      echo "engine: engine-plan unavailable; falling back to full uncached suite" >&2
    fi
  fi

  if [ "$use_plan" -eq 0 ]; then
    preflight_miss=1
    prod_total=$expected_prod; prod_miss_count=$expected_prod; prod_miss_csv=""
    tiny_total=$expected_tiny; tiny_miss_count=$expected_tiny; tiny_miss_csv=""
    sims_total=6; sims_miss_count=6; sims_miss_csv=""
  elif [ "$preflight_miss" -eq 0 ] && [ "$prod_miss_count" -eq 0 ] && [ "$tiny_miss_count" -eq 0 ] && [ "$sims_miss_count" -eq 0 ]; then
    echo "cached (engine): $hits_count/$total_count granular scopes hit (preflight + $prod_total prod + $tiny_total tiny + $sims_total sims)"
    signal_ready
    rm -rf "$work_dir"
    return 0
  else
    echo "engine plan: $hits_count/$total_count hit (preflight_miss=$preflight_miss, prod_miss=$prod_miss_count/$prod_total, tiny_miss=$tiny_miss_count/$tiny_total, sims_miss=$sims_miss_count/$sims_total)"
  fi

  if ! zig_tests_selfcheck; then
    signal_ready_on_failure
    rm -rf "$work_dir"
    return 1
  fi

  if [ "$prod_miss_count" -gt 0 ] || [ "$tiny_miss_count" -gt 0 ]; then
    setup_ramdisk
  fi

  if [ "$preflight_miss" -eq 1 ]; then
    if ! zig_engine_preflight "$zig"; then
      signal_ready_on_failure
      rm -rf "$work_dir"
      return 1
    fi
  fi
  signal_ready

  if [ "$prod_miss_count" -gt 0 ] || [ "$tiny_miss_count" -gt 0 ] || [ "$sims_miss_count" -gt 0 ]; then
    wait_barrier_file "$fast_done_file" "$parent_pid"
    if [ -n "$fast_done_file" ] && [ ! -f "$fast_done_file" ]; then
      echo "zig_engine: aborted before tests/sims (parent exited before fast wave completed)" >&2
      rm -rf "$work_dir"
      return 1
    fi
    wait_barrier_file "$app_done_file" "$app_pid"
    if [ -n "$app_done_file" ] && [ ! -f "$app_done_file" ]; then
      if [ -n "$parent_pid" ] && [ "$app_pid" = "$parent_pid" ]; then
        echo "zig_engine: aborted before tests/sims (parent exited before app completed)" >&2
      else
        echo "zig_engine: aborted before tests/sims (app exited before completing)" >&2
      fi
      rm -rf "$work_dir"
      return 1
    fi

    if [ "$sims_miss_count" -gt 0 ] && { [ "$prod_miss_count" -gt 0 ] || [ "$tiny_miss_count" -gt 0 ]; }; then
      run_step_bg engine-tests "$work_dir/tests.log" zig_engine_tests_chain \
        "$zig" "$prod_total" "$prod_miss_count" "$prod_miss_csv" "$prod_counts" \
        "$tiny_total" "$tiny_miss_count" "$tiny_miss_csv" "$tiny_counts"
      p1=$RAVINE_LAST_BG_PID; RAVINE_BG_PIDS+=("$p1")
      run_step_bg engine-sims "$work_dir/sims.log" zig_run_sims "$zig" 1 "$sims_total" "$sims_miss_count" "$sims_miss_csv"
      p2=$RAVINE_LAST_BG_PID; RAVINE_BG_PIDS+=("$p2")
      if ! wait_job_group 0 engine-tests "$p1" "$work_dir/tests.log" engine-sims "$p2" "$work_dir/sims.log"; then
        RAVINE_BG_PIDS=()
        rm -rf "$work_dir"
        return 1
      fi
      RAVINE_BG_PIDS=()
    elif [ "$sims_miss_count" -gt 0 ]; then
      local sim_contended=0
      if [ "${RAVINE_IN_BG_WORKER:-0}" = "1" ] && { [ -z "$fast_done_file" ] || [ -z "$app_done_file" ]; }; then
        sim_contended=1
      fi
      if ! zig_run_sims "$zig" "$sim_contended" "$sims_total" "$sims_miss_count" "$sims_miss_csv"; then
        rm -rf "$work_dir"
        return 1
      fi
    else
      local run_profiles=(zig_engine_tests_chain)
      if [ "$prod_miss_count" -gt 0 ] && [ "$tiny_miss_count" -gt 0 ] && [ -z "${CI:-}" ]; then
        run_profiles=(zig_engine_profiles_parallel "$work_dir")
      fi
      if ! "${run_profiles[@]}" "$zig" "$prod_total" "$prod_miss_count" "$prod_miss_csv" "$prod_counts" \
        "$tiny_total" "$tiny_miss_count" "$tiny_miss_csv" "$tiny_counts"; then
        rm -rf "$work_dir"
        return 1
      fi
    fi
  fi

  if [ "$use_plan" -eq 1 ]; then
    engine_plan_batch_put "$prod_counts" "$tiny_counts" "$plan_all"
  fi
  rm -rf "$work_dir"
  if [ "${RAVINE_IN_BG_WORKER:-0}" != "1" ]; then
    prune_zig_cache
  fi
}

# count_csv_items CSV: prints the count of non-empty comma-separated entries in CSV, failing closed
# on empty input, newlines, or any empty segment (`a,,b`, `,a`, `a,`). Bash 3.2-safe, unset-IFS-safe,
# and immune to pathname globbing.
count_csv_items() {
  local csv=$1 items=() item
  [ -n "$csv" ] || { echo "empty comma-separated selector list" >&2; return 1; }
  case "$csv" in
    ,* | *, | *,,* | *$'\n'*)
      echo "malformed comma-separated selector list: $csv" >&2
      return 1
      ;;
  esac
  IFS=',' read -r -a items <<< "$csv"
  [ "${#items[@]}" -gt 0 ] || return 1
  for item in "${items[@]}"; do
    [ -n "$item" ] || { echo "empty entry in selector list: $csv" >&2; return 1; }
  done
  printf '%s\n' "${#items[@]}"
}

# tested_roots [prod|tiny] [BUILD_ZIG]: how many modules of BUILD_ZIG's table run their tests for
# the given limits profile: each a test step.
tested_roots() {
  local profile=${1:-prod} build_zig=${2:-$ENGINE/build.zig} rows
  rows=$(awk '/^const modules = \[_\]Mod\{/ { on = 1; next } on && /^\};/ { on = 0 } on' "$build_zig" |
    grep '\.name = ' | grep -vE '\.tested = \(*false\)*')
  if [ "$profile" = "tiny" ]; then
    printf '%s\n' "$rows" | grep -vcE '\.tiny = \(*false\)*'
  else
    printf '%s\n' "$rows" | grep -c .
  fi
}

# test_steps LOG: the lines of the build summary of LOG that are test steps, one per step. What
# a test printed comes before the summary, under a line `run test stderr` that is no step.
test_steps() {
  sed -n '/^Build Summary:/,$p' "$1" | grep -E '^[ |+-]*run test( |$)'
}

# tests_verdict LOG EXPECTED: fails unless the summary of LOG holds EXPECTED test steps and each
# ran tests (`every-check-runs`): a step that ran tests says how many passed, and a step whose
# tests were all skipped or that holds none says 0, or no count at all.
tests_verdict() {
  local log=$1 expected=$2 steps count empty
  steps=$(test_steps "$log")
  count=$(printf '%s' "$steps" | grep -c 'run test')
  empty=$(printf '%s\n' "$steps" | grep -vE 'run test [1-9][0-9]* pass')
  if [ "$count" -eq 0 ]; then
    echo "no test step ran" >&2
    return 1
  elif [ "$count" -ne "$expected" ]; then
    echo "$count test steps ran, $expected modules run their tests" >&2
    return 1
  elif [ -n "$empty" ]; then
    echo "a test step ran no test:" >&2
    printf '%s\n' "$empty" >&2
    return 1
  fi
  echo "$count test steps, each ran tests; $(grep -oE 'Build Summary: .*' "$log")"
}

# zig_tests_selfcheck: the verdict on test steps catches what it must (`check-must-catch-a-fault`):
# it takes a summary whose steps all ran tests, one of which printed to stderr, refuses one with a
# step whose tests were all skipped, one with a step that holds none, and one that lacks a step,
# verifies profile-aware expected-step counting (`tested_roots prod` vs `tiny`), and checks
# `count_csv_items` for partial `-Droots=...` selectors.
zig_tests_selfcheck() {
  (
    local dir dir_q log fake_build status=0 prod_n tiny_n
    dir=$(mktemp -d "${TMPDIR:-/tmp}/ravine-engine-selfcheck.XXXXXX") || exit 1
    dir_q=$(printf '%q' "$dir")
    trap "rm -rf $dir_q" EXIT
    trap "rm -rf $dir_q; exit 130" INT
    trap "rm -rf $dir_q; exit 143" TERM
    log="$dir/summary.log"
    fake_build="$dir/build.zig"
    summary() {
      printf 'test\n+- run test stderr\nhello from a test\n\nBuild Summary: 5/5 steps succeeded; 3/3 tests passed\ntest success\n'
      printf '%s\n' "$@"
    }
    summary '+- run test 1 pass (1 total) 455ms MaxRSS:2M' '+- run test 2 pass (2 total) 251ms MaxRSS:2M' >"$log"
    tests_verdict "$log" 2 >/dev/null 2>&1 || { echo "check.sh: a summary whose every step ran tests was refused" >&2; status=1; }
    summary '+- run test 1 pass (1 total) 455ms MaxRSS:2M' '+- run test 0 pass, 1 skip (1 total) 251ms MaxRSS:2M' >"$log"
    tests_verdict "$log" 2 >/dev/null 2>&1 && { echo "check.sh: a step whose tests were all skipped was taken" >&2; status=1; }
    summary '+- run test 1 pass (1 total) 455ms MaxRSS:2M' '+- run test success 251ms MaxRSS:2M' >"$log"
    tests_verdict "$log" 2 >/dev/null 2>&1 && { echo "check.sh: a step that holds no test was taken" >&2; status=1; }
    summary '+- run test 1 pass (1 total) 455ms MaxRSS:2M' >"$log"
    tests_verdict "$log" 2 >/dev/null 2>&1 && { echo "check.sh: a summary that lacks a step was taken" >&2; status=1; }

    cat >"$fake_build" <<'EOF'
const modules = [_]Mod{
    .{ .name = "engine", .root = "src/engine.zig", .imports = &.{} },
    .{ .name = "io", .root = "src/io.zig", .imports = &.{"engine"}, .tiny = false },
    .{ .name = "support", .root = "test/support.zig", .imports = &.{}, .tested = false },
};
EOF
    prod_n=$(tested_roots prod "$fake_build")
    tiny_n=$(tested_roots tiny "$fake_build")
    [ "$prod_n" -eq 2 ] || { echo "check.sh: tested_roots prod counted $prod_n, expected 2" >&2; status=1; }
    [ "$tiny_n" -eq 1 ] || { echo "check.sh: tested_roots tiny counted $tiny_n, expected 1" >&2; status=1; }
    cat >"$fake_build" <<'EOF'
const modules = [_]Mod{
    .{ .name = "engine", .root = "src/engine.zig", .imports = &.{} },
    .{ .name = "io", .root = "src/io.zig", .imports = &.{"engine"}, .tiny = (false) },
    .{ .name = "support", .root = "test/support.zig", .imports = &.{}, .tested = (false) },
};
EOF
    [ "$(tested_roots prod "$fake_build")" -eq 2 ] || { echo "check.sh: tested_roots prod miscounted parenthesized flags" >&2; status=1; }
    [ "$(tested_roots tiny "$fake_build")" -eq 1 ] || { echo "check.sh: tested_roots tiny miscounted parenthesized flags" >&2; status=1; }
    summary '+- run test 1 pass (1 total) 455ms MaxRSS:2M' >"$log"
    tests_verdict "$log" "$tiny_n" >/dev/null 2>&1 || { echo "check.sh: tiny summary with expected step count was refused" >&2; status=1; }
    tests_verdict "$log" "$prod_n" >/dev/null 2>&1 && { echo "check.sh: prod summary missing a tiny-excluded step was taken" >&2; status=1; }
    prod_n=$(tested_roots prod)
    tiny_n=$(tested_roots tiny)
    if [ "$prod_n" -le 0 ] || [ "$tiny_n" -le 0 ] || [ "$tiny_n" -gt "$prod_n" ]; then
      echo "check.sh: unexpected tested_roots counts on build.zig: prod=$prod_n tiny=$tiny_n" >&2
      status=1
    fi
    [ "$(count_csv_items "test_command")" = "1" ] || { echo "check.sh: count_csv_items failed on single item" >&2; status=1; }
    [ "$(count_csv_items "source_check,test_command,io")" = "3" ] || { echo "check.sh: count_csv_items failed on 3 items" >&2; status=1; }
    [ "$(count_csv_items "a,*,b")" = "3" ] || { echo "check.sh: count_csv_items expanded globs" >&2; status=1; }
    for bad_csv in "" "," ",a" "a," "a,,b" $'a\nb'; do
      if count_csv_items "$bad_csv" >/dev/null 2>&1; then
        echo "check.sh: count_csv_items accepted malformed '$bad_csv'" >&2
        status=1
      fi
    done
    exit "$status"
  )
}

# zig_tests ZIG [OPTION...]: runs every selected test step of the engine for its profile (full
# profile when `-Droots=...` is omitted, or the exact comma-separated subset when `-Droots=...` is
# given), none from Zig's test result cache, and fails unless every expected module ran tests
# (`tests_verdict`). When RAVINE_ZIG_COUNTS_FILE is set, writes one passing-test count per step.
zig_tests() {
  (
    local zig=$1 log log_q status expected profile=prod has_roots=0 roots_csv="" arg count_lines
    shift
    for arg in ${1+"$@"}; do
      case "$arg" in
        -Dlimits_profile=tiny) profile=tiny ;;
        -Droots=*) has_roots=1; roots_csv=${arg#-Droots=} ;;
      esac
    done
    if [ "$has_roots" -eq 1 ]; then
      expected=$(count_csv_items "$roots_csv") || exit 1
    else
      expected=$(tested_roots "$profile") || exit 1
    fi
    log=$(mktemp "${TMPDIR:-/tmp}/ravine-engine-tests.XXXXXX") || exit 1
    log_q=$(printf '%q' "$log")
    trap "rm -f $log_q" EXIT
    trap "rm -f $log_q; exit 130" INT
    trap "rm -f $log_q; exit 143" TERM
    if [ -n "${CI:-}" ]; then
      zig_build "$zig" test --summary all -Drerun=true ${1+"$@"} 2>&1 | tee "$log"
      status=${PIPESTATUS[0]}
    else
      zig_build "$zig" test --summary all -Drerun=true ${1+"$@"} >"$log" 2>&1
      status=$?
    fi
    if [ "$status" -ne 0 ]; then
      [ -n "${CI:-}" ] || cat "$log" >&2
    elif ! tests_verdict "$log" "$expected" | sed "s/^/zig build test $*: /"; then
      echo "zig build test $*: the test steps did not all run" >&2
      status=1
    elif [ -n "${RAVINE_ZIG_COUNTS_FILE:-}" ]; then
      test_steps "$log" | sed -E 's/.*run test ([1-9][0-9]*) pass.*/\1/' >"$RAVINE_ZIG_COUNTS_FILE"
      count_lines=$(grep -cE '^[1-9][0-9]*$' "$RAVINE_ZIG_COUNTS_FILE" 2>/dev/null || true)
      if [ "$count_lines" -ne "$expected" ]; then
        rm -f "$RAVINE_ZIG_COUNTS_FILE"
        echo "zig build test $*: failed to extract $expected passing test counts (got $count_lines)" >&2
        status=1
      fi
    fi
    exit "$status"
  )
}

engine() { step engine zig_engine; }
engine_tests() { step engine-tests zig_engine_tests; }
engine_sims() { step engine-sims zig_engine_sims; }

# swift_boundary_check SOURCES: fails when a Swift file anywhere under SOURCES imports SwiftUI, as the
# app is AppKit alone, or when one under SOURCES/RavineClient or SOURCES/RavineAppCore imports
# AppKit. An import counts in any form Swift takes: with an attribute
# (@preconcurrency), an access level (public, package, internal...), a kind (import struct
# SwiftUI.Color), a submodule (AppKit.NSImage), or ended or preceded by a semicolon (import
# Foundation; import SwiftUI). The client and the core hold no view, so the client and the store build
# and test without the UI frameworks; an import in a comment or a string does not count.
# Uses a single perl process across all matched `.swift` files.
swift_boundary_check() {
  local sources=$1 dir
  for dir in RavineClient RavineAppCore; do
    if [ ! -d "$sources/$dir" ]; then
      echo "swift boundary: no $sources/$dir" >&2
      return 1
    fi
  done
  find "$sources" -type f -name '*.swift' -print0 | perl -e '
    use strict;
    use warnings;
    my $sources = shift @ARGV;
    $sources =~ s{/+$}{};
    my $pattern = qr/(?:^|;)[ \t]*(?:\@[A-Za-z_]+(?:\([^)]*\))?[ \t]+)*(?:(?:public|package|internal|fileprivate|private|open)[ \t]+)?import[ \t]+(?:(?:typealias|struct|class|enum|protocol|let|var|func)[ \t]+)?(AppKit|SwiftUI)(?=[.; \t]|$)/;
    local $/ = "\0";
    my $blank = sub { my $s = shift; $s =~ s/[^\n]/ /g; $s };
    my $found = 0;
    my $scanned = 0;
    while (my $file = <STDIN>) {
      chomp $file;
      next if $file eq "";
      $scanned++;
      open my $fh, "<", $file or die "swift boundary: cannot open $file: $!\n";
      my $t = do { local $/; <$fh> };
      close $fh;
      my $o = "";
      pos($t) = 0;
      my @st = (["code", 0, 0]);
      while (pos($t) < length $t) {
        my $top = $st[-1];
        if ($top->[0] eq "code") {
          if ($t =~ /\G\/\*/gc) {
            my $depth = 1;
            while ($depth && pos($t) < length $t) {
              if ($t =~ /\G\/\*/gc) { $depth++ }
              elsif ($t =~ /\G\*\//gc) { $depth-- }
              elsif ($t =~ /\G\n/gc) { $o .= "\n" }
              else { $t =~ /\G./gcs }
            }
            $o .= " ";
          }
          elsif ($t =~ /\G\/\/[^\n]*/gc) { }
          elsif ($t =~ /\G(#*)"""/gc) { $o .= "$1\"\"\""; push @st, ["string", length $1, 1] }
          elsif ($t =~ /\G(#*)"/gc) { $o .= "$1\""; push @st, ["string", length $1, 0] }
          elsif ($t =~ /\G\(/gc) { $top->[1]++; $o .= "(" }
          elsif ($t =~ /\G\)/gc) {
            if ($top->[2] && $top->[1] == 0) { pop @st } elsif ($top->[1] > 0) { $top->[1]-- }
            $o .= ")";
          }
          elsif ($t =~ /\G([^\/*"()#]+)/gc) { $o .= $1 }
          else { $t =~ /\G(.)/gcs; $o .= $1 }
        } else {
          my $h = "#" x $top->[1];
          my $close = ($top->[2] ? "\"\"\"" : "\"") . $h;
          if ($t =~ /\G\Q$close\E/gc) { $o .= $close; pop @st }
          elsif ($t =~ /\G\\\Q$h\E\(/gc) { $o .= "\\$h("; push @st, ["code", 0, 1] }
          elsif ($t =~ /\G(\\\Q$h\E.)/gcs) { $o .= $blank->($1) }
          elsif ($t =~ /\G\n/gc) { $o .= "\n"; pop @st unless $top->[2] }
          elsif ($t =~ /\G([^"\\#\n]+)/gc) { $o .= " " x length($1) }
          else { $t =~ /\G./gcs; $o .= " " }
        }
      }
      my $rel = $file;
      $rel =~ s{^\Q$sources/\E}{};
      $o =~ s/\r//g;
      my $lineno = 0;
      for my $line (split /\n/, $o, -1) {
        $lineno++;
        while ($line =~ /$pattern/g) {
          next if $1 eq "AppKit" && $rel !~ m{^(?:RavineClient|RavineAppCore)/};
          print STDERR "$rel:$lineno:$line\n";
          $found = 1;
        }
      }
    }
    if ($scanned == 0) {
      print STDERR "swift boundary: no swift files under $sources\n";
      exit 1;
    }
    if ($found) {
      print STDERR "swift boundary: nothing imports SwiftUI, and RavineClient and RavineAppCore import no AppKit\n";
      exit 1;
    }
  ' "$sources"
}

# swift_boundary_selfcheck: the boundary check catches what it must (`check-must-catch-a-fault`).
# It takes a tree whose only mentions of the two frameworks are in comments, nested comments,
# strings, interpolations and other imports, or import AppKit in the views, and refuses SwiftUI in
# the views, also after AppKit on one line, each form of import in either other target, an
# import ended or preceded by a semicolon, one after a /* held in a string inside an interpolation,
# a file in a subfolder, and a tree missing one of the targets.
swift_boundary_selfcheck() {
  (
    local tree tree_q status=0
    tree=$(mktemp -d "${TMPDIR:-/tmp}/ravine-boundary-selfcheck.XXXXXX") || exit 1
    tree_q=$(printf '%q' "$tree")
    trap "rm -rf $tree_q" EXIT
    trap "rm -rf $tree_q; exit 130" INT
    trap "rm -rf $tree_q; exit 143" TERM
    clean_tree() {
      rm -rf "$tree/RavineClient" "$tree/RavineAppCore" "$tree/RavineAppUI"
      mkdir -p "$tree/RavineClient" "$tree/RavineAppCore" "$tree/RavineAppUI"
      printf 'import AppKit\n// import SwiftUI\n' >"$tree/RavineAppUI/C.swift"
      printf '%s\n' 'import Foundation' '// import AppKit' '/* outer /* inner */' 'import SwiftUI' '*/' \
        'let glob = "src/*.swift" // a /* here opens nothing' 'import Observation' 'import AppKitLike' >"$tree/RavineClient/A.swift"
      printf '%s\n' 'import Foundation' '  // @preconcurrency import SwiftUI' 'let s = "import AppKit"' \
        'let t = "a; import SwiftUI"' 'let u = "\(f("/*")) and \(g(")")); import AppKit"' \
        'let v = #"\(x); import AppKit \#(y)"#' 'let w = """' 'import SwiftUI' '"""' 'import Observation;' \
        >"$tree/RavineAppCore/B.swift"
    }
    refused() {
      swift_boundary_check "$tree" >/dev/null 2>&1 && { echo "check.sh: the swift boundary took $1" >&2; status=1; }
      clean_tree
    }
    clean_tree
    swift_boundary_check "$tree" >/dev/null 2>&1 || { echo "check.sh: the swift boundary refused a clean tree" >&2; status=1; }
    printf 'import SwiftUI\n' >>"$tree/RavineAppUI/C.swift"; refused "import SwiftUI in the views"
    printf 'import AppKit; import SwiftUI\n' >>"$tree/RavineAppUI/C.swift"; refused "import AppKit; import SwiftUI in the views"
    printf 'import AppKit\n' >>"$tree/RavineClient/A.swift"; refused "import AppKit"
    printf 'import AppKit\r\n' >>"$tree/RavineClient/A.swift"; refused "import AppKit with CRLF"
    printf 'import SwiftUI\n' >>"$tree/RavineAppCore/B.swift"; refused "import SwiftUI"
    printf 'import SwiftUI\r\n' >>"$tree/RavineAppCore/B.swift"; refused "import SwiftUI with CRLF"
    printf '@preconcurrency import AppKit\n' >>"$tree/RavineAppCore/B.swift"; refused "@preconcurrency import AppKit"
    printf 'public import SwiftUI\n' >>"$tree/RavineClient/A.swift"; refused "public import SwiftUI"
    printf 'import struct SwiftUI.Color\n' >>"$tree/RavineAppCore/B.swift"; refused "import struct SwiftUI.Color"
    printf 'import AppKit.NSImage\n' >>"$tree/RavineClient/A.swift"; refused "import AppKit.NSImage"
    printf '/* a */ import AppKit\n' >>"$tree/RavineClient/A.swift"; refused "an import after a closed comment"
    printf 'import AppKit;\n' >>"$tree/RavineClient/A.swift"; refused "import AppKit;"
    printf 'import Foundation; import SwiftUI\n' >>"$tree/RavineAppCore/B.swift"; refused "import Foundation; import SwiftUI"
    printf '%s\n' 'let s = "\(f("/*"))"' 'import SwiftUI' >>"$tree/RavineClient/A.swift"
    refused "an import after a /* in a string inside an interpolation"
    mkdir -p "$tree/RavineAppCore/Deep" && printf 'import SwiftUI\n' >"$tree/RavineAppCore/Deep/C.swift"; refused "an import in a subfolder"
    rm -rf "$tree/RavineAppCore"; refused "a tree with no RavineAppCore"
    exit "$status"
  )
}

app_cross_os() {
  swift_boundary_selfcheck || return 1
  swift_boundary_check "$ROOT/app/Sources" || return 1
  "$ROOT/app/Scripts/test-linux-bundle.sh"
}

# wait_barrier_file FILE [PID]: waits until FILE exists (or fallback PID exits if FILE was never
# created, e.g. on SIGKILL). Checking FILE first prevents stale-PID reuse races after PID has
# already exited and been reaped by its parent.
wait_barrier_file() {
  local file=${1:-} pid=${2:-}
  [ -n "$file" ] || return 0
  while [ ! -f "$file" ]; do
    if [ -n "$pid" ] && pid_has_exited "$pid"; then
      break
    fi
    sleep 0.1
  done
}

mac_app_bundle_step() {
  local zig=$1 bin_dir=$2 app=$3
  RAVINE_SWIFT_BIN_DIR="$bin_dir" RAVINE_SKIP_ENGINE_LIB=1 RAVINE_SKIP_SWIFT_BUILD=1 ZIG=$zig "$app/Scripts/bundle-app.sh" debug &&
    codesign --verify "$app/.build/Ravine.app"
}

mac_app_tests_step() {
  local app=$1 bin_dir=$2 verdict_file=$3 fast_done_file=${4:-} parent_pid=${5:-} engine_done_file=${6:-} engine_pid=${7:-}
  wait_barrier_file "$fast_done_file" "$parent_pid"
  if [ -n "$fast_done_file" ] && [ ! -f "$fast_done_file" ]; then
    echo "mac_app: aborted before swift_tests (parent exited before fast wave completed)" >&2
    return 1
  fi
  wait_barrier_file "$engine_done_file" "$engine_pid"
  RAVINE_SWIFT_BIN_DIR="$bin_dir" swift_tests "$app" "$verdict_file"
}

# The Mac app: its Swift boundary everywhere (`swift_boundary_check`); then, on macOS only, the
# verdict's own check, the engine's library and its E2E harness
# into app/.zig-out, the package and its tests with every warning an error, every test, and the
# signed bundle, built with the same unified target flags and shared Zig cache.
mac_app() {
  local wait_file=${1:-} engine_pid=${2:-} engine_done_file=${3:-} fast_done_file=${4:-} parent_pid=${5:-} app_done_file=${6:-} key_before=""
  if [ -n "$app_done_file" ]; then
    RAVINE_DONE_FILE=$app_done_file
  fi
  if cache_get app; then
    return 0
  fi
  key_before=$RAVINE_CACHE_KEY
  app_cross_os || return 1
  if [ "$(uname -s)" != "Darwin" ]; then
    cache_put app "mac-app cross-OS checks (swift boundary + linux bundle) ok" 3 "$key_before"
    echo "mac-app: skipped on $(uname -s) (macOS only)"
    return 0
  fi
  local zig=${ZIG:-zig} app=$ROOT/app bin_dir app_par_dir verdict_file bundle_log bundle_pid tests_log tests_pid
  local verdict_line count verdict
  if ! command -v swift >/dev/null 2>&1; then
    echo "swift is not installed; install Xcode or its command line tools" >&2
    return 1
  fi
  zig_present "$zig" || return 1
  setup_ramdisk
  swift_tests_selfcheck || return 1
  wait_barrier_file "$wait_file" "${parent_pid:-$engine_pid}"
  if [ -n "$wait_file" ] && [ ! -f "$wait_file" ]; then
    echo "mac_app: aborted before build-engine-lib (parent exited before engine preflight completed)" >&2
    return 1
  fi
  RAVINE_SKIP_HELPER_CODESIGN=1 ZIG=$zig "$app/Scripts/build-engine-lib.sh" safe || return 1
  zig_build "$zig" e2e-engine --prefix "$app/.zig-out" || return 1
  (cd "$app" && swift build --build-tests -Xswiftc -warnings-as-errors) || return 1
  bin_dir=$(cd "$app" && swift build --show-bin-path -Xswiftc -warnings-as-errors) || return 1
  if [ ! -x "$bin_dir/RavineApp" ] || [ "$app/.zig-out/lib/libravine_client.a" -nt "$bin_dir/RavineApp" ]; then
    rm -f "$bin_dir/RavineApp"
    (cd "$app" && swift build --product RavineApp -Xswiftc -warnings-as-errors) || return 1
  fi

  app_par_dir=$(mktemp -d "${TMPDIR:-/tmp}/ravine-app-par.XXXXXX") || return 1
  RAVINE_TEMP_DIRS+=("$app_par_dir")
  verdict_file="$app_par_dir/verdict"
  bundle_log="$app_par_dir/bundle.log"
  tests_log="$app_par_dir/tests.log"

  run_step_bg app-bundle "$bundle_log" mac_app_bundle_step "$zig" "$bin_dir" "$app"
  bundle_pid=$RAVINE_LAST_BG_PID; RAVINE_BG_PIDS+=("$bundle_pid")
  run_step_bg app-tests "$tests_log" mac_app_tests_step "$app" "$bin_dir" "$verdict_file" "$fast_done_file" "$parent_pid" "$engine_done_file" "$engine_pid"
  tests_pid=$RAVINE_LAST_BG_PID; RAVINE_BG_PIDS+=("$tests_pid")

  if ! wait_job_group 0 app-bundle "$bundle_pid" "$bundle_log" app-tests "$tests_pid" "$tests_log"; then
    RAVINE_BG_PIDS=()
    rm -rf "$app_par_dir"
    return 1
  fi
  RAVINE_BG_PIDS=()
  verdict_line=$(cat "$verdict_file")
  rm -rf "$app_par_dir"
  count=${verdict_line%%$'\t'*}
  verdict=${verdict_line#*$'\t'}
  cache_put app "$verdict" "$count" "$key_before"
  if [ "${RAVINE_IN_BG_WORKER:-0}" != "1" ]; then
    prune_zig_cache
  fi
}

app() { step app mac_app; }

# The commit of Blood's fork that ui-blood is built from: its manifest and its lock name the one in ui-blood/PIN,
# and no checkout of one computer. It needs neither `blood` nor the network.
blood_pin_check() { "$ROOT/ui-blood/bump.sh" --check; }

blood_pin() { step blood-pin blood_pin_check; }

# Resolves and strictly verifies the pinned Blood compiler via install-blood.sh (version prefix +
# 3 sibling license files). Never skips silently.
blood_resolve_compiler() {
  "$ROOT/tools/ci/install-blood.sh" --verify --compiler-only --print-blood
}

# Resolves and strictly verifies BLOOD_FORK_SRC (or cached fork) against BLOOD_FORK_COMMIT in ui-blood/PIN.
blood_resolve_fork() {
  "$ROOT/tools/ci/install-blood.sh" --verify --fork-only --print-fork
}

# Prepares sealed BLOOD_STD_STORE (once per run) and offline BLOOD_PKG_CACHE from the verified
# pinned Blood fork checkout inside WORK, exporting BLOOD_FORK_SRC / BLOOD_STD_STORE / BLOOD_PKG_CACHE.
# Fails closed if the fork lacks std/package.blood or BLOOD_FORK_COMMIT.
blood_prepare_fork_env() {
  local work=$1 blood=$2 fork_src=$3 fork_commit fork_repo mirror
  fork_commit=$(sed -n 's/^BLOOD_FORK_COMMIT=//p' "$ROOT/ui-blood/PIN")
  fork_repo=$(sed -n 's/^BLOOD_FORK_REPO=//p' "$ROOT/ui-blood/PIN")
  if [ ! -d "$fork_src" ] || [ ! -f "$fork_src/std/package.blood" ]; then
    echo "blood-ci: Blood fork checkout $fork_src is missing std/package.blood" >&2
    return 1
  fi
  if ! git -C "$fork_src" rev-parse --verify --quiet "${fork_commit}^{commit}" >/dev/null 2>&1; then
    echo "blood-ci: Blood fork checkout $fork_src does not contain pinned commit $fork_commit" >&2
    return 1
  fi
  export BLOOD_FORK_SRC="$fork_src"
  if [ -z "${BLOOD_STD_STORE:-}" ] || [ "${BLOOD_STD_STORE:-}" = "0" ]; then
    mkdir -p "$work/std-src" || return 1
    git -C "$fork_src" archive "$fork_commit" std package.blood | tar -x -C "$work/std-src" || return 1
    printf 'Workspace { members: ["std"] }\n' > "$work/std-src/workspace.blood" || return 1
    (cd "$work/std-src" && BLOOD_DAEMON=0 BLOOD_STD_STORE=0 "$blood" --db "$work/std-db" build --std-store "$work/std-store") || return 1
    [ -s "$work/std-store/sysroot.k2" ] || {
      echo "blood-ci: failed to seal std-store from $fork_src ($fork_commit)" >&2
      return 1
    }
    export BLOOD_STD_STORE="$work/std-store"
  fi
  if [ -z "${BLOOD_PKG_CACHE:-}" ] && [ "$fork_repo" = "amontlabs/blood" ]; then
    mirror="$work/pkg-cache/git/eaaefa0061e05090a4a10290019013a1621ffbc69f98b12605c83dfe35514186.git"
    mkdir -p "$work/pkg-cache/git" || return 1
    git clone --bare --quiet "$fork_src" "$mirror" || return 1
    git -C "$mirror" remote set-url origin "https://github.com/$fork_repo.git" || return 1
    (cd "$ROOT/ui-blood" && BLOOD_DAEMON=0 BLOOD_PKG_CACHE="$work/pkg-cache" "$blood" --color never pkg fetch --offline >/dev/null) || return 1
    export BLOOD_PKG_CACHE="$work/pkg-cache"
  fi
}

# blood_check_run: verifies pinned Blood compiler + fork + ui-blood/PIN, seals fork std-store once,
# then runs `blood check .` and `blood lint src/` in an isolated store with BLOOD_DAEMON=0.
blood_check_run() {
  local blood fork_src
  blood_pin_check || return 1
  blood=$(blood_resolve_compiler) || return 1
  fork_src=$(blood_resolve_fork) || return 1
  (
    local work work_q log rc
    work=$(mktemp -d "${TMPDIR:-/tmp}/ravine-blood-check.XXXXXX") || exit 1
    work_q=$(printf '%q' "$work")
    trap "rm -rf $work_q" EXIT
    trap "rm -rf $work_q; exit 130" INT
    trap "rm -rf $work_q; exit 143" TERM

    blood_prepare_fork_env "$work" "$blood" "$fork_src" || exit 1

    log="$work/check.log"
    rc=0
    (cd "$ROOT/ui-blood" && BLOOD_DAEMON=0 "$blood" --db "$work/db" --color never check .) >"$log" 2>&1 || rc=$?
    cat "$log"
    if [ "$rc" -ne 0 ] || grep -q '^blood trap:' "$log"; then
      echo "blood-check: blood check . failed (rc=$rc)" >&2
      exit 1
    fi

    log="$work/lint.log"
    rc=0
    (cd "$ROOT/ui-blood" && BLOOD_DAEMON=0 "$blood" --db "$work/db" --color never lint src/) >"$log" 2>&1 || rc=$?
    cat "$log"
    if [ "$rc" -ne 0 ] || grep -q '^blood trap:' "$log"; then
      echo "blood-check: blood lint src/ failed (rc=$rc)" >&2
      exit 1
    fi
  )
}

blood_check() { step blood-check blood_check_run; }

# blood_refusals_run: verifies pinned Blood compiler + fork + PIN, seals fork std-store once,
# then runs ui-blood/refusals/check.sh.
blood_refusals_run() {
  local blood fork_src
  blood_pin_check || return 1
  blood=$(blood_resolve_compiler) || return 1
  fork_src=$(blood_resolve_fork) || return 1
  (
    local work work_q
    work=$(mktemp -d "${TMPDIR:-/tmp}/ravine-blood-refusals.XXXXXX") || exit 1
    work_q=$(printf '%q' "$work")
    trap "rm -rf $work_q" EXIT
    trap "rm -rf $work_q; exit 130" INT
    trap "rm -rf $work_q; exit 143" TERM

    blood_prepare_fork_env "$work" "$blood" "$fork_src" || exit 1
    "$ROOT/ui-blood/refusals/check.sh" "$blood"
  )
}

blood_refusals() { step blood-refusals blood_refusals_run; }

# blood_shim_tests_run (Darwin): verifies BLOOD_FORK_SRC HEAD == BLOOD_FORK_COMMIT, stages
# libravine_client.a, and compiles + executes ui-blood/mac/shim_tests.m TWICE:
#   1. Unsanitized (-O1 -fno-omit-frame-pointer -Wall -Wextra -Werror) so SANITIZED == 0 and Mach VM
#      copies_in_memory(...) == 0 zero-secret-residue checks actually execute.
#   2. Sanitized (-O1 -g -fno-omit-frame-pointer -fsanitize=address,undefined -fno-sanitize-recover=all).
blood_shim_tests_run() {
  if [ "$(uname -s)" != "Darwin" ]; then
    echo "blood-shim-tests: skipped on $(uname -s) (macOS only)"
    return 0
  fi
  local zig=${ZIG:-zig} fork_src
  blood_pin_check || return 1
  if [ -n "${BLOOD:-}" ]; then
    blood_resolve_compiler >/dev/null || return 1
  fi
  fork_src=$(blood_resolve_fork) || return 1
  zig_present "$zig" || return 1
  RAVINE_SKIP_HELPER_CODESIGN=1 ZIG="$zig" "$ROOT/app/Scripts/build-engine-lib.sh" safe || return 1
  ZIG="$zig" "$ROOT/ui-blood/Scripts/build-blood-app.sh" --stage-only || return 1

  (
    local work work_q
    work=$(mktemp -d "${TMPDIR:-/tmp}/ravine-blood-shim-tests.XXXXXX") || exit 1
    work_q=$(printf '%q' "$work")
    trap "rm -rf $work_q" EXIT
    trap "rm -rf $work_q; exit 130" INT
    trap "rm -rf $work_q; exit 143" TERM

    local common_sources=(
      -std=c23 -fobjc-arc -Wall -Wextra -Werror
      -I"$fork_src/pkg/ui/mac"
      -I"$fork_src/pkg/ui"
      "$ROOT/ui-blood/mac/shim_tests.m"
      "$ROOT/ui-blood/mac/shell_shim.m"
      "$ROOT/ui-blood/mac/text_pane.m"
      "$ROOT/ui-blood/lib/libravine_client.a"
      "$fork_src/pkg/ui/mac/shell_mac.m"
      "$fork_src/pkg/ui/mac/metal_mac.m"
      "$fork_src/pkg/ui/mac/a11y_mac.m"
      -Wl,-framework,Cocoa -Wl,-framework,Metal -Wl,-framework,QuartzCore
      -Wl,-framework,CoreText -Wl,-framework,ImageIO -Wl,-framework,Carbon
      -Wl,-framework,UniformTypeIdentifiers -Wl,-framework,CoreVideo
      -Wl,-framework,IOSurface -Wl,-framework,Network -Wl,-framework,WebKit
    )
    local fonts_dir="$ROOT/ui-blood/resources/Fonts"

    run_shim_pass() {
      local label=$1 subdir=$2 sanitize=$3 bin log rc summary
      shift 3
      mkdir -p "$work/$subdir"
      # Exact basename `shim_tests` ensures shim_tests.m cleans ~/Library/*/shim_tests on exit.
      bin="$work/$subdir/shim_tests"
      log="$work/$subdir/run.log"
      echo "blood-shim-tests [$label]: compiling..."
      (cd "$ROOT/ui-blood/mac" && xcrun clang "$@" "${common_sources[@]}" -o "$bin") || {
        echo "blood-shim-tests [$label]: compilation failed" >&2
        return 1
      }
      echo "blood-shim-tests [$label]: running..."
      rc=0
      if [ "$sanitize" -eq 1 ]; then
        (cd "$ROOT/ui-blood/mac" && \
          ASAN_OPTIONS="detect_leaks=0:halt_on_error=1" \
          UBSAN_OPTIONS="print_stacktrace=1:halt_on_error=1" \
          "$bin" "$fonts_dir") >"$log" 2>&1 || rc=$?
      else
        (cd "$ROOT/ui-blood/mac" && "$bin" "$fonts_dir") >"$log" 2>&1 || rc=$?
      fi
      cat "$log"
      if [ "$rc" -ne 0 ]; then
        echo "blood-shim-tests [$label]: failed (rc=$rc)" >&2
        return 1
      fi
      summary=$(grep -E '^[1-9][0-9]* checks, 0 failed$' "$log" | tail -n 1 || true)
      if [ -z "$summary" ] || grep -qE '^  FAILED |^FAIL ' "$log"; then
        echo "blood-shim-tests [$label]: missing clean pass summary or recorded failure" >&2
        return 1
      fi
      echo "blood-shim-tests [$label]: $summary"
    }

    run_hot_host_pass() {
      local label=$1 subdir=$2 sanitize=$3 bin log rc summary
      shift 3
      mkdir -p "$work/$subdir"
      bin="$work/$subdir/hot_host_tests"
      log="$work/$subdir/run.log"
      echo "blood-shim-tests [hot-host $label]: compiling..."
      (cd "$ROOT/ui-blood" && xcrun clang -std=c23 -fobjc-arc -Wall -Wextra -Werror "$@" \
        -Wl,-export_dynamic mac/hot_host_tests.m mac/hot_host.m \
        -framework Foundation -framework AppKit -o "$bin") || {
        echo "blood-shim-tests [hot-host $label]: compilation failed" >&2
        return 1
      }
      echo "blood-shim-tests [hot-host $label]: running..."
      rc=0
      if [ "$sanitize" -eq 1 ]; then
        (ASAN_OPTIONS="detect_leaks=0:halt_on_error=1" \
          UBSAN_OPTIONS="print_stacktrace=1:halt_on_error=1" \
          "$bin") >"$log" 2>&1 || rc=$?
      else
        "$bin" >"$log" 2>&1 || rc=$?
      fi
      cat "$log"
      if [ "$rc" -ne 0 ]; then
        echo "blood-shim-tests [hot-host $label]: failed (rc=$rc)" >&2
        return 1
      fi
      summary=$(grep -E 'hot_host_tests: [1-9][0-9]* checks, 0 failed$' "$log" | tail -n 1 || true)
      if [ -z "$summary" ] || grep -qE '^  FAILED |^FAIL ' "$log"; then
        echo "blood-shim-tests [hot-host $label]: missing clean pass summary or recorded failure" >&2
        return 1
      fi
      echo "blood-shim-tests [hot-host $label]: $summary"
    }

    run_shim_pass "unsanitized (SANITIZED=0)" unsanitized 0 \
      -O1 -fno-omit-frame-pointer || exit 1
    run_shim_pass "asan+ubsan" sanitized 1 \
      -O1 -g -fno-omit-frame-pointer -fsanitize=address,undefined -fno-sanitize-recover=all || exit 1
    run_hot_host_pass "unsanitized" hot-unsanitized 0 \
      -O1 -fno-omit-frame-pointer || exit 1
    run_hot_host_pass "asan+ubsan" hot-sanitized 1 \
      -O1 -g -fno-omit-frame-pointer -fsanitize=address,undefined -fno-sanitize-recover=all || exit 1
  )
}

blood_shim_tests() { step blood-shim-tests blood_shim_tests_run; }

# blood_linux_shim_tests_run (macOS & Linux): compiles and executes ui-blood/linux/ C11 + WGSL
# shim tests in 4 native configurations (plain, -O2, ASan+UBSan, -DRAVINE_LINUX_WITH_CLIENT=1)
# and cross-compiles + links static Linux musl ELFs for both x86_64-linux-musl and
# aarch64-linux-musl with zero warnings.
blood_linux_shim_tests_run() {
  local cc=${CC:-cc} zig=${ZIG:-zig} key_before=""
  if ! command -v "$cc" >/dev/null 2>&1; then
    echo "blood-linux-shim-tests: C compiler '$cc' is not installed" >&2
    return 1
  fi
  zig_present "$zig" || return 1
  if cache_get blood-linux-shim-tests; then
    return 0
  fi
  key_before=$RAVINE_CACHE_KEY

  (
    local work work_q linux_dir="$ROOT/ui-blood/linux" total_checks=0
    work=$(mktemp -d "${TMPDIR:-/tmp}/ravine-blood-linux-shim-tests.XXXXXX") || exit 1
    work_q=$(printf '%q' "$work")
    trap "rm -rf $work_q" EXIT
    trap "rm -rf $work_q; exit 130" INT
    trap "rm -rf $work_q; exit 143" TERM

    local linux_sources=(
      linux_shim_tests.c
      shell_shim_linux.c
      recipe_linux.c
      secret_linux.c
      text_pane_linux.c
      preview_linux.c
    )

    run_native_pass() {
      local label=$1 subdir=$2 sanitize=$3 bin log rc summary count
      shift 3
      mkdir -p "$work/$subdir/home" "$work/$subdir/xdg-config" "$work/$subdir/xdg-state" "$work/$subdir/xdg-data"
      bin="$work/$subdir/linux_shim_tests"
      log="$work/$subdir/run.log"
      echo "blood-linux-shim-tests [$label]: compiling..."
      (cd "$linux_dir" && "$cc" -std=c11 -Wall -Wextra -Werror "$@" "${linux_sources[@]}" -lpthread -lm -o "$bin") || {
        echo "blood-linux-shim-tests [$label]: compilation failed" >&2
        return 1
      }
      echo "blood-linux-shim-tests [$label]: running..."
      rc=0
      (
        cd "$linux_dir" || exit 1
        unset RAVINE_DATA RAVINE_RESOURCES RAVINE_TRACE RAVINE_TRACE_FILE RAVINE_NO_AUTOSTART_ENGINE RAVINE_RECIPE_TIMEOUT_MS
        export HOME="$work/$subdir/home"
        export XDG_CONFIG_HOME="$work/$subdir/xdg-config"
        export XDG_STATE_HOME="$work/$subdir/xdg-state"
        export XDG_DATA_HOME="$work/$subdir/xdg-data"
        export DBUS_SESSION_BUS_ADDRESS=""
        if [ "$sanitize" -eq 1 ]; then
          export ASAN_OPTIONS="detect_leaks=0:halt_on_error=1"
          export UBSAN_OPTIONS="print_stacktrace=1:halt_on_error=1"
        fi
        "$bin"
      ) >"$log" 2>&1 || rc=$?
      cat "$log"
      if [ "$rc" -ne 0 ]; then
        echo "blood-linux-shim-tests [$label]: failed (rc=$rc)" >&2
        return 1
      fi
      summary=$(grep -E '^[1-9][0-9]* checks, 0 failed$' "$log" | tail -n 1 || true)
      if [ -z "$summary" ] || grep -qE '^  FAILED |^FAIL ' "$log"; then
        echo "blood-linux-shim-tests [$label]: missing clean pass summary or recorded failure" >&2
        return 1
      fi
      count=${summary%% checks, 0 failed}
      total_checks=$((total_checks + count))
      echo "blood-linux-shim-tests [$label]: $summary"
    }

    run_musl_cross() {
      local label=$1 target=$2 subdir=$3 want_machine=$4 bin log rc size
      shift 4
      mkdir -p "$work/$subdir"
      bin="$work/$subdir/linux_shim_tests"
      log="$work/$subdir/build.log"
      echo "blood-linux-shim-tests [$label]: cross-compiling static ELF..."
      rc=0
      (cd "$linux_dir" && "$zig" cc -target "$target" -static -std=c11 -Wall -Wextra -Werror "$@" "${linux_sources[@]}" -lpthread -lm -o "$bin") >"$log" 2>&1 || rc=$?
      if [ -s "$log" ]; then
        cat "$log"
      fi
      if [ "$rc" -ne 0 ]; then
        echo "blood-linux-shim-tests [$label]: cross-compile failed (rc=$rc)" >&2
        return 1
      fi
      if grep -qi 'warning:' "$log"; then
        echo "blood-linux-shim-tests [$label]: compiler emitted warnings" >&2
        return 1
      fi
      if [ ! -s "$bin" ]; then
        echo "blood-linux-shim-tests [$label]: missing or empty ELF binary" >&2
        return 1
      fi
      if ! perl -e '
        my ($path, $want) = @ARGV;
        open my $fh, "<:raw", $path or exit 1;
        my $hdr = "";
        read($fh, $hdr, 20) == 20 or exit 1;
        substr($hdr, 0, 4) eq "\x7fELF" or exit 1;
        my $ei_class = unpack("C", substr($hdr, 4, 1));
        my $ei_data = unpack("C", substr($hdr, 5, 1));
        my $machine = unpack("v", substr($hdr, 18, 2));
        exit(($ei_class == 2 && $ei_data == 1 && $machine == $want) ? 0 : 1);
      ' "$bin" "$want_machine"; then
        echo "blood-linux-shim-tests [$label]: invalid 64-bit little-endian ELF header (expected e_machine=$want_machine)" >&2
        return 1
      fi
      size=$(wc -c <"$bin" | tr -d ' ')
      echo "blood-linux-shim-tests [$label]: static ELF ok (${size} bytes, e_machine=${want_machine}, 0 warnings)"
    }

    run_native_pass "native plain" plain 0 || exit 1
    run_native_pass "native -O2" o2 0 -O2 || exit 1
    run_native_pass "native asan+ubsan" asan 1 \
      -g -O1 -fno-omit-frame-pointer -fsanitize=address,undefined -fno-sanitize-recover=all || exit 1
    run_native_pass "native with-client" client 0 -DRAVINE_LINUX_WITH_CLIENT=1 || exit 1
    run_musl_cross "x86_64-linux-musl" x86_64-linux-musl musl-x86_64 62 || exit 1
    run_musl_cross "x86_64-linux-musl with-client" x86_64-linux-musl musl-x86_64-client 62 -DRAVINE_LINUX_WITH_CLIENT=1 || exit 1
    run_musl_cross "aarch64-linux-musl" aarch64-linux-musl musl-aarch64 183 || exit 1
    run_musl_cross "aarch64-linux-musl with-client" aarch64-linux-musl musl-aarch64-client 183 -DRAVINE_LINUX_WITH_CLIENT=1 || exit 1

    local verdict="blood-linux-shim-tests: 4 native passes (${total_checks} checks, 0 failed) + 4 musl static ELFs ok"
    echo "$verdict"
    cache_put blood-linux-shim-tests "$verdict" "$total_checks" "$key_before"
  )
}

blood_linux_shim_tests() { step blood-linux-shim-tests blood_linux_shim_tests_run; }

# blood_test_verdict SUITE LOG: extracts positive passing test count from `blood test` output,
# failing closed on `^blood trap:`, `0 passed`, `passed=0`, non-zero failures/refusals, or missing count.
blood_test_verdict() {
  local suite=$1 log=$2 summary passed=""
  if grep -q '^blood trap:' "$log"; then
    echo "blood-tests ($suite): compiler or runtime trapped (^blood trap:)" >&2
    return 1
  fi
  if grep -qE '(^|[^0-9])0 passed([^0-9]|$)|passed=0([^0-9]|$)|executed=0([^0-9]|$)' "$log"; then
    echo "blood-tests ($suite): 0 tests passed" >&2
    return 1
  fi
  if grep -qE 'failed=[1-9][0-9]*|refused=[1-9][0-9]*' "$log"; then
    echo "blood-tests ($suite): reported test failure or refusal" >&2
    return 1
  fi
  summary=$(grep -E '^ok .*passed=[1-9][0-9]*' "$log" | tail -n 1 || true)
  if [ -n "$summary" ]; then
    passed=$(printf '%s\n' "$summary" | sed -nE 's/.*passed=([1-9][0-9]*).*/\1/p')
  else
    summary=$(grep -E '(^|[^0-9])[1-9][0-9]* passed([^0-9]|$)' "$log" | tail -n 1 || true)
    if [ -n "$summary" ]; then
      passed=$(printf '%s\n' "$summary" | sed -nE 's/.*(^|[^0-9])([1-9][0-9]*) passed.*/\2/p')
    fi
  fi
  case "$passed" in
    '' | *[!0-9]* | 0)
      echo "blood-tests ($suite): could not verify positive passing test count" >&2
      return 1
      ;;
  esac
  printf '%s\n' "$passed"
}

# blood_tests_run (Darwin): stages libravine_client.a, auto-discovers ui-blood/src/*_tests.blood
# (asserting >= 13 suites), supports optional BLOOD_TEST_SHARD=k/n, warms package cache once,
# and runs each suite with BLOOD_DAEMON=0 and an isolated --db.
blood_tests_run() {
  if [ "$(uname -s)" != "Darwin" ]; then
    echo "blood-tests: skipped on $(uname -s) (macOS only)"
    return 0
  fi
  local zig=${ZIG:-zig} blood fork_src suite suites=() selected=() total_suites shard_note=""
  local shard_idx=1 shard_total=1 i
  blood_pin_check || return 1
  blood=$(blood_resolve_compiler) || return 1
  fork_src=$(blood_resolve_fork) || return 1
  zig_present "$zig" || return 1
  RAVINE_SKIP_HELPER_CODESIGN=1 ZIG="$zig" "$ROOT/app/Scripts/build-engine-lib.sh" safe || return 1
  ZIG="$zig" "$ROOT/ui-blood/Scripts/build-blood-app.sh" --stage-only || return 1

  while IFS= read -r suite; do
    [ -n "$suite" ] && suites+=("$suite")
  done < <(cd "$ROOT/ui-blood" && find src -maxdepth 1 -type f -name '*_tests.blood' | LC_ALL=C sort)

  total_suites=${#suites[@]}
  if [ "$total_suites" -lt 13 ]; then
    echo "blood-tests: found only $total_suites suites under ui-blood/src/*_tests.blood (expected >= 13)" >&2
    return 1
  fi

  if [ -n "${BLOOD_TEST_SHARD:-}" ]; then
    if [[ ! "$BLOOD_TEST_SHARD" =~ ^([1-9][0-9]*)/([1-9][0-9]*)$ ]]; then
      echo "blood-tests: invalid BLOOD_TEST_SHARD '$BLOOD_TEST_SHARD' (expected k/n with 1 <= k <= n)" >&2
      return 1
    fi
    shard_idx=${BASH_REMATCH[1]}
    shard_total=${BASH_REMATCH[2]}
    if [ "$shard_idx" -lt 1 ] || [ "$shard_idx" -gt "$shard_total" ]; then
      echo "blood-tests: invalid BLOOD_TEST_SHARD '$BLOOD_TEST_SHARD' (requires 1 <= k <= n)" >&2
      return 1
    fi
    i=0
    while [ "$i" -lt "$total_suites" ]; do
      if [ $((i % shard_total)) -eq $((shard_idx - 1)) ]; then
        selected+=("${suites[$i]}")
      fi
      i=$((i + 1))
    done
    if [ "${#selected[@]}" -eq 0 ]; then
      echo "blood-tests: BLOOD_TEST_SHARD=$BLOOD_TEST_SHARD selected 0 of $total_suites suites" >&2
      return 1
    fi
    shard_note=", shard $shard_idx/$shard_total"
  else
    selected=("${suites[@]}")
  fi

  (
    local work work_q suites_passed=0 tests_passed=0 idx=0 rc suite_log count
    work=$(mktemp -d "${TMPDIR:-/tmp}/ravine-blood-tests.XXXXXX") || exit 1
    work_q=$(printf '%q' "$work")
    trap "rm -rf $work_q" EXIT
    trap "rm -rf $work_q; exit 130" INT
    trap "rm -rf $work_q; exit 143" TERM

    blood_prepare_fork_env "$work" "$blood" "$fork_src" || exit 1
    if [ -z "${BLOOD_PKG_CACHE:-}" ]; then
      (cd "$ROOT/ui-blood" && BLOOD_DAEMON=0 "$blood" --color never pkg fetch) || exit 1
    fi

    for suite in "${selected[@]}"; do
      idx=$((idx + 1))
      suite_log="$work/suite-$idx.log"
      rc=0
      (cd "$ROOT/ui-blood" && BLOOD_DAEMON=0 BLOOD_NO_VERDICT_CACHE=1 "$blood" --db "$work/db-$idx" --color never test "$suite") >"$suite_log" 2>&1 || rc=$?
      if [ "$rc" -ne 0 ]; then
        cat "$suite_log" >&2
        echo "blood-tests: FAILED $suite (rc=$rc)" >&2
        exit 1
      fi
      if ! count=$(blood_test_verdict "$suite" "$suite_log"); then
        cat "$suite_log" >&2
        exit 1
      fi
      suites_passed=$((suites_passed + 1))
      tests_passed=$((tests_passed + count))
      printf 'ok   %-34s %s passed\n' "$suite" "$count"
    done

    echo "blood-tests: ${suites_passed}/${#selected[@]} suites passed (${tests_passed} tests passed, ${total_suites} total suites${shard_note})"
  )
}

blood_tests() { step blood-tests blood_tests_run; }

# blood_app_bundle_run (Darwin): builds RavineBlood.app via ui-blood/Scripts/build-blood-app.sh,
# runs codesign --verify --deep --strict, and asserts 0 Swift/SwiftUI dylibs in otool -L.
blood_app_bundle_run() {
  if [ "$(uname -s)" != "Darwin" ]; then
    echo "blood-app-bundle: skipped on $(uname -s) (macOS only)"
    return 0
  fi
  local zig=${ZIG:-zig} blood fork_src bundle="$ROOT/ui-blood/dist/RavineBlood.app"
  blood_pin_check || return 1
  blood=$(blood_resolve_compiler) || return 1
  fork_src=$(blood_resolve_fork) || return 1
  zig_present "$zig" || return 1

  (
    local work work_q linked swift_refs swift_count
    work=$(mktemp -d "${TMPDIR:-/tmp}/ravine-blood-bundle.XXXXXX") || exit 1
    work_q=$(printf '%q' "$work")
    trap "rm -rf $work_q" EXIT
    trap "rm -rf $work_q; exit 130" INT
    trap "rm -rf $work_q; exit 143" TERM

    blood_prepare_fork_env "$work" "$blood" "$fork_src" || exit 1
    BLOOD="$blood" BLOOD_DB="$work/db" BLOOD_DAEMON=0 ZIG="$zig" "$ROOT/ui-blood/Scripts/build-blood-app.sh" --engine || exit 1
    [ -x "$bundle/Contents/MacOS/Ravine" ] || {
      echo "blood-app-bundle: missing executable $bundle/Contents/MacOS/Ravine" >&2
      exit 1
    }
    [ -s "$bundle/Contents/Resources/ravine_materials.metallib" ] || {
      echo "blood-app-bundle: missing precompiled $bundle/Contents/Resources/ravine_materials.metallib" >&2
      exit 1
    }
    codesign --verify --deep --strict "$bundle" || exit 1
    linked=$(otool -L "$bundle/Contents/MacOS/Ravine") || exit 1
    swift_refs=$(printf '%s\n' "$linked" | tail -n +2 | grep -iE 'libswift|SwiftUI|/Swift\.framework|\bSwift\b' || true)
    if [ -n "$swift_refs" ]; then
      echo "blood-app-bundle: RavineBlood.app unexpectedly links Swift/SwiftUI:" >&2
      printf '%s\n' "$swift_refs" >&2
      exit 1
    fi
    swift_count=$(printf '%s\n' "$linked" | tail -n +2 | grep -ciE 'libswift|SwiftUI|/Swift\.framework|\bSwift\b' || true)
    echo "blood-app-bundle: ok ($bundle, codesign --verify --deep --strict ok, ${swift_count:-0} Swift/SwiftUI dylibs)"
  )
}

blood_app_bundle() { step blood-app-bundle blood_app_bundle_run; }

# The plan of this checkout: always run live because governance depends on git history/HEAD.
plan_check() {
  (cd "$ROOT" && "$ROOT/tools/plan/bin/plan" check) || return 1
  node "$ROOT/tools/ci/verify-checks.mjs" --root "$ROOT"
}

plan() { step plan-check plan_check; }

# acceptance_vm_out: the folder that holds the computer's kernel, libkrun and gvproxy. A linked
# worktree has no app/.vm-out of its own until one is fetched into it, so when this checkout's is
# missing one of the three, the main checkout's (the folder that holds the common git directory)
# is used when it holds all three. Assets are taken from one folder only, never mixed.
acceptance_vm_out() {
  local own="$ROOT/app/.vm-out" common main
  vm_out_complete() { [ -f "$1/Image" ] && [ -f "$1/libkrun.dylib" ] && [ -x "$1/gvproxy" ]; }
  if ! vm_out_complete "$own" && common=$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null); then
    main=$(dirname "$common")
    if [ "$main/app/.vm-out" != "$own" ] && vm_out_complete "$main/app/.vm-out"; then
      echo "acceptance: using $main/app/.vm-out" >&2
      printf '%s\n' "$main/app/.vm-out"
      return 0
    fi
  fi
  printf '%s\n' "$own"
}

# Real-stack macOS VM acceptance scenarios and clause proof manifest verification.
acceptance_check() {
  if [ "$(uname -s)" != "Darwin" ]; then
    echo "acceptance: skipped on $(uname -s) (macOS real-VM acceptance only)"
    return 0
  fi
  local zig=${ZIG:-zig} manifest vm_out cached_disk="$HOME/.cache/ravine/acceptance-base/disk.raw"
  zig_present "$zig" || return 1
  vm_out=$(acceptance_vm_out) || return 1
  local base_disk=${RAVINE_BASE_DISK:-}
  local kernel=${RAVINE_KERNEL:-}
  local libkrun=${RAVINE_LIBKRUN:-}
  local gvproxy=${RAVINE_GVPROXY:-}
  [ -n "$kernel" ] || [ ! -f "$vm_out/Image" ] || kernel="$vm_out/Image"
  [ -n "$libkrun" ] || [ ! -f "$vm_out/libkrun.dylib" ] || libkrun="$vm_out/libkrun.dylib"
  [ -n "$gvproxy" ] || [ ! -x "$vm_out/gvproxy" ] || gvproxy="$vm_out/gvproxy"
  [ -n "$base_disk" ] || [ ! -f "$cached_disk" ] || base_disk="$cached_disk"

  # The scenarios prove this tree, so what they run must be what its vm/ builds. A program named by
  # hand is the caller's own; one still taken from the folder beside it is then only told of.
  if [ -z "${RAVINE_KERNEL:-}" ] || [ -z "${RAVINE_LIBKRUN:-}" ] || [ -z "${RAVINE_GVPROXY:-}" ]; then
    "$ROOT/vm/stage.sh" --target darwin-arm64 --check --out "$vm_out" ||
      [ -n "${RAVINE_KERNEL:-}${RAVINE_LIBKRUN:-}${RAVINE_GVPROXY:-}" ] || return 1
  fi

  # Build the live engine, CLI, and hypervisor-entitled helper binaries used by the acceptance runner.
  zig_build "$zig" || return 1
  codesign --force --sign - --entitlements "$ENGINE/entitlements/ravine-helper.plist" "$ENGINE/zig-out/bin/ravine-helper" || return 1

  manifest=$(mktemp "${TMPDIR:-/tmp}/ravine-executed-checks.XXXXXX") || return 1
  RAVINE_TEMP_DIRS+=("$manifest")
  (
    RAVINE_CHECKS_MANIFEST="$manifest" \
    RAVINE_ACCEPTANCE_BIN_DIR="$ENGINE/zig-out/bin" \
    RAVINE_BASE_DISK="$base_disk" \
    RAVINE_KERNEL="$kernel" \
    RAVINE_LIBKRUN="$libkrun" \
    RAVINE_GVPROXY="$gvproxy" \
    zig_build "$zig" acceptance
  ) || return 1
  node "$ROOT/tools/ci/verify-checks.mjs" --root "$ROOT" --manifest "$manifest" --manifest-scope engine/test/acceptance/acceptance_runner.zig
}

acceptance() { step acceptance acceptance_check; }

# Every non-merge commit on HEAD must follow Conventional Commits with the 11 standard types.
# Always run live because it reads git history directly.
commits_check() {
  git -C "$ROOT" log --no-merges --format='%h%x09%s' HEAD | perl -e '
    use strict;
    use warnings;
    my $pat = qr/^(?:feat|fix|docs|style|refactor|perf|test|build|ci|chore|revert)(?:\([a-zA-Z0-9._,\/-]+\))?!?: [^\s]/;
    my ($total, $bad) = (0, 0);
    while (my $line = <STDIN>) {
      $line =~ s/\r?\n$//;
      my ($sha, $subj) = split /\t/, $line, 2;
      $subj = "" unless defined $subj;
      $total++;
      if ($subj !~ $pat) {
        print STDERR "non-conventional commit: $sha $subj\n" if $bad < 20;
        $bad++;
      }
    }
    if ($total == 0) {
      print STDERR "commits check scanned 0 commits\n";
      exit 1;
    }
    if ($bad != 0) {
      print STDERR "$bad non-conventional commit(s) found (expected <type>[(<scope>)][!]: <description>)\n";
      exit 1;
    }
    print "commits check: $total non-merge commits ok\n";
  '
}

commits() { step commits commits_check; }

# Relative links in every tracked Markdown and MDX file, offline so web links never
# make the check flaky.
lychee_links() {
  local lychee=${LYCHEE:-lychee} version key_before="" file
  local all_files=() md_files=() docs_mdx_files=()
  if ! command -v "$lychee" >/dev/null 2>&1; then
    echo "lychee $LYCHEE_VERSION is not installed (https://github.com/lycheeverse/lychee/releases/tag/lychee-v$LYCHEE_VERSION); put it on PATH or set LYCHEE" >&2
    return 1
  fi
  version=$("$lychee" --version 2>&1)
  if [ "$version" != "lychee $LYCHEE_VERSION" ]; then
    echo "lychee $LYCHEE_VERSION is required, found: $version" >&2
    return 1
  fi
  if cache_get links; then
    return 0
  fi
  key_before=$RAVINE_CACHE_KEY
  while IFS= read -r -d '' file; do
    all_files+=("$file")
    case "$file" in
      docs/src/pages/*.mdx) docs_mdx_files+=("$file") ;;
      *) md_files+=("$file") ;;
    esac
  done < <(git -C "$ROOT" ls-files -z -- '*.md' '*.mdx')
  if [ "${#all_files[@]}" -eq 0 ]; then
    echo "no tracked Markdown/MDX file found" >&2
    return 1
  fi
  if [ "${#md_files[@]}" -gt 0 ]; then
    (cd "$ROOT" && "$lychee" --offline --no-progress "${md_files[@]}") || return 1
  fi
  if [ "${#docs_mdx_files[@]}" -gt 0 ]; then
    # Vocs docs/src/pages/*.mdx resolve root-relative links against docs/src/pages/ (pages with
    # .mdx/.md extensions and index.mdx) and docs/public/ (static assets such as /screenshots/...).
    local pages_dir="$ROOT/docs/src/pages" public_dir="$ROOT/docs/public"
    local pages_re remap_args=() pub base base_re
    pages_re=$(printf '%s' "$pages_dir" | sed 's/[][\\.^$*+?(){}|]/\\&/g')
    if [ -d "$public_dir" ]; then
      while IFS= read -r -d '' pub; do
        base=$(basename "$pub")
        base_re=$(printf '%s' "$base" | sed 's/[][\\.^$*+?(){}|]/\\&/g')
        if [ -d "$pub" ]; then
          remap_args+=(--remap "^file://${pages_re}/${base_re}/ file://${public_dir}/${base}/")
        elif [ -f "$pub" ]; then
          remap_args+=(--remap "^file://${pages_re}/${base_re}$ file://${public_dir}/${base}")
        fi
      done < <(find "$public_dir" -mindepth 1 -maxdepth 1 -print0 | LC_ALL=C sort -z)
    fi
    (cd "$ROOT" && "$lychee" --offline --no-progress \
      --root-dir "$pages_dir" \
      --fallback-extensions mdx,md \
      --index-files index.mdx,index.md \
      ${remap_args[@]+"${remap_args[@]}"} \
      "${docs_mdx_files[@]}") || return 1
  fi
  cache_put links "lychee $LYCHEE_VERSION: ${#all_files[@]} markdown/mdx files ok" "${#all_files[@]}" "$key_before"
}

links() { step links lychee_links; }

# website_deps_barrier READY_FILE OK_FILE: installs website npm dependencies when any website check
# misses cache (or RAVINE_NO_CACHE=1), then signals waiting website steps without blocking `engine`
# or non-website checks on `npm ci`.
website_deps_barrier() {
  local ready_file=$1 ok_file=$2 rc=0
  RAVINE_READY_FILE=$ready_file
  if website_needs_deps; then
    npm_deps "$WEBSITE" || rc=$?
  fi
  if [ "$rc" -eq 0 ]; then
    touch "$ok_file" 2>/dev/null || rc=1
  fi
  if [ "$rc" -eq 0 ] || { [ "${RAVINE_FAIL_FAST:-1}" = "0" ] && [ "${RAVINE_IN_BG_WORKER:-0}" != "1" ]; }; then
    touch "$ready_file" 2>/dev/null || true
    RAVINE_READY_FILE=
  fi
  return "$rc"
}

# after_barrier READY_FILE OK_FILE DEP_PID COMMAND...: waits for READY_FILE (or DEP_PID exit), then
# runs COMMAND only if OK_FILE exists (failing cleanly if the prerequisite failed or died).
after_barrier() {
  local ready_file=$1 ok_file=$2 dep_pid=$3
  shift 3
  wait_barrier_file "$ready_file" "$dep_pid"
  if [ ! -f "$ok_file" ]; then
    echo "skipped: website-deps failed" >&2
    return 1
  fi
  "$@"
}

# run_parallel_waves MODE: runs fast checks concurrently using one memoized `batch-get` lookup and
# a lazy shared RAM disk (mounted only when at least one disk-using step misses cache).
# MODE=fast runs only the fast cross-OS gate (used by CI's `fast` job); MODE=all also launches
# `engine` and `app` immediately at t=0 alongside the fast wave:
#   engine.preflight -> ready_file -> app.build -> (fast_done_file) -> app.swift_tests (~6s,
#   uncontended CPUs, fast fail-fast!) -> app_done_file -> engine.tests+sims (uncontended CPUs).
# Uses a Bash 3.2-safe fail-fast poll loop (`RAVINE_FAIL_FAST`, default 1) across all jobs.
run_parallel_waves() {
  local mode=$1 coord_dir batch_dir engine_plan_file dir ready_file fast_done_file app_done_file engine_pid deps_ready deps_ok deps_pid
  local parent_pid=$$ fail_fast=${RAVINE_FAIL_FAST:-1}
  local batch_ok=0 engine_plan_ok=0 need_ramdisk=0 engine_or_app_ran=0
  local names=() pids=() logs=() groups=() done_flags=()
  local fast_remaining=0 heavy_remaining=0 fast_signaled=0
  local count i pid rc rc_file ticks=0 check_proc progressed vw
  prefer_direct_git

  coord_dir=$(mktemp -d "${TMPDIR:-/tmp}/ravine-par-coord-${mode}.XXXXXX") || { failed+=("$mode"); return 1; }
  RAVINE_TEMP_DIRS+=("$coord_dir")
  batch_dir="$coord_dir/batch"
  engine_plan_file="$coord_dir/engine-plan.json"

  if [ "${RAVINE_NO_CACHE:-0}" != "1" ]; then
    if [ "$mode" = "fast" ]; then
      if batch_cache_prepare "$batch_dir" \
        website-typecheck website-tests website-build plan-tests workshop-tests ci-checks-tests vm-stage-tests links; then
        batch_ok=1
      fi
    else
      if node "$ROOT/tools/ci/cache.mjs" batch-get \
        website-typecheck website-tests website-build plan-tests workshop-tests ci-checks-tests vm-stage-tests links app \
        --root "$ROOT" --materialize-dir "$batch_dir" \
        --engine-plan-out "$engine_plan_file" --engine-plan-group all >/dev/null 2>&1; then
        batch_ok=1
        [ -s "$engine_plan_file" ] && engine_plan_ok=1
      fi
    fi
  fi

  if [ "$batch_ok" -eq 1 ]; then
    export RAVINE_BATCH_CACHE_DIR="$batch_dir"
  fi

  if [ "${RAVINE_NO_CACHE:-0}" = "1" ] || [ "$batch_ok" -eq 0 ]; then
    need_ramdisk=1
    [ "$mode" != "fast" ] && engine_or_app_ran=1
  else
    if [ ! -f "$batch_dir/website-tests.hit" ] \
      || [ ! -f "$batch_dir/plan-tests.hit" ] \
      || [ ! -f "$batch_dir/workshop-tests.hit" ] \
      || [ ! -f "$batch_dir/ci-checks-tests.hit" ]; then
      need_ramdisk=1
    fi
    if [ "$mode" != "fast" ]; then
      if [ "$(uname -s)" = "Darwin" ] && [ ! -f "$batch_dir/app.hit" ]; then
        need_ramdisk=1
        engine_or_app_ran=1
      fi
      if [ "$engine_plan_ok" -eq 0 ]; then
        need_ramdisk=1
        engine_or_app_ran=1
      else
        local ep_expected_prod="" ep_expected_tiny=""
        if ep_expected_prod=$(tested_roots prod 2>/dev/null) \
          && ep_expected_tiny=$(tested_roots tiny 2>/dev/null) \
          && load_engine_plan_vars "$engine_plan_file" \
          && [ "$EP_preflight_total" -eq 1 ] \
          && [ "$EP_prod_total" -eq "$ep_expected_prod" ] \
          && [ "$EP_tiny_total" -eq "$ep_expected_tiny" ] \
          && [ "$EP_sims_total" -eq 6 ]; then
          if [ "$EP_prod_miss_count" -gt 0 ] || [ "$EP_tiny_miss_count" -gt 0 ]; then
            need_ramdisk=1
          fi
          if [ "$EP_misses_count" -gt 0 ]; then
            engine_or_app_ran=1
          fi
        else
          need_ramdisk=1
          engine_or_app_ran=1
        fi
      fi
    fi
  fi

  if [ "$need_ramdisk" -eq 1 ]; then
    setup_ramdisk
  fi

  vw=$(vitest_worker_flags)
  dir=$(mktemp -d "${TMPDIR:-/tmp}/ravine-par-${mode}.XXXXXX") || {
    [ "$batch_ok" -eq 1 ] && unset RAVINE_BATCH_CACHE_DIR
    rm -rf "$coord_dir"
    failed+=("$mode")
    return 1
  }
  RAVINE_TEMP_DIRS+=("$dir")

  launch() {
    local group=$1 name=$2 idx=${#names[@]}
    shift 2
    names+=("$name")
    logs+=("$dir/$idx.log")
    groups+=("$group")
    done_flags+=(0)
    run_step_bg "$name" "$dir/$idx.log" "$@"
    pid=$RAVINE_LAST_BG_PID
    pids+=("$pid")
    RAVINE_BG_PIDS+=("$pid")
    if [ "$group" = "heavy" ]; then
      heavy_remaining=$((heavy_remaining + 1))
    else
      fast_remaining=$((fast_remaining + 1))
    fi
  }

  if [ "$mode" != "fast" ]; then
    ready_file="$coord_dir/zig-build-ready"
    fast_done_file="$coord_dir/fast-wave-done"
    app_done_file="$coord_dir/app-done"
    if [ "$engine_plan_ok" -eq 1 ]; then
      export RAVINE_ENGINE_PLAN_FILE="$engine_plan_file"
    fi
    launch heavy engine zig_engine "$ready_file" "" "$fast_done_file" "$parent_pid" "$app_done_file" "$parent_pid"
    engine_pid=$RAVINE_LAST_BG_PID
    if [ "$engine_plan_ok" -eq 1 ]; then
      unset RAVINE_ENGINE_PLAN_FILE
    fi
    launch heavy app mac_app "$ready_file" "$engine_pid" "" "$fast_done_file" "$parent_pid" "$app_done_file"
  fi

  if website_needs_deps && { [ ! -s "$WEBSITE/node_modules/.package-lock.json" ] || [ "$WEBSITE/package-lock.json" -nt "$WEBSITE/node_modules/.package-lock.json" ]; }; then
    deps_ready="$coord_dir/website-deps-ready"
    deps_ok="$coord_dir/website-deps-ok"
    launch fast website-deps website_deps_barrier "$deps_ready" "$deps_ok"
    deps_pid=$RAVINE_LAST_BG_PID
    launch fast website-typecheck after_barrier "$deps_ready" "$deps_ok" "$deps_pid" typecheck_check
    launch fast website-tests after_barrier "$deps_ready" "$deps_ok" "$deps_pid" cached_node_suite website-tests 2 "$WEBSITE" -- "$vw"
    launch fast website-build after_barrier "$deps_ready" "$deps_ok" "$deps_pid" build_check
  else
    launch fast website-typecheck typecheck_check
    launch fast website-tests cached_node_suite website-tests 2 "$WEBSITE" -- "$vw"
    launch fast website-build build_check
  fi

  launch fast tests-verdict node_tests_selfcheck
  launch fast plan-tests cached_node_suite plan-tests 1 "$ROOT/tools/plan"
  launch fast workshop-tests cached_node_suite workshop-tests 1 "$ROOT/tools/workshop"
  launch fast ci-checks-tests ci_checks_suite
  launch fast vm-stage-tests vm_stage_tests
  launch fast blood-pin blood_pin_check
  launch fast plan-check plan_check
  launch fast commits commits_check
  launch fast links lychee_links

  if [ "$mode" = "fast" ]; then
    launch fast app-cross-os app_cross_os
  fi

  count=${#pids[@]}
  while [ $((fast_remaining + heavy_remaining)) -gt 0 ]; do
    progressed=0
    check_proc=0
    if [ $((ticks % 10)) -eq 9 ]; then
      check_proc=1
    fi
    i=0
    while [ "$i" -lt "$count" ]; do
      if [ "${done_flags[$i]}" -eq 0 ]; then
        pid=${pids[$i]}
        rc_file="${logs[$i]}.rc"
        if [ -f "$rc_file" ] || { [ "$check_proc" -eq 1 ] && pid_has_exited "$pid"; }; then
          drain_worker_pgid "$pid" "$rc_file"
          rc=0
          wait "$pid" || rc=$?
          done_flags[$i]=1
          progressed=1
          remove_bg_pid "$pid"
          if [ "${groups[$i]}" = "heavy" ]; then
            heavy_remaining=$((heavy_remaining - 1))
          else
            fast_remaining=$((fast_remaining - 1))
          fi
          if [ "$rc" -eq 0 ]; then
            cat "${logs[$i]}"
          else
            cat "${logs[$i]}" >&2
            failed+=("${names[$i]}")
            if [ "$fail_fast" != "0" ]; then
              stop_bg_jobs
              RAVINE_BG_PIDS=()
              [ "$batch_ok" -eq 1 ] && unset RAVINE_BATCH_CACHE_DIR
              rm -rf "$dir" "$coord_dir"
              return 1
            fi
          fi
          if [ "${names[$i]}" = "engine" ] && [ -n "${ready_file:-}" ]; then
            touch "$ready_file" 2>/dev/null || true
          fi
          if [ "${names[$i]}" = "app" ] && [ -n "${app_done_file:-}" ]; then
            touch "$app_done_file" 2>/dev/null || true
          fi
        fi
      fi
      i=$((i + 1))
    done

    if [ "$fast_remaining" -eq 0 ] && [ "$fast_signaled" -eq 0 ]; then
      fast_signaled=1
      if [ -n "${fast_done_file:-}" ] && ! touch "$fast_done_file"; then
        echo "check.sh: failed to create $fast_done_file" >&2
        stop_bg_jobs
        RAVINE_BG_PIDS=()
        failed+=("$mode")
        [ "$batch_ok" -eq 1 ] && unset RAVINE_BATCH_CACHE_DIR
        rm -rf "$dir" "$coord_dir"
        return 1
      fi
    fi

    if [ $((fast_remaining + heavy_remaining)) -gt 0 ] && [ "$progressed" -eq 0 ]; then
      sleep 0.1
      ticks=$((ticks + 1))
    fi
  done

  RAVINE_BG_PIDS=()
  [ "$batch_ok" -eq 1 ] && unset RAVINE_BATCH_CACHE_DIR
  rm -rf "$dir" "$coord_dir"
  if [ "$mode" != "fast" ] && [ "$engine_or_app_ran" -eq 1 ] && [ "${#failed[@]}" -eq 0 ]; then
    prune_zig_cache
  fi
}

fast_gate() { run_parallel_waves fast; }
run_parallel_all() { run_parallel_waves all; }

usage() {
  echo "usage: check.sh [all|parallel|fast-gate|deps|typecheck|tests|build|engine|engine-tests|engine-sims|app|blood-pin|blood-check|blood-refusals|blood-shim-tests|blood-linux-shim-tests|blood-tests|blood-app-bundle|plan|commits|links|acceptance]" >&2
}

part=${1:-all}
if [ $# -gt 1 ]; then
  usage
  exit 2
fi
case "$part" in
  -h | --help) usage; exit 0 ;;
  all | parallel) run_parallel_all ;;
  fast-gate) fast_gate ;;
  engine-tests) engine_tests ;;
  engine-sims) engine_sims ;;
  blood-pin) blood_pin ;;
  blood-check) blood_check ;;
  blood-refusals) blood_refusals ;;
  blood-shim-tests) blood_shim_tests ;;
  blood-linux-shim-tests) blood_linux_shim_tests ;;
  blood-tests) blood_tests ;;
  blood-app-bundle) blood_app_bundle ;;
  deps | typecheck | tests | build | engine | app | plan | commits | links | acceptance) "$part" ;;
  *) die "unknown part '$part' (all, parallel, fast-gate, deps, typecheck, tests, build, engine, engine-tests, engine-sims, app, blood-pin, blood-check, blood-refusals, blood-shim-tests, blood-linux-shim-tests, blood-tests, blood-app-bundle, plan, commits, links or acceptance)" ;;
esac
finish
