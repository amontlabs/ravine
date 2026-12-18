#!/usr/bin/env bash
# The whole check of this repository. CI and the merge gate both run it.
#
#   check.sh          every part, in parallel waves with content-addressed caching
#   check.sh PART     one part: all, parallel, fast-gate, deps, typecheck, tests, build,
#                     engine, engine-tests, engine-sims, app, plan, design, commits, links or acceptance
#
# Set RAVINE_NO_CACHE=1 to bypass the content-addressed verdict cache (tools/ci/cache.mjs).
# The links part needs lychee 0.24.2: $LYCHEE when set, otherwise lychee on PATH.
# The engine and app parts need zig 0.17.1: $ZIG when set, otherwise zig on PATH.
# The app part checks the Swift boundary everywhere; the rest of it runs on macOS only, with swift
# on PATH, and elsewhere it says it is skipped.
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

LYCHEE_VERSION=0.24.2
ZIG_VERSION=0.17.1
WEBSITE=$ROOT/website
ENGINE=$ROOT/engine

RAVINE_CACHE_KEY=

cache_get() {
  local scope=$1 out rc
  RAVINE_CACHE_KEY=
  [ "${RAVINE_NO_CACHE:-0}" != "1" ] || return 1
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
  local scope
  for scope in website-typecheck website-tests website-build; do
    if ! node "$ROOT/tools/ci/cache.mjs" get "$scope" >/dev/null 2>&1; then
      return 0
    fi
  done
  return 1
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

# run_step_bg NAME LOG COMMAND...: runs one check in its own process group in the background,
# capturing its output in LOG and recording its PID/PGID in RAVINE_LAST_BG_PID.
# Worker subshells never touch parent state or RAM disks (reusing the parent's TMPDIR/ATELIER_TMP
# when a RAM disk is active) and clean up only their own child jobs and temporary files on exit.
run_step_bg() {
  local name=$1 log=$2 parent_has_ramdisk=0
  shift 2
  [ -n "${RAVINE_RAMDISK_MNT:-}" ] && parent_has_ramdisk=1
  set -m
  (
    RAVINE_IN_BG_WORKER=1
    RAVINE_BG_PIDS=()
    RAVINE_TEMP_DIRS=()
    RAVINE_READY_FILE=
    RAVINE_DONE_FILE=
    RAVINE_RAMDISK_DEV=
    RAVINE_RAMDISK_CONTAINER=
    RAVINE_RAMDISK_MNT=
    if [ "$parent_has_ramdisk" -eq 1 ]; then
      export RAVINE_NO_RAMDISK=1
    fi
    worker_cleanup() {
      if [ -n "${RAVINE_READY_FILE:-}" ]; then
        touch "$RAVINE_READY_FILE" 2>/dev/null || true
        RAVINE_READY_FILE=
      fi
      stop_bg_jobs
      cleanup_temp_dirs
      if [ -n "${RAVINE_DONE_FILE:-}" ]; then
        touch "$RAVINE_DONE_FILE" 2>/dev/null || true
        RAVINE_DONE_FILE=
      fi
    }
    trap 'worker_cleanup' EXIT
    trap 'worker_cleanup; exit 130' INT
    trap 'worker_cleanup; exit 143' TERM
    local started=$SECONDS
    echo "== $name: $*"
    if "$@"; then
      echo "== $name: ok ($((SECONDS - started)) s)"
    else
      echo "== $name: FAILED ($((SECONDS - started)) s)" >&2
      exit 1
    fi
  ) </dev/null >"$log" 2>&1 &
  RAVINE_LAST_BG_PID=$!
  set +m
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

# Every test suite, run concurrently and reported in order: the verdict check, the website's
# (node --test, then vitest), the plan tool's, the Workshop tool's, and the CI checks verifier's.
tests() {
  prefer_direct_git
  setup_ramdisk
  local dir names pids logs i pid vw
  vw=$(vitest_worker_flags)
  names=(tests-verdict website-tests plan-tests workshop-tests ci-checks-tests)
  dir=$(mktemp -d "${TMPDIR:-/tmp}/ravine-tests-par.XXXXXX") || { failed+=(tests); return 1; }
  RAVINE_TEMP_DIRS+=("$dir")
  logs=("$dir/0.log" "$dir/1.log" "$dir/2.log" "$dir/3.log" "$dir/4.log")
  pids=()
  run_step_bg tests-verdict "${logs[0]}" node_tests_selfcheck
  pid=$RAVINE_LAST_BG_PID; pids+=("$pid"); RAVINE_BG_PIDS+=("$pid")
  run_step_bg website-tests "${logs[1]}" cached_node_suite website-tests 2 "$WEBSITE" -- "$vw"
  pid=$RAVINE_LAST_BG_PID; pids+=("$pid"); RAVINE_BG_PIDS+=("$pid")
  run_step_bg plan-tests "${logs[2]}" cached_node_suite plan-tests 1 "$ROOT/tools/plan"
  pid=$RAVINE_LAST_BG_PID; pids+=("$pid"); RAVINE_BG_PIDS+=("$pid")
  run_step_bg workshop-tests "${logs[3]}" cached_node_suite workshop-tests 1 "$ROOT/tools/workshop"
  pid=$RAVINE_LAST_BG_PID; pids+=("$pid"); RAVINE_BG_PIDS+=("$pid")
  run_step_bg ci-checks-tests "${logs[4]}" ci_checks_suite
  pid=$RAVINE_LAST_BG_PID; pids+=("$pid"); RAVINE_BG_PIDS+=("$pid")
  for i in 0 1 2 3 4; do
    if wait "${pids[$i]}"; then
      cat "${logs[$i]}"
    else
      cat "${logs[$i]}" >&2
      failed+=("${names[$i]}")
    fi
  done
  RAVINE_BG_PIDS=()
  rm -rf "$dir"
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
    node --test "$ROOT/tools/ci/verify-checks.test.mjs" "$ROOT/tools/ci/cache.test.mjs" 2>&1 | tee "$log"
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
    # suite NAME [TEXT...]: a suite with one test file per TEXT, run by node --test into NAME.log.
    suite() {
      local name=$1 text i=0
      shift
      mkdir -p "$dir/$name/test"
      for text in "$@"; do
        i=$((i + 1))
        printf '%s\n' "$text" >"$dir/$name/test/t$i.test.mjs"
      done
      (cd "$dir/$name" && node --test test/ >"$dir/$name.log" 2>&1)
      return 0
    }
    taken() { node_tests_verdict "$dir/$1.log" "${2:-1}" >/dev/null 2>&1; }
    vitest_tests() { printf ' Test Files  1 passed (1)\n      Tests  %s\n' "$1" >>"$dir/$2.log"; }
    suite passed "$head test('a', () => {}); test('s', { skip: 'off' }, () => {}); test.todo('t');"
    taken passed || { echo "check.sh: a suite whose test passed was refused" >&2; status=1; }
    (cd "$dir/passed" && FORCE_COLOR=1 node --test test/ >"$dir/colored.log" 2>&1)
    taken colored || { echo "check.sh: a suite whose test passed, in color, was refused" >&2; status=1; }
    suite empty
    taken empty && { echo "check.sh: a suite with no test file was taken" >&2; status=1; }
    suite none '// no test here' "$head test('a', () => {});"
    taken none && { echo "check.sh: a suite with a file that holds no test was taken" >&2; status=1; }
    suite skipped "$head test('s', { skip: 'off' }, () => {}); test.todo('t', () => { throw new Error('t'); });"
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
    suite expected "$head test('a', () => {}); test('k', { expectFailure: true }, () => { throw new Error('k'); });"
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

# cached_node_suite SCOPE RUNS DIR [ARG...]: cache-aware wrapper around node_suite.
cached_node_suite() {
  local scope=$1 runs=$2 dir=$3 key_before="" verdict_file line count verdict
  shift 3
  if cache_get "$scope"; then
    return 0
  fi
  key_before=$RAVINE_CACHE_KEY
  verdict_file=$(mktemp "${TMPDIR:-/tmp}/ravine-node-verdict.XXXXXX") || return 1
  RAVINE_TEMP_DIRS+=("$verdict_file")
  if RAVINE_NODE_VERDICT_FILE=$verdict_file node_suite "$runs" "$dir" "$@"; then
    line=$(cat "$verdict_file")
    rm -f "$verdict_file"
    count=${line%%$'\t'*}
    verdict=${line#*$'\t'}
    cache_put "$scope" "$verdict" "$count" "$key_before"
  else
    rm -f "$verdict_file"
    return 1
  fi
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

# zig_engine_preflight ZIG TARGET_FLAG: checks header, builds default artifacts, and runs check-source.
zig_engine_preflight() {
  local zig=$1 target_flag=${2:-}
  (cd "$ENGINE" && "${CC:-cc}" -std=c11 -Wall -Wextra -Werror -fsyntax-only include/ravine_client.h) || return 1
  (cd "$ENGINE" && "$zig" build ${target_flag:+"$target_flag"}) || return 1
  (cd "$ENGINE" && "$zig" build check-source ${target_flag:+"$target_flag"}) || return 1
}

# zig_engine_tests: C header, build, source check, prod tests, tiny tests, and debug C-API tests.
# Used directly by CI's engine-tests job and check.sh engine-tests.
zig_engine_tests() {
  local zig=${ZIG:-zig} target_flag key_before="" log_dir p1 p2 s1 s2 prod_n tiny_n count parent_has_ramdisk=0
  prefer_direct_git
  zig_present "$zig" || return 1
  zig_tests_selfcheck || return 1
  if cache_get engine-tests; then
    return 0
  fi
  key_before=$RAVINE_CACHE_KEY
  setup_ramdisk
  [ -n "${RAVINE_RAMDISK_MNT:-}" ] && parent_has_ramdisk=1
  target_flag=$(zig_target_flags)

  if [ -n "${CI:-}" ]; then
    echo "== engine-tests: preflight"
    zig_engine_preflight "$zig" "$target_flag" || return 1
    echo "== engine-tests: prod tests"
    (cd "$ENGINE" && zig_tests "$zig" ${target_flag:+"$target_flag"}) || return 1
    echo "== engine-tests: tiny tests"
    (cd "$ENGINE" && zig_tests "$zig" ${target_flag:+"$target_flag"} -Dlimits_profile=tiny) || return 1
    echo "== engine-tests: debug C-API tests"
    (cd "$ENGINE" && "$zig" build test-c-api --summary all -Drerun=true ${target_flag:+"$target_flag"} -Doptimize=debug) || return 1
  else
    zig_engine_preflight "$zig" "$target_flag" || return 1
    (cd "$ENGINE" && zig_tests "$zig" ${target_flag:+"$target_flag"}) || return 1

    log_dir=$(mktemp -d "${TMPDIR:-/tmp}/ravine-engine-tests-par.XXXXXX") || return 1
    RAVINE_TEMP_DIRS+=("$log_dir")
    [ "${RAVINE_IN_BG_WORKER:-0}" != "1" ] && set -m
    (
      trap - EXIT INT TERM
      RAVINE_BG_PIDS=()
      RAVINE_TEMP_DIRS=()
      RAVINE_READY_FILE=
      RAVINE_RAMDISK_DEV=
      RAVINE_RAMDISK_CONTAINER=
      RAVINE_RAMDISK_MNT=
      [ "$parent_has_ramdisk" -eq 1 ] && export RAVINE_NO_RAMDISK=1
      cd "$ENGINE" && zig_tests "$zig" ${target_flag:+"$target_flag"} -Dlimits_profile=tiny
    ) </dev/null >"$log_dir/tiny.log" 2>&1 &
    p1=$!
    RAVINE_BG_PIDS=("$p1")
    (
      trap - EXIT INT TERM
      RAVINE_BG_PIDS=()
      RAVINE_TEMP_DIRS=()
      RAVINE_READY_FILE=
      RAVINE_RAMDISK_DEV=
      RAVINE_RAMDISK_CONTAINER=
      RAVINE_RAMDISK_MNT=
      [ "$parent_has_ramdisk" -eq 1 ] && export RAVINE_NO_RAMDISK=1
      cd "$ENGINE" && "$zig" build test-c-api ${target_flag:+"$target_flag"} -Doptimize=debug
    ) </dev/null >"$log_dir/capi.log" 2>&1 &
    p2=$!
    RAVINE_BG_PIDS+=("$p2")
    [ "${RAVINE_IN_BG_WORKER:-0}" != "1" ] && set +m
    wait "$p1"; s1=$?
    wait "$p2"; s2=$?
    RAVINE_BG_PIDS=()
    if [ "$s1" -ne 0 ]; then cat "$log_dir/tiny.log" >&2; else cat "$log_dir/tiny.log"; fi
    if [ "$s2" -ne 0 ]; then cat "$log_dir/capi.log" >&2; else cat "$log_dir/capi.log"; fi
    rm -rf "$log_dir"
    if [ "$s1" -ne 0 ] || [ "$s2" -ne 0 ]; then
      return 1
    fi
  fi

  prod_n=$(tested_roots prod)
  tiny_n=$(tested_roots tiny)
  count=$((prod_n + tiny_n + 1))
  cache_put engine-tests "engine-tests: prod=$prod_n steps, tiny=$tiny_n steps, debug C-API ok" "$count" "$key_before"
}

# zig_engine_sims: builds and runs all six deterministic simulators concurrently.
# Used directly by CI's engine-sims job and check.sh engine-sims.
zig_engine_sims() {
  local zig=${ZIG:-zig} target_flag key_before=""
  prefer_direct_git
  zig_present "$zig" || return 1
  if cache_get engine-sims; then
    return 0
  fi
  key_before=$RAVINE_CACHE_KEY
  setup_ramdisk
  target_flag=$(zig_target_flags)
  if [ -n "${CI:-}" ]; then
    echo "== engine-sims: running sim, sim-tiny, loop-sim, matcher-sim, storage-sim, helper-sim"
    (cd "$ENGINE" && "$zig" build sims --summary all ${target_flag:+"$target_flag"}) || return 1
  else
    (cd "$ENGINE" && "$zig" build sims ${target_flag:+"$target_flag"}) || return 1
  fi
  cache_put engine-sims "6 simulators (sim, sim-tiny, loop-sim, matcher-sim, storage-sim, helper-sim) ok" 6 "$key_before"
}

# zig_engine [READY_FILE [DONE_FILE [FAST_DONE_FILE [PARENT_PID]]]]: full engine suite with
# pipelined Wave A (prod -> tiny) and Wave B (sims -> test-c-api debug) to eliminate idle gaps
# between waves. When READY_FILE is supplied, touches READY_FILE once preflight `zig build`
# finishes (or on early failure/cache hit/exit trap) so `app` can immediately compile against the
# warm unified Zig object cache without deadlocking. When FAST_DONE_FILE is supplied, waits for
# the fast JS/plan/website wave to finish before launching the many-core test+sim waves so
# timing-sensitive Vitest suites never starve behind 100+ Zig threads.
zig_engine() {
  local ready_file=${1:-} done_file=${2:-} fast_done_file=${3:-} parent_pid=${4:-}
  local zig=${ZIG:-zig} target_flag key_before="" log_dir p1 p2 s1 s2 prod_n tiny_n count parent_has_ramdisk=0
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
  prefer_direct_git
  if ! zig_present "$zig" || ! zig_tests_selfcheck; then
    signal_ready
    return 1
  fi
  if cache_get engine; then
    signal_ready
    return 0
  fi
  key_before=$RAVINE_CACHE_KEY
  setup_ramdisk
  [ -n "${RAVINE_RAMDISK_MNT:-}" ] && parent_has_ramdisk=1
  target_flag=$(zig_target_flags)
  if ! zig_engine_preflight "$zig" "$target_flag"; then
    signal_ready
    return 1
  fi
  signal_ready
  wait_barrier_file "$fast_done_file" "$parent_pid"
  if [ -n "$fast_done_file" ] && [ ! -f "$fast_done_file" ]; then
    echo "zig_engine: aborted before tests/sims (parent exited before fast wave completed)" >&2
    return 1
  fi

  log_dir=$(mktemp -d "${TMPDIR:-/tmp}/ravine-engine-par.XXXXXX") || return 1
  RAVINE_TEMP_DIRS+=("$log_dir")
  [ "${RAVINE_IN_BG_WORKER:-0}" != "1" ] && set -m
  (
    trap - EXIT INT TERM
    RAVINE_BG_PIDS=()
    RAVINE_TEMP_DIRS=()
    RAVINE_READY_FILE=
    RAVINE_DONE_FILE=
    RAVINE_RAMDISK_DEV=
    RAVINE_RAMDISK_CONTAINER=
    RAVINE_RAMDISK_MNT=
    [ "$parent_has_ramdisk" -eq 1 ] && export RAVINE_NO_RAMDISK=1
    cd "$ENGINE" &&
      zig_tests "$zig" ${target_flag:+"$target_flag"} &&
      zig_tests "$zig" ${target_flag:+"$target_flag"} -Dlimits_profile=tiny
  ) </dev/null >"$log_dir/tests.log" 2>&1 &
  p1=$!
  RAVINE_BG_PIDS=("$p1")
  (
    trap - EXIT INT TERM
    RAVINE_BG_PIDS=()
    RAVINE_TEMP_DIRS=()
    RAVINE_READY_FILE=
    RAVINE_DONE_FILE=
    RAVINE_RAMDISK_DEV=
    RAVINE_RAMDISK_CONTAINER=
    RAVINE_RAMDISK_MNT=
    [ "$parent_has_ramdisk" -eq 1 ] && export RAVINE_NO_RAMDISK=1
    cd "$ENGINE" &&
      "$zig" build sims ${target_flag:+"$target_flag"} &&
      "$zig" build test-c-api ${target_flag:+"$target_flag"} -Doptimize=debug
  ) </dev/null >"$log_dir/sims_capi.log" 2>&1 &
  p2=$!
  RAVINE_BG_PIDS+=("$p2")
  [ "${RAVINE_IN_BG_WORKER:-0}" != "1" ] && set +m
  wait "$p1"; s1=$?
  wait "$p2"; s2=$?
  RAVINE_BG_PIDS=()
  if [ "$s1" -ne 0 ]; then cat "$log_dir/tests.log" >&2; else cat "$log_dir/tests.log"; fi
  if [ "$s2" -ne 0 ]; then cat "$log_dir/sims_capi.log" >&2; else cat "$log_dir/sims_capi.log"; fi
  rm -rf "$log_dir"
  if [ "$s1" -ne 0 ] || [ "$s2" -ne 0 ]; then
    return 1
  fi

  prod_n=$(tested_roots prod)
  tiny_n=$(tested_roots tiny)
  count=$((prod_n + tiny_n + 6 + 1))
  cache_put engine "engine: prod=$prod_n steps, tiny=$tiny_n steps, 6 sims, debug C-API ok" "$count" "$key_before"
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
# and verifies profile-aware expected-step counting (`tested_roots prod` vs `tiny`).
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
    exit "$status"
  )
}

# zig_tests ZIG [OPTION...]: runs every test step of the engine for its profile, none from its
# cache, and fails unless each module that runs its tests ran some (`tests_verdict`).
zig_tests() {
  (
    local zig=$1 log log_q status expected profile=prod arg
    shift
    for arg in "$@"; do
      case "$arg" in
        -Dlimits_profile=tiny) profile=tiny ;;
      esac
    done
    expected=$(tested_roots "$profile") || exit 1
    log=$(mktemp "${TMPDIR:-/tmp}/ravine-engine-tests.XXXXXX") || exit 1
    log_q=$(printf '%q' "$log")
    trap "rm -f $log_q" EXIT
    trap "rm -f $log_q; exit 130" INT
    trap "rm -f $log_q; exit 143" TERM
    if [ -n "${CI:-}" ]; then
      "$zig" build test --summary all -Drerun=true "$@" 2>&1 | tee "$log"
      status=${PIPESTATUS[0]}
    else
      "$zig" build test --summary all -Drerun=true "$@" >"$log" 2>&1
      status=$?
    fi
    if [ "$status" -ne 0 ]; then
      [ -n "${CI:-}" ] || cat "$log" >&2
    elif ! tests_verdict "$log" "$expected" | sed "s/^/zig build test $*: /"; then
      echo "zig build test $*: the test steps did not all run" >&2
      status=1
    fi
    exit "$status"
  )
}

engine() { step engine zig_engine; }
engine_tests() { step engine-tests zig_engine_tests; }
engine_sims() { step engine-sims zig_engine_sims; }

# The marks Swift Testing starts its own lines with: a test or suite started, passed, failed,
# passed with a known issue, did not run to its end (skipped or cancelled), and details.
SWIFT_TESTING_MARK='(◇|✔|✘|━|➜|↳)'

# swift_tests_verdict LOG: fails unless the swift test run of LOG passed with at least one test,
# and every test ran to its end with no issue (`every-check-runs`). Only the runners' own lines
# count, so a test named with the word skipped, or a line a test printed, changes nothing. The
# summary counts skipped and cancelled tests among those it ran, so they are looked for apart. An
# XCTest failure that XCTExpectFailure expected, XCTest's known issue, counts in no summary: its
# own lines are looked for.
swift_tests_verdict() {
  local log=$1 summary count bad
  bad=$(grep -E "^✘ |^➜ |^$SWIFT_TESTING_MARK (Test|Suite) .* with [1-9][0-9]* known issues?\.\$|^Test Case '.*' skipped \(|with [1-9][0-9]* tests? skipped|^XCTExpectFailure: |:[0-9]+: Expected failure in -\[" "$log" | head -n 20)
  if [ -n "$bad" ]; then
    echo "a test failed, was skipped, was cancelled or has a known issue:" >&2
    printf '%s\n' "$bad" >&2
    return 1
  fi
  summary=$(grep -E '^✔ Test run with [0-9]+ tests? in [0-9]+ suites? passed after [0-9.]+ seconds\.$' "$log" | tail -n 1)
  if [ -z "$summary" ]; then
    echo "no passing Swift Testing summary" >&2
    return 1
  fi
  count=$(printf '%s\n' "$summary" | sed -E 's/^✔ Test run with ([0-9]+) tests?.*/\1/')
  if [ "$count" -eq 0 ]; then
    echo "the run held no test: $summary" >&2
    return 1
  fi
  printf '%s\n' "${summary#✔ }"
}

# swift_tests_failures LOG: prints up to 80 lines of LOG that name what failed in a swift test run.
# Progress lines (`◇`, `✔`, `➜`) are skipped first so parameterised test labels like `error:` in
# `malformedManifestsAreRefused(from:to:error:)` never crowd out the real failures.
swift_tests_failures() {
  awk '
    {
      gsub(/\033\[[0-9;]*m/, "")
      if ($0 ~ /^(◇|✔|➜) /) next
      if ($0 ~ /^✘ |^[[:space:]]*↳ |recorded an issue|^Test Case \047.*\047 failed|(^|:[0-9]+: )error:|Fatal error:/) {
        print
        if (++n >= 80) exit
      }
    }
  ' "$1"
}

# swift_tests_selfcheck: the verdict and failure filter on a swift test run catch what they must
# (`check-must-catch-a-fault`). It takes a run whose tests all passed, with a test named with the
# word skipped and a line a test printed with it. It refuses a run that held no test, one with a
# skipped test, a skipped suite, a cancelled test, a known issue, a failed test, an XCTest test
# skipped, an XCTest failure XCTExpectFailure expected, one with no summary, and one whose only
# summary is a line a test printed. It also checks that `swift_tests_failures` drops parameterised
# `◇` lines containing `error:` while keeping Swift Testing, XCTest, SwiftPM and fatal failures.
# swift_test_targets PACKAGE_SWIFT: prints each active `.testTarget(name: "...")` declared in
# PACKAGE_SWIFT (ignoring // and nested /* ... */ comments), sorted cleanly.
swift_test_targets() {
  local manifest=$1
  [ -f "$manifest" ] || { echo "swift test: missing manifest $manifest" >&2; return 1; }
  perl -e '
    use strict;
    use warnings;
    my $file = shift @ARGV;
    open my $fh, "<", $file or die "swift test: cannot open $file: $!\n";
    my $t = do { local $/; <$fh> };
    close $fh;
    $t =~ s/\r\n/\n/g;
    my $o = "";
    pos($t) = 0;
    while (pos($t) < length $t) {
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
      elsif ($t =~ /\G("(?:\\.|[^"\\])*")/gcs) { $o .= $1 }
      elsif ($t =~ /\G([^\/*"]+)/gc) { $o .= $1 }
      else { $t =~ /\G(.)/gcs; $o .= $1 }
    }
    my @targets;
    my %seen;
    while ($o =~ /\.testTarget\s*\(\s*name\s*:\s*"([^"]+)"/gs) {
      if (!$seen{$1}++) { push @targets, $1; }
    }
    if (!@targets) {
      print STDERR "swift test: no .testTarget(name: ...) found in $file\n";
      exit 1;
    }
    for my $name (sort @targets) {
      print "$name\n";
    }
  ' "$manifest"
}

# swift_test_shard_filters TARGET SHARDS: reads newline-delimited test IDs emitted by
# `swiftpm-testing-helper --list-tests` on stdin, validates that every entry belongs to TARGET with
# no duplicates, and prints up to SHARDS lines of `<expected_count>\t<anchored_regex>` partitioning
# every discovered test round-robin across shards.
swift_test_shard_filters() {
  local target=$1 shards=$2
  perl -e '
    use strict;
    use warnings;
    my ($target, $shards) = @ARGV;
    die "swift test shard: invalid arguments\n"
      unless defined $target && $target ne "" && defined $shards && $shards =~ /^[1-9][0-9]*$/;
    my $prefix = "$target.";
    my @tests;
    my %seen;
    while (my $line = <STDIN>) {
      $line =~ s/\r?\n$//;
      next if $line eq "";
      if (index($line, $prefix) != 0 || $line =~ /[\t\0]/) {
        print STDERR "swift test shard: unexpected test id for $target: $line\n";
        exit 1;
      }
      if ($seen{$line}++) {
        print STDERR "swift test shard: duplicate test id: $line\n";
        exit 1;
      }
      push @tests, $line;
    }
    if (!@tests) {
      print STDERR "swift test shard: no tests discovered for $target\n";
      exit 1;
    }
    for my $t (@tests) {
      my $pos = 0;
      while ((my $slash = index($t, "/", $pos)) != -1) {
        my $pfx = substr($t, 0, $slash);
        if ($seen{$pfx}) {
          print STDERR "swift test shard: prefix collision: $pfx vs $t\n";
          exit 1;
        }
        $pos = $slash + 1;
      }
    }
    $shards = scalar(@tests) if $shards > scalar(@tests);
    my @buckets = map { [] } (1 .. $shards);
    for (my $i = 0; $i < @tests; $i++) {
      push @{ $buckets[$i % $shards] }, $tests[$i];
    }
    for my $b (@buckets) {
      my @escaped = map {
        my $s = $_;
        $s =~ s/([\\\.\+\*\?\^\$\(\)\[\]\{\}\|])/\\$1/g;
        $s;
      } @$b;
      print scalar(@escaped), "\t^(", join("|", @escaped), ")(/|\$)\n";
    }
  ' "$target" "$shards"
}

swift_tests_selfcheck() {
  (
    local dir dir_q log fake_pkg status=0 out i parsed
    dir=$(mktemp -d "${TMPDIR:-/tmp}/ravine-app-selfcheck.XXXXXX") || exit 1
    dir_q=$(printf '%q' "$dir")
    trap "rm -rf $dir_q" EXIT
    trap "rm -rf $dir_q; exit 130" INT
    trap "rm -rf $dir_q; exit 143" TERM
    log="$dir/run.log"
    fake_pkg="$dir/Package.swift"
    swift_run() {
      printf '\t Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.001) seconds\n'
      printf '◇ Test run started.\n'
      printf '%s\n' "$@"
    }
    taken() {
      swift_run "$@" >"$log"
      swift_tests_verdict "$log" >/dev/null 2>&1
    }
    taken '◇ Test "restore is skipped: the head holds" started.' 'engine: Test connection skipped.' \
      '✔ Test "restore is skipped: the head holds" passed after 0.001 seconds.' '✔ Test a() passed after 0.001 seconds.' \
      '✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' ||
      { echo "check.sh: a run whose every test passed was refused" >&2; status=1; }
    taken '✔ Test run with 0 tests in 0 suites passed after 0.001 seconds.' &&
      { echo "check.sh: a run that held no test was taken" >&2; status=1; }
    taken '➜ Test b() skipped: "off"' '✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' &&
      { echo "check.sh: a run with a skipped test was taken" >&2; status=1; }
    taken '➜ Suite S skipped.' '✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' &&
      { echo "check.sh: a run with a skipped suite was taken" >&2; status=1; }
    taken '➜ Test c() was cancelled after 0.001 seconds: "not now"' '✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' &&
      { echo "check.sh: a run with a cancelled test was taken" >&2; status=1; }
    taken '━ Test k() passed after 0.001 seconds with 1 known issue.' \
      '━ Test run with 2 tests in 1 suite passed after 0.001 seconds with 1 known issue.' &&
      { echo "check.sh: a run with a known issue was taken" >&2; status=1; }
    taken '✘ Test a() failed after 0.001 seconds with 1 issue.' '✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' &&
      { echo "check.sh: a run with a failed test was taken" >&2; status=1; }
    taken "Test Case '-[T.X testSkip]' skipped (0.001 seconds)." \
      '	 Executed 1 test, with 1 test skipped and 0 failures (0 unexpected) in 0.001 (0.001) seconds' \
      '✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' &&
      { echo "check.sh: a run with an XCTest test skipped was taken" >&2; status=1; }
    taken 'XCTExpectFailure: matcher accepted Assertion Failure at T.swift:4: XCTAssertEqual failed: ("1") is not equal to ("2")' \
      "T.swift:4: Expected failure in -[T.X testKnown]: XCTAssertEqual failed: (\"1\") is not equal to (\"2\")Reason: (known bug)" \
      "Test Case '-[T.X testKnown]' passed (0.001 seconds)." \
      '	 Executed 1 test, with 0 failures (0 unexpected) in 0.001 (0.001) seconds' \
      '✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' &&
      { echo "check.sh: a run with an XCTest expected failure was taken" >&2; status=1; }
    taken '✔ Test a() passed after 0.001 seconds.' &&
      { echo "check.sh: a run with no summary was taken" >&2; status=1; }
    taken '✔ Test a() passed after 0.001 seconds.' 'engine: ✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' &&
      { echo "check.sh: a run whose only summary a test printed was taken" >&2; status=1; }
    : >"$log"
    for i in $(seq 1 100); do
      printf '◇ Test case passing 3 arguments from → "a", to → "b", error → badVersion at v to malformedManifestsAreRefused(from:to:error:) started.\n' >>"$log"
      printf '✔ Test case passing 3 arguments from → "a", to → "b", error → badVersion at v to malformedManifestsAreRefused(from:to:error:) passed after 0.001 seconds.\n' >>"$log"
    done
    printf 'engine: error: expected negative check\n' >>"$log"
    printf '\033[31m✘\033[0m Test foo() recorded an issue at T.swift:9:5: Expectation failed\n' >>"$log"
    printf '↳ first sync timed out\n' >>"$log"
    printf '✘ Test foo() failed after 5.001 seconds with 1 issue.\n' >>"$log"
    printf 'T.swift:4: error: -[T.X testBad] : XCTAssertEqual failed\n' >>"$log"
    printf "Test Case '-[T.X testBad]' failed (0.002 seconds).\n" >>"$log"
    printf 'error: no tests found\n' >>"$log"
    printf 'App.swift:12: Fatal error: unexpected nil\n' >>"$log"
    out=$(swift_tests_failures "$log")
    if printf '%s\n' "$out" | grep -qE '^(◇|✔|➜) |engine: error:'; then
      echo "check.sh: swift_tests_failures kept a progress or benign log line" >&2
      status=1
    fi
    for i in 'Test foo() recorded an issue' '↳ first sync timed out' 'Test foo() failed' \
      'T.swift:4: error:' "Test Case '-[T.X testBad]' failed" 'error: no tests found' 'Fatal error: unexpected nil'; do
      if ! printf '%s\n' "$out" | grep -Fq "$i"; then
        echo "check.sh: swift_tests_failures missed: $i" >&2
        status=1
      fi
    done

    cat >"$fake_pkg" <<'EOF'
let package = Package(
    targets: [
        // .testTarget(name: "CommentedOutTests"),
        /* outer /* inner */ .testTarget(name: "BlockCommentTests"), */
        .testTarget(
            name: "AlphaTests",
            dependencies: []
        ),
        .testTarget(name: "BetaTests"),
    ]
)
EOF
    parsed=$(swift_test_targets "$fake_pkg" | tr '\n' ',')
    if [ "$parsed" != "AlphaTests,BetaTests," ]; then
      echo "check.sh: swift_test_targets parsed '$parsed', expected 'AlphaTests,BetaTests,'" >&2
      status=1
    fi
    printf 'let package = Package(targets: [])\n' >"$fake_pkg"
    if swift_test_targets "$fake_pkg" >/dev/null 2>&1; then
      echo "check.sh: swift_test_targets accepted a manifest with zero test targets" >&2
      status=1
    fi
    parsed=$(swift_test_targets "$ROOT/app/Package.swift" | tr '\n' ',')
    if [ -z "$parsed" ] || ! printf '%s' "$parsed" | grep -Fq 'RavineAppTests,'; then
      echo "check.sh: swift_test_targets failed on app/Package.swift (got '$parsed')" >&2
      status=1
    fi

    local shard_out shard_counts shard_lines
    shard_out=$(printf '%s\n' \
      'RavineE2ETests.S/a()' \
      'RavineE2ETests.S/b(x:)' \
      'RavineE2ETests.S/c()' \
      'RavineE2ETests.S/d()' \
      'RavineE2ETests.S/e()' | swift_test_shard_filters RavineE2ETests 3) || {
      echo "check.sh: swift_test_shard_filters failed on valid 5-test input" >&2
      status=1
    }
    shard_counts=$(printf '%s\n' "$shard_out" | cut -f1 | tr '\n' ',')
    if [ "$shard_counts" != "2,2,1," ]; then
      echo "check.sh: swift_test_shard_filters counts '$shard_counts', expected '2,2,1,'" >&2
      status=1
    fi
    if ! printf '%s\n' "$shard_out" | grep -Fq '^(RavineE2ETests\.S/a\(\)|RavineE2ETests\.S/d\(\))(/|$)'; then
      echo "check.sh: swift_test_shard_filters produced unexpected anchored regex: $shard_out" >&2
      status=1
    fi
    shard_lines=$(printf '%s\n' 'RavineE2ETests.S/a()' 'RavineE2ETests.S/b()' | swift_test_shard_filters RavineE2ETests 4 | wc -l | tr -d ' ')
    if [ "$shard_lines" != "2" ]; then
      echo "check.sh: swift_test_shard_filters did not cap shard count to test count (got $shard_lines)" >&2
      status=1
    fi
    if printf '' | swift_test_shard_filters RavineE2ETests 2 >/dev/null 2>&1; then
      echo "check.sh: swift_test_shard_filters accepted empty input" >&2
      status=1
    fi
    if printf '%s\n' 'RavineE2ETests.S/a()' 'RavineE2ETests.S/a()' | swift_test_shard_filters RavineE2ETests 2 >/dev/null 2>&1; then
      echo "check.sh: swift_test_shard_filters accepted duplicate test IDs" >&2
      status=1
    fi
    if printf '%s\n' 'OtherTarget.S/a()' | swift_test_shard_filters RavineE2ETests 2 >/dev/null 2>&1; then
      echo "check.sh: swift_test_shard_filters accepted foreign target test ID" >&2
      status=1
    fi
    if printf '%s\n' 'RavineE2ETests.S' 'RavineE2ETests.S!' 'RavineE2ETests.S/a()' | swift_test_shard_filters RavineE2ETests 2 >/dev/null 2>&1; then
      echo "check.sh: swift_test_shard_filters accepted /-prefix collision" >&2
      status=1
    fi
    if printf '%s\n' 'RavineE2ETests.S/f()' 'RavineE2ETests.S/f()/File.swift:12:6' | swift_test_shard_filters RavineE2ETests 2 >/dev/null 2>&1; then
      echo "check.sh: swift_test_shard_filters accepted overload /-prefix collision" >&2
      status=1
    fi
    exit "$status"
  )
}

# swift_tests APP [VERDICT_FILE]: runs declared `.testTarget` bundles in APP concurrently via
# `swiftpm-testing-helper` and `swiftpm-xctest-helper` on 3+ CPU hosts (falling back to serial
# `swift test --skip-build` on 1-2 CPU hosts or if either helper is unavailable), shards serialized
# `RavineE2ETests` dynamically across concurrent OS processes with fail-closed per-shard and total
# test-count verification, validates every log with `swift_tests_verdict`, and optionally records
# `<total_count>\t<verdict>` to VERDICT_FILE. Honors `RAVINE_SWIFT_BIN_DIR` when precomputed.
swift_tests() {
  (
    local app=$1 verdict_file=${2:-} bin_dir swift_bin tc_usr helper xctest_helper dev_dir plat cpus targets_raw
    local targets=() bundle tgt exe logs=() names=() expected_counts=() i status=0 total=0 combined="" summary n exp
    local e2e_shards e2e_ids e2e_spec shard_exps=() shard_pats=() s_exp s_pat shard_n s run_xc
    local e2e_sharded=0 e2e_expected_total=0 e2e_ran_total=0
    swift_test_dir=$(mktemp -d "${TMPDIR:-/tmp}/ravine-app-tests.XXXXXX") || exit 1
    swift_test_pids=()
    cleanup_swift_tests() {
      local p d kill_list=()
      if [ "${#swift_test_pids[@]}" -gt 0 ]; then
        for p in "${swift_test_pids[@]}"; do
          kill_list+=("$p")
          while IFS= read -r d; do
            [ -n "$d" ] && kill_list+=("$d")
          done < <(descendants_of "$p")
        done
        kill -TERM "${kill_list[@]}" 2>/dev/null || true
        for p in "${swift_test_pids[@]}"; do
          wait "$p" 2>/dev/null || true
        done
        swift_test_pids=()
      fi
      if [ -n "${swift_test_dir:-}" ]; then
        rm -rf "$swift_test_dir" 2>/dev/null || true
        swift_test_dir=
      fi
    }
    trap 'cleanup_swift_tests' EXIT
    trap 'cleanup_swift_tests; exit 130' INT
    trap 'cleanup_swift_tests; exit 143' TERM

    cpus=$(cpu_count)
    swift_bin=$(xcrun --find swift 2>/dev/null || true)
    tc_usr=""
    [ -n "$swift_bin" ] && tc_usr=$(dirname "$(dirname "$swift_bin")")
    helper="${tc_usr:+$tc_usr/libexec/swift/pm/swiftpm-testing-helper}"
    xctest_helper="${tc_usr:+$tc_usr/libexec/swift/pm/swiftpm-xctest-helper}"
    dev_dir=$(xcode-select -p 2>/dev/null || true)
    plat="${dev_dir:+$dev_dir/Platforms/MacOSX.platform/Developer}"

    if [ "$cpus" -ge 3 ] && [ -x "$helper" ] && [ -x "$xctest_helper" ] && [ -d "$plat/Library/Frameworks" ] && [ -d "$plat/usr/lib" ]; then
      if [ -n "${RAVINE_SWIFT_BIN_DIR:-}" ]; then
        if [ ! -d "$RAVINE_SWIFT_BIN_DIR" ]; then
          echo "swift test: RAVINE_SWIFT_BIN_DIR is not a directory: $RAVINE_SWIFT_BIN_DIR" >&2
          exit 1
        fi
        bin_dir=$RAVINE_SWIFT_BIN_DIR
      else
        bin_dir=$(cd "$app" && swift build --show-bin-path -Xswiftc -warnings-as-errors) || exit 1
      fi

      targets_raw=$(swift_test_targets "$app/Package.swift") || exit 1
      while IFS= read -r tgt; do
        [ -n "$tgt" ] && targets+=("$tgt")
      done <<< "$targets_raw"
      if [ "${#targets[@]}" -eq 0 ]; then
        echo "swift test: no test targets declared in $app/Package.swift" >&2
        exit 1
      fi

      for tgt in "${targets[@]}"; do
        bundle="$bin_dir/$tgt.xctest"
        exe="$bundle/Contents/MacOS/$tgt"
        if [ ! -d "$bundle" ] || [ ! -x "$exe" ]; then
          echo "swift test: missing declared test bundle executable $exe" >&2
          exit 1
        fi
      done

      export DYLD_FRAMEWORK_PATH="$plat/Library/Frameworks${DYLD_FRAMEWORK_PATH:+:$DYLD_FRAMEWORK_PATH}"
      export DYLD_LIBRARY_PATH="$plat/usr/lib:$tc_usr/lib/swift/macosx${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}"
      i=0
      for tgt in "${targets[@]}"; do
        bundle="$bin_dir/$tgt.xctest"
        exe="$bundle/Contents/MacOS/$tgt"
        if [ "$tgt" = "RavineE2ETests" ]; then
          if [ "$cpus" -ge 6 ]; then
            e2e_shards=4
          else
            e2e_shards=2
          fi
          if e2e_ids=$(cd "$app" && "$helper" --test-bundle-path "$exe" "$exe" --list-tests --testing-library swift-testing 2>/dev/null) \
            && [ -n "$e2e_ids" ] \
            && e2e_spec=$(printf '%s\n' "$e2e_ids" | swift_test_shard_filters "$tgt" "$e2e_shards" 2>/dev/null); then
            shard_exps=()
            shard_pats=()
            while IFS=$'\t' read -r s_exp s_pat; do
              if [ -n "$s_exp" ] && [ -n "$s_pat" ]; then
                shard_exps+=("$s_exp")
                shard_pats+=("$s_pat")
              fi
            done <<< "$e2e_spec"
            shard_n=${#shard_exps[@]}
            if [ "$shard_n" -ge 2 ]; then
              e2e_sharded=1
              e2e_expected_total=0
              s=0
              while [ "$s" -lt "$shard_n" ]; do
                s_exp=${shard_exps[$s]}
                s_pat=${shard_pats[$s]}
                e2e_expected_total=$((e2e_expected_total + s_exp))
                names+=("$tgt[$((s + 1))/$shard_n]")
                logs+=("$swift_test_dir/$i.log")
                expected_counts+=("$s_exp")
                run_xc=0
                [ "$s" -eq $((shard_n - 1)) ] && run_xc=1
                (
                  cd "$app" || exit 1
                  if [ "$run_xc" -eq 1 ]; then
                    xc_json="$swift_test_dir/$i.xc.json"
                    SWIFT_TESTING_ENABLED=0 "$xctest_helper" "$bundle" "$xc_json" || exit $?
                    xc_count=$(node -e '
                      const fs = require("node:fs");
                      const d = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
                      if (!d || typeof d !== "object" || !Array.isArray(d.tests)) {
                        throw new Error("invalid xctest discovery JSON: missing tests array");
                      }
                      process.stdout.write(String(d.tests.length));
                    ' "$xc_json") || exit $?
                    if [ "$xc_count" -gt 0 ]; then
                      SWIFT_TESTING_ENABLED=0 xcrun xctest "$bundle" || exit $?
                    fi
                  fi
                  "$helper" --test-bundle-path "$exe" "$exe" --testing-library swift-testing --filter "$s_pat"
                ) >"$swift_test_dir/$i.log" 2>&1 &
                swift_test_pids+=("$!")
                i=$((i + 1))
                s=$((s + 1))
              done
              continue
            fi
          else
            echo "swift test: note: $tgt sharding unavailable; running unsharded" >&2
          fi
        fi
        names+=("$tgt")
        logs+=("$swift_test_dir/$i.log")
        expected_counts+=("")
        (
          cd "$app" || exit 1
          xc_json="$swift_test_dir/$i.xc.json"
          SWIFT_TESTING_ENABLED=0 "$xctest_helper" "$bundle" "$xc_json" || exit $?
          xc_count=$(node -e '
            const fs = require("node:fs");
            const d = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
            if (!d || typeof d !== "object" || !Array.isArray(d.tests)) {
              throw new Error("invalid xctest discovery JSON: missing tests array");
            }
            process.stdout.write(String(d.tests.length));
          ' "$xc_json") || exit $?
          if [ "$xc_count" -gt 0 ]; then
            SWIFT_TESTING_ENABLED=0 xcrun xctest "$bundle" || exit $?
          fi
          "$helper" --test-bundle-path "$exe" "$exe" --testing-library swift-testing
        ) >"$swift_test_dir/$i.log" 2>&1 &
        swift_test_pids+=("$!")
        i=$((i + 1))
      done

      i=0
      for pid in "${swift_test_pids[@]}"; do
        tgt=${names[$i]}
        exp=${expected_counts[$i]}
        if ! wait "$pid"; then
          echo "swift test failed ($tgt); what failed:" >&2
          swift_tests_failures "${logs[$i]}" >&2
          echo "the end of the run ($tgt):" >&2
          tail -n 60 "${logs[$i]}" >&2
          status=1
        elif ! summary=$(swift_tests_verdict "${logs[$i]}"); then
          echo "swift test verdict failed ($tgt):" >&2
          tail -n 60 "${logs[$i]}" >&2
          status=1
        else
          n=$(printf '%s\n' "$summary" | sed -E 's/^Test run with ([0-9]+) tests?.*/\1/')
          if [ -n "$exp" ] && [ "$n" -ne "$exp" ]; then
            echo "swift test shard count mismatch ($tgt): ran $n tests, expected $exp" >&2
            tail -n 60 "${logs[$i]}" >&2
            status=1
          else
            if [ -n "$exp" ]; then
              e2e_ran_total=$((e2e_ran_total + n))
            fi
            total=$((total + n))
            combined="${combined:+$combined; }$tgt: $summary"
          fi
        fi
        i=$((i + 1))
      done
      swift_test_pids=()
      if [ "$status" -eq 0 ] && [ "$e2e_sharded" -eq 1 ] && [ "$e2e_ran_total" -ne "$e2e_expected_total" ]; then
        echo "swift test shard total mismatch (RavineE2ETests): ran $e2e_ran_total tests, discovered $e2e_expected_total" >&2
        status=1
      fi
      [ "$status" -eq 0 ] || exit "$status"
      printf 'swift test: %s\n' "$combined"
      if [ -n "$verdict_file" ]; then
        printf '%s\t%s\n' "$total" "swift test: $combined" >"$verdict_file"
      fi
    else
      local log="$swift_test_dir/serial.log"
      if [ -n "${CI:-}" ]; then
        (cd "$app" && swift test --skip-build) 2>&1 | tee "$log"
        status=${PIPESTATUS[0]}
      else
        (cd "$app" && swift test --skip-build) >"$log" 2>&1
        status=$?
      fi
      if [ "$status" -ne 0 ]; then
        echo "swift test failed; what failed:" >&2
        swift_tests_failures "$log" >&2
        echo "the end of the run:" >&2
        tail -n 60 "$log" >&2
        exit "$status"
      fi
      if ! summary=$(swift_tests_verdict "$log"); then
        tail -n 60 "$log" >&2
        exit 1
      fi
      printf 'swift test: %s\n' "$summary"
      if [ -n "$verdict_file" ]; then
        total=$(printf '%s\n' "$summary" | sed -E 's/^Test run with ([0-9]+) tests?.*/\1/')
        printf '%s\t%s\n' "$total" "swift test: $summary" >"$verdict_file"
      fi
    fi
  )
}

# swift_boundary_check SOURCES: fails when a Swift file anywhere under SOURCES/RavineClient or
# SOURCES/RavineAppCore imports AppKit or SwiftUI, in any form Swift takes: with an attribute
# (@preconcurrency), an access level (public, package, internal...), a kind (import struct
# SwiftUI.Color), a submodule (AppKit.NSImage), or ended or preceded by a semicolon (import
# Foundation; import SwiftUI). Those two targets hold no view, so the client and the store build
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
  find "$sources/RavineClient" "$sources/RavineAppCore" -type f -name '*.swift' -print0 | perl -e '
    use strict;
    use warnings;
    my $sources = shift @ARGV;
    $sources =~ s{/+$}{};
    my $pattern = qr/(?:^|;)[ \t]*(?:\@[A-Za-z_]+(?:\([^)]*\))?[ \t]+)*(?:(?:public|package|internal|fileprivate|private|open)[ \t]+)?import[ \t]+(?:(?:typealias|struct|class|enum|protocol|let|var|func)[ \t]+)?(AppKit|SwiftUI)(?:[.; \t]|$)/;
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
        if ($line =~ $pattern) {
          print STDERR "$rel:$lineno:$line\n";
          $found = 1;
        }
      }
    }
    if ($scanned == 0) {
      print STDERR "swift boundary: no swift files under $sources/RavineClient or $sources/RavineAppCore\n";
      exit 1;
    }
    if ($found) {
      print STDERR "swift boundary: RavineClient and RavineAppCore import neither AppKit nor SwiftUI\n";
      exit 1;
    }
  ' "$sources"
}

# swift_boundary_selfcheck: the boundary check catches what it must (`check-must-catch-a-fault`).
# It takes a tree whose only mentions of the two frameworks are in comments, nested comments,
# strings, interpolations and other imports, and refuses each form of import in either target, an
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
      rm -rf "$tree/RavineClient" "$tree/RavineAppCore"
      mkdir -p "$tree/RavineClient" "$tree/RavineAppCore"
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
    if [ -n "$pid" ]; then
      if ! kill -0 "$pid" 2>/dev/null; then
        break
      fi
      case "$(ps -o stat= -p "$pid" 2>/dev/null || true)" in
        "" | *Z*) break ;;
      esac
    fi
    sleep 0.1
  done
}

# The Mac app: its Swift boundary everywhere (`swift_boundary_check`); then, on macOS only, the
# verdict's own check, the engine's library and its E2E harness
# into app/.zig-out, the package and its tests with every warning an error, every test, and the
# signed bundle, built with the same unified target flags so nothing is compiled twice.
mac_app() {
  local wait_file=${1:-} engine_pid=${2:-} engine_done_file=${3:-} fast_done_file=${4:-} parent_pid=${5:-} key_before=""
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
  local zig=${ZIG:-zig} app=$ROOT/app target_flag bin_dir app_par_dir verdict_file bundle_log bundle_pid tests_log tests_pid
  local tests_status bundle_status verdict_line count verdict parent_has_ramdisk=0
  if ! command -v swift >/dev/null 2>&1; then
    echo "swift is not installed; install Xcode or its command line tools" >&2
    return 1
  fi
  zig_present "$zig" || return 1
  setup_ramdisk
  [ -n "${RAVINE_RAMDISK_MNT:-}" ] && parent_has_ramdisk=1
  swift_tests_selfcheck || return 1
  wait_barrier_file "$wait_file" "$engine_pid"
  target_flag=$(zig_target_flags)
  RAVINE_SKIP_HELPER_CODESIGN=1 ZIG=$zig "$app/Scripts/build-engine-lib.sh" safe || return 1
  (cd "$ENGINE" && "$zig" build e2e-engine ${target_flag:+"$target_flag"} --prefix "$app/.zig-out") || return 1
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
  [ "${RAVINE_IN_BG_WORKER:-0}" != "1" ] && set -m
  (
    trap - EXIT INT TERM
    RAVINE_BG_PIDS=()
    RAVINE_TEMP_DIRS=()
    RAVINE_READY_FILE=
    RAVINE_DONE_FILE=
    RAVINE_RAMDISK_DEV=
    RAVINE_RAMDISK_CONTAINER=
    RAVINE_RAMDISK_MNT=
    [ "$parent_has_ramdisk" -eq 1 ] && export RAVINE_NO_RAMDISK=1
    RAVINE_SWIFT_BIN_DIR="$bin_dir" RAVINE_SKIP_ENGINE_LIB=1 RAVINE_SKIP_SWIFT_BUILD=1 ZIG=$zig "$app/Scripts/bundle-app.sh" debug &&
      codesign --verify "$app/.build/Ravine.app"
  ) </dev/null >"$bundle_log" 2>&1 &
  bundle_pid=$!
  (
    trap - EXIT INT TERM
    RAVINE_BG_PIDS=()
    RAVINE_TEMP_DIRS=()
    RAVINE_READY_FILE=
    RAVINE_DONE_FILE=
    RAVINE_RAMDISK_DEV=
    RAVINE_RAMDISK_CONTAINER=
    RAVINE_RAMDISK_MNT=
    [ "$parent_has_ramdisk" -eq 1 ] && export RAVINE_NO_RAMDISK=1
    # In `check.sh parallel`, wait for the fast wave and `zig_engine` to finish before running
    # Swift tests so timing-sensitive tests and @MainActor suites do not contend with Vitest or
    # 16-core LLVM/sim storms (`swift build` and `bundle-app.sh` still overlap fully).
    # When `engine` or fast checks hit cache, their barrier files already exist so `swift_tests`
    # runs in parallel with `bundle-app.sh` with zero delay and no PID-reuse hazard.
    wait_barrier_file "$fast_done_file" "$parent_pid"
    if [ -n "$fast_done_file" ] && [ ! -f "$fast_done_file" ]; then
      echo "mac_app: aborted before swift_tests (parent exited before fast wave completed)" >&2
      exit 1
    fi
    wait_barrier_file "$engine_done_file" "$engine_pid"
    RAVINE_SWIFT_BIN_DIR="$bin_dir" swift_tests "$app" "$verdict_file"
  ) </dev/null >"$tests_log" 2>&1 &
  tests_pid=$!
  RAVINE_BG_PIDS=("$bundle_pid" "$tests_pid")
  [ "${RAVINE_IN_BG_WORKER:-0}" != "1" ] && set +m

  wait "$tests_pid"
  tests_status=$?
  wait "$bundle_pid"
  bundle_status=$?
  RAVINE_BG_PIDS=()
  if [ "$tests_status" -ne 0 ]; then
    cat "$tests_log" >&2
  else
    cat "$tests_log"
  fi
  if [ "$bundle_status" -ne 0 ]; then
    cat "$bundle_log" >&2
  else
    cat "$bundle_log"
  fi
  if [ "$tests_status" -ne 0 ] || [ "$bundle_status" -ne 0 ]; then
    rm -rf "$app_par_dir"
    return 1
  fi
  verdict_line=$(cat "$verdict_file")
  rm -rf "$app_par_dir"
  count=${verdict_line%%$'\t'*}
  verdict=${verdict_line#*$'\t'}
  cache_put app "$verdict" "$count" "$key_before"
}

app() { step app mac_app; }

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
  local zig=${ZIG:-zig} manifest vm_out cached_disk="$HOME/.cache/ravine/acceptance-base/disk.raw" target_flag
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

  # Build the live engine, CLI, and hypervisor-entitled helper binaries used by the acceptance runner.
  target_flag=$(zig_target_flags)
  (cd "$ENGINE" && "$zig" build ${target_flag:+"$target_flag"}) || return 1
  codesign --force --sign - --entitlements "$ENGINE/entitlements/ravine-helper.plist" "$ENGINE/zig-out/bin/ravine-helper" || return 1

  manifest=$(mktemp "${TMPDIR:-/tmp}/ravine-executed-checks.XXXXXX") || return 1
  RAVINE_TEMP_DIRS+=("$manifest")
  rm -f "$manifest"
  (
    cd "$ENGINE" &&
      RAVINE_CHECKS_MANIFEST="$manifest" \
      RAVINE_ACCEPTANCE_BIN_DIR="$ENGINE/zig-out/bin" \
      RAVINE_BASE_DISK="$base_disk" \
      RAVINE_KERNEL="$kernel" \
      RAVINE_LIBKRUN="$libkrun" \
      RAVINE_GVPROXY="$gvproxy" \
      "$zig" build acceptance ${target_flag:+"$target_flag"}
  ) || return 1
  if [ -f "$manifest" ]; then
    node "$ROOT/tools/ci/verify-checks.mjs" --root "$ROOT" --manifest "$manifest" --manifest-scope engine/test/acceptance/acceptance_runner.zig
  else
    node "$ROOT/tools/ci/verify-checks.mjs" --root "$ROOT"
  fi
}

acceptance() { step acceptance acceptance_check; }

# Shared design definitions: generated HTML workbench and Swift files must match design/*.json.
design_check() {
  local key_before="" verdict_file line count verdict
  if cache_get design; then
    return 0
  fi
  key_before=$RAVINE_CACHE_KEY
  node "$ROOT/tools/design/sync.mjs" --check || return 1
  verdict_file=$(mktemp "${TMPDIR:-/tmp}/ravine-design-verdict.XXXXXX") || return 1
  RAVINE_TEMP_DIRS+=("$verdict_file")
  if RAVINE_NODE_VERDICT_FILE=$verdict_file node_suite 1 "$ROOT/tools/design"; then
    line=$(cat "$verdict_file")
    rm -f "$verdict_file"
    count=${line%%$'\t'*}
    verdict=${line#*$'\t'}
    cache_put design "design sync: ok; $verdict" "$count" "$key_before"
  else
    rm -f "$verdict_file"
    return 1
  fi
}

design() { step design-check design_check; }

# Every non-merge commit on HEAD must follow Conventional Commits with the 11 standard types.
# Always run live because it reads git history directly.
commits_check() {
  local pat='^(feat|fix|docs|style|refactor|perf|test|build|ci|chore|revert)(\([a-zA-Z0-9._,/-]+\))?!?: [^[:space:]]'
  local total=0 bad=0 sha subj
  while IFS=$'\t' read -r sha subj; do
    total=$((total + 1))
    if ! [[ "$subj" =~ $pat ]]; then
      if [ "$bad" -lt 20 ]; then
        echo "non-conventional commit: $sha $subj" >&2
      fi
      bad=$((bad + 1))
    fi
  done < <(git -C "$ROOT" log --no-merges --format='%h%x09%s' HEAD)
  if [ "$total" -eq 0 ]; then
    echo "commits check scanned 0 commits" >&2
    return 1
  fi
  if [ "$bad" -ne 0 ]; then
    echo "$bad non-conventional commit(s) found (expected <type>[(<scope>)][!]: <description>)" >&2
    return 1
  fi
  echo "commits check: $total non-merge commits ok"
}

commits() { step commits commits_check; }

# Relative links in every tracked Markdown file, offline so web links never
# make the check flaky.
lychee_links() {
  local lychee=${LYCHEE:-lychee} version key_before="" files=()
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
  while IFS= read -r -d '' file; do files+=("$file"); done < <(git -C "$ROOT" ls-files -z -- '*.md')
  if [ "${#files[@]}" -eq 0 ]; then
    echo "no tracked Markdown file found" >&2
    return 1
  fi
  (cd "$ROOT" && "$lychee" --offline --no-progress "${files[@]}") || return 1
  cache_put links "lychee $LYCHEE_VERSION: ${#files[@]} markdown files ok" "${#files[@]}" "$key_before"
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
  touch "$ready_file" 2>/dev/null || true
  RAVINE_READY_FILE=
  return "$rc"
}

# after_barrier READY_FILE OK_FILE DEP_PID COMMAND...: waits for READY_FILE (or DEP_PID exit), then
# runs COMMAND only if OK_FILE exists (failing cleanly if the prerequisite failed or died).
after_barrier() {
  local ready_file=$1 ok_file=$2 dep_pid=$3
  shift 3
  while [ ! -f "$ready_file" ]; do
    if [ -n "$dep_pid" ]; then
      if ! kill -0 "$dep_pid" 2>/dev/null; then
        break
      fi
      case "$(ps -o stat= -p "$dep_pid" 2>/dev/null || true)" in
        "" | *Z*) break ;;
      esac
    fi
    sleep 0.1
  done
  if [ ! -f "$ok_file" ]; then
    echo "skipped: website-deps failed" >&2
    return 1
  fi
  "$@"
}

# run_parallel_waves MODE: runs fast checks concurrently on ONE shared RAM disk.
# MODE=fast runs only the fast cross-OS gate (used by CI's `fast` job); MODE=all also launches
# `engine` immediately at t=0 alongside the fast wave and starts `app` once `engine`'s `zig build`
# warms the shared unified Zig object cache. When website npm dependencies are missing or stale,
# `website-deps` runs in the background and gates only website-typecheck/tests/build.
run_parallel_waves() {
  local mode=$1 dir ready_file engine_done_file fast_done_file engine_pid deps_ready deps_ok deps_pid parent_pid=$$
  local names pids logs heavy_indices fast_indices i h_pos rem_pos pid vw
  prefer_direct_git
  setup_ramdisk
  vw=$(vitest_worker_flags)
  dir=$(mktemp -d "${TMPDIR:-/tmp}/ravine-par-${mode}.XXXXXX") || { failed+=("$mode"); return 1; }
  RAVINE_TEMP_DIRS+=("$dir")
  names=()
  pids=()
  logs=()
  heavy_indices=()
  fast_indices=()

  launch() {
    local group=$1 name=$2 idx=${#names[@]}
    shift 2
    names+=("$name")
    logs+=("$dir/$idx.log")
    run_step_bg "$name" "$dir/$idx.log" "$@"
    pid=$RAVINE_LAST_BG_PID
    pids+=("$pid")
    RAVINE_BG_PIDS+=("$pid")
    if [ "$group" = "heavy" ]; then
      heavy_indices+=("$idx")
    else
      fast_indices+=("$idx")
    fi
  }

  if [ "$mode" != "fast" ]; then
    ready_file="$dir/zig-build-ready"
    engine_done_file="$dir/zig-engine-done"
    fast_done_file="$dir/fast-wave-done"
    launch heavy engine zig_engine "$ready_file" "$engine_done_file" "$fast_done_file" "$parent_pid"
    engine_pid=$RAVINE_LAST_BG_PID
    launch heavy app mac_app "$ready_file" "$engine_pid" "$engine_done_file" "$fast_done_file" "$parent_pid"
  fi

  if [ ! -f "$WEBSITE/node_modules/.package-lock.json" ] || [ "$WEBSITE/package-lock.json" -nt "$WEBSITE/node_modules/.package-lock.json" ]; then
    deps_ready="$dir/website-deps-ready"
    deps_ok="$dir/website-deps-ok"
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
  launch fast plan-check plan_check
  launch fast design-check design_check
  launch fast commits commits_check
  launch fast links lychee_links

  if [ "$mode" = "fast" ]; then
    launch fast app-cross-os app_cross_os
  fi

  # Wait on the fast wave first and signal `fast_done_file` so `engine`'s multi-core test+sim
  # storm and `app`'s Swift tests run with uncontended CPUs after the ~1-10s fast wave ends.
  if [ "${#fast_indices[@]}" -gt 0 ]; then
    for i in "${fast_indices[@]}"; do
      if wait "${pids[$i]}"; then
        cat "${logs[$i]}"
      else
        cat "${logs[$i]}" >&2
        failed+=("${names[$i]}")
      fi
    done
  fi
  # Drop already-reaped fast-wave PIDs from RAVINE_BG_PIDS before the heavy wave runs,
  # preventing signal cleanup from killing a reused PID later.
  RAVINE_BG_PIDS=()
  if [ "${#heavy_indices[@]}" -gt 0 ]; then
    for i in "${heavy_indices[@]}"; do
      RAVINE_BG_PIDS+=("${pids[$i]}")
    done
  fi
  if [ -n "${fast_done_file:-}" ] && ! touch "$fast_done_file"; then
    echo "check.sh: failed to create $fast_done_file" >&2
    stop_bg_jobs
    RAVINE_BG_PIDS=()
    failed+=("$mode")
    rm -rf "$dir"
    return 1
  fi

  if [ "${#heavy_indices[@]}" -gt 0 ]; then
    for h_pos in "${!heavy_indices[@]}"; do
      i=${heavy_indices[$h_pos]}
      if wait "${pids[$i]}"; then
        cat "${logs[$i]}"
      else
        cat "${logs[$i]}" >&2
        failed+=("${names[$i]}")
      fi
      # Keep only still-unreaped heavy PIDs in RAVINE_BG_PIDS.
      RAVINE_BG_PIDS=()
      for rem_pos in "${!heavy_indices[@]}"; do
        if [ "$rem_pos" -gt "$h_pos" ]; then
          RAVINE_BG_PIDS+=("${pids[${heavy_indices[$rem_pos]}]}")
        fi
      done
      if [ "${names[$i]}" = "engine" ]; then
        [ -n "${ready_file:-}" ] && touch "$ready_file" 2>/dev/null || true
        [ -n "${engine_done_file:-}" ] && touch "$engine_done_file" 2>/dev/null || true
      fi
    done
  fi
  RAVINE_BG_PIDS=()
  rm -rf "$dir"
}

fast_gate() { run_parallel_waves fast; }
run_parallel_all() { run_parallel_waves all; }

part=${1:-all}
[ $# -le 1 ] || die "usage: check.sh [all|parallel|fast-gate|deps|typecheck|tests|build|engine|engine-tests|engine-sims|app|plan|design|commits|links|acceptance]"
case "$part" in
  all | parallel) run_parallel_all ;;
  fast-gate) fast_gate ;;
  engine-tests) engine_tests ;;
  engine-sims) engine_sims ;;
  deps | typecheck | tests | build | engine | app | plan | design | commits | links | acceptance) "$part" ;;
  *) die "unknown part '$part' (all, parallel, fast-gate, deps, typecheck, tests, build, engine, engine-tests, engine-sims, app, plan, design, commits, links or acceptance)" ;;
esac
finish
