#!/usr/bin/env bash
# Launches ui-blood/dist/RavineBlood.app with RAVINE_TRACE on, against a data directory of its own,
# so an agent or developer driving the app never reaches the owner's computers. It prints key=value
# lines: the app's pid, the trace file, and the commands that dump the app's state, stop it, and
# remove what the run left.
#
#   ui-blood/Scripts/launch-traced.sh [--trace <mode|path>] [--trace-file <path>]
#                                     [--data <dir> | --live-data] [--engine none|mock|local]
#                                     [--build | --no-build] [--nocache] [--wait]
#
# The app is started from its bundle's executable, RavineBlood.app/Contents/MacOS/Ravine: macOS
# still knows it as com.amontlabs.ravine.blood, it keeps the environment it is given, and $! is its own
# pid, which `kill -USR1` reaches.
set -euo pipefail
unset CDPATH

usage() {
  cat <<'EOF'
usage: ui-blood/Scripts/launch-traced.sh [options]

  --trace <mode|path>   RAVINE_TRACE mode (debug, full, off, or comma-separated categories such as
                        input,focus,store), OR a file path for RAVINE_TRACE_FILE with mode=full
                        (default mode: full)
  --trace-file <path>   RAVINE_TRACE_FILE, made absolute, and never in the owner's data
                        (default: <run_dir>/trace.jsonl)
  --data <dir>          RAVINE_DATA, kept short so <dir>/run/engine.sock fits in 103 bytes, never
                        the owner's data, and with no link at run or run/engine.sock
                        (default: a new folder <run_dir>/d)
  --live-data           the owner's own data, only when the owner asks: $RAVINE_DATA when set,
                        else ~/Library/Application Support/Ravine
  --engine <kind>       none (default), mock (ravine-e2e-engine) or local (ravine-engine)
  --build               always run ui-blood/Scripts/build-blood-app.sh first, and build the mock
                        engine when --engine mock
  --no-build            never build; fail fast if RavineBlood.app or the chosen engine is missing
                        (default without --build/--no-build builds only if missing)
  --nocache             export BLOOD_RT_NOCACHE=1 for leak checking with /usr/bin/leaks
  --wait                stay until the app exits, stop the engine this script started, and exit
                        with the app's status; run_dir is kept
  -h, --help            this text

It prints app_pid, engine_pid, bundle_id, app_bundle, run_dir, data_dir, trace_mode, trace_file,
nocache, app_log, engine_log, dump_cmd (not with --trace off), stop_cmd and cleanup_cmd, one
key=value a line.
run_dir is a new folder under $ATELIER_TMP, or /private/tmp when that path is long or in the
owner's data; it holds the logs, the trace by default and the data unless --data or --live-data
names other data.
cleanup_cmd removes run_dir and nothing else.
EOF
}

fail() {
  echo "launch-traced.sh: $*" >&2
  exit 2
}

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
ui_blood="$(cd -- "$here/.." && pwd -P)"
repo="$(cd -- "$ui_blood/.." && pwd -P)"
app="$repo/app"
bundle="$ui_blood/dist/RavineBlood.app"
app_exe="$bundle/Contents/MacOS/Ravine"
bundle_id="com.amontlabs.ravine.blood"
socket_name="/run/engine.sock"
socket_path_max=103
engine_ready_seconds=10

trace_mode="full"
trace_file=""
trace_file_from_trace=0
trace_file_explicit=0
data_dir=""
live_data=0
engine="none"
force_build=0
no_build=0
nocache=0
wait_app=0

needs_value() {
  [[ $# -ge 2 && -n "$2" ]] || fail "$1 needs a value"
}

is_trace_mode() {
  local raw="$1" word token
  local -a tokens=()
  local off_modes=" 0 off false no disabled "
  local on_modes=" 1 on true yes debug full all "
  local categories=" input hittest focus panel store invariants all "
  [[ "$raw" =~ ^[A-Za-z0-9]+(,[A-Za-z0-9]+)*$ ]] || return 1
  word="$(printf '%s' "$raw" | LC_ALL=C tr 'A-Z' 'a-z')"
  if [[ "$off_modes" == *" $word "* || "$on_modes" == *" $word "* ]]; then return 0; fi
  IFS=, read -r -a tokens <<<"$word"
  for token in "${tokens[@]}"; do
    [[ "$categories" == *" $token "* ]] || return 1
  done
  return 0
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --trace)
      needs_value "$@"
      if is_trace_mode "$2"; then
        trace_mode="$2"
      elif [[ "$2" == */* || "$2" == *.jsonl || "$2" == *.json || "$2" == *.log || "$2" == *.txt ]]; then
        trace_file="$2"
        trace_file_from_trace=1
      else
        fail "--trace takes debug, full, off, comma-separated categories, or a trace file path, not $2"
      fi
      shift 2
      ;;
    --trace-file)
      needs_value "$@"
      trace_file="$2"
      trace_file_explicit=1
      shift 2
      ;;
    --data) needs_value "$@"; data_dir="$2"; shift 2 ;;
    --live-data) live_data=1; shift ;;
    --engine) needs_value "$@"; engine="$2"; shift 2 ;;
    --build) force_build=1; shift ;;
    --no-build) no_build=1; shift ;;
    --nocache) nocache=1; shift ;;
    --wait) wait_app=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; fail "unknown argument $1" ;;
  esac
done

if [[ $force_build -eq 1 && $no_build -eq 1 ]]; then
  fail "--build and --no-build cannot be used together"
fi
if [[ $trace_file_from_trace -eq 1 && $trace_file_explicit -eq 1 ]]; then
  fail "pass either --trace <path> or --trace-file <path>, not both"
fi

case "$engine" in
  none | mock | local) ;;
  *) fail "--engine is none, mock or local, not $engine" ;;
esac

trace_off_modes=" 0 off false no disabled "
trace_word="$(printf '%s' "$trace_mode" | LC_ALL=C tr 'A-Z' 'a-z')"
tracing=1
if [[ "$trace_off_modes" == *" $trace_word "* ]]; then
  tracing=0
fi
if [[ $live_data -eq 1 && -n "$data_dir" ]]; then fail "--live-data and --data name two data directories: give one"; fi

absolute() {
  case "$1" in
    /*) printf '%s\n' "$1" ;;
    *) printf '%s\n' "$PWD/$1" ;;
  esac
}

resolved() {
  local path rest="" name
  path="$(absolute "$1")"
  while [[ ! -d "$path" ]]; do
    name="$(basename -- "$path")"
    path="$(dirname -- "$path")"
    if [[ -z "$rest" ]]; then rest="$name"; else rest="$name/$rest"; fi
  done
  path="$(cd -- "$path" && pwd -P)"
  if [[ -z "$rest" ]]; then
    printf '%s\n' "$path"
  elif [[ "$path" == "/" ]]; then
    printf '/%s\n' "$rest"
  else
    printf '%s/%s\n' "$path" "$rest"
  fi
}

live_dir="$(resolved "${RAVINE_DATA:-$HOME/Library/Application Support/Ravine}")"
home_live_dir="$(resolved "$HOME/Library/Application Support/Ravine")"
owners_dirs=("$live_dir" "$home_live_dir")
user_name="$(id -un)"
if [[ "$user_name" =~ ^[A-Za-z0-9._-]+$ ]]; then
  user_home="$(eval "printf '%s' ~$user_name")"
  if [[ "$user_home" == /* ]]; then owners_dirs+=("$(resolved "$user_home/Library/Application Support/Ravine")"); fi
fi

folded() {
  if [[ -z "$(printf '%s' "$1" | LC_ALL=C tr -d '\001-\177')" ]]; then
    printf '%s' "$1" | LC_ALL=C tr 'A-Z' 'a-z'
    return 0
  fi
  /usr/bin/perl -CSA -MUnicode::Normalize -Mfeature=fc \
    -e 'exit 1 if $ARGV[0] =~ /\p{Unassigned}/; print NFD(fc(NFD($ARGV[0])))' -- "$1" 2>/dev/null
}

within() {
  local path="$1" top="$2" anchor tail="" anchor_id below=""
  if [[ "$path" == "$top" || "$path" == "$top/"* ]]; then return 0; fi
  anchor="$top"
  while [[ ! -e "$anchor" ]]; do
    tail="/$(basename -- "$anchor")$tail"
    anchor="$(dirname -- "$anchor")"
  done
  anchor_id="$(stat -f '%d:%i' -- "$anchor")"
  tail="$(folded "$tail")" || return 0
  while :; do
    if [[ -e "$path" && "$(stat -f '%d:%i' -- "$path")" == "$anchor_id" ]]; then
      below="$(folded "$below")" || return 0
      if [[ -z "$tail" || "$below" == "$tail" || "$below" == "$tail/"* ]]; then return 0; fi
    fi
    [[ "$path" == "/" ]] && return 1
    below="/$(basename -- "$path")$below"
    path="$(dirname -- "$path")"
  done
}

if [[ $live_data -eq 1 ]]; then
  data_dir="$live_dir"
elif [[ -n "$data_dir" ]]; then
  given="$data_dir"
  if [[ -e "$given" ]]; then
    [[ -d "$given" ]] || fail "--data $given is not a directory"
    data_dir="$(cd -- "$given" && pwd -P)"
  else
    parent="$(dirname -- "$(absolute "$given")")"
    [[ -d "$parent" ]] || fail "--data $given: its parent $parent does not exist"
    data_dir="$(cd -- "$parent" && pwd -P)/$(basename -- "$given")"
    [[ ! -L "$data_dir" ]] ||
      fail "--data $given is a symbolic link to $(readlink -- "$data_dir"), which does not exist: give a folder, or a new name"
  fi
fi

if [[ "$engine" == "mock" && $live_data -eq 1 ]]; then fail "--engine mock never runs on --live-data"; fi
if [[ $live_data -eq 0 && -n "$data_dir" ]]; then
  for owners in "${owners_dirs[@]}"; do
    if within "$data_dir" "$owners"; then
      if [[ "$engine" == "mock" ]]; then
        fail "--engine mock never runs on the owner's data, and --data $data_dir is in $owners"
      fi
      fail "--data $data_dir is in the owner's data $owners: pass --live-data instead, and only when the owner asks"
    fi
  done
  for made in "$data_dir/run" "$data_dir/run/engine.sock"; do
    [[ ! -L "$made" ]] ||
      fail "--data $data_dir holds a symbolic link at ${made#"$data_dir/"}, to $(readlink -- "$made"): give a folder the engine made, or a new one"
  done
fi

byte_length() {
  local text="$1"
  local LC_ALL=C
  echo "${#text}"
}

check_socket() {
  local socket="$1$socket_name"
  local length
  length="$(byte_length "$socket")"
  if [[ $length -gt $socket_path_max ]]; then
    fail "the engine's socket $socket would be $length bytes, longer than $socket_path_max: give a shorter --data"
  fi
}
if [[ -n "$data_dir" ]]; then check_socket "$data_dir"; fi

engine_program() {
  local name="$1" candidate
  for candidate in "$app/.zig-out/bin/$name" "$repo/engine/zig-out/bin/$name"; do
    if [[ -x "$candidate" ]]; then
      echo "$candidate"
      return 0
    fi
  done
  return 1
}

resolve_blood() {
  if [[ -n "${BLOOD:-}" ]]; then
    printf '%s\n' "$BLOOD"
    return 0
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

build_mock_engine() {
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
  ) >&2
}

need_app_build=0
need_mock_build=0
need_local_build=0
if [[ $force_build -eq 1 ]]; then
  need_app_build=1
  if [[ "$engine" == "mock" ]]; then need_mock_build=1; fi
  if [[ "$engine" == "local" ]]; then need_local_build=1; fi
elif [[ $no_build -eq 0 ]]; then
  if [[ ! -x "$app_exe" ]]; then need_app_build=1; fi
  if [[ "$engine" == "mock" ]] && ! engine_program ravine-e2e-engine >/dev/null 2>&1; then need_mock_build=1; fi
  if [[ "$engine" == "local" ]] && ! engine_program ravine-engine >/dev/null 2>&1; then need_local_build=1; fi
fi

if [[ $need_local_build -eq 1 ]]; then
  "$app/Scripts/build-engine-lib.sh" safe >&2
fi
if [[ $need_app_build -eq 1 ]]; then
  blood_bin="$(resolve_blood)" || fail "no Blood compiler found: set BLOOD or put blood on PATH"
  BLOOD="$blood_bin" "$here/build-blood-app.sh" >&2
fi
if [[ $need_mock_build -eq 1 ]]; then
  build_mock_engine
fi

[[ -x "$app_exe" ]] || fail "$app_exe is not built: run ui-blood/Scripts/build-blood-app.sh, or omit --no-build"
if [[ -f "$bundle/Contents/Info.plist" ]]; then
  plist_bundle_id="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$bundle/Contents/Info.plist" 2>/dev/null || true)"
  if [[ -n "$plist_bundle_id" ]]; then
    bundle_id="$plist_bundle_id"
  fi
fi

engine_exe=""
case "$engine" in
  mock)
    engine_exe="$(engine_program ravine-e2e-engine)" ||
      fail "ravine-e2e-engine is not built: run (cd engine && \${ZIG:-zig} build e2e-engine --prefix ../app/.zig-out), or omit --no-build"
    ready_marker="ravine-e2e-engine: ready "
    ;;
  local)
    engine_exe="$(engine_program ravine-engine)" ||
      fail "ravine-engine is not built: run app/Scripts/build-engine-lib.sh, or pass --build"
    ready_marker="ravine-engine: running, data at "
    ;;
esac

if [[ -n "$trace_file" ]]; then
  trace_file="$(absolute "$trace_file")"
  for owners in "${owners_dirs[@]}"; do
    if within "$(resolved "$trace_file")" "$owners"; then
      fail "--trace-file $trace_file is in the owner's data $owners: give a path outside it"
    fi
  done
  trace_parent="$(dirname -- "$trace_file")"
  (umask 077 && mkdir -p -- "$trace_parent") || fail "--trace-file: cannot make $trace_parent"
  trace_file="$(cd -- "$trace_parent" && pwd -P)/$(basename -- "$trace_file")"
fi

base="/private/tmp"
if [[ -n "${ATELIER_TMP:-}" && -d "$ATELIER_TMP" ]]; then
  atelier_tmp="$(cd -- "$ATELIER_TMP" && pwd -P)"
  in_owners=0
  for owners in "${owners_dirs[@]}"; do
    if within "$atelier_tmp" "$owners"; then in_owners=1; fi
  done
  if [[ $in_owners -eq 0 && $(byte_length "$atelier_tmp") -lt 59 ]]; then base="$atelier_tmp"; fi
fi
run_dir="$(mktemp -d "$base/ravine-blood-traced-XXXXXX")"
run_dir="$(cd -- "$run_dir" && pwd -P)"

if [[ -z "$data_dir" ]]; then
  data_dir="$run_dir/d"
  check_socket "$data_dir"
fi

if [[ -z "$trace_file" ]]; then trace_file="$run_dir/trace.jsonl"; fi

app_pid=""
engine_pid=""

stop_started() {
  if [[ -n "$app_pid" ]] && kill -0 "$app_pid" 2>/dev/null; then kill "$app_pid" 2>/dev/null || true; fi
  if [[ -n "$engine_pid" ]] && kill -0 "$engine_pid" 2>/dev/null; then
    kill "$engine_pid" 2>/dev/null || true
    wait "$engine_pid" 2>/dev/null || true
  fi
}

launched=0
on_exit() {
  if [[ $wait_app -eq 1 || $launched -eq 0 ]]; then stop_started; fi
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

engine_log=""
if [[ -n "$engine_exe" ]]; then
  engine_log="$run_dir/engine.log"
  : >"$engine_log"
  engine_args=(--data "$data_dir")
  if [[ "$engine" == "local" && $live_data -eq 0 ]]; then engine_args+=(--keychain-in-memory); fi
  if [[ $wait_app -eq 1 ]]; then
    env -u RAVINE_DATA "$engine_exe" "${engine_args[@]}" </dev/null >"$engine_log" 2>&1 &
  else
    /usr/bin/perl -MPOSIX=setsid -e 'POSIX::setsid(); $SIG{HUP} = "IGNORE"; delete $ENV{RAVINE_DATA}; exec { $ARGV[0] } @ARGV or die "exec $ARGV[0]: $!\n"' -- \
      "$engine_exe" "${engine_args[@]}" </dev/null >"$engine_log" 2>&1 &
  fi
  engine_pid=$!
  ready=0
  for _ in $(seq 1 $((engine_ready_seconds * 10))); do
    if grep -qF "$ready_marker" "$engine_log"; then
      ready=1
      break
    fi
    if ! kill -0 "$engine_pid" 2>/dev/null; then
      engine_status=0
      wait "$engine_pid" || engine_status=$?
      engine_pid=""
      tail -n 20 "$engine_log" >&2 || true
      fail "$(basename "$engine_exe") exited with status $engine_status before it was ready; its log is $engine_log"
    fi
    sleep 0.1
  done
  if [[ $ready -eq 0 ]]; then
    tail -n 20 "$engine_log" >&2 || true
    fail "$(basename "$engine_exe") did not print \"$ready_marker\" within $engine_ready_seconds s; its log is $engine_log"
  fi
fi

app_log="$run_dir/app.log"
app_env=(
  "RAVINE_DATA=$data_dir"
  "RAVINE_TRACE=$trace_mode"
  "RAVINE_TRACE_FILE=$trace_file"
  "RAVINE_NO_AUTOSTART_ENGINE=1"
)
if [[ $nocache -eq 1 ]]; then
  app_env+=("BLOOD_RT_NOCACHE=1")
fi

if [[ $wait_app -eq 1 ]]; then
  env "${app_env[@]}" "$app_exe" </dev/null >"$app_log" 2>&1 &
else
  env "${app_env[@]}" \
    /usr/bin/perl -MPOSIX=setsid -e 'POSIX::setsid(); $SIG{HUP} = "IGNORE"; exec { $ARGV[0] } @ARGV or die "exec $ARGV[0]: $!\n"' -- \
    "$app_exe" </dev/null >"$app_log" 2>&1 &
fi
app_pid=$!

sleep 0.5
if ! kill -0 "$app_pid" 2>/dev/null; then
  tail -n 20 "$app_log" >&2 || true
  fail "RavineBlood exited at launch; its log is $app_log"
fi
launched=1

stop_cmd="kill $app_pid"
if [[ -n "$engine_pid" ]]; then stop_cmd="$stop_cmd $engine_pid"; fi

echo "app_pid=$app_pid"
if [[ -n "$engine_pid" ]]; then echo "engine_pid=$engine_pid"; fi
echo "bundle_id=$bundle_id"
echo "app_bundle=$bundle"
echo "run_dir=$run_dir"
echo "data_dir=$data_dir"
echo "trace_mode=$trace_mode"
echo "trace_file=$trace_file"
echo "nocache=$nocache"
echo "app_log=$app_log"
if [[ -n "$engine_log" ]]; then echo "engine_log=$engine_log"; fi
if [[ $tracing -eq 1 ]]; then echo "dump_cmd=kill -USR1 $app_pid"; fi
echo "stop_cmd=$stop_cmd"
printf 'cleanup_cmd=rm -rf %q\n' "$run_dir"

if [[ $wait_app -eq 1 ]]; then
  app_status=0
  wait "$app_pid" || app_status=$?
  app_pid=""
  stop_started
  engine_pid=""
  exit "$app_status"
fi
