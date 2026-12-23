#!/usr/bin/env bash
# Automated checks for vm/stage.sh, run for each target (darwin-arm64 and linux-x86_64) with fake
# assets, on any machine:
# - deterministic --print-hash, the same for every target, and --print-kernel-hash
# - the hashes follow the files they cover: vm/libkrun/PIN changes the first alone, vm/kernel both,
#   vm/libkrun/bump.sh and README.md neither
# - --package builds the target's archive + .sha256 + MANIFEST.json + SHA256SUMS
#   (ravine-vm-runtime-<hash>.tar.xz for darwin-arm64, ravine-vm-runtime-linux-x86_64-<hash>.tar.xz
#   for linux-x86_64)
# - default download mode stages from file:// URL, caches locally, and passes --check
# - second invocation is a cache/up-to-date no-op
# - --check fails when any staged file is tampered with
# - corrupted download checksum is refused without clobbering an existing valid staged directory
# - a download over https is held to the sum vm/release-sums.sha256 pins, and refused without one
# - a directory staged for one target does not pass --check for the other
# - without --target, the target is this machine's
# - --local-libkrun replaces libkrun alone in a staged directory, again and again, and refuses a
#   directory with no gvproxy or kernel, with a damaged one or from another vm/ tree
# - a directory with a local libkrun fails --check and --package, passes --check --allow-local, and
#   the default download mode brings the pinned libkrun back
# - --local-libkrun takes the library from the target directory cargo names
# - --fetch-libkrun takes a library whose SHA-256 is the one in PIN, refuses any other, refuses
#   http://, exits 2 when PIN has an empty one, and exits 1 when PIN is malformed
# - https:// downloads tell curl to follow HTTPS redirects alone
# - bump.sh takes the upstream version from the tag's name or from --upstream-tag, and pins nothing
#   without one of them
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
stage="$here/stage.sh"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/ravine-stage-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# The file:// URL of a path: its characters that a URL reads otherwise are percent-encoded.
file_url() {
  printf 'file://%s' "$(printf '%s' "$1" | sed 's/%/%25/g; s/ /%20/g; s/#/%23/g; s/?/%3F/g')"
}

# 1. Deterministic 16-hex hash.
h1="$("$stage" --print-hash)"
h2="$("$stage" --print-hash)"
[[ "$h1" =~ ^[0-9a-f]{16}$ ]] || { echo "bad hash: $h1" >&2; exit 1; }
[[ "$h1" == "$h2" ]] || { echo "non-deterministic hash: $h1 != $h2" >&2; exit 1; }

k1="$("$stage" --print-kernel-hash)"
k2="$("$stage" --print-kernel-hash)"
[[ "$k1" =~ ^[0-9a-f]{16}$ ]] || { echo "bad kernel hash: $k1" >&2; exit 1; }
[[ "$k1" == "$k2" ]] || { echo "non-deterministic kernel hash: $k1 != $k2" >&2; exit 1; }

# A copy of the files stage.sh reads, so that a check can edit them: stage.sh finds PIN and the
# rest of the tree from its own path.
copy="$tmp/copy"
mkdir -p "$copy/vm" "$copy/app/Resources"
cp -R "$here/kernel" "$here/libkrun" "$here/gvproxy" "$stage" "$copy/vm/"
cp "$here/../app/Resources/THIRD_PARTY_NOTICES.txt" "$copy/app/Resources/"
copy_stage="$copy/vm/stage.sh"

expect_hashes() {
  local what="$1" want="$2" got
  got="$("$copy_stage" --print-hash) $("$copy_stage" --print-kernel-hash)"
  [[ "$got" == "$want" ]] || { echo "$what: hashes $got, expected $want" >&2; exit 1; }
}
expect_hashes "a copy of the tree" "$h1 $k1"
echo '# edited' >> "$copy/vm/libkrun/bump.sh"
echo 'edited' >> "$copy/vm/libkrun/README.md"
echo 'edited' >> "$copy/vm/kernel/README.md"
expect_hashes "bump.sh and README.md edited" "$h1 $k1"
echo '# edited' >> "$copy/vm/libkrun/PIN"
h_pin="$("$copy_stage" --print-hash)"
[[ "$h_pin" != "$h1" ]] || { echo "PIN edited: the vm tree hash did not change" >&2; exit 1; }
expect_hashes "PIN edited" "$h_pin $k1"
echo '# edited' >> "$copy/vm/kernel/build.sh"
if [[ "$("$copy_stage" --print-hash)" == "$h_pin" || "$("$copy_stage" --print-kernel-hash)" == "$k1" ]]; then
  echo "vm/kernel edited: a hash did not change" >&2
  exit 1
fi

# Writes the copy's PIN with these SHA-256s (darwin-arm64, linux-x86_64).
write_pin() {
  cat > "$copy/vm/libkrun/PIN" <<EOF
LIBKRUN_REPO=amontlabs/libkrun
LIBKRUN_UPSTREAM_TAG=v0.0.0
LIBKRUN_TAG=ravine-v0.0.0-r0
LIBKRUN_COMMIT=0000000000000000000000000000000000000000
LIBKRUN_SHA256_DARWIN_ARM64=$1
LIBKRUN_SHA256_LINUX_X86_64=$2
EOF
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

# Runs the copy's --fetch-libkrun, which must exit with status WANT and write nothing into DIR.
refuse_fetch() {
  local want="$1" target="$2" url="$3" dir="$4" what="$5" status=0
  RAVINE_LIBKRUN_BASE_URL="$url" \
    "$copy_stage" --target "$target" --fetch-libkrun "$dir/libkrun" >/dev/null 2>&1 || status=$?
  [[ $status -eq $want ]] || { echo "$what: --fetch-libkrun exited $status, expected $want" >&2; exit 1; }
  [[ -z "$(ls -A "$dir" 2>/dev/null)" ]] || { echo "$what: --fetch-libkrun left a file" >&2; exit 1; }
}

# --local-libkrun with the library LIB_FILE must refuse DIR and leave its libkrun, a copy of KEPT.
refuse_local() {
  local target="$1" lib_file="$2" dir="$3" lib="$4" kept="$5" what="$6"
  if "$stage" --target "$target" --local-libkrun "$lib_file" --out "$dir" >/dev/null 2>&1; then
    echo "expected --local-libkrun to refuse $what" >&2
    exit 1
  fi
  cmp "$kept" "$dir/$lib"
}

# --fetch-libkrun must exit 1, never 2, with the PIN that stdin gives.
refuse_pin() {
  local target="$1" dir="$2" what="$3"
  cat > "$copy/vm/libkrun/PIN"
  refuse_fetch 1 "$target" "$(file_url "$tmp")" "$dir" "$what"
}

# The checks of one target: its libkrun, its kernel, the name of its archive and the name of its
# libkrun in the fork's releases.
check_target() {
  local target="$1" lib="$2" kernel="$3" archive_name="$4" asset="$5"
  local t="$tmp/$target"
  # The functions called from here use this target's copy of the tree.
  local copy="$tmp/copy-$target"
  local copy_stage="$copy/vm/stage.sh"

  # 2. Package fake assets into a versioned release archive.
  mkdir -p "$t/fake-in" "$t/release"
  printf 'fake-libkrun-%s' "$target" > "$t/fake-in/$lib"
  printf '#!/bin/sh\nexit 0\n' > "$t/fake-in/gvproxy"
  chmod +x "$t/fake-in/gvproxy"
  printf 'fake-kernel-%s' "$target" > "$t/fake-in/$kernel"
  printf 'CONFIG_BLK_DEV_WRITE_MOUNTED=n\n' > "$t/fake-in/config"

  "$stage" --target "$target" --package "$t/fake-in" "$t/release"
  local archive="$t/release/$archive_name"
  [[ -s "$archive" ]] || { echo "missing archive $archive" >&2; exit 1; }
  [[ -s "$archive.sha256" ]] || { echo "missing $archive.sha256" >&2; exit 1; }
  grep -q "\"target\": \"$target\"" "$t/release/MANIFEST.json" ||
    { echo "MANIFEST.json does not name $target" >&2; exit 1; }

  # 3. Stage via file:// release URL into out/ and verify --check passes.
  local out="$t/out"
  local cache="$t/cache"
  RAVINE_VM_RUNTIME_BASE_URL="$(file_url "$t/release")" \
  RAVINE_VM_RUNTIME_CACHE="$cache" \
    "$stage" --target "$target" --out "$out"
  "$stage" --target "$target" --check --out "$out"
  [[ -x "$out/gvproxy" ]] || { echo "gvproxy not executable" >&2; exit 1; }
  [[ -s "$out/$lib" && -s "$out/$kernel" ]] || { echo "missing $lib or $kernel" >&2; exit 1; }
  [[ -s "$out/THIRD_PARTY_NOTICES.txt" ]] || { echo "missing THIRD_PARTY_NOTICES.txt" >&2; exit 1; }

  # 4. Re-running with unreachable URL succeeds because out/ is already up to date.
  RAVINE_VM_RUNTIME_BASE_URL="$(file_url "$t/does-not-exist")" \
  RAVINE_VM_RUNTIME_CACHE="$cache" \
    "$stage" --target "$target" --out "$out"

  # 5. Tampering with a staged file causes --check to fail.
  cp -R "$out" "$t/tampered"
  printf 'corrupted' >> "$t/tampered/$kernel"
  if "$stage" --target "$target" --check --out "$t/tampered" >/dev/null 2>&1; then
    echo "expected --check to fail on tampered $kernel" >&2
    exit 1
  fi

  # 6. Refusing bad archive checksum leaves an existing directory untouched.
  mkdir -p "$t/bad-release"
  cp "$archive" "$t/bad-release/"
  printf '0000000000000000000000000000000000000000000000000000000000000000  %s\n' "$archive_name" \
    > "$t/bad-release/$archive_name.sha256"
  if RAVINE_VM_RUNTIME_BASE_URL="$(file_url "$t/bad-release")" \
     RAVINE_VM_RUNTIME_CACHE="$t/cache2" \
     "$stage" --target "$target" --out "$t/tampered" >/dev/null 2>&1; then
    echo "expected stage.sh to refuse mismatched archive SHA-256" >&2
    exit 1
  fi
  [[ -d "$t/tampered" ]] || { echo "refused download removed the existing directory" >&2; exit 1; }
  # A directory that holds anything staging did not put there is refused, never replaced.
  mkdir -p "$t/mine"
  printf 'keep' > "$t/mine/notes.txt"
  if RAVINE_VM_RUNTIME_BASE_URL="$(file_url "$t/release")" \
     RAVINE_VM_RUNTIME_CACHE="$cache" \
     "$stage" --target "$target" --out "$t/mine" >/dev/null 2>&1; then
    echo "expected stage.sh to refuse an --out directory that holds other files" >&2
    exit 1
  fi
  [[ "$(cat "$t/mine/notes.txt" 2>/dev/null)" == keep ]] ||
    { echo "stage.sh removed a file it did not stage" >&2; exit 1; }
  # Non-HTTPS URL is refused.
  if RAVINE_VM_RUNTIME_BASE_URL="http://127.0.0.1:1" \
     RAVINE_VM_RUNTIME_CACHE="$t/cache2" \
     "$stage" --target "$target" --out "$t/tampered" >/dev/null 2>&1; then
    echo "expected stage.sh to refuse plain http:// URL" >&2
    exit 1
  fi

  # 7. --local-libkrun replaces libkrun and nothing else.
  local f sum
  cp -R "$out" "$t/local"
  printf 'local-libkrun-%s' "$target" > "$t/local-lib"
  sum="$(sha256_of "$t/local-lib")"
  "$stage" --target "$target" --local-libkrun "$t/local-lib" --out "$t/local"
  "$stage" --target "$target" --check --allow-local --out "$t/local"
  "$stage" --target "$target" --check --allow-local --out "$out"
  grep -Fq '"libkrun_source": "pinned"' "$out/MANIFEST.json" ||
    { echo "MANIFEST.json does not say the libkrun is pinned" >&2; exit 1; }
  grep -Fq '"libkrun_source": "local"' "$t/local/MANIFEST.json" ||
    { echo "MANIFEST.json does not say the libkrun is local" >&2; exit 1; }
  if "$stage" --target "$target" --check --out "$t/local" >/dev/null 2>"$t/err"; then
    echo "expected --check to refuse a local libkrun" >&2
    exit 1
  fi
  grep -Fq -- '--allow-local' "$t/err" || { echo "--check does not name --allow-local" >&2; exit 1; }
  if "$stage" --target "$target" --package "$t/local" "$t/local-release" >/dev/null 2>&1; then
    echo "expected --package to refuse a local libkrun" >&2
    exit 1
  fi
  [[ ! -e "$t/local-release" ]] || { echo "refused --package left a directory" >&2; exit 1; }
  "$stage" --target "$target" --package "$out" "$t/pinned-release" >/dev/null
  cmp "$t/local-lib" "$t/local/$lib"
  for f in gvproxy "$kernel" config; do
    cmp "$out/$f" "$t/local/$f"
  done
  [[ -x "$t/local/gvproxy" ]] || { echo "--local-libkrun left gvproxy not executable" >&2; exit 1; }
  grep -Fq "\"$lib\": { \"sha256\": \"$sum\"" "$t/local/MANIFEST.json" ||
    { echo "MANIFEST.json does not have the local $lib" >&2; exit 1; }
  grep -Fxq "$sum  $lib" "$t/local/SHA256SUMS" ||
    { echo "SHA256SUMS does not have the local $lib" >&2; exit 1; }
  # A library that does not exist leaves the staged directory as it was.
  if "$stage" --target "$target" --local-libkrun "$t/no-lib" --out "$t/local" >/dev/null 2>&1; then
    echo "expected --local-libkrun to refuse a missing library" >&2
    exit 1
  fi
  "$stage" --target "$target" --check --allow-local --out "$t/local"
  # So does a directory that also holds a file staging did not put there, which is kept.
  cp -R "$out" "$t/local-mine"
  printf 'keep' > "$t/local-mine/notes.txt"
  refuse_local "$target" "$t/local-lib" "$t/local-mine" "$lib" "$out/$lib" "a directory that holds other files"
  [[ "$(cat "$t/local-mine/notes.txt" 2>/dev/null)" == keep ]] ||
    { echo "--local-libkrun removed a file it did not stage" >&2; exit 1; }
  # A second local library replaces the first.
  printf 'second-local-libkrun-%s' "$target" > "$t/local-lib2"
  "$stage" --target "$target" --local-libkrun "$t/local-lib2" --out "$t/local"
  "$stage" --target "$target" --check --allow-local --out "$t/local"
  cmp "$t/local-lib2" "$t/local/$lib"
  # --allow-local accepts a local libkrun, not a damaged one.
  cp -R "$t/local" "$t/local-damaged"
  printf 'corrupted' >> "$t/local-damaged/$lib"
  if "$stage" --target "$target" --check --allow-local --out "$t/local-damaged" >/dev/null 2>&1; then
    echo "expected --check --allow-local to fail on a damaged $lib" >&2
    exit 1
  fi
  # Everything but libkrun has to be as it was staged.
  for f in gvproxy "$kernel" config THIRD_PARTY_NOTICES.txt; do
    rm -rf "$t/local-tampered"
    cp -R "$out" "$t/local-tampered"
    printf 'corrupted' >> "$t/local-tampered/$f"
    refuse_local "$target" "$t/local-lib" "$t/local-tampered" "$lib" "$out/$lib" "a damaged $f"
  done
  rm -rf "$t/local-tampered"
  cp -R "$out" "$t/local-tampered"
  chmod -x "$t/local-tampered/gvproxy"
  refuse_local "$target" "$t/local-lib" "$t/local-tampered" "$lib" "$out/$lib" "a gvproxy not executable"
  rm -rf "$t/local-tampered"
  cp -R "$out" "$t/local-tampered"
  sed 's/"vm_tree_hash": "[0-9a-f]*"/"vm_tree_hash": "0000000000000000"/' "$out/MANIFEST.json" \
    > "$t/local-tampered/MANIFEST.json"
  refuse_local "$target" "$t/local-lib" "$t/local-tampered" "$lib" "$out/$lib" "another vm/ tree"
  rm -rf "$t/local-tampered"
  cp -R "$out" "$t/local-tampered"
  grep -v '  config$' "$out/SHA256SUMS" > "$t/local-tampered/SHA256SUMS"
  refuse_local "$target" "$t/local-lib" "$t/local-tampered" "$lib" "$out/$lib" "a file SHA256SUMS does not list"
  # The default mode does not take a local libkrun for the pinned one: it stages that one again.
  RAVINE_VM_RUNTIME_BASE_URL="$(file_url "$t/release")" \
  RAVINE_VM_RUNTIME_CACHE="$cache" \
    "$stage" --target "$target" --out "$t/local"
  "$stage" --target "$target" --check --out "$t/local"
  cmp "$out/$lib" "$t/local/$lib"
  # With nothing staged there is no gvproxy and no kernel to keep.
  if "$stage" --target "$target" --local-libkrun "$t/local-lib" --out "$t/never-staged" >/dev/null 2>"$t/err"; then
    echo "expected --local-libkrun to refuse a directory that was never staged" >&2
    exit 1
  fi
  grep -Fq 'run vm/stage.sh first' "$t/err" || { echo "--local-libkrun does not say to stage first" >&2; exit 1; }
  [[ ! -e "$t/never-staged" ]] || { echo "refused --local-libkrun left a directory" >&2; exit 1; }

  # 8. --fetch-libkrun, with the copy's PIN.
  local release="$t/fork-release" zeros
  zeros="$(printf '0%.0s' {1..64})"
  mkdir -p "$release"
  printf 'prebuilt-libkrun-%s' "$target" > "$release/$asset"
  sum="$(sha256_of "$release/$asset")"
  # The other target's SHA-256 is wrong: only this target's counts.
  if [[ "$target" == darwin-arm64 ]]; then write_pin "$sum" "$zeros"; else write_pin "$zeros" "$sum"; fi
  RAVINE_LIBKRUN_BASE_URL="$(file_url "$release")" \
    "$copy_stage" --target "$target" --fetch-libkrun "$t/fetched/$lib"
  cmp "$release/$asset" "$t/fetched/$lib"
  [[ -x "$t/fetched/$lib" ]] || { echo "fetched $lib not executable" >&2; exit 1; }
  refuse_fetch 1 "$target" "http://127.0.0.1:1" "$t/refused" "plain http:// URL"
  refuse_fetch 1 "$target" "$(file_url "$t/does-not-exist")" "$t/refused" "missing library"
  write_pin "$zeros" "$zeros"
  refuse_fetch 1 "$target" "$(file_url "$release")" "$t/refused" "wrong SHA-256"
  write_pin not-a-sha256 not-a-sha256
  refuse_fetch 1 "$target" "$(file_url "$release")" "$t/refused" "malformed SHA-256"
  write_pin "" ""
  refuse_fetch 2 "$target" "$(file_url "$release")" "$t/refused" "no SHA-256 in PIN"
  # A last line with no newline still counts.
  local good="$t/good-pin" key
  write_pin "$sum" "$sum"
  printf '%s' "$(cat "$copy/vm/libkrun/PIN")" > "$t/pin-no-newline"
  cp "$t/pin-no-newline" "$copy/vm/libkrun/PIN"
  RAVINE_LIBKRUN_BASE_URL="$(file_url "$release")" \
    "$copy_stage" --target "$target" --fetch-libkrun "$t/fetched-no-newline/$lib"
  # A malformed PIN is never taken for one whose SHA-256 is empty.
  write_pin "" ""
  cp "$copy/vm/libkrun/PIN" "$good"
  for key in LIBKRUN_REPO LIBKRUN_UPSTREAM_TAG LIBKRUN_TAG LIBKRUN_COMMIT \
    LIBKRUN_SHA256_DARWIN_ARM64 LIBKRUN_SHA256_LINUX_X86_64; do
    grep -v "^$key=" "$good" | refuse_pin "$target" "$t/refused" "PIN without $key"
    { cat "$good"; grep "^$key=" "$good"; } | refuse_pin "$target" "$t/refused" "PIN with $key twice"
    sed "s/^$key=/$key =/" "$good" | refuse_pin "$target" "$t/refused" "PIN with a space before = of $key"
    sed "s/^$key=/$key= /" "$good" | refuse_pin "$target" "$t/refused" "PIN with a space after = of $key"
    sed "s/^$key=.*/$key/" "$good" | refuse_pin "$target" "$t/refused" "PIN with $key and no ="
  done
  { cat "$good"; echo LIBKRUN_OTHER=1; } | refuse_pin "$target" "$t/refused" "PIN with an unknown key"
  { cat "$good"; printf 'garbage'; } | refuse_pin "$target" "$t/refused" "PIN ending in garbage"
  refuse_pin "$target" "$t/refused" "empty PIN" < /dev/null
}

# The two targets are checked at the same time, each with its own copy of the tree, since the checks
# rewrite PIN.
start_target() {
  local target="$1"
  cp -R "$copy" "$tmp/copy-$target"
  check_target "$@" > "$tmp/$target.log" 2>&1 &
}
start_target darwin-arm64 libkrun.dylib Image "ravine-vm-runtime-$h1.tar.xz" \
  libkrun-darwin-arm64.dylib
darwin_pid=$!
start_target linux-x86_64 libkrun.so vmlinux "ravine-vm-runtime-linux-x86_64-$h1.tar.xz" \
  libkrun-linux-x86_64.so
linux_pid=$!
darwin_status=0
linux_status=0
wait "$darwin_pid" || darwin_status=$?
wait "$linux_pid" || linux_status=$?
cat "$tmp/darwin-arm64.log" "$tmp/linux-x86_64.log"
if [[ $darwin_status -ne 0 || $linux_status -ne 0 ]]; then
  echo "vm/test-stage.sh: failed (darwin-arm64 exited $darwin_status, linux-x86_64 exited $linux_status)" >&2
  exit 1
fi

# A download over https is held to the sum the repository pins for its archive: the sums that come
# with an archive are its own. Tried on a copy of vm/ with a pinned-sums file of the test's, and a
# curl that serves a folder.
check_pinned() {
  local t="$tmp/pinned" archive="ravine-vm-runtime-$h1.tar.xz"
  mkdir -p "$t/tree/vm" "$t/tree/app/Resources" "$t/bin"
  cp "$stage" "$t/tree/vm/"
  cp -R "$here/kernel" "$here/libkrun" "$here/gvproxy" "$t/tree/vm/"
  cp "$here/../app/Resources/THIRD_PARTY_NOTICES.txt" "$t/tree/app/Resources/"
  cat >"$t/bin/curl" <<SH
#!/usr/bin/env bash
while [ \$# -gt 0 ]; do
  case "\$1" in
    -o) out=\$2; shift 2 ;;
    *) url=\$1; shift ;;
  esac
done
cp "$tmp/darwin-arm64/release/\${url##*/}" "\$out"
SH
  chmod +x "$t/bin/curl"
  local sum pinned="$t/tree/vm/release-sums.sha256" wrong
  sum="$(cut -d' ' -f1 "$tmp/darwin-arm64/release/$archive.sha256")"
  wrong="$(printf '%064d' 0)"
  download() {
    rm -rf "$t/out" "$t/cache"
    PATH="$t/bin:$PATH" RAVINE_VM_RUNTIME_BASE_URL="https://release.invalid/$h1" \
      RAVINE_VM_RUNTIME_CACHE="$t/cache" "$t/tree/vm/stage.sh" --target darwin-arm64 --out "$t/out" \
      >"$t/log" 2>&1
  }

  printf '%s  %s\n' "$wrong" "$archive" >"$pinned"
  if download || [[ -e "$t/out" ]]; then
    echo "stage.sh staged a download that is not the archive the repository pins" >&2
    exit 1
  fi
  grep -q "$wrong" "$t/log" && grep -q "$sum" "$t/log" ||
    { echo "a mismatch did not name both sums" >&2; cat "$t/log" >&2; exit 1; }

  printf '# no sum for this archive\n' >"$pinned"
  if download || [[ -e "$t/out" ]] || ! grep -q 'no SHA-256 pinned' "$t/log"; then
    echo "stage.sh staged a download whose sum the repository does not pin" >&2
    cat "$t/log" >&2
    exit 1
  fi

  printf '%s  %s\n' "$sum" "$archive" >"$pinned"
  download || { echo "stage.sh refused the pinned archive" >&2; cat "$t/log" >&2; exit 1; }
}
check_pinned

# 9. A directory staged for one target is not the other's.
if "$stage" --target linux-x86_64 --check --out "$tmp/darwin-arm64/out" >/dev/null 2>&1; then
  echo "expected the darwin-arm64 directory to fail --check for linux-x86_64" >&2
  exit 1
fi
if "$stage" --target darwin-arm64 --check --out "$tmp/linux-x86_64/out" >/dev/null 2>&1; then
  echo "expected the linux-x86_64 directory to fail --check for darwin-arm64" >&2
  exit 1
fi

# 10. Without --target, the target is this machine's: linux-x86_64 on x86_64 Linux, darwin-arm64
# anywhere else.
if [[ "$(uname -s)" == "Linux" && "$(uname -m)" == "x86_64" ]]; then
  host=linux-x86_64 other=darwin-arm64
else
  host=darwin-arm64 other=linux-x86_64
fi
"$stage" --check --out "$tmp/$host/out"
if "$stage" --check --out "$tmp/$other/out" >/dev/null 2>&1; then
  echo "expected --check without --target to refuse the $other directory" >&2
  exit 1
fi
# An unknown target is refused.
if "$stage" --target linux-riscv64 --check --out "$tmp/$host/out" >/dev/null 2>&1; then
  echo "expected stage.sh to refuse an unknown target" >&2
  exit 1
fi

# --allow-local belongs to --check alone.
if "$stage" --allow-local --out "$tmp/$host/out" >/dev/null 2>&1; then
  echo "expected stage.sh to refuse --allow-local without --check" >&2
  exit 1
fi

# 11. --local-libkrun with a checkout: a stand-in for cargo builds into the target directory that
# its metadata names, outside the checkout. A library left in the checkout's own target/ is not
# taken.
if [[ $host == linux-x86_64 ]]; then host_lib=libkrun.so; else host_lib=libkrun.dylib; fi
mkdir -p "$tmp/bin" "$tmp/checkout/target/release"
cat > "$tmp/bin/cargo" <<'EOF'
#!/bin/sh
case "$1" in
  metadata) printf '{"packages":[],"target_directory":"%s","version":1}\n' "$FAKE_TARGET_DIR" ;;
  build)
    mkdir -p "$FAKE_TARGET_DIR/release"
    printf 'built-by-cargo' > "$FAKE_TARGET_DIR/release/$FAKE_LIB"
    ;;
esac
EOF
chmod +x "$tmp/bin/cargo"
printf 'stale' > "$tmp/checkout/target/release/$host_lib"
cp -R "$tmp/$host/out" "$tmp/from-checkout"
PATH="$tmp/bin:$PATH" FAKE_TARGET_DIR="$tmp/cargo target" FAKE_LIB="$host_lib" \
  "$stage" --local-libkrun "$tmp/checkout" --out "$tmp/from-checkout"
[[ "$(cat "$tmp/from-checkout/$host_lib")" == built-by-cargo ]] ||
  { echo "--local-libkrun did not take the library cargo built" >&2; exit 1; }
"$stage" --check --allow-local --out "$tmp/from-checkout"

# 12. https:// downloads limit curl to HTTPS, redirects included. A stand-in for curl writes down
# its arguments and fails: nothing goes out.
cat > "$tmp/bin/curl" <<'EOF'
#!/bin/sh
echo "$*" >> "$CURL_LOG"
exit 22
EOF
chmod +x "$tmp/bin/curl"
expect_https_only() {
  local what="$1"
  [[ -s "$tmp/curl.log" ]] || { echo "$what did not call curl" >&2; exit 1; }
  if grep -Fv -- '--proto =https --proto-redir =https' "$tmp/curl.log" >&2; then
    echo "$what lets curl leave HTTPS" >&2
    exit 1
  fi
  rm -f "$tmp/curl.log"
}
sums64="$(printf '0%.0s' {1..64})"
write_pin "$sums64" "$sums64"
if PATH="$tmp/bin:$PATH" CURL_LOG="$tmp/curl.log" RAVINE_LIBKRUN_BASE_URL=https://ravine.invalid \
   "$copy_stage" --fetch-libkrun "$tmp/https/lib" >/dev/null 2>&1; then
  echo "expected --fetch-libkrun to fail when curl does" >&2
  exit 1
fi
expect_https_only "--fetch-libkrun"
# From the tree whose sums file pins the archive: with nothing pinned, nothing is asked for.
if PATH="$tmp/bin:$PATH" CURL_LOG="$tmp/curl.log" RAVINE_VM_RUNTIME_BASE_URL=https://ravine.invalid \
   RAVINE_VM_RUNTIME_CACHE="$tmp/https-cache" "$tmp/pinned/tree/vm/stage.sh" --target darwin-arm64 \
   --out "$tmp/https/out" >/dev/null 2>&1; then
  echo "expected the download to fail when curl does" >&2
  exit 1
fi
expect_https_only "the runtime download"

# 13. bump.sh, on the copy of the tree and a local stand-in for the fork: Git reads
# https://github.com/ from a directory.
bump="$copy/vm/libkrun/bump.sh"
fork="$tmp/github/amontlabs/libkrun.git"
mkdir -p "$fork" "$tmp/bump-release"
git -C "$fork" init -q
git -C "$fork" -c user.name=test -c user.email=test@invalid -c commit.gpgsign=false \
  commit -q --allow-empty -m test
fork_commit="$(git -C "$fork" rev-parse HEAD)"
for tag in ravine-v2.0.0-r2 ravine-v2.1.0-rc1-r1 ravine-v2.1.0-rc1 custom; do
  git -C "$fork" -c user.name=test -c user.email=test@invalid -c tag.gpgsign=false tag -a -m test "$tag"
done
bump_darwin="$(printf '1%.0s' {1..64})"
bump_linux="$(printf '2%.0s' {1..64})"
printf '%s  libkrun-darwin-arm64.dylib\n%s  libkrun-linux-x86_64.so\n' "$bump_darwin" "$bump_linux" \
  > "$tmp/bump-release/SHA256SUMS"

run_bump() {
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.$(file_url "$tmp/github/").insteadOf" \
  GIT_CONFIG_VALUE_0=https://github.com/ RAVINE_LIBKRUN_BASE_URL="${bump_url:-$(file_url "$tmp/bump-release")}" \
    "$bump" "$@"
}
# Runs bump.sh with the arguments after WANT, then expects PIN and the notices to name WANT upstream.
expect_bump() {
  local want="$1" tag
  shift
  for tag in "$@"; do :; done
  write_pin "" ""
  run_bump "$@" >/dev/null
  cat > "$tmp/want-pin" <<EOF
LIBKRUN_REPO=amontlabs/libkrun
LIBKRUN_UPSTREAM_TAG=$want
LIBKRUN_TAG=$tag
LIBKRUN_COMMIT=$fork_commit
LIBKRUN_SHA256_DARWIN_ARM64=$bump_darwin
LIBKRUN_SHA256_LINUX_X86_64=$bump_linux
EOF
  diff "$tmp/want-pin" "$copy/vm/libkrun/PIN"
  if ! grep -Fxq "Pinned upstream libkrun release: $want" "$copy/app/Resources/THIRD_PARTY_NOTICES.txt" ||
     ! grep -Fxq "Pinned Ravine fork tag: $tag (commit $fork_commit)" "$copy/app/Resources/THIRD_PARTY_NOTICES.txt"; then
    echo "bump.sh $*: wrong versions in THIRD_PARTY_NOTICES.txt" >&2
    exit 1
  fi
}
# Runs bump.sh with the arguments after WHAT: it must exit 1, say MESSAGE and change nothing.
refuse_bump() {
  local message="$1" status=0
  shift
  write_pin "" ""
  cp "$copy/vm/libkrun/PIN" "$tmp/pin-before"
  cp "$copy/app/Resources/THIRD_PARTY_NOTICES.txt" "$tmp/notices-before"
  run_bump "$@" >/dev/null 2>"$tmp/bump-err" || status=$?
  [[ $status -eq 1 ]] || { echo "bump.sh $*: exited $status, expected 1" >&2; exit 1; }
  grep -Fq -- "$message" "$tmp/bump-err" || { echo "bump.sh $*: does not say: $message" >&2; exit 1; }
  cmp "$tmp/pin-before" "$copy/vm/libkrun/PIN"
  cmp "$tmp/notices-before" "$copy/app/Resources/THIRD_PARTY_NOTICES.txt"
}
expect_bump v2.0.0 ravine-v2.0.0-r2
expect_bump v2.1.0-rc1 ravine-v2.1.0-rc1-r1
expect_bump v3.0.0 --upstream-tag v3.0.0 custom
expect_bump v2.1.0-rc1 --upstream-tag v2.1.0-rc1 ravine-v2.1.0-rc1
refuse_bump --upstream-tag custom
refuse_bump --upstream-tag ravine-v2.1.0-rc1
refuse_bump "not a tag name" --upstream-tag 'v1 v2' custom
bump_url=http://127.0.0.1:1 refuse_bump "refusing non-HTTPS URL" ravine-v2.0.0-r2
PATH="$tmp/bin:$PATH" CURL_LOG="$tmp/curl.log" bump_url=https://ravine.invalid \
  refuse_bump "cannot fetch" ravine-v2.0.0-r2
expect_https_only "bump.sh"

echo "vm/test-stage.sh: all checks passed (hash $h1, targets darwin-arm64 and linux-x86_64)"
