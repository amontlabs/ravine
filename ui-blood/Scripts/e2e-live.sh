#!/usr/bin/env bash
# Repeatable one-command real-engine live FFI + RavineBlood.app E2E smoke runner.
#
#   ui-blood/Scripts/e2e-live.sh [--rebuild] [--skip-app]
#
# Phase A: Compiles ui-blood/e2e/live_e2e_probe.blood against the REAL ui-blood/src/*.blood +
#          ui-blood/mac/*.m + ui-blood/lib/libravine_client.a (zero mock presenters), runs it
#          against a real isolated ravine-e2e-engine under BLOOD_RT_NOCACHE=1 /usr/bin/leaks --atExit,
#          exercising live RPCs, follower events, linear secrets, preview keys, records, receipts,
#          refusals, real App+Runner state transitions, and clean StopEngine.
# Phase B: Seeds a fresh real isolated ravine-e2e-engine, launches the real signed
#          ui-blood/dist/RavineBlood.app via ui-blood/Scripts/launch-traced.sh --no-build --nocache,
#          captures live state via SIGUSR1, verifies live host connection, computer names, waiting
#          asks, window visibility, 0600 trace permissions, 0 app errors/crashes, and 0 leaks via
#          /usr/bin/leaks <pid>.
#
# Every temporary directory, FIFO, Blood DB, engine process, and app process is cleaned up on exit.
set -euo pipefail
unset CDPATH BLOOD_DB
export BLOOD_DAEMON=0

usage() {
  cat <<'EOF'
usage: ui-blood/Scripts/e2e-live.sh [options]

  --rebuild   force rebuild of engine library, ravine-e2e-engine, and RavineBlood.app
  --skip-app  run Phase A (real-FFI Blood probe + leaks) only; skip Phase B (RavineBlood.app)
  -h, --help  this text
EOF
}

die() {
  echo "e2e-live.sh: $*" >&2
  exit 1
}

rebuild=0
skip_app=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --rebuild) rebuild=1; shift ;;
    --skip-app) skip_app=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument $1" ;;
  esac
done

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
ui_blood="$(cd -- "$here/.." && pwd -P)"
repo="$(cd -- "$ui_blood/.." && pwd -P)"
app="$repo/app"
zig_out="$app/.zig-out"
bundle="$ui_blood/dist/RavineBlood.app"
app_exe="$bundle/Contents/MacOS/Ravine"
probe_src="$ui_blood/e2e/live_e2e_probe.blood"

resolve_blood() {
  if [[ -n "${BLOOD:-}" ]]; then
    if [[ -x "$BLOOD" ]]; then
      printf '%s\n' "$BLOOD"
      return 0
    fi
    if command -v "$BLOOD" >/dev/null 2>&1; then
      command -v "$BLOOD"
      return 0
    fi
    return 1
  fi
  if command -v blood >/dev/null 2>&1; then
    command -v blood
    return 0
  fi
  local pinned candidate
  pinned="$(sed -n 's/^BLOOD_TOOLCHAIN_VERSION=//p' "$ui_blood/PIN")"
  for candidate in \
    "$(dirname -- "$repo")/toolchain/blood-$pinned/blood" \
    "$repo/.worktrees/toolchain/blood-$pinned/blood"; do
    if [[ -x "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

blood_bin="$(resolve_blood)" || die "no Blood compiler found: set BLOOD or put blood on PATH"
pinned_blood="$(sed -n 's/^BLOOD_TOOLCHAIN_VERSION=//p' "$ui_blood/PIN")"
case "$("$blood_bin" --version 2>/dev/null)" in
  "blood $pinned_blood "*) ;;
  *) die "\`$blood_bin\` is not Blood $pinned_blood (as ui-blood/PIN requires)" ;;
esac
[[ -f "$probe_src" ]] || die "missing $probe_src"

# ---------------------------------------------------------------------------------------------
# Build / reuse engine library, ravine-e2e-engine, staged client lib, and RavineBlood.app
# ---------------------------------------------------------------------------------------------

need_engine=0
if [[ $rebuild -eq 1 ]]; then
  need_engine=1
else
  for f in lib/libravine_client.a include/ravine_client.h bin/ravine-engine bin/ravine-helper bin/ravine; do
    [[ -f "$zig_out/$f" ]] || need_engine=1
  done
  if [[ $need_engine -eq 0 ]]; then
    if [[ -n "$(find "$repo/engine/src" "$repo/engine/include" "$repo/engine/build.zig" "$repo/engine/build.zig.zon" -type f -newer "$zig_out/lib/libravine_client.a" 2>/dev/null | head -n 1)" ]]; then
      need_engine=1
    fi
  fi
fi
if [[ $need_engine -eq 1 ]]; then
  echo "==> Building engine library & binaries (app/Scripts/build-engine-lib.sh safe)"
  "$app/Scripts/build-engine-lib.sh" safe
fi

e2e_engine="$zig_out/bin/ravine-e2e-engine"
need_e2e_engine=0
if [[ $rebuild -eq 1 || $need_engine -eq 1 || ! -x "$e2e_engine" || "$zig_out/lib/libravine_client.a" -nt "$e2e_engine" ]]; then
  need_e2e_engine=1
elif [[ -n "$(find "$repo/engine/src" "$repo/engine/include" "$repo/engine/test" "$repo/engine/build.zig" -type f -newer "$e2e_engine" 2>/dev/null | head -n 1)" ]]; then
  need_e2e_engine=1
fi
if [[ $need_e2e_engine -eq 1 ]]; then
  echo "==> Building ravine-e2e-engine"
  (
    RAVINE_NO_TRAPS=1 source "$repo/tools/ci/common.sh"
    set -euo pipefail
    target_flag="$(zig_target_flags)"
    cache_flags=()
    if cs="$(zig_cache_flags "$repo")" && [[ -n "$cs" ]]; then
      cache_flags=(--cache-dir "${cs#--cache-dir }")
    fi
    cd -- "$repo/engine"
    "${ZIG:-zig}" build e2e-engine "$target_flag" ${cache_flags[@]+"${cache_flags[@]}"} --prefix ../app/.zig-out
  )
fi
[[ -x "$e2e_engine" ]] || die "missing $e2e_engine"

need_stage=0
if [[ $rebuild -eq 1 || ! -f "$ui_blood/lib/libravine_client.a" || ! -f "$ui_blood/lib/ravine_client.h" ]]; then
  need_stage=1
elif [[ "$zig_out/lib/libravine_client.a" -nt "$ui_blood/lib/libravine_client.a" || "$zig_out/include/ravine_client.h" -nt "$ui_blood/lib/ravine_client.h" ]]; then
  need_stage=1
fi
if [[ $need_stage -eq 1 ]]; then
  echo "==> Staging ui-blood/lib/libravine_client.a"
  BLOOD="$blood_bin" "$here/build-blood-app.sh" --stage-only
fi

need_app=0
if [[ $skip_app -eq 0 ]]; then
  if [[ $rebuild -eq 1 || ! -x "$app_exe" || ! -f "$bundle/Contents/Resources/ravine_materials.metallib" ]]; then
    need_app=1
  elif [[ "$ui_blood/lib/libravine_client.a" -nt "$app_exe" \
       || "$zig_out/bin/ravine-engine" -nt "$app_exe" \
       || "$ui_blood/package.blood" -nt "$app_exe" \
       || "$ui_blood/package.lock" -nt "$app_exe" \
       || "$ui_blood/PIN" -nt "$app_exe" ]] \
    || [[ -n "$(find "$ui_blood/src" "$ui_blood/mac" "$ui_blood/resources/Fonts" -type f \( -name '*.blood' -o -name '*.m' -o -name '*.h' -o -name '*.metal' -o -name '*.woff2' -o -name '*.ttf' -o -name '*.otf' \) ! -name '*_tests.blood' ! -name 'shim_tests.m' -newer "$app_exe" 2>/dev/null | head -n 1)" ]]; then
    need_app=1
  fi
fi
if [[ $need_app -eq 1 ]]; then
  echo "==> Building RavineBlood.app"
  BLOOD="$blood_bin" "$here/build-blood-app.sh"
fi

# ---------------------------------------------------------------------------------------------
# Isolated workspace & guaranteed cleanup trap
# ---------------------------------------------------------------------------------------------

work="$(mktemp -d /private/tmp/ravine-live-e2e-XXXXXX)"
work="$(cd -- "$work" && pwd -P)"

eng1_pid=""
eng2_pid=""
app_pid=""
app_run_dir=""

stop_pid() {
  local pid="$1"
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    for _ in $(seq 1 30); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.1
    done
    if kill -0 "$pid" 2>/dev/null; then
      kill -9 "$pid" 2>/dev/null || true
    fi
    wait "$pid" 2>/dev/null || true
  fi
}

cleanup() {
  stop_pid "$app_pid"
  stop_pid "$eng1_pid"
  stop_pid "$eng2_pid"
  exec 3>&- 4>&- 5>&- 6>&- 2>/dev/null || true
  if [[ -n "$app_run_dir" && -d "$app_run_dir" ]]; then rm -rf -- "$app_run_dir"; fi
  if [[ -n "$work" && -d "$work" ]]; then rm -rf -- "$work"; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

copy_fast() {
  cp -c "$1" "$2" 2>/dev/null || cp "$1" "$2"
}

# ---------------------------------------------------------------------------------------------
# Build standalone real-FFI Blood probe (zero modifications to ui-blood/src/ or RavineBlood.app)
# ---------------------------------------------------------------------------------------------

echo "==> Compiling real-FFI Blood live_e2e_probe"
probe_pkg="$work/probe-pkg"
mkdir -p "$probe_pkg/src" "$probe_pkg/mac" "$probe_pkg/lib"
copy_fast "$ui_blood/package.lock" "$probe_pkg/package.lock"
copy_fast "$ui_blood/lib/libravine_client.a" "$probe_pkg/lib/libravine_client.a"
copy_fast "$ui_blood/lib/ravine_client.h" "$probe_pkg/lib/ravine_client.h"
for f in "$ui_blood"/mac/*.m "$ui_blood"/mac/*.h; do
  case "$f" in *shim_tests.m) continue ;; esac
  copy_fast "$f" "$probe_pkg/mac/$(basename -- "$f")"
done
for f in "$ui_blood"/src/*.blood; do
  case "$f" in *_tests.blood) continue ;; esac
  copy_fast "$f" "$probe_pkg/src/$(basename -- "$f")"
done
copy_fast "$probe_src" "$probe_pkg/src/live_e2e_probe.blood"

sed -e 's|entry: "ravine.main"|entry: "ravine.e2e.main"|' \
    -e 's|caps: \[.Fs\]|caps: [.Fs, .Env, .Process, .Clock, .Stdio]|' \
    -e '/unloaded:/d' \
    "$ui_blood/package.blood" > "$probe_pkg/package.blood"
grep -q 'entry: "ravine.e2e.main"' "$probe_pkg/package.blood" || die "failed to patch probe package.blood entry"
grep -q 'caps: \[.Fs, .Env, .Process, .Clock, .Stdio\]' "$probe_pkg/package.blood" || die "failed to patch probe package.blood caps"

probe_bin="$work/live_e2e_probe"
probe_env=()
fork_commit="$(sed -n 's/^BLOOD_FORK_COMMIT=//p' "$ui_blood/PIN")"
fork_repo="$(sed -n 's/^BLOOD_FORK_REPO=//p' "$ui_blood/PIN")"
fork_src=""
if [[ -n "${BLOOD_FORK_SRC:-}" ]]; then
  fork_src="$BLOOD_FORK_SRC"
else
  cached_fork="${RUNNER_TOOL_CACHE:-$HOME/.cache/ravine-tools}/blood-fork-${fork_commit}"
  if [[ -d "$cached_fork" ]]; then
    fork_src="$cached_fork"
  fi
fi
if [[ -n "$fork_src" ]]; then
  [[ -d "$fork_src" ]] || die "BLOOD_FORK_SRC directory does not exist: $fork_src"
  [[ -f "$fork_src/std/package.blood" ]] || die "Blood fork checkout $fork_src is missing std/package.blood"
  git -C "$fork_src" rev-parse --verify --quiet "${fork_commit}^{commit}" >/dev/null ||
    die "Blood fork checkout $fork_src does not contain pinned commit $fork_commit"
  if [[ -z "${BLOOD_STD_STORE:-}" || "${BLOOD_STD_STORE:-}" == "0" ]]; then
    mkdir -p "$work/std-src"
    git -C "$fork_src" archive "$fork_commit" std package.blood | tar -x -C "$work/std-src"
    printf 'Workspace { members: ["std"] }\n' > "$work/std-src/workspace.blood"
    (cd "$work/std-src" && BLOOD_DAEMON=0 BLOOD_STD_STORE=0 "$blood_bin" --db "$work/std-db" build --std-store "$work/std-store")
    [[ -s "$work/std-store/sysroot.k2" ]] || die "failed to seal std-store from $fork_src ($fork_commit)"
    probe_env+=("BLOOD_STD_STORE=$work/std-store")
  fi
  if [[ -z "${BLOOD_PKG_CACHE:-}" && "$fork_repo" == "amontlabs/blood" ]]; then
    mirror="$work/pkg-cache/git/eaaefa0061e05090a4a10290019013a1621ffbc69f98b12605c83dfe35514186.git"
    mkdir -p "$work/pkg-cache/git"
    git clone --bare --quiet "$fork_src" "$mirror"
    git -C "$mirror" remote set-url origin "https://github.com/$fork_repo.git"
    (cd -- "$probe_pkg" && BLOOD_DAEMON=0 BLOOD_PKG_CACHE="$work/pkg-cache" "$blood_bin" pkg fetch --offline >/dev/null)
    probe_env+=("BLOOD_PKG_CACHE=$work/pkg-cache")
  fi
fi
(
  cd -- "$probe_pkg"
  env ${probe_env[@]+"${probe_env[@]}"} "$blood_bin" --db "$work/probe-db" check .
  env ${probe_env[@]+"${probe_env[@]}"} "$blood_bin" --db "$work/probe-db" lint src/live_e2e_probe.blood
  env ${probe_env[@]+"${probe_env[@]}"} "$blood_bin" --db "$work/probe-db" build ravine.e2e.main --release -o "$probe_bin"
)

start_mock_engine() {
  local tag="$1" data_dir="$2" in_fifo="$3" out_fifo="$4" log_file="$5" helper_script="$6"
  mkfifo "$in_fifo" "$out_fifo"
  : > "$log_file"
  cat > "$helper_script" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "\$*" > "$in_fifo"
if ! IFS= read -r -t 10 reply <> "$out_fifo"; then
  echo "e2e-helper: timed out or EOF waiting for engine reply to: \$*" >&2
  exit 1
fi
printf '%s\n' "\$reply"
EOF
  chmod +x "$helper_script"
}

wait_engine_ready() {
  local pid="$1" log_file="$2"
  for _ in $(seq 1 100); do
    if grep -qF "ravine-e2e-engine: ready " "$log_file"; then
      return 0
    fi
    if ! kill -0 "$pid" 2>/dev/null; then
      tail -n 20 "$log_file" >&2 || true
      die "ravine-e2e-engine exited before ready"
    fi
    sleep 0.1
  done
  tail -n 20 "$log_file" >&2 || true
  die "ravine-e2e-engine did not become ready within 10s"
}

# ---------------------------------------------------------------------------------------------
# Phase A: Real-FFI Blood↔Zig Engine Probe + BLOOD_RT_NOCACHE=1 /usr/bin/leaks --atExit
# ---------------------------------------------------------------------------------------------

echo ""
echo "==> Phase A: Real-FFI Blood<->Zig Engine Live Probe (BLOOD_RT_NOCACHE=1 /usr/bin/leaks --atExit)"
mkdir -p "$work/exports1"
start_mock_engine eng1 "$work/d1" "$work/eng1.in" "$work/eng1.out" "$work/eng1.log" "$work/eng1-cmd"
exec 3<>"$work/eng1.in"
exec 4<>"$work/eng1.out"
env -u RAVINE_DATA "$e2e_engine" --data "$work/d1" <&3 >&4 2>"$work/eng1.log" &
eng1_pid=$!
exec 4>&-
wait_engine_ready "$eng1_pid" "$work/eng1.log"

phase_a_log="$work/phase_a.log"
set +e
BLOOD_RT_NOCACHE=1 /usr/bin/leaks --atExit -- \
  "$probe_bin" --data "$work/d1" --cmd "$work/eng1-cmd" --export-dir "$work/exports1" --mode full \
  3>&- >"$phase_a_log" 2>&1
phase_a_rc=$?
set -e

grep -E '^\[PASS\]|^\[FAIL\]|nodes malloced|leaks for ' "$phase_a_log" || cat "$phase_a_log"
if [[ $phase_a_rc -ne 0 ]] || grep -q '^\[FAIL\]' "$phase_a_log" || ! grep -q '^\[PASS\] ALL PHASE A PROBE CHECKS PASSED$' "$phase_a_log"; then
  echo "--- full Phase A log ---" >&2
  cat "$phase_a_log" >&2
  die "Phase A probe or leaks check failed (leaks exit code $phase_a_rc)"
fi
if ! grep -qE '0 leaks for 0 total leaked bytes\.' "$phase_a_log"; then
  echo "--- full Phase A log ---" >&2
  cat "$phase_a_log" >&2
  die "Phase A leaks check did not report 0 leaks for 0 total leaked bytes"
fi

# Verify engine 1 exited cleanly after Do.StopEngine.
eng1_stopped=0
for _ in $(seq 1 50); do
  if ! kill -0 "$eng1_pid" 2>/dev/null; then
    eng1_stopped=1
    break
  fi
  sleep 0.1
done
[[ $eng1_stopped -eq 1 ]] || die "Phase A engine did not stop cleanly after Do.StopEngine"
wait "$eng1_pid" || die "Phase A engine exited with non-zero status"
eng1_pid=""
exec 3>&-
echo "[PASS] Phase A complete: all real-FFI RPCs/events/App transitions passed with 0 leaks!"

if [[ $skip_app -eq 1 ]]; then
  echo "Skipping Phase B (--skip-app)."
  exit 0
fi

# ---------------------------------------------------------------------------------------------
# Phase B: Real Signed RavineBlood.app + launch-traced.sh + SIGUSR1 Live Dump + /usr/bin/leaks
# ---------------------------------------------------------------------------------------------

echo ""
echo "==> Phase B: Real Signed RavineBlood.app Live Trace, SIGUSR1 Dump & /usr/bin/leaks"
start_mock_engine eng2 "$work/d2" "$work/eng2.in" "$work/eng2.out" "$work/eng2.log" "$work/eng2-cmd"
exec 5<>"$work/eng2.in"
exec 6<>"$work/eng2.out"
env -u RAVINE_DATA "$e2e_engine" --data "$work/d2" <&5 >&6 2>"$work/eng2.log" &
eng2_pid=$!
exec 6>&-
wait_engine_ready "$eng2_pid" "$work/eng2.log"

"$probe_bin" --data "$work/d2" --cmd "$work/eng2-cmd" --mode seed 5>&-

launch_out="$work/launch.out"
ATELIER_TMP="$work" "$here/launch-traced.sh" --no-build --data "$work/d2" --trace "$work/app-trace.jsonl" --nocache 5>&- >"$launch_out"
cat "$launch_out"

kv() {
  sed -n "s/^$1=//p" "$launch_out" | head -n 1
}

app_pid="$(kv app_pid)"
app_run_dir="$(kv run_dir)"
trace_file="$(kv trace_file)"
app_log="$(kv app_log)"
dump_cmd="$(kv dump_cmd)"
[[ -n "$app_pid" && -n "$trace_file" && -n "$dump_cmd" ]] || die "launch-traced.sh did not print expected keys"

# Poll with SIGUSR1 (respecting the 1.0s cooldown) until RavineBlood.app has rendered live engine state.
verified_dump=""
for attempt in $(seq 1 10); do
  kill -0 "$app_pid" 2>/dev/null || {
    cat "$app_log" >&2 || true
    die "RavineBlood.app crashed before SIGUSR1 dump (attempt $attempt)"
  }
  kill -USR1 "$app_pid"
  sleep 0.35
  if [[ -s "$trace_file" ]]; then
    last_line="$(tail -n 1 "$trace_file")"
    if node -e '
      const d = JSON.parse(process.argv[1]);
      const pid = Number(process.argv[2]);
      const ok = d.event === "ravine_mac.sigusr1"
        && d.pid === pid
        && d.main && d.main.visible === true
        && Array.isArray(d.main.frame) && d.main.frame[2] >= 860 && d.main.frame[3] >= 620
        && d.connected === true
        && d.materials === "metallib"
        && Number(d.waiting) >= 1
        && Array.isArray(d.computers)
        && d.computers.includes("e2e-alpha")
        && d.computers.includes("e2e-beta");
      process.exit(ok ? 0 : 1);
    ' "$last_line" "$app_pid"; then
      verified_dump="$last_line"
      break
    fi
  fi
  # Wait past the 1.0s SIGNAL_DUMP_INTERVAL_NS before next SIGUSR1.
  sleep 0.85
done

if [[ -z "$verified_dump" ]]; then
  echo "--- trace file ($trace_file) ---" >&2
  cat "$trace_file" >&2 || true
  echo "--- app log ($app_log) ---" >&2
  cat "$app_log" >&2 || true
  die "RavineBlood.app SIGUSR1 dump did not reflect live connected state + e2e-alpha/e2e-beta + waiting>=1"
fi

trace_mode_bits="$(stat -f %Lp "$trace_file")"
[[ "$trace_mode_bits" == "600" ]] || die "trace file permissions are $trace_mode_bits, expected 600"

if [[ -s "$app_log" ]]; then
  echo "--- app log ($app_log) ---" >&2
  cat "$app_log" >&2
  die "RavineBlood.app emitted unexpected errors/output in app.log"
fi

echo "[PASS] RavineBlood.app SIGUSR1 live dump verified (mode 0600, 0 app errors):"
echo "       $verified_dump"

# Verify 0 leaks on the live running signed RavineBlood.app under BLOOD_RT_NOCACHE=1!
phase_b_leaks="$work/phase_b_leaks.log"
set +e
/usr/bin/leaks "$app_pid" >"$phase_b_leaks" 2>&1
leaks_rc=$?
set -e
grep -E 'nodes malloced|leaks for ' "$phase_b_leaks" || cat "$phase_b_leaks"
if [[ $leaks_rc -ne 0 ]] || ! grep -qE '0 leaks for 0 total leaked bytes\.' "$phase_b_leaks"; then
  echo "--- full Phase B leaks report ---" >&2
  cat "$phase_b_leaks" >&2
  die "Phase B /usr/bin/leaks failed (exit $leaks_rc)"
fi
echo "[PASS] Phase B complete: RavineBlood.app reported 0 leaks for 0 total leaked bytes!"

# Clean shutdown of RavineBlood.app and Engine 2 (cleanup trap also guards against early exits).
stop_pid "$app_pid"
app_pid=""
stop_pid "$eng2_pid"
eng2_pid=""
exec 5>&-
rm -rf -- "$app_run_dir"
app_run_dir=""

echo ""
echo "ALL REAL-ENGINE LIVE E2E CHECKS PASSED (Phase A + Phase B, 0 leaks)."
