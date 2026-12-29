#!/usr/bin/env bash
# Hermetic non-vacuous self-tests for ui-blood/ packaging, font relocation, bump.sh atomicity &
# lockstep, build-blood-app.sh release/debug guards, strict inside-out signing order, and
# release-dmg.sh staging, notarization & guards. Needs only bash, git, python3, and standard macOS
# tools (zero network, Zig, Blood, or real Apple certificates).
set -euo pipefail

# Unset inherited RAVINE_* / BLOOD_* / BLOOD env vars so tests are 100% hermetic.
for _env_var in $(compgen -e); do
  case "$_env_var" in
    RAVINE_* | BLOOD_*) unset "$_env_var" ;;
  esac
done
unset BLOOD 2>/dev/null || true

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ui_blood="$(cd "$here/.." && pwd -P)"
repo="$(cd "$ui_blood/.." && pwd -P)"
app="$repo/app"

fail() {
  echo "test-blood-bundle.sh: FAIL: $*" >&2
  exit 1
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/ravine-blood-bundle-test.XXXXXX")"
tmp="$(cd "$tmp" && pwd -P)"
extra_cleanup=()
cleanup_all() {
  local p
  for p in "${extra_cleanup[@]+${extra_cleanup[@]}}"; do
    [[ -n "$p" ]] && rm -rf -- "$p" 2>/dev/null || true
  done
  rm -rf -- "$tmp"
}
trap cleanup_all EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Read current PIN dynamically so future bump.sh updates never break these tests.
pin_value() {
  sed -n "s/^$1=//p" "$ui_blood/PIN" | head -n 1 | tr -d '\r'
}
pin_ver="$(pin_value BLOOD_TOOLCHAIN_VERSION)"
pin_upstream="$(pin_value BLOOD_UPSTREAM_TAG)"
pin_tag="$(pin_value BLOOD_FORK_TAG)"
pin_commit="$(pin_value BLOOD_FORK_COMMIT)"
[[ -n "$pin_ver" && -n "$pin_upstream" && -n "$pin_tag" && -n "$pin_commit" ]] ||
  fail "could not parse $ui_blood/PIN"

# ---------------------------------------------------------------------------------------------
# 1. Shell syntax checks (bash -n) & zero macOS BSD static-mktemp suffix bugs
# ---------------------------------------------------------------------------------------------
echo "==> 1. bash -n syntax checks & BSD mktemp suffix check"
for script in "$ui_blood/bump.sh" "$app/Scripts/signing-common.sh" "$here"/*.sh; do
  [[ -f "$script" ]] || continue
  bash -n "$script" || fail "bash -n failed on $script"
done

# macOS BSD mktemp ignores XXXXXX when followed by a suffix like `.plist`, creating static paths.
for script in "$app/Scripts/signing-common.sh" "$ui_blood/bump.sh" "$here"/*.sh; do
  [[ -f "$script" ]] || continue
  [[ "$(basename -- "$script")" == "$(basename -- "${BASH_SOURCE[0]}")" ]] && continue
  if grep -nE 'mktemp[^#]*XXXXXX\.[A-Za-z0-9]' "$script" >&2; then
    fail "$script contains a macOS BSD static-filename mktemp suffix (XXXXXX.<ext>)"
  fi
done

# ---------------------------------------------------------------------------------------------
# 2. Font relocation, BLOOD_NOTICES.txt, untouched THIRD_PARTY_NOTICES, 0 app/Sources refs
# ---------------------------------------------------------------------------------------------
echo "==> 2. Font relocation, notices, and zero app/Sources/ references in ui-blood/Scripts/"
required_fonts=(
  ibm-plex-sans-400-normal.woff2
  ibm-plex-mono-400-normal.woff2
  ibm-plex-mono-500-normal.woff2
  ibm-plex-mono-400-italic.woff2
  OFL.txt
)
for f in "${required_fonts[@]}"; do
  [[ -s "$ui_blood/resources/Fonts/$f" ]] || fail "missing or empty ui-blood/resources/Fonts/$f"
done

if [[ -d "$app/Sources/RavineAppUI/Resources/Fonts" ]]; then
  for f in ibm-plex-sans-400-normal.woff2 ibm-plex-mono-400-normal.woff2 ibm-plex-mono-500-normal.woff2 OFL.txt; do
    cmp -s "$app/Sources/RavineAppUI/Resources/Fonts/$f" "$ui_blood/resources/Fonts/$f" ||
      fail "ui-blood/resources/Fonts/$f differs from app/Sources/RavineAppUI/Resources/Fonts/$f"
  done
fi

[[ -s "$ui_blood/resources/BLOOD_NOTICES.txt" ]] || fail "missing ui-blood/resources/BLOOD_NOTICES.txt"
grep -Fq "MIT License" "$ui_blood/resources/BLOOD_NOTICES.txt" || fail "BLOOD_NOTICES.txt missing Blood MIT License"
grep -Fq "SIL Open Font License 1.1" "$ui_blood/resources/BLOOD_NOTICES.txt" || fail "BLOOD_NOTICES.txt missing IBM Plex OFL notice"

if grep -rn "app/Sources" "$here"/ --exclude="$(basename "${BASH_SOURCE[0]}")" >&2; then
  fail "ui-blood/Scripts/ still references app/Sources/"
fi

# ---------------------------------------------------------------------------------------------
# 3. ui-blood/bump.sh lockstep, remote tags, rollback atomicity & --allow-unreleased hardening
# ---------------------------------------------------------------------------------------------
echo "==> 3. ui-blood/bump.sh lockstep, rollback safety, remote failure & --allow-unreleased"
"$ui_blood/bump.sh" --check >/dev/null || fail "ui-blood/bump.sh --check failed on live checkout"

bump_sandbox="$tmp/bump-sandbox"
mkdir -p "$bump_sandbox/resources"
cp "$ui_blood/bump.sh" "$ui_blood/PIN" "$ui_blood/package.blood" "$ui_blood/package.lock" "$bump_sandbox/"
cp "$ui_blood/resources/BLOOD_NOTICES.txt" "$bump_sandbox/resources/"
chmod +x "$bump_sandbox/bump.sh"

"$bump_sandbox/bump.sh" --check >/dev/null || fail "bump.sh --check failed in clean sandbox"

# 3a. Planted lockstep faults using dynamically read PIN values.
sed "s/$pin_commit/0000000000000000000000000000000000000000/" "$ui_blood/package.blood" >"$bump_sandbox/package.blood"
if "$bump_sandbox/bump.sh" --check >/dev/null 2>&1; then fail "bump.sh --check accepted package.blood rev drift"; fi
cp "$ui_blood/package.blood" "$bump_sandbox/package.blood"

sed "s/$pin_commit/0000000000000000000000000000000000000000/" "$ui_blood/package.lock" >"$bump_sandbox/package.lock"
if "$bump_sandbox/bump.sh" --check >/dev/null 2>&1; then fail "bump.sh --check accepted package.lock commit drift"; fi
cp "$ui_blood/package.lock" "$bump_sandbox/package.lock"

sed "s/$pin_tag/ravine-${pin_upstream}-r999/" "$ui_blood/resources/BLOOD_NOTICES.txt" >"$bump_sandbox/resources/BLOOD_NOTICES.txt"
if "$bump_sandbox/bump.sh" --check >/dev/null 2>&1; then fail "bump.sh --check accepted BLOOD_NOTICES.txt tag drift"; fi
cp "$ui_blood/resources/BLOOD_NOTICES.txt" "$bump_sandbox/resources/BLOOD_NOTICES.txt"

{ printf '// LOCAL BLOOD: test\n'; cat "$ui_blood/package.blood"; } >"$bump_sandbox/package.blood"
if "$bump_sandbox/bump.sh" --check >/dev/null 2>&1; then fail "bump.sh --check accepted LOCAL BLOOD marker"; fi
cp "$ui_blood/package.blood" "$bump_sandbox/package.blood"

# 3b. Local git remote for testing `git ls-remote --tags` vs `--allow-unreleased`.
bump_remote="$tmp/bump-remote"
mkdir -p "$bump_remote/pkg/ui" "$bump_remote/std"
printf 'Package { name: "ui" }\n' >"$bump_remote/pkg/ui/package.blood"
printf 'Package { name: "std" }\n' >"$bump_remote/std/package.blood"
printf 'Package { name: "blood" }\n' >"$bump_remote/package.blood"
git -C "$bump_remote" init -q -b ravine
git -C "$bump_remote" config user.name "Test"
git -C "$bump_remote" config user.email "test@example.com"
git -C "$bump_remote" add -A
git -C "$bump_remote" commit -q -m "feat: fork commit 1"
tag_commit="$(git -C "$bump_remote" rev-parse HEAD)"
pub_tag="ravine-${pin_upstream}-r90"
unrel_tag="ravine-${pin_upstream}-r91"
git -C "$bump_remote" tag -a "$pub_tag" -m "release r90"
printf '// second\n' >>"$bump_remote/std/package.blood"
git -C "$bump_remote" add -A
git -C "$bump_remote" commit -q -m "feat: unreleased commit 2"
unreleased_commit="$(git -C "$bump_remote" rev-parse HEAD)"

bump_blood="$tmp/bump-blood"
cat >"$bump_blood" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "pkg" && "${2:-}" == "lock" ]]; then
  if [[ -n "${FAIL_PKG_LOCK:-}" ]]; then
    echo "fake-blood: simulated pkg lock failure" >&2
    exit 1
  fi
  url="$(sed -nE 's/.*url: "([^"]+)".*/\1/p' package.blood | head -n 1)"
  rev="$(sed -nE 's/.*rev: "([^"]+)".*/\1/p' package.blood | head -n 1)"
  perl -i -pe "s|url: \"[^\"]+\"|url: \"$url\"|g; s|commit: \"[^\"]+\"|commit: \"$rev\"|g" package.lock
  exit 0
fi
exit 0
SH
chmod +x "$bump_blood"

snap_dir="$tmp/bump-snap"
mkdir -p "$snap_dir"
cp "$bump_sandbox/PIN" "$snap_dir/PIN"
cp "$bump_sandbox/package.blood" "$snap_dir/package.blood"
cp "$bump_sandbox/package.lock" "$snap_dir/package.lock"
cp "$bump_sandbox/resources/BLOOD_NOTICES.txt" "$snap_dir/BLOOD_NOTICES.txt"

assert_bump_unchanged() {
  local label="$1"
  cmp -s "$snap_dir/PIN" "$bump_sandbox/PIN" || fail "$label: PIN was altered or deleted"
  cmp -s "$snap_dir/package.blood" "$bump_sandbox/package.blood" || fail "$label: package.blood was altered or deleted"
  cmp -s "$snap_dir/package.lock" "$bump_sandbox/package.lock" || fail "$label: package.lock was altered or deleted"
  cmp -s "$snap_dir/BLOOD_NOTICES.txt" "$bump_sandbox/resources/BLOOD_NOTICES.txt" || fail "$label: BLOOD_NOTICES.txt was altered or deleted"
}

# 3c. Verify `git ls-remote` is invoked with GIT_TERMINAL_PROMPT=0 and `--tags -- <remote_url>`.
git_spy_dir="$tmp/git-spy"
mkdir -p "$git_spy_dir"
git_spy_log="$tmp/git-spy.log"
real_git="$(command -v git)"
cat >"$git_spy_dir/git" <<SH
#!/usr/bin/env bash
if [[ "\${1:-}" == "ls-remote" ]]; then
  printf 'prompt=%s|args=%s\n' "\${GIT_TERMINAL_PROMPT:-unset}" "\$*" >>"$git_spy_log"
fi
exec "$real_git" "\$@"
SH
chmod +x "$git_spy_dir/git"

# Missing remote tag fails BEFORE begin_edit (even with nonexistent blood!).
: >"$git_spy_log"
if PATH="$git_spy_dir:$PATH" BLOOD="/nonexistent/blood" BLOOD_FORK_URL="$bump_remote" \
  "$bump_sandbox/bump.sh" "$unrel_tag" >"$tmp/bump-missing.log" 2>&1 ||
  ! grep -Fq "has no tag $unrel_tag" "$tmp/bump-missing.log"; then
  cat "$tmp/bump-missing.log" >&2 || true
  fail "bump.sh accepted missing tag $unrel_tag"
fi
grep -Fq "prompt=0|args=ls-remote --tags -- $bump_remote refs/tags/$unrel_tag" "$git_spy_log" || {
  cat "$git_spy_log" >&2 || true
  fail "bump.sh did not invoke git ls-remote with GIT_TERMINAL_PROMPT=0 and --tags -- <remote>"
}
assert_bump_unchanged "missing remote tag"

# 3d. Reject tag formats / mismatched --upstream-tag incompatible with tools/ci/install-blood.sh.
if BLOOD="$bump_blood" BLOOD_FORK_URL="$bump_remote" \
  "$bump_sandbox/bump.sh" --upstream-tag "$pin_upstream" "custom-nonravine-tag" >"$tmp/bump-badtag.log" 2>&1 ||
  ! grep -Fq "is not named ravine-v<major>.<minor>.<patch>-r<N>" "$tmp/bump-badtag.log"; then
  cat "$tmp/bump-badtag.log" >&2 || true
  fail "bump.sh accepted tag format incompatible with tools/ci/install-blood.sh"
fi
if BLOOD="$bump_blood" BLOOD_FORK_URL="$bump_remote" \
  "$bump_sandbox/bump.sh" --upstream-tag "v9.9.9" "$pub_tag" >"$tmp/bump-badup.log" 2>&1 ||
  ! grep -Fq "does not match tag $pub_tag" "$tmp/bump-badup.log"; then
  cat "$tmp/bump-badup.log" >&2 || true
  fail "bump.sh accepted mismatched --upstream-tag"
fi

# 3e. --allow-unreleased hardening: requires --commit, refuses conflicting remote tag, AND refuses
#     unreachable remote (distinguishing remote query failure from tag-absent).
if BLOOD="$bump_blood" BLOOD_FORK_URL="$bump_remote" BLOOD_FORK_SRC="$bump_remote" \
  "$bump_sandbox/bump.sh" --allow-unreleased "$unrel_tag" >"$tmp/bump-no-commit.log" 2>&1 ||
  ! grep -Fq "requires explicit --commit" "$tmp/bump-no-commit.log"; then
  cat "$tmp/bump-no-commit.log" >&2 || true
  fail "bump.sh --allow-unreleased fell back to BLOOD_FORK_SRC instead of requiring --commit"
fi
assert_bump_unchanged "--allow-unreleased without --commit"

if BLOOD="$bump_blood" BLOOD_FORK_URL="$bump_remote" \
  "$bump_sandbox/bump.sh" --allow-unreleased --commit "$unreleased_commit" "$pub_tag" >"$tmp/bump-conflict.log" 2>&1 ||
  ! grep -Fq "already exists at $tag_commit" "$tmp/bump-conflict.log"; then
  cat "$tmp/bump-conflict.log" >&2 || true
  fail "bump.sh --allow-unreleased allowed a conflicting commit for published tag $pub_tag"
fi
assert_bump_unchanged "--allow-unreleased conflicting commit"

if BLOOD="$bump_blood" BLOOD_FORK_URL="$tmp/does-not-exist-remote.git" \
  "$bump_sandbox/bump.sh" --allow-unreleased --commit "$unreleased_commit" "$unrel_tag" >"$tmp/bump-unreachable.log" 2>&1 ||
  ! grep -Fq "remote query failed" "$tmp/bump-unreachable.log"; then
  cat "$tmp/bump-unreachable.log" >&2 || true
  fail "bump.sh --allow-unreleased silently treated unreachable remote as tag-absent"
fi
assert_bump_unchanged "--allow-unreleased unreachable remote"

# 3f. True rollback when `blood pkg lock` fails AFTER PIN, BLOOD_NOTICES.txt, and package.blood were rewritten!
if FAIL_PKG_LOCK=1 BLOOD="$bump_blood" BLOOD_FORK_URL="$bump_remote" \
  "$bump_sandbox/bump.sh" "$pub_tag" >"$tmp/bump-rollback.log" 2>&1 ||
  ! grep -Fq "blood pkg lock failed" "$tmp/bump-rollback.log" ||
  ! grep -Fq "nothing changed" "$tmp/bump-rollback.log"; then
  cat "$tmp/bump-rollback.log" >&2 || true
  fail "bump.sh did not fail & roll back cleanly on blood pkg lock failure"
fi
assert_bump_unchanged "blood pkg lock rollback"

# 3g. Failed rollback MUST preserve $work backup directory, print unrestored files, and NEVER print "nothing changed"!
restore_fail_dir="$tmp/restore-fail-bin"
mkdir -p "$restore_fail_dir"
real_cp="$(command -v cp)"
cat >"$restore_fail_dir/cp" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  case "\$arg" in
    *.restore.*)
      echo "fake-cp: simulated ENOSPC during rollback restore" >&2
      exit 1
      ;;
  esac
done
exec "$real_cp" "\$@"
SH
chmod +x "$restore_fail_dir/cp"

restore_sandbox="$tmp/restore-fail-sandbox"
cp -R "$bump_sandbox" "$restore_sandbox"
if PATH="$restore_fail_dir:$PATH" FAIL_PKG_LOCK=1 BLOOD="$bump_blood" BLOOD_FORK_URL="$bump_remote" \
  "$restore_sandbox/bump.sh" "$pub_tag" >"$tmp/bump-restorefail.log" 2>&1; then
  fail "bump.sh unexpectedly succeeded when pkg lock and restore failed"
fi
if grep -Fq "nothing changed" "$tmp/bump-restorefail.log"; then
  cat "$tmp/bump-restorefail.log" >&2
  fail "bump.sh printed 'nothing changed' despite failed rollback!"
fi
grep -Fq "ERROR: rollback failed; backups preserved at " "$tmp/bump-restorefail.log" || {
  cat "$tmp/bump-restorefail.log" >&2
  fail "bump.sh did not report preserved backup dir on failed rollback"
}
preserved_work="$(sed -n 's/.*backups preserved at //p' "$tmp/bump-restorefail.log" | head -n 1)"
[[ -n "$preserved_work" && -d "$preserved_work" && -f "$preserved_work/PIN.bak" ]] || {
  cat "$tmp/bump-restorefail.log" >&2
  fail "bump.sh deleted \$work backup dir ($preserved_work) after failed rollback!"
}
extra_cleanup+=("$preserved_work")

# 3h. Backup `cp` failure MUST NOT delete any existing managed file!
fail_cp_dir="$tmp/fail-cp-bin"
mkdir -p "$fail_cp_dir"
cp_count_file="$tmp/cp-count"
printf '0\n' >"$cp_count_file"
cat >"$fail_cp_dir/cp" <<SH
#!/usr/bin/env bash
n="\$(cat "$cp_count_file")"
n=\$((n + 1))
printf '%s\n' "\$n" >"$cp_count_file"
if [[ "\$n" -ge 2 ]]; then
  echo "fake-cp: simulated ENOSPC on backup #\$n" >&2
  exit 1
fi
exec "$real_cp" "\$@"
SH
chmod +x "$fail_cp_dir/cp"
if PATH="$fail_cp_dir:$PATH" BLOOD="$bump_blood" BLOOD_FORK_URL="$bump_remote" \
  "$bump_sandbox/bump.sh" "$pub_tag" >"$tmp/bump-cpfail.log" 2>&1 ||
  ! grep -Fq "failed to back up" "$tmp/bump-cpfail.log"; then
  cat "$tmp/bump-cpfail.log" >&2 || true
  fail "bump.sh did not fail cleanly when backup cp failed"
fi
assert_bump_unchanged "backup cp failure must delete zero managed files"

# 3i. Published annotated remote tag succeeds and keeps all 4 files in lockstep.
BLOOD="$bump_blood" BLOOD_FORK_URL="$bump_remote" \
  "$bump_sandbox/bump.sh" "$pub_tag" >"$tmp/bump-ok.log" 2>&1 || {
    cat "$tmp/bump-ok.log" >&2
    fail "bump.sh failed on published remote annotated tag $pub_tag"
  }
BLOOD_FORK_URL="$bump_remote" "$bump_sandbox/bump.sh" --check --verify-remote >/dev/null ||
  fail "bump.sh --check --verify-remote failed after pinning published tag"
grep -Fq "BLOOD_FORK_COMMIT=$tag_commit" "$bump_sandbox/PIN" || fail "PIN missing resolved tag commit"
grep -Fq "Pinned Ravine fork tag: $pub_tag (commit $tag_commit)" "$bump_sandbox/resources/BLOOD_NOTICES.txt" ||
  fail "BLOOD_NOTICES.txt not updated by bump.sh"

# 3j. Unreleased tag with explicit --commit succeeds against reachable remote where tag is absent.
BLOOD="$bump_blood" BLOOD_FORK_URL="$bump_remote" \
  "$bump_sandbox/bump.sh" --allow-unreleased --commit "$unreleased_commit" "$unrel_tag" >"$tmp/bump-unrel.log" 2>&1 || {
    cat "$tmp/bump-unrel.log" >&2
    fail "bump.sh --allow-unreleased --commit failed"
  }
grep -Fq "note: $unrel_tag pinned with --allow-unreleased" "$tmp/bump-unrel.log" ||
  fail "bump.sh --allow-unreleased did not print advisory note"
"$bump_sandbox/bump.sh" --check >/dev/null || fail "bump.sh --check failed after --allow-unreleased"
grep -Fq "BLOOD_FORK_COMMIT=$unreleased_commit" "$bump_sandbox/PIN" || fail "PIN missing unreleased commit"

# ---------------------------------------------------------------------------------------------
# 4. Isolated tree with non-vacuous stateful stubs for build-blood-app.sh and release-dmg.sh
# ---------------------------------------------------------------------------------------------
echo "==> 4. Setting up isolated packaging test tree & stateful stubs"

make_elf() {
  local out="$1" e_type="$2" e_machine="$3"
  shift 3
  python3 - "$out" "$e_type" "$e_machine" "$@" <<'PY'
import struct, sys
out_path, e_type, e_machine = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
needed = sys.argv[4:]
strtab = bytearray(b"\x00")
offsets = []
for name in needed:
    offsets.append(len(strtab))
    strtab.extend(name.encode("utf-8") + b"\x00")
dyn = bytearray()
for off in offsets:
    dyn.extend(struct.pack("<qQ", 1, off))
dyn.extend(struct.pack("<qQ", 0, 0))
ehdr_size = 64
str_off = ehdr_size
dyn_off = str_off + len(strtab)
if dyn_off % 8:
    strtab.extend(b"\x00" * (8 - dyn_off % 8))
    dyn_off = str_off + len(strtab)
shoff = dyn_off + len(dyn)
e_ident = b"\x7fELF" + bytes([2, 1, 1, 0]) + b"\x00" * 8
ehdr = struct.pack("<16sHHIQQQIHHHHHH", e_ident, e_type, e_machine, 1, 0, 0, shoff, 0, ehdr_size, 0, 0, 64, 3, 0)
sh0 = struct.pack("<IIQQQQIIQQ", 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
sh1 = struct.pack("<IIQQQQIIQQ", 0, 3, 0, 0, str_off, len(strtab), 0, 0, 1, 0)
sh2 = struct.pack("<IIQQQQIIQQ", 0, 6, 0, 0, dyn_off, len(dyn), 1, 0, 8, 16)
with open(out_path, "wb") as f:
    f.write(ehdr + bytes(strtab) + bytes(dyn) + sh0 + sh1 + sh2)
PY
}

valid_linux="$tmp/valid-linux"
mkdir -p "$valid_linux"
make_elf "$valid_linux/ravine" 3 62 libc.so.6
make_elf "$valid_linux/ravine-engine" 3 62 libc.so.6 libm.so.6
make_elf "$valid_linux/ravine-helper" 3 62 libc.so.6 libm.so.6
make_elf "$valid_linux/libkrun.so" 3 62 libc.so.6 libgcc_s.so.1 libm.so.6
make_elf "$valid_linux/gvproxy" 2 62
make_elf "$valid_linux/vmlinux" 2 62

fake_vm="$tmp/fake-vm"
mkdir -p "$fake_vm"
printf 'x' >"$fake_vm/libkrun.dylib"
printf '#!/bin/sh\n' >"$fake_vm/gvproxy"
chmod +x "$fake_vm/gvproxy"
printf 'x' >"$fake_vm/Image"
printf 'config\n' >"$fake_vm/config"

tree="$tmp/tree"
mkdir -p \
  "$tree/app/Scripts" \
  "$tree/app/Resources" \
  "$tree/app/.zig-out/bin" \
  "$tree/app/.zig-out/lib" \
  "$tree/app/.zig-out/include" \
  "$tree/engine/entitlements" \
  "$tree/extensions" \
  "$tree/vm" \
  "$tree/ui-blood/Scripts" \
  "$tree/ui-blood/resources/Fonts" \
  "$tree/ui-blood/mac" \
  "$tree/tools/ci"

cp "$app/Scripts/signing-common.sh" "$app/Scripts/stage-linux-server.sh" "$tree/app/Scripts/"
cp "$repo/tools/ci/install-blood.sh" "$tree/tools/ci/"
cp "$app/Resources/Info.plist" "$app/Resources/RavineEngine-Info.plist" "$app/Resources/THIRD_PARTY_NOTICES.txt" "$app/Resources/AppIcon.icns" "$tree/app/Resources/"
cp "$repo/engine/build.zig.zon" "$tree/engine/"
cp "$repo/engine/entitlements/ravine-helper.plist" "$tree/engine/entitlements/"
cp "$repo/vm/stage.sh" "$tree/vm/"
cp -R "$repo/vm/kernel" "$repo/vm/libkrun" "$repo/vm/gvproxy" "$tree/vm/"
cp "$ui_blood/bump.sh" "$ui_blood/PIN" "$ui_blood/package.blood" "$ui_blood/package.lock" "$tree/ui-blood/"
cp "$ui_blood/resources/BLOOD_NOTICES.txt" "$tree/ui-blood/resources/"
cp "$ui_blood/resources/Fonts/"* "$tree/ui-blood/resources/Fonts/"
cp "$here/build-blood-app.sh" "$here/release-dmg.sh" "$tree/ui-blood/Scripts/"
printf '// fake metal shader\n' >"$tree/ui-blood/mac/materials.metal"
printf 'engine one\n' >"$tree/engine/source.zig"

git -C "$tree" init -q
git -C "$tree" config user.name "Test"
git -C "$tree" config user.email "test@example.com"

valid_mac_vm="$tmp/valid-mac-vm"
mkdir -p "$valid_mac_vm"
"$tree/vm/stage.sh" --target darwin-arm64 --package "$fake_vm" "$tmp/mac-vm-release" >/dev/null
tar -C "$valid_mac_vm" -xJf "$tmp/mac-vm-release/"*.tar.xz
restore_mac_vm() {
  rm -rf "$tree/app/.vm-out"
  cp -R "$valid_mac_vm" "$tree/app/.vm-out"
}
restore_mac_vm

stamped_linux="$tmp/stamped-linux"
cp -R "$valid_linux" "$stamped_linux"
"$tree/app/Scripts/stage-linux-server.sh" --source-hash >"$stamped_linux/.source"

engine_version="$(sed -n 's/^[[:space:]]*\.version = "\(.*\)",.*$/\1/p' "$tree/engine/build.zig.zon" | sed -n 1p)"
engine_build_log="$tmp/engine-build.log"
cat >"$tree/app/Scripts/build-engine-lib.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
printf 'build-engine-lib:%s\n' "\${1:-}" >>"$engine_build_log"
mkdir -p "$tree/app/.zig-out/bin" "$tree/app/.zig-out/lib" "$tree/app/.zig-out/include"
printf '#!/bin/sh\necho "ravine %s, protocol 10"\n' "$engine_version" >"$tree/app/.zig-out/bin/ravine"
printf '#!/bin/sh\nexit 0\n' >"$tree/app/.zig-out/bin/ravine-engine"
printf '#!/bin/sh\nexit 0\n' >"$tree/app/.zig-out/bin/ravine-helper"
chmod +x "$tree/app/.zig-out/bin/"*
printf '/* header */\n' >"$tree/app/.zig-out/include/ravine_client.h"
printf 'fresh-archive' >"$tree/app/.zig-out/lib/libravine_client.a"
SH
chmod +x "$tree/app/Scripts/build-engine-lib.sh"

"$tree/app/Scripts/build-engine-lib.sh" safe
: >"$engine_build_log"

# Build a fake Blood fork git repo and dynamically align $tree/ui-blood/PIN to it.
fake_fork="$tmp/fake-fork"
mkdir -p "$fake_fork/std" "$fake_fork/pkg/ui/mac"
printf 'Package { name: "std" }\n' >"$fake_fork/std/package.blood"
printf 'Package { name: "blood" }\n' >"$fake_fork/package.blood"
for rel in pkg/ui/ui_clips.h pkg/ui/mac/ui_abi.h pkg/ui/mac/shell_mac.m pkg/ui/mac/metal_mac.m pkg/ui/mac/a11y_mac.m; do
  printf '// %s\n' "$rel" >"$fake_fork/$rel"
done
git -C "$fake_fork" init -q -b ravine
git -C "$fake_fork" config user.name "Test"
git -C "$fake_fork" config user.email "test@example.com"
git -C "$fake_fork" add -A
git -C "$fake_fork" commit -q -m "feat: fake fork commit"
fake_fork_commit="$(git -C "$fake_fork" rev-parse HEAD)"
git -C "$fake_fork" tag -a "$pin_tag" -m "pinned"

for f in "$tree/ui-blood/PIN" "$tree/ui-blood/package.blood" "$tree/ui-blood/package.lock" "$tree/ui-blood/resources/BLOOD_NOTICES.txt"; do
  perl -i -pe "s/$pin_commit/$fake_fork_commit/g" "$f"
done
"$tree/ui-blood/bump.sh" --check >/dev/null || fail "tree bump.sh --check failed after fake_fork_commit align"

fake_tc="$tmp/fake-tc"
mkdir -p "$fake_tc"
printf 'MIT License\n' >"$fake_tc/LICENSE"
printf 'Third-Party Notices\n' >"$fake_tc/THIRD-PARTY-NOTICES.md"
printf 'UNICODE LICENSE V3\n' >"$fake_tc/UNICODE-LICENSE.txt"
cat >"$fake_tc/blood" <<SH
#!/usr/bin/env bash
set -euo pipefail
if [[ "\${1:-}" == "--version" ]]; then
  echo "blood $pin_ver (#deadbeef, store vintage #cafebabe)"
  exit 0
fi
if [[ "\${1:-}" == "--db" ]]; then shift 2; fi
if [[ "\${1:-}" == "pkg" && "\${2:-}" == "fetch" ]]; then
  [[ "\${3:-}" == "--offline" ]]
  mirror=( "\$BLOOD_PKG_CACHE"/git/*.git )
  [[ "\$(git -C "\${mirror[0]}" rev-parse HEAD)" == "$fake_fork_commit" ]]
  touch "\$BLOOD_PKG_CACHE/fetched"
  exit 0
fi
if [[ "\${1:-}" == "build" && "\${2:-}" == "--std-store" ]]; then
  [[ "\${BLOOD_STD_STORE:-}" == 0 ]]
  git -C "$fake_fork" show "$fake_fork_commit:std/package.blood" | cmp - std/package.blood
  mkdir -p "\$3"
  printf 'sealed-sysroot-from-fork\\n' >"\$3/sysroot.k2"
  exit 0
fi
if [[ "\${1:-}" == "build" ]]; then
  grep -qx 'sealed-sysroot-from-fork' "\$BLOOD_STD_STORE/sysroot.k2"
  [[ -f "\$BLOOD_PKG_CACHE/fetched" ]]
  out_bin=""
  while [[ \$# -gt 0 ]]; do
    if [[ "\$1" == "-o" ]]; then out_bin="\$2"; shift 2; continue; fi
    shift
  done
  printf '#!/bin/sh\necho fake-ravine-blood\n' >"\$out_bin"
  chmod +x "\$out_bin"
  exit 0
fi
exit 0
SH
chmod +x "$fake_tc/blood"

stubs="$tmp/stubs"
mkdir -p "$stubs"
codesign_log="$tmp/codesign.log"
codesign_state="$tmp/codesign-state"
mkdir -p "$codesign_state"
hdiutil_log="$tmp/hdiutil.log"
notary_log="$tmp/notary.log"

cat >"$stubs/metal" <<'SH'
#!/usr/bin/env bash
out=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "-o" ]]; then out="$2"; shift 2; continue; fi
  shift
done
printf 'air\n' >"$out"
SH

cat >"$stubs/metallib" <<'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == "--app-store-validate" ]]; then
  [[ -s "${2:-}" ]] || exit 1
  exit 0
fi
out=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "-o" ]]; then out="$2"; shift 2; continue; fi
  shift
done
printf 'metallib\n' >"$out"
SH

cat >"$stubs/xcrun" <<SH
#!/usr/bin/env bash
set -euo pipefail
if [[ "\${1:-}" == "--find" && "\${2:-}" == "metal" ]]; then echo "$stubs/metal"; exit 0; fi
if [[ "\${1:-}" == "--find" && "\${2:-}" == "metallib" ]]; then echo "$stubs/metallib"; exit 0; fi
if [[ "\${1:-}" == "--sdk" && "\${2:-}" == "macosx" && "\${3:-}" == "--show-sdk-path" ]]; then echo "/fake/sdk"; exit 0; fi
if [[ "\${1:-}" == "notarytool" ]]; then
  printf 'NOTARY|%s\n' "\$*" >>"$notary_log"
  case "\${2:-}" in
    history)
      [[ -z "\${FAKE_NOTARY_HISTORY_FAIL:-}" ]] || { echo "invalid notary creds" >&2; exit 1; }
      exit 0
      ;;
    submit)
      if [[ -n "\${FAKE_NOTARY_REJECT:-}" ]]; then
        printf '{"id":"sub-bad-123","status":"Invalid"}\n'
        exit 0
      fi
      printf '{"id":"sub-ok-123","status":"Accepted"}\n'
      exit 0
      ;;
    log)
      printf '{"status":"Invalid","issues":[{"message":"simulated rejection"}]}\n'
      exit 0
      ;;
  esac
fi
if [[ "\${1:-}" == "stapler" ]]; then
  printf 'STAPLER|%s\n' "\$*" >>"$notary_log"
  case "\${2:-}" in
    staple) [[ -z "\${FAKE_STAPLE_FAIL:-}" ]] || { echo "staple failed" >&2; exit 1; } ;;
    validate) [[ -z "\${FAKE_STAPLE_VALIDATE_FAIL:-}" ]] || { echo "staple validate failed" >&2; exit 1; } ;;
  esac
  exit 0
fi
exit 0
SH

cat >"$stubs/spctl" <<SH
#!/usr/bin/env bash
printf 'SPCTL|%s\n' "\$*" >>"$notary_log"
if [[ -n "\${FAKE_SPCTL_FAIL:-}" ]]; then
  echo "rejected (simulated spctl failure)" >&2
  exit 3
fi
exit 0
SH

printf '#!/bin/sh\nexit 0\n' >"$stubs/strip"
printf '#!/bin/sh\nexit 0\n' >"$stubs/install_name_tool"

cat >"$stubs/otool" <<'SH'
#!/usr/bin/env bash
printf '%s:\n' "${2:-Ravine}"
printf '\t/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit (compatibility version 45.0.0)\n'
printf '\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0)\n'
if [[ -n "${FAKE_OTOOL_EXTRA_LIB:-}" ]]; then
  printf '\t%s (compatibility version 1.0.0)\n' "$FAKE_OTOOL_EXTRA_LIB"
fi
SH

cat >"$stubs/codesign" <<SH
#!/usr/bin/env bash
set -euo pipefail
state_dir="$codesign_state"
log_file="$codesign_log"

key_of() {
  local p="\$1"
  p="\${p%/}"
  stat -f "%d-%i" "\$p"
}

if [[ "\${1:-}" == "--verify" ]]; then
  target="\${!#}"
  k="\$(key_of "\$target")"
  [[ -f "\$state_dir/\$k.meta" ]] || { echo "fake-codesign: --verify failed (unsigned target: \$target)" >&2; exit 1; }
  printf 'VERIFY|%s\n' "\$target" >>"\$log_file"
  exit 0
fi

if [[ "\${1:-}" == "-dvv" ]]; then
  target="\${!#}"
  k="\$(key_of "\$target")"
  [[ -f "\$state_dir/\$k.meta" ]] || { echo "fake-codesign: -dvv failed (unsigned target: \$target)" >&2; exit 1; }
  # shellcheck disable=SC1090
  source "\$state_dir/\$k.meta"
  if [[ "\${META_RUNTIME:-0}" == "1" ]]; then
    printf 'flags=0x10000(runtime)\n'
  else
    printf 'flags=0x0(none)\n'
  fi
  if [[ "\${META_TIMESTAMP:-0}" == "1" ]]; then
    printf 'Timestamp=now\n'
  fi
  exit 0
fi

if [[ "\${1:-}" == "-d" ]]; then
  if [[ -n "\${FAKE_CODESIGN_D_FAIL:-}" ]]; then exit 1; fi
  target="\${!#}"
  k="\$(key_of "\$target")"
  [[ -f "\$state_dir/\$k.meta" ]] || { echo "fake-codesign: -d failed (unsigned target: \$target)" >&2; exit 1; }
  if [[ -f "\$state_dir/\$k.ent" ]]; then
    cat "\$state_dir/\$k.ent"
  fi
  if [[ -n "\${FAKE_EXTRA_ENTITLEMENT:-}" ]]; then
    printf '\n%s\n' "\$FAKE_EXTRA_ENTITLEMENT"
  fi
  exit 0
fi

runtime=0
timestamp=0
ident=""
ent_file=""
sign_id=""
target=""
while [[ \$# -gt 0 ]]; do
  case "\$1" in
    --deep)
      echo "fake-codesign: --deep is forbidden during signing" >&2
      exit 1
      ;;
    --force) shift ;;
    --options)
      [[ "\${2:-}" == "runtime" ]] && runtime=1
      shift 2
      ;;
    --timestamp)
      timestamp=1
      shift
      ;;
    --identifier)
      ident="\${2:-}"
      shift 2
      ;;
    --entitlements)
      ent_file="\${2:-}"
      shift 2
      ;;
    --sign)
      sign_id="\${2:-}"
      shift 2
      ;;
    --)
      shift
      target="\${1:-}"
      break
      ;;
    *)
      target="\$1"
      shift
      ;;
  esac
done

[[ -n "\$target" && -e "\$target" ]] || { echo "fake-codesign: missing signing target: \$target" >&2; exit 1; }
printf 'SIGN|runtime=%s|timestamp=%s|id=%s|ent=%s|sign=%s|target=%s\n' \
  "\$runtime" "\$timestamp" "\$ident" "\$ent_file" "\$sign_id" "\$target" >>"\$log_file"

record_sig() {
  local path="\$1" k
  k="\$(key_of "\$path")"
  {
    printf 'META_RUNTIME=%s\n' "\$runtime"
    printf 'META_TIMESTAMP=%s\n' "\$timestamp"
    printf 'META_ID=%q\n' "\$ident"
  } >"\$state_dir/\$k.meta"
  if [[ -n "\$ent_file" && -f "\$ent_file" ]]; then
    cp -- "\$ent_file" "\$state_dir/\$k.ent"
  else
    : >"\$state_dir/\$k.ent"
  fi
}

record_sig "\$target"
if [[ -d "\$target/Contents/MacOS" ]]; then
  if [[ -f "\$target/Contents/Info.plist" ]]; then
    exe_name="\$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "\$target/Contents/Info.plist" 2>/dev/null || true)"
    if [[ -n "\$exe_name" && -f "\$target/Contents/MacOS/\$exe_name" ]]; then
      record_sig "\$target/Contents/MacOS/\$exe_name"
    fi
  fi
fi
exit 0
SH

fake_profile="$tmp/RavineEngine.provisionprofile"
printf 'fake-cms-profile\n' >"$fake_profile"

cat >"$stubs/security" <<'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == "find-identity" ]]; then
  if [[ -n "${FAKE_DEV_ID_PRESENT:-}" ]]; then
    printf '  1) EF5C2CCB8965288CED56BC278E413D0DCD93EBC7 "Developer ID Application: Test Org (AB12CD34EF)"\n'
  fi
  exit 0
fi
if [[ "${1:-}" == "cms" && "${2:-}" == "-D" && "${3:-}" == "-i" ]]; then
  if [[ -n "${FAKE_VALID_PROFILE:-}" && -f "${4:-}" ]]; then
    cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>ExpirationDate</key>
  <date>${FAKE_EXPIRATION:-2099-01-01T00:00:00Z}</date>
  <key>DeveloperCertificates</key>
  <array><data>${FAKE_CERT:-dGVzdCBjZXJ0aWZpY2F0ZQ==}</data></array>
  <key>ProvisionsAllDevices</key>
  <true/>
  <key>Entitlements</key>
  <dict>
    <key>com.apple.application-identifier</key>
    <string>AB12CD34EF.com.amontlabs.ravine.engine</string>
    <key>com.apple.developer.team-identifier</key>
    <string>AB12CD34EF</string>
  </dict>
</dict>
</plist>
PLIST
    exit 0
  fi
  exit 1
fi
exit 0
SH

cat >"$stubs/lipo" <<'SH'
#!/bin/sh
[ "$1" = -archs ] && [ -x "$2" ] || exit 1
echo x86_64
SH

cat >"$stubs/hdiutil" <<SH
#!/usr/bin/env bash
set -euo pipefail
volname=""
srcfolder=""
fmt=""
out=""
while [[ \$# -gt 0 ]]; do
  case "\$1" in
    create) shift ;;
    -volname) volname="\${2:-}"; shift 2 ;;
    -srcfolder) srcfolder="\${2:-}"; shift 2 ;;
    -format) fmt="\${2:-}"; shift 2 ;;
    -ov) shift ;;
    -imagekey) shift 2 ;;
    *) out="\$1"; shift ;;
  esac
done
[[ -n "\$volname" && -d "\$srcfolder" && -n "\$out" ]] || { echo "fake-hdiutil: invalid arguments" >&2; exit 1; }
[[ -d "\$srcfolder/\${volname}.app" ]] || { echo "fake-hdiutil: missing \${volname}.app in \$srcfolder" >&2; exit 1; }
[[ -L "\$srcfolder/Applications" ]] || { echo "fake-hdiutil: missing Applications symlink in \$srcfolder" >&2; exit 1; }
app_link="\$(readlink "\$srcfolder/Applications")"
[[ "\$app_link" == "/Applications" ]] || { echo "fake-hdiutil: Applications symlink points to \$app_link, expected /Applications" >&2; exit 1; }
printf 'HDIUTIL|volname=%s|format=%s|app=%s|applications=%s|out=%s\n' \
  "\$volname" "\$fmt" "\${volname}.app" "\$app_link" "\$out" >>"$hdiutil_log"
printf 'fake-udzo-dmg\n' >"\$out"
SH

chmod +x "$stubs"/*

build_script="$tree/ui-blood/Scripts/build-blood-app.sh"
dmg_script="$tree/ui-blood/Scripts/release-dmg.sh"

# ---------------------------------------------------------------------------------------------
# 5. build-blood-app.sh fail-closed guards (including --out safety & --engine --stage-only)
# ---------------------------------------------------------------------------------------------
echo "==> 5. build-blood-app.sh fail-closed guards & --engine --stage-only"

# 5a. --engine --stage-only rebuilds engine via build-engine-lib.sh safe even when .zig-out exists!
: >"$engine_build_log"
env PATH="$stubs:$PATH" "$build_script" --engine --stage-only >"$tmp/stage-only.log" 2>&1 || {
  cat "$tmp/stage-only.log" >&2
  fail "--engine --stage-only failed"
}
grep -Fq "build-engine-lib:safe" "$engine_build_log" ||
  fail "--engine --stage-only did not invoke build-engine-lib.sh safe"

# 5b. --out safety refusals: non-.app dir, fake .app without Contents/, and symlink.
docs_dir="$tmp/Documents"
mkdir -p "$docs_dir"
printf 'do not delete\n' >"$docs_dir/important.txt"
if env PATH="$stubs:$PATH" "$build_script" debug --out "$docs_dir" >"$tmp/guard.log" 2>&1 ||
  ! grep -Fq "must end in .app" "$tmp/guard.log"; then
  cat "$tmp/guard.log" >&2 || true
  fail "build-blood-app.sh accepted --out $docs_dir"
fi
[[ -f "$docs_dir/important.txt" ]] || fail "--out $docs_dir deleted files inside Documents!"

fake_app_dir="$tmp/Fake.app"
mkdir -p "$fake_app_dir"
printf 'keep me\n' >"$fake_app_dir/important.txt"
if env PATH="$stubs:$PATH" "$build_script" debug --out "$fake_app_dir" >"$tmp/guard.log" 2>&1 ||
  ! grep -Fq "not an existing .app bundle containing Contents/" "$tmp/guard.log"; then
  cat "$tmp/guard.log" >&2 || true
  fail "build-blood-app.sh accepted --out $fake_app_dir without Contents/"
fi
[[ -f "$fake_app_dir/important.txt" ]] || fail "--out $fake_app_dir deleted files!"

ln -s "$docs_dir" "$tmp/Link.app"
if env PATH="$stubs:$PATH" "$build_script" debug --out "$tmp/Link.app" >"$tmp/guard.log" 2>&1 ||
  ! grep -Fq "refusing to replace symbolic link" "$tmp/guard.log"; then
  cat "$tmp/guard.log" >&2 || true
  fail "build-blood-app.sh accepted symlink --out $tmp/Link.app"
fi
[[ -f "$docs_dir/important.txt" ]] || fail "symlink --out deleted Documents/important.txt!"

# 5c. Release forbids RAVINE_BUNDLE_* overrides and RAVINE_BUNDLE_LINUX=0.
for override in \
  "RAVINE_BUNDLE_GVPROXY=$fake_vm/gvproxy" \
  "RAVINE_BUNDLE_LIBKRUN=$fake_vm/libkrun.dylib" \
  "RAVINE_BUNDLE_KERNEL=$fake_vm/Image" \
  "RAVINE_BUNDLE_BASE_DISK=$fake_vm/Image"; do
  if env PATH="$stubs:$PATH" RAVINE_VERSION="$engine_version" "$override" \
    RAVINE_LINUX_BUNDLE_DIR="$tmp/nope" "$build_script" release >"$tmp/guard.log" 2>&1 ||
    ! grep -Fq "is not allowed in release builds" "$tmp/guard.log"; then
    cat "$tmp/guard.log" >&2 || true
    fail "release accepted $override"
  fi
done
if env PATH="$stubs:$PATH" RAVINE_VERSION="$engine_version" RAVINE_BUNDLE_LINUX=0 \
  RAVINE_LINUX_BUNDLE_DIR="$stamped_linux" "$build_script" release >"$tmp/guard.log" 2>&1 ||
  ! grep -Fq "RAVINE_BUNDLE_LINUX=0 is not allowed in release builds" "$tmp/guard.log"; then
  cat "$tmp/guard.log" >&2 || true
  fail "release accepted RAVINE_BUNDLE_LINUX=0"
fi

# 5d. Release rejects RAVINE_VERSION mismatch & already-tagged earlier commit.
if env PATH="$stubs:$PATH" RAVINE_VERSION="9.9.9" \
  RAVINE_LINUX_BUNDLE_DIR="$stamped_linux" "$build_script" release >"$tmp/guard.log" 2>&1 ||
  ! grep -Fq "raise .version in engine/build.zig.zon" "$tmp/guard.log"; then
  cat "$tmp/guard.log" >&2 || true
  fail "release accepted mismatched RAVINE_VERSION=9.9.9"
fi

git -C "$tree" -c commit.gpgsign=false commit -q --allow-empty -m "release one"
git -C "$tree" -c tag.gpgsign=false tag "v$engine_version"
git -C "$tree" -c commit.gpgsign=false commit -q --allow-empty -m "after release"
if env PATH="$stubs:$PATH" RAVINE_VERSION="$engine_version" \
  RAVINE_LINUX_BUNDLE_DIR="$stamped_linux" "$build_script" release >"$tmp/guard.log" 2>&1 ||
  ! grep -Fq "was released from another commit" "$tmp/guard.log"; then
  cat "$tmp/guard.log" >&2 || true
  fail "release accepted version already tagged at an earlier commit"
fi
git -C "$tree" tag -d "v$engine_version" >/dev/null

export FAKE_DEV_ID_PRESENT=1 FAKE_VALID_PROFILE=1
cert=EF5C2CCB8965288CED56BC278E413D0DCD93EBC7
(
  export PATH="$stubs:$PATH"
  source "$tree/app/Scripts/signing-common.sh"
  for identity in "Test Org" "$(echo "$cert" | tr '[:upper:]' '[:lower:]')"; do
    resolve_sign_identity "$identity"
    [[ "$RAVINE_RESOLVED_TEAM_ID" == AB12CD34EF && "$RAVINE_RESOLVED_SIGN_ID" == "$cert" ]] ||
      fail "identity $identity lost its team or certificate"
  done
  validate_engine_provisionprofile "$fake_profile" AB12CD34EF || fail "matching profile rejected"
  for bad in FAKE_EXPIRATION=2000-01-01T00:00:00Z FAKE_CERT=YmFk; do
    if ( export "$bad"; validate_engine_provisionprofile "$fake_profile" AB12CD34EF ); then
      fail "profile accepted with $bad"
    fi
  done
)

# 5e. Release rejects Developer ID signing without valid provisioning profile & conflicting profile env vars.
if env PATH="$stubs:$PATH" HOME="$tmp/empty-home" \
  RAVINE_VERSION="$engine_version" \
  RAVINE_SIGN_IDENTITY="Developer ID Application: Test Org (AB12CD34EF)" \
  RAVINE_ENGINE_PROVISIONING_PROFILE="$tmp/missing.provisionprofile" \
  "$build_script" release >"$tmp/guard.log" 2>&1 ||
  ! grep -Fq "invalid RAVINE_ENGINE_PROVISIONPROFILE" "$tmp/guard.log"; then
  cat "$tmp/guard.log" >&2 || true
  fail "release accepted Developer ID signing with missing RAVINE_ENGINE_PROVISIONING_PROFILE"
fi

if env PATH="$stubs:$PATH" \
  RAVINE_ENGINE_PROVISIONING_PROFILE="/a" RAVINE_ENGINE_PROVISIONPROFILE="/b" \
  "$build_script" debug >"$tmp/guard.log" 2>&1 ||
  ! grep -Fq "disagree" "$tmp/guard.log"; then
  cat "$tmp/guard.log" >&2 || true
  fail "accepted conflicting provisioning profile env vars"
fi

# 5f. Release refuses local libkrun, missing/stale Linux bundle; debug skips stale Linux bundle.
sed -i.bak 's/"libkrun_source": "pinned"/"libkrun_source": "local"/' "$tree/app/.vm-out/MANIFEST.json"
rm -f "$tree/app/.vm-out/MANIFEST.json.bak"
if env PATH="$stubs:$PATH" RAVINE_VERSION="$engine_version" \
  RAVINE_LINUX_BUNDLE_DIR="$stamped_linux" "$build_script" release >"$tmp/guard.log" 2>&1 ||
  ! grep -Fq "is a local libkrun build" "$tmp/guard.log"; then
  cat "$tmp/guard.log" >&2 || true
  fail "release accepted local libkrun build"
fi
restore_mac_vm

if env PATH="$stubs:$PATH" RAVINE_VERSION="$engine_version" \
  RAVINE_LINUX_BUNDLE_DIR="$tmp/does-not-exist" "$build_script" release >"$tmp/guard.log" 2>&1 ||
  ! grep -Fq "missing Linux x86_64 server bundle directory" "$tmp/guard.log"; then
  cat "$tmp/guard.log" >&2 || true
  fail "release accepted missing Linux server bundle"
fi

printf 'stale-hash\n' >"$stamped_linux/.source"
if env PATH="$stubs:$PATH" RAVINE_VERSION="$engine_version" \
  RAVINE_LINUX_BUNDLE_DIR="$stamped_linux" "$build_script" release >"$tmp/guard.log" 2>&1 ||
  ! grep -Fq "was not staged from this source tree" "$tmp/guard.log"; then
  cat "$tmp/guard.log" >&2 || true
  fail "release accepted stale Linux server bundle"
fi

env PATH="$stubs:$PATH" \
  BLOOD="$fake_tc/blood" \
  BLOOD_FORK_SRC="$fake_fork" \
  RAVINE_SKIP_ENGINE_LIB=1 \
  RAVINE_LINUX_BUNDLE_DIR="$stamped_linux" \
  BLOOD_STD_STORE="$tmp/untrusted-store" BLOOD_PKG_CACHE="$tmp/untrusted-cache" \
  "$build_script" debug >"$tmp/debug-stale.log" 2>&1 || {
    cat "$tmp/debug-stale.log" >&2
    fail "debug build failed on stale Linux bundle"
  }
if [[ -e "$tree/ui-blood/dist/RavineBlood.app/Contents/Resources/linux_x86_64" ]]; then
  fail "debug build bundled stale Contents/Resources/linux_x86_64 despite .source mismatch"
fi
"$tree/app/Scripts/stage-linux-server.sh" --source-hash >"$stamped_linux/.source"

# An ordinary checkout can keep both tools beside its common Git directory.
mkdir -p "$tree/.worktrees/toolchain" "$tmp/debug-home"
ln -s "$fake_tc" "$tree/.worktrees/toolchain/blood-$pin_ver"
ln -s "$fake_fork" "$tree/.worktrees/blood-fork"
printf '// uncommitted edit\n' >>"$fake_fork/std/package.blood"
env -i HOME="$tmp/debug-home" PATH="$stubs:/usr/bin:/bin:/usr/sbin:/sbin" \
  "$build_script" debug >"$tmp/debug-discovery.log" 2>&1 || {
    cat "$tmp/debug-discovery.log" >&2
    fail "debug build did not use the tools in .worktrees and seal the pinned std/"
  }
if "$tree/tools/ci/install-blood.sh" --verify --fork-only --fork-dir "$fake_fork" >"$tmp/guard.log" 2>&1 ||
  ! grep -Fq 'tracked changes' "$tmp/guard.log"; then
  fail "explicit fork with modified tracked files passed verification"
fi
git -C "$fake_fork" restore std/package.blood
rm "$tree/.worktrees/toolchain/blood-$pin_ver" "$tree/.worktrees/blood-fork"

# 5g. Release refuses stale .zig-out/bin/ravine when RAVINE_SKIP_ENGINE_LIB=1.
printf '#!/bin/sh\necho "ravine 0.0.0-stale, protocol 1"\n' >"$tree/app/.zig-out/bin/ravine"
chmod +x "$tree/app/.zig-out/bin/ravine"
if env PATH="$stubs:$PATH" \
  BLOOD="$fake_tc/blood" \
  BLOOD_FORK_SRC="$fake_fork" \
  RAVINE_VERSION="$engine_version" \
  RAVINE_SKIP_ENGINE_LIB=1 \
  RAVINE_LINUX_BUNDLE_DIR="$stamped_linux" \
  "$build_script" release >"$tmp/guard.log" 2>&1 ||
  ! grep -Fq 'ravine 0.0.0-stale, protocol 1' "$tmp/guard.log"; then
  cat "$tmp/guard.log" >&2 || true
  fail "release accepted stale .zig-out/bin/ravine under RAVINE_SKIP_ENGINE_LIB=1"
fi

# 5h. Release fails closed when BLOOD_FORK_SRC lacks pinned commit; Swift dylib link rejected.
bad_fork="$tmp/bad-fork"
mkdir -p "$bad_fork/std"
printf 'Package { name: "std" }\n' >"$bad_fork/std/package.blood"
git -C "$bad_fork" init -q
git -C "$bad_fork" config user.name "Test"
git -C "$bad_fork" config user.email "test@example.com"
git -C "$bad_fork" add -A
git -C "$bad_fork" commit -q -m "wrong commit"
if env PATH="$stubs:$PATH" \
  BLOOD="$fake_tc/blood" \
  BLOOD_FORK_SRC="$bad_fork" \
  RAVINE_VERSION="$engine_version" \
  RAVINE_LINUX_BUNDLE_DIR="$stamped_linux" \
  "$build_script" release >"$tmp/guard.log" 2>&1 ||
  ! grep -Fq "Blood fork commit mismatch" "$tmp/guard.log"; then
  cat "$tmp/guard.log" >&2 || true
  fail "release accepted Blood fork missing pinned BLOOD_FORK_COMMIT"
fi

if env PATH="$stubs:$PATH" \
  BLOOD="$fake_tc/blood" \
  BLOOD_FORK_SRC="$fake_fork" \
  RAVINE_SKIP_ENGINE_LIB=1 \
  RAVINE_LINUX_BUNDLE_DIR="$stamped_linux" \
  FAKE_OTOOL_EXTRA_LIB="/usr/lib/swift/libswiftCore.dylib" \
  "$build_script" debug >"$tmp/guard.log" 2>&1 ||
  ! grep -Fq "links Swift/SwiftUI" "$tmp/guard.log"; then
  cat "$tmp/guard.log" >&2 || true
  fail "build-blood-app.sh accepted libswiftCore.dylib in otool -L"
fi

# ---------------------------------------------------------------------------------------------
# 6. Full Developer ID release builds: engine rebuild, strict inside-out signing order,
#    bundle ID parity (Ravine / RavineBlood / custom), and non-vacuous verify_hardened_bundle
# ---------------------------------------------------------------------------------------------
echo "==> 6. Developer ID release builds, strict inside-out order, bundle IDs & engine rebuild"

printf '#!/bin/sh\necho "ravine 0.0.0-stale, protocol 1"\n' >"$tree/app/.zig-out/bin/ravine"
chmod +x "$tree/app/.zig-out/bin/ravine"
: >"$engine_build_log"
: >"$codesign_log"
rm -rf "$codesign_state"/*
rm -f "${TMPDIR:-/tmp}/ravine-engine-entitlements.XXXXXX.plist" "${TMPDIR:-/tmp}/ravine-profile.XXXXXX.plist"

# `true`, or whatever else RavineDebugDefaultTrace is in an app's Info.plist, and nothing when it is absent.
traces_by_default() {
  plutil -extract RavineDebugDefaultTrace raw "$1/Contents/Info.plist" 2>/dev/null || true
}
# Releases are built from a template that has the key, so that one which only does not add it is caught.
plutil -replace RavineDebugDefaultTrace -bool true "$tree/app/Resources/Info.plist"

env PATH="$stubs:$PATH" \
  HOME="$tmp/empty-home" \
  RUNNER_TOOL_CACHE="$tmp/release-cache" \
  BLOOD="$fake_tc/blood" \
  BLOOD_FORK_URL="$fake_fork" \
  RAVINE_VERSION="$engine_version" \
  RAVINE_BUILD_NUMBER="42" \
  RAVINE_SIGN_IDENTITY="auto" \
  RAVINE_ENGINE_PROVISIONING_PROFILE="$fake_profile" \
  RAVINE_LINUX_BUNDLE_DIR="$stamped_linux" \
  FAKE_DEV_ID_PRESENT=1 \
  FAKE_VALID_PROFILE=1 \
  "$build_script" release --product-name Ravine >"$tmp/rel-ravine.log" 2>&1 || {
    cat "$tmp/rel-ravine.log" >&2
    fail "release build --product-name Ravine failed"
  }

grep -Fq "build-engine-lib:safe" "$engine_build_log" ||
  fail "release build did NOT invoke build-engine-lib.sh safe when RAVINE_SKIP_ENGINE_LIB was unset"

[[ ! -e "${TMPDIR:-/tmp}/ravine-engine-entitlements.XXXXXX.plist" ]] ||
  fail "static BSD mktemp filename ravine-engine-entitlements.XXXXXX.plist was created"
[[ ! -e "${TMPDIR:-/tmp}/ravine-profile.XXXXXX.plist" ]] ||
  fail "static BSD mktemp filename ravine-profile.XXXXXX.plist was created"

rel_app="$tree/ui-blood/dist/Ravine.app"
[[ -d "$rel_app" ]] || fail "expected $rel_app"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$rel_app/Contents/Info.plist")" == "com.amontlabs.ravine" ]] ||
  fail "Ravine.app CFBundleIdentifier != com.amontlabs.ravine"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$rel_app/Contents/Info.plist")" == "$engine_version" ]] ||
  fail "Ravine.app CFBundleShortVersionString mismatch"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$rel_app/Contents/Info.plist")" == "42" ]] ||
  fail "Ravine.app CFBundleVersion != 42"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :RavineConfiguration' "$rel_app/Contents/Info.plist")" == "release" ]] ||
  fail "Ravine.app RavineConfiguration != release"
[[ "$(plutil -extract RavineDebugDefaultTrace raw -expect bool "$tree/app/Resources/Info.plist")" == true && -z "$(traces_by_default "$rel_app")" ]] ||
  fail "release Ravine.app records by default (RavineDebugDefaultTrace)"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$rel_app/Contents/Helpers/RavineEngine.app/Contents/Info.plist")" == "$engine_version" ]] ||
  fail "RavineEngine.app CFBundleShortVersionString mismatch"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$rel_app/Contents/Helpers/RavineEngine.app/Contents/Info.plist")" == "42" ]] ||
  fail "RavineEngine.app CFBundleVersion != 42"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :RavineConfiguration' "$rel_app/Contents/Helpers/RavineEngine.app/Contents/Info.plist")" == "release" ]] ||
  fail "RavineEngine.app RavineConfiguration != release"
[[ -s "$rel_app/Contents/Helpers/RavineEngine.app/Contents/embedded.provisionprofile" ]] ||
  fail "RavineEngine.app missing embedded.provisionprofile"
[[ -d "$rel_app/Contents/Resources/linux_x86_64" ]] ||
  fail "release Ravine.app missing Contents/Resources/linux_x86_64"
grep -Fq "Blood Interface and Font Notices" "$rel_app/Contents/Resources/THIRD_PARTY_NOTICES.txt" ||
  fail "THIRD_PARTY_NOTICES.txt missing concatenated BLOOD_NOTICES.txt"
grep -Fq "Linux Kernel" "$rel_app/Contents/Resources/THIRD_PARTY_NOTICES.txt" ||
  fail "THIRD_PARTY_NOTICES.txt missing base app notices"

for flag in NSIncludesSubdomains NSExceptionAllowsInsecureHTTPLoads; do
  [[ "$(plutil -extract "NSAppTransportSecurity.NSExceptionDomains.localhost.$flag" raw -expect bool "$rel_app/Contents/Info.plist")" == true ]] ||
    fail "missing localhost ATS flag $flag"
done
if env PATH="$stubs:$PATH" "$build_script" debug --product-name ravine >"$tmp/guard.log" 2>&1 ||
  ! grep -qi 'case' "$tmp/guard.log"; then
  fail "accepted noncanonical Ravine casing"
fi
good_inode="$(stat -f %i "$rel_app")"
python3 - "$codesign_log" "$rel_app" <<'PY'
import os, sys

log_path, rel_app = sys.argv[1], sys.argv[2]
signs = []
with open(log_path, "r", encoding="utf-8") as f:
    for line in f:
        line = line.strip()
        if not line.startswith("SIGN|"):
            continue
        parts = dict(item.split("=", 1) for item in line.split("|")[1:])
        signs.append(parts)

stage = signs[-1]["target"]
if stage == rel_app or os.path.basename(stage) != "Ravine.app":
    raise SystemExit(f"expected a staged Ravine.app, got {stage}")
rel_app = stage
expected = [
    (f"{rel_app}/Contents/Frameworks/libkrun.dylib", "0", "1", "com.amontlabs.ravine.libkrun", False),
    (f"{rel_app}/Contents/MacOS/gvproxy", "1", "1", "com.amontlabs.ravine.gvproxy", False),
    (f"{rel_app}/Contents/Helpers/ravine", "1", "1", "com.amontlabs.ravine.cli", False),
    (f"{rel_app}/Contents/Helpers/RavineEngine.app", "1", "1", "", True),
    (f"{rel_app}/Contents/MacOS/ravine-helper", "1", "1", "com.amontlabs.ravine.helper", True),
    (rel_app, "1", "1", "", False),
]

if len(signs) != len(expected):
    raise SystemExit(f"expected {len(expected)} SIGN calls, got {len(signs)}: {signs}")

for i, (exp_target, exp_rt, exp_ts, exp_id, need_ent) in enumerate(expected):
    got = signs[i]
    if os.path.realpath(got["target"]) != os.path.realpath(exp_target):
        raise SystemExit(f"step {i}: expected target {exp_target}, got {got['target']} (wrong inside-out order)")
    if got["runtime"] != exp_rt or got["timestamp"] != exp_ts:
        raise SystemExit(f"step {i} ({exp_target}): runtime={got['runtime']}/{exp_rt} timestamp={got['timestamp']}/{exp_ts}")
    if got["id"] != exp_id:
        raise SystemExit(f"step {i} ({exp_target}): id={got['id']!r} != {exp_id!r}")
    if need_ent and not got["ent"]:
        raise SystemExit(f"step {i} ({exp_target}): missing entitlements")
    if "XXXXXX" in got["ent"]:
        raise SystemExit(f"step {i} ({exp_target}): static mktemp filename leaked: {got['ent']}")
PY

if env PATH="$stubs:$PATH" \
  HOME="$tmp/empty-home" \
  BLOOD="$fake_tc/blood" \
  BLOOD_FORK_SRC="$fake_fork" \
  RAVINE_VERSION="$engine_version" \
  RAVINE_SIGN_IDENTITY="auto" \
  RAVINE_ENGINE_PROVISIONING_PROFILE="$fake_profile" \
  RAVINE_SKIP_ENGINE_LIB=1 \
  RAVINE_LINUX_BUNDLE_DIR="$stamped_linux" \
  FAKE_DEV_ID_PRESENT=1 \
  FAKE_VALID_PROFILE=1 \
  FAKE_EXTRA_ENTITLEMENT="com.apple.security.get-task-allow" \
  "$build_script" release --product-name Ravine >"$tmp/guard.log" 2>&1 ||
  ! grep -Fq "forbidden entitlement com.apple.security.get-task-allow" "$tmp/guard.log"; then
  cat "$tmp/guard.log" >&2 || true
  fail "verify_hardened_bundle did not reject forbidden entitlement get-task-allow"
fi
[[ "$(stat -f %i "$rel_app")" == "$good_inode" ]] || fail "verification failure displaced the signed app"

env PATH="$stubs:$PATH" \
  HOME="$tmp/empty-home" \
  BLOOD="$fake_tc/blood" \
  BLOOD_FORK_SRC="$fake_fork" \
  RAVINE_VERSION="$engine_version" \
  RAVINE_BUILD_NUMBER="42" \
  RAVINE_SIGN_IDENTITY="auto" \
  RAVINE_ENGINE_PROVISIONING_PROFILE="$fake_profile" \
  RAVINE_SKIP_ENGINE_LIB=1 \
  RAVINE_LINUX_BUNDLE_DIR="$stamped_linux" \
  FAKE_DEV_ID_PRESENT=1 \
  FAKE_VALID_PROFILE=1 \
  "$build_script" release >"$tmp/rel-blood.log" 2>&1 || {
    cat "$tmp/rel-blood.log" >&2
    fail "release build (default RavineBlood) failed"
  }
rel_blood_app="$tree/ui-blood/dist/RavineBlood.app"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$rel_blood_app/Contents/Info.plist")" == "com.amontlabs.ravine.blood" ]] ||
  fail "RavineBlood.app CFBundleIdentifier != com.amontlabs.ravine.blood"
[[ -z "$(traces_by_default "$rel_blood_app")" ]] ||
  fail "release RavineBlood.app records by default (RavineDebugDefaultTrace)"
# A debug build adds the key to a template that has none.
plutil -remove RavineDebugDefaultTrace "$tree/app/Resources/Info.plist"

env PATH="$stubs:$PATH" \
  BLOOD="$fake_tc/blood" \
  BLOOD_FORK_SRC="$fake_fork" \
  RAVINE_SKIP_ENGINE_LIB=1 \
  RAVINE_LINUX_BUNDLE_DIR="$stamped_linux" \
  "$build_script" debug --product-name "Ravine Staging" >"$tmp/dbg-custom.log" 2>&1 || {
    cat "$tmp/dbg-custom.log" >&2
    fail "debug build --product-name 'Ravine Staging' failed"
  }
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$tree/ui-blood/dist/Ravine Staging.app/Contents/Info.plist")" == "com.amontlabs.ravine.ravine-staging" ]] ||
  fail "custom product name bundle ID derivation mismatch"
[[ "$(plutil -extract RavineDebugDefaultTrace raw -expect bool "$tree/ui-blood/dist/Ravine Staging.app/Contents/Info.plist")" == true ]] ||
  fail "debug bundle does not record by default (RavineDebugDefaultTrace)"
[[ -z "$(traces_by_default "$tree/ui-blood/dist/Ravine Staging.app/Contents/Helpers/RavineEngine.app")" ]] ||
  fail "RavineEngine.app has RavineDebugDefaultTrace, which is the app's alone"

env PATH="$stubs:$PATH" \
  BLOOD="$fake_tc/blood" \
  BLOOD_FORK_SRC="$fake_fork" \
  RAVINE_SKIP_ENGINE_LIB=1 \
  RAVINE_LINUX_BUNDLE_DIR="$stamped_linux" \
  "$build_script" debug --product-name "Ravine Staging" --bundle-id "com.example.ravine.custom" >"$tmp/dbg-custom-id.log" 2>&1 || {
    cat "$tmp/dbg-custom-id.log" >&2
    fail "debug build --bundle-id override failed"
  }
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$tree/ui-blood/dist/Ravine Staging.app/Contents/Info.plist")" == "com.example.ravine.custom" ]] ||
  fail "--bundle-id override did not take effect"

# ---------------------------------------------------------------------------------------------
# 7. release-dmg.sh fail-closed guards, CFBundleIdentifier & .dmg checks, notarization paths
# ---------------------------------------------------------------------------------------------
echo "==> 7. release-dmg.sh fail-closed guards, CFBundleIdentifier, notarization & DMG checks"

# 7a. Invalid --app bundle names and non-.dmg --out refused before hdiutil/ditto/rm.
for bad_app in "$tmp/.app" "$tmp/-evil.app"; do
  if env PATH="$stubs:$PATH" \
    "$dmg_script" --app "$bad_app" --skip-notarize --identity auto --out "$tmp/bad.dmg" >"$tmp/dmg.log" 2>&1 ||
    ! grep -Fq "invalid .app bundle name" "$tmp/dmg.log"; then
    cat "$tmp/dmg.log" >&2 || true
    fail "release-dmg.sh accepted invalid --app $bad_app"
  fi
done

printf 'keep-me\n' >"$tmp/precious.txt"
if env PATH="$stubs:$PATH" \
  "$dmg_script" --app "$rel_app" --skip-notarize --identity auto --out "$tmp/precious.txt" >"$tmp/dmg.log" 2>&1 ||
  ! grep -Fq "must end in .dmg" "$tmp/dmg.log"; then
  cat "$tmp/dmg.log" >&2 || true
  fail "release-dmg.sh accepted non-.dmg --out path"
fi
[[ -f "$tmp/precious.txt" ]] || fail "release-dmg.sh deleted non-.dmg --out file!"

# 7b. Forbids RAVINE_BUNDLE_* overrides and ad-hoc signing ('-').
if env PATH="$stubs:$PATH" RAVINE_BUNDLE_LIBKRUN="$fake_vm/libkrun.dylib" \
  "$dmg_script" --skip-build --skip-notarize --identity auto >"$tmp/dmg.log" 2>&1 ||
  ! grep -Fq "is not allowed for release DMGs" "$tmp/dmg.log"; then
  cat "$tmp/dmg.log" >&2 || true
  fail "release-dmg.sh accepted RAVINE_BUNDLE_LIBKRUN"
fi

if env PATH="$stubs:$PATH" \
  "$dmg_script" --skip-build --skip-notarize --identity - >"$tmp/dmg.log" 2>&1 ||
  ! grep -Fq "ad-hoc signing ('-') is not allowed" "$tmp/dmg.log"; then
  cat "$tmp/dmg.log" >&2 || true
  fail "release-dmg.sh accepted ad-hoc signing identity '-'"
fi

sign_copy_as_release() {
  local src="$1" dst="$2"
  rm -rf -- "$dst"
  mkdir -p "$(dirname -- "$dst")"
  cp -R "$src" "$dst"
  PATH="$stubs:$PATH" bash -c '
    source "$1"
    sign_library fake "com.amontlabs.ravine.libkrun" "$2/Contents/Frameworks/libkrun.dylib"
    sign_executable fake "com.amontlabs.ravine.gvproxy" "$2/Contents/MacOS/gvproxy"
    sign_executable fake "com.amontlabs.ravine.cli" "$2/Contents/Helpers/ravine"
    write_engine_entitlements "AB12CD34EF" "AB12CD34EF.com.amontlabs.ravine.engine" "$3/e.plist"
    sign_bundle fake "$2/Contents/Helpers/RavineEngine.app" "$3/e.plist"
    sign_executable fake "com.amontlabs.ravine.helper" "$2/Contents/MacOS/ravine-helper" "$4"
    sign_bundle fake "$2"
  ' _ "$tree/app/Scripts/signing-common.sh" "$dst" "$tmp" "$tree/engine/entitlements/ravine-helper.plist"
}

# 7c. Refuses debug bundle, mismatched CFBundleIdentifier, Swift dylib, codesign -d failure,
#     missing linux_x86_64, debug disk/key, and CLI/engine version mismatches.
debug_app="$tmp/dbg-case/RavineBlood.app"
mkdir -p "$tmp/dbg-case"
cp -R "$rel_blood_app" "$debug_app"
plutil -replace RavineConfiguration -string "debug" "$debug_app/Contents/Info.plist"
if env PATH="$stubs:$PATH" \
  "$dmg_script" --app "$debug_app" --skip-notarize --identity auto --out "$tmp/debug.dmg" >"$tmp/dmg.log" 2>&1 ||
  ! grep -Fq "is a debug bundle" "$tmp/dmg.log"; then
  cat "$tmp/dmg.log" >&2 || true
  fail "release-dmg.sh packaged a debug bundle"
fi

bad_id_app="$tmp/badid-case/Ravine.app"
sign_copy_as_release "$rel_app" "$bad_id_app"
plutil -replace CFBundleIdentifier -string "com.evil.spoofed" "$bad_id_app/Contents/Info.plist"
if env PATH="$stubs:$PATH" \
  "$dmg_script" --app "$bad_id_app" --skip-notarize --identity auto --out "$tmp/badid.dmg" >"$tmp/dmg.log" 2>&1 ||
  ! grep -Fq "has CFBundleIdentifier 'com.evil.spoofed', expected 'com.amontlabs.ravine'" "$tmp/dmg.log"; then
  cat "$tmp/dmg.log" >&2 || true
  fail "release-dmg.sh accepted mismatched CFBundleIdentifier on --app"
fi

if env PATH="$stubs:$PATH" FAKE_OTOOL_EXTRA_LIB="/System/Library/Frameworks/SwiftUI.framework/SwiftUI" \
  "$dmg_script" --app "$rel_blood_app" --skip-notarize --identity auto --out "$tmp/swift.dmg" >"$tmp/dmg.log" 2>&1 ||
  ! grep -Fq "links Swift/SwiftUI" "$tmp/dmg.log"; then
  cat "$tmp/dmg.log" >&2 || true
  fail "release-dmg.sh packaged a bundle linking SwiftUI"
fi

if env PATH="$stubs:$PATH" FAKE_CODESIGN_D_FAIL=1 \
  "$dmg_script" --app "$rel_blood_app" --skip-notarize --identity auto --out "$tmp/csfail.dmg" >"$tmp/dmg.log" 2>&1 ||
  ! grep -Fq "failed to inspect entitlements" "$tmp/dmg.log"; then
  cat "$tmp/dmg.log" >&2 || true
  fail "release-dmg.sh swallowed codesign -d failure"
fi

nolinux_app="$tmp/nolinux-case/RavineBlood.app"
sign_copy_as_release "$rel_blood_app" "$nolinux_app"
rm -rf "$nolinux_app/Contents/Resources/linux_x86_64"
if env PATH="$stubs:$PATH" \
  "$dmg_script" --app "$nolinux_app" --skip-notarize --identity auto --out "$tmp/nolinux.dmg" >"$tmp/dmg.log" 2>&1 ||
  ! grep -Fq "missing Contents/Resources/linux_x86_64" "$tmp/dmg.log"; then
  cat "$tmp/dmg.log" >&2 || true
  fail "release-dmg.sh packaged a bundle missing linux_x86_64"
fi

for extra in disk.raw id_ed25519; do
  extra_app="$tmp/extra-${extra}/RavineBlood.app"
  sign_copy_as_release "$rel_blood_app" "$extra_app"
  printf 'x' >"$extra_app/Contents/Resources/$extra"
  if env PATH="$stubs:$PATH" \
    "$dmg_script" --app "$extra_app" --skip-notarize --identity auto --out "$tmp/extra.dmg" >"$tmp/dmg.log" 2>&1 ||
    ! grep -Fq "Contents/Resources/$extra" "$tmp/dmg.log"; then
    cat "$tmp/dmg.log" >&2 || true
    fail "release-dmg.sh packaged a bundle holding $extra"
  fi
done

mismatch_app="$tmp/mismatch-case/RavineBlood.app"
sign_copy_as_release "$rel_blood_app" "$mismatch_app"
printf '#!/bin/sh\necho "ravine 0.0.0, protocol 10"\n' >"$mismatch_app/Contents/Helpers/ravine"
chmod +x "$mismatch_app/Contents/Helpers/ravine"
if env PATH="$stubs:$PATH" \
  "$dmg_script" --app "$mismatch_app" --skip-notarize --identity auto --out "$tmp/mismatch.dmg" >"$tmp/dmg.log" 2>&1 ||
  ! grep -Fq "raise .version in engine/build.zig.zon" "$tmp/dmg.log"; then
  cat "$tmp/dmg.log" >&2 || true
  fail "release-dmg.sh accepted bundle whose ravine CLI reports mismatched version"
fi

eng_mismatch_app="$tmp/eng-mismatch-case/RavineBlood.app"
sign_copy_as_release "$rel_blood_app" "$eng_mismatch_app"
plutil -replace CFBundleVersion -string "999" "$eng_mismatch_app/Contents/Helpers/RavineEngine.app/Contents/Info.plist"
if env PATH="$stubs:$PATH" \
  "$dmg_script" --app "$eng_mismatch_app" --skip-notarize --identity auto --out "$tmp/eng-mismatch.dmg" >"$tmp/dmg.log" 2>&1 ||
  ! grep -Fq "does not match outer bundle" "$tmp/dmg.log"; then
  cat "$tmp/dmg.log" >&2 || true
  fail "release-dmg.sh accepted RavineEngine.app version mismatch"
fi

reject_dmg() {
  local why=$1
  shift
  if env PATH="$stubs:$PATH" "$dmg_script" --skip-notarize "$@" >"$tmp/guard.log" 2>&1 ||
     ! grep -Fq "$why" "$tmp/guard.log"; then
    cat "$tmp/guard.log" >&2
    fail "expected DMG rejection for $why"
  fi
}
reject_dmg "Developer ID Application" --app "$rel_app" --identity "Apple Development"
FAKE_EXPIRATION=2000-01-01T00:00:00Z reject_dmg "embedded engine provisioning profile" --app "$rel_app"
FAKE_CERT=YmFk reject_dmg "embedded engine provisioning profile" --skip-build
git -C "$tree" tag "v$engine_version" HEAD^
reject_dmg "was released from another commit" --skip-build
git -C "$tree" tag -d "v$engine_version" >/dev/null
cp "$tree/engine/build.zig.zon" "$tmp/before.zon"
sed 's/\.version = "[^"]*"/.version = "9.9.9"/' "$tmp/before.zon" >"$tree/engine/build.zig.zon"
reject_dmg "raise .version" --app "$rel_app"
cp "$tmp/before.zon" "$tree/engine/build.zig.zon"
printf 'changed\n' >"$tree/engine/changed.zig"
reject_dmg "source tree" --app "$rel_app"
rm "$tree/engine/changed.zig"
RAVINE_BUILD_NUMBER=99 reject_dmg "not the one asked for" --app "$rel_app"
env PATH="$stubs:$PATH" RAVINE_BUILD_NUMBER=42 "$dmg_script" --skip-build --skip-notarize >"$tmp/arch.log" 2>&1 ||
  { cat "$tmp/arch.log" >&2; fail "skip-build with matching build number failed"; }
[[ -s "$tree/ui-blood/dist/RavineBlood-$engine_version-x86_64.dmg" ]] || fail "DMG did not use Mach-O architecture"

env PATH="$stubs:$PATH" HOME="$tmp/empty-home" BLOOD="$fake_tc/blood" BLOOD_FORK_SRC="$fake_fork" \
  RAVINE_ENGINE_PROVISIONING_PROFILE="$fake_profile" RAVINE_LINUX_BUNDLE_DIR="$stamped_linux" \
  RAVINE_VERSION="$engine_version" RAVINE_BUILD_NUMBER=77 \
  "$dmg_script" --skip-notarize --out "$tmp/build-number.dmg" >"$tmp/build-number.log" 2>&1 ||
  { cat "$tmp/build-number.log" >&2; fail "release-dmg.sh failed to rebuild with RAVINE_BUILD_NUMBER"; }
[[ "$(plutil -extract CFBundleVersion raw "$rel_blood_app/Contents/Info.plist")" == 77 ]] ||
  fail "release-dmg.sh dropped RAVINE_BUILD_NUMBER on rebuild"

# 7d. Notarization rejection, staple failure, spctl rejection, and full notarized happy path!
out_dmg="$tmp/Ravine-${engine_version}-arm64.dmg"
printf 'previous' >"$out_dmg"
printf 'previous-sum' >"$out_dmg.sha256"
: >"$notary_log"
if env PATH="$stubs:$PATH" FAKE_NOTARY_REJECT=1 \
  "$dmg_script" --app "$rel_app" --identity auto --out "$out_dmg" >"$tmp/notary-rej.log" 2>&1 ||
  ! grep -Fq "notarization failed" "$tmp/notary-rej.log"; then
  cat "$tmp/notary-rej.log" >&2 || true
  fail "release-dmg.sh did not fail on rejected Apple notarization"
fi
grep -Fq "NOTARY|notarytool log sub-bad-123" "$notary_log" || {
  cat "$notary_log" >&2 || true
  fail "release-dmg.sh did not fetch Apple notarization log on rejection"
}

if env PATH="$stubs:$PATH" FAKE_STAPLE_FAIL=1 \
  "$dmg_script" --app "$rel_app" --identity auto --out "$out_dmg" >"$tmp/staple-fail.log" 2>&1; then
  fail "release-dmg.sh succeeded despite xcrun stapler staple failure"
fi

if env PATH="$stubs:$PATH" FAKE_SPCTL_FAIL=1 \
  "$dmg_script" --app "$rel_app" --identity auto --out "$out_dmg" >"$tmp/spctl-fail.log" 2>&1; then
  fail "release-dmg.sh succeeded despite spctl Gatekeeper rejection"
fi

[[ "$(cat "$out_dmg")" == previous && "$(cat "$out_dmg.sha256")" == previous-sum ]] ||
  fail "failed notarization, stapling or verification destroyed previous release"
: >"$hdiutil_log"
: >"$codesign_log"
: >"$notary_log"
env PATH="$stubs:$PATH" \
  "$dmg_script" --app "$rel_app" --identity auto \
  --version "$engine_version" --build-number 42 --out "$out_dmg" >"$tmp/dmg-ok.log" 2>&1 || {
    cat "$tmp/dmg-ok.log" >&2
    fail "release-dmg.sh failed on valid hardened notarized release bundle"
  }
[[ -s "$out_dmg" ]] || fail "release-dmg.sh did not create $out_dmg"
[[ -s "$out_dmg.sha256" ]] || fail "release-dmg.sh did not create $out_dmg.sha256"
grep -Fq "notarized=yes" "$tmp/dmg-ok.log" || fail "release-dmg.sh did not report notarized=yes"
stage_dmg="$(sed -n 's/.*|out=//p' "$hdiutil_log")"
[[ "$stage_dmg" == "$tmp/"* && "$stage_dmg" != "$out_dmg" && ! -e "$stage_dmg" ]] || fail "DMG was not staged and moved"
grep -Fq "HDIUTIL|volname=Ravine|format=UDZO|app=Ravine.app|applications=/Applications|out=$stage_dmg" "$hdiutil_log" || {
  cat "$hdiutil_log" >&2 || true
  fail "hdiutil staging did not match expected volname/UDZO/Ravine.app/Applications symlink"
}
grep -Fq "SIGN|runtime=0|timestamp=1|id=|ent=|sign=$cert|target=$stage_dmg" "$codesign_log" || {
  cat "$codesign_log" >&2 || true
  fail "release-dmg.sh did not sign the DMG with --timestamp"
}
grep -Fq "VERIFY|$stage_dmg" "$codesign_log" || {
  cat "$codesign_log" >&2 || true
  fail "release-dmg.sh did not verify the signed DMG"
}
grep -Fq "STAPLER|stapler staple $stage_dmg" "$notary_log" || fail "release-dmg.sh did not staple DMG"
grep -Fq "STAPLER|stapler validate $stage_dmg" "$notary_log" || fail "release-dmg.sh did not validate staple"
grep -Fq "SPCTL|-a -vvv -t open --context context:primary-signature $stage_dmg" "$notary_log" ||
  fail "release-dmg.sh did not run spctl verification"
(cd "$tmp" && shasum -a 256 -c "$(basename "$out_dmg.sha256")" >/dev/null) ||
  fail "release-dmg.sh .sha256 failed verification"

echo "test-blood-bundle.sh: all checks passed"
