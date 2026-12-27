#!/usr/bin/env bash
# Automated planted-fault checks for app/Scripts/stage-linux-server.sh and the Linux server bundle
# guards in app/Scripts/bundle-app.sh. Needs only bash, python3 and git (no Zig or network).
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
stage="$here/stage-linux-server.sh"
bundle="$here/bundle-app.sh"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/ravine-linux-bundle-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# Helper: synthesize a minimal valid ELF64 little-endian file with optional DT_NEEDED entries.
make_elf() {
  local out="$1" e_type="$2" e_machine="$3"
  shift 3
  python3 - "$out" "$e_type" "$e_machine" "$@" <<'PY'
import struct
import sys

out_path = sys.argv[1]
e_type = int(sys.argv[2])
e_machine = int(sys.argv[3])
needed = sys.argv[4:]

# Sections: 0=NULL, 1=.dynstr (SHT_STRTAB=3), 2=.dynamic (SHT_DYNAMIC=6)
strtab = bytearray(b"\x00")
offsets = []
for name in needed:
    offsets.append(len(strtab))
    strtab.extend(name.encode("utf-8") + b"\x00")

dyn = bytearray()
for off in offsets:
    dyn.extend(struct.pack("<qQ", 1, off))  # DT_NEEDED
dyn.extend(struct.pack("<qQ", 0, 0))  # DT_NULL

ehdr_size = 64
str_off = ehdr_size
dyn_off = str_off + len(strtab)
if dyn_off % 8:
    pad = 8 - (dyn_off % 8)
    strtab.extend(b"\x00" * pad)
    dyn_off = str_off + len(strtab)
shoff = dyn_off + len(dyn)

e_ident = b"\x7fELF" + bytes([2, 1, 1, 0]) + b"\x00" * 8
ehdr = struct.pack(
    "<16sHHIQQQIHHHHHH",
    e_ident,
    e_type,
    e_machine,
    1,
    0,
    0,
    shoff,
    0,
    ehdr_size,
    0,
    0,
    64,
    3,
    0,
)

sh0 = struct.pack("<IIQQQQIIQQ", 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
sh1 = struct.pack("<IIQQQQIIQQ", 0, 3, 0, 0, str_off, len(strtab), 0, 0, 1, 0)
sh2 = struct.pack("<IIQQQQIIQQ", 0, 6, 0, 0, dyn_off, len(dyn), 1, 0, 8, 16)

with open(out_path, "wb") as f:
    f.write(ehdr + bytes(strtab) + bytes(dyn) + sh0 + sh1 + sh2)
PY
}

# 1. Valid 6-file x86_64 Linux server bundle passes --check (both full and --bins-only).
valid="$tmp/valid"
mkdir -p "$valid"
make_elf "$valid/ravine" 3 62 libc.so.6
make_elf "$valid/ravine-engine" 3 62 libc.so.6 libm.so.6
make_elf "$valid/ravine-helper" 3 62 libc.so.6 libm.so.6
make_elf "$valid/libkrun.so" 3 62 libc.so.6 libgcc_s.so.1 libm.so.6
make_elf "$valid/gvproxy" 2 62
make_elf "$valid/vmlinux" 2 62

"$stage" --check --out "$valid" >/dev/null
"$stage" --check --bins-only --out "$valid" >/dev/null

# 2. Planted fault: missing file fails --check.
missing="$tmp/missing"
cp -R "$valid" "$missing"
rm -f "$missing/vmlinux"
if "$stage" --check --out "$missing" >/dev/null 2>&1; then
  echo "test-linux-bundle.sh: --check accepted a bundle missing vmlinux" >&2
  exit 1
fi

# 3. Planted fault: non-ELF file fails --check.
non_elf="$tmp/non-elf"
cp -R "$valid" "$non_elf"
printf 'not an elf binary\n' >"$non_elf/ravine-helper"
if "$stage" --check --out "$non_elf" >/dev/null 2>&1; then
  echo "test-linux-bundle.sh: --check accepted a non-ELF ravine-helper" >&2
  exit 1
fi

# 4. Planted fault: wrong architecture (aarch64, e_machine=183) fails --check.
wrong_arch="$tmp/wrong-arch"
cp -R "$valid" "$wrong_arch"
make_elf "$wrong_arch/ravine" 3 183 libc.so.6
if "$stage" --check --out "$wrong_arch" >/dev/null 2>&1; then
  echo "test-linux-bundle.sh: --check accepted an aarch64 ELF binary" >&2
  exit 1
fi

# 5. Planted fault: disallowed dynamic library (libssl.so.3 on ravine-helper, libc on static gvproxy).
bad_dep="$tmp/bad-dep"
cp -R "$valid" "$bad_dep"
make_elf "$bad_dep/ravine-helper" 3 62 libc.so.6 libssl.so.3
if "$stage" --check --out "$bad_dep" >/dev/null 2>&1; then
  echo "test-linux-bundle.sh: --check accepted ravine-helper dynamically linking libssl.so.3" >&2
  exit 1
fi

bad_gvproxy="$tmp/bad-gvproxy"
cp -R "$valid" "$bad_gvproxy"
make_elf "$bad_gvproxy/gvproxy" 3 62 libc.so.6
if "$stage" --check --out "$bad_gvproxy" >/dev/null 2>&1; then
  echo "test-linux-bundle.sh: --check accepted dynamically linked gvproxy" >&2
  exit 1
fi

# A file cut short loses its section table, at its end, and with it the list of the libraries it
# links: it is refused, and so is a file with none.
cut="$tmp/cut"
cp -R "$valid" "$cut"
make_elf "$cut/ravine-helper" 3 62 libc.so.6 libssl.so.3
size="$(wc -c <"$cut/ravine-helper" | tr -d ' ')"
head -c "$((size - 1))" "$cut/ravine-helper" >"$cut/ravine-helper.part"
mv "$cut/ravine-helper.part" "$cut/ravine-helper"
if "$stage" --check --out "$cut" >/dev/null 2>&1; then
  echo "test-linux-bundle.sh: --check accepted a ravine-helper cut short" >&2
  exit 1
fi
make_elf "$cut/ravine-helper" 3 62 libc.so.6
printf '\0\0' | dd of="$cut/ravine-helper" bs=1 seek=60 conv=notrunc status=none
if "$stage" --check --out "$cut" >/dev/null 2>&1; then
  echo "test-linux-bundle.sh: --check accepted a ravine-helper with no section table" >&2
  exit 1
fi

# 6. Planted fault: unsafe optimize mode refused.
if "$stage" --optimize fast --bins-only --out "$tmp/unused" >"$tmp/optimize.log" 2>&1 ||
  ! grep -q 'must be safe or debug' "$tmp/optimize.log"; then
  echo "test-linux-bundle.sh: --optimize fast was accepted" >&2
  exit 1
fi

# 7. A copy of the scripts in a tree of its own, so that what a release refuses is tried with
# staged directories of the test's and nothing of this checkout is built or replaced.
fake_vm="$tmp/fake-vm"
mkdir -p "$fake_vm"
printf 'x' >"$fake_vm/libkrun.dylib"
printf '#!/bin/sh\n' >"$fake_vm/gvproxy"
chmod +x "$fake_vm/gvproxy"
printf 'x' >"$fake_vm/Image"
printf 'config\n' >"$fake_vm/config"

tree="$tmp/tree"
mkdir -p "$tree/app/Scripts" "$tree/app/Resources" "$tree/app/.vm-out" "$tree/engine" "$tree/extensions" "$tree/vm"
cp "$here/bundle-app.sh" "$here/stage-linux-server.sh" "$here/signing-common.sh" "$here/release-dmg.sh" "$tree/app/Scripts/"
cp "$here/../Resources/THIRD_PARTY_NOTICES.txt" "$here/../Resources/Info.plist" "$tree/app/Resources/"
cp "$here/../../engine/build.zig.zon" "$tree/engine/"
cp "$here/../../vm/stage.sh" "$tree/vm/"
cp -R "$here/../../vm/kernel" "$here/../../vm/libkrun" "$here/../../vm/gvproxy" "$tree/vm/"
printf 'engine one\n' >"$tree/engine/source.zig"
git -C "$tree" init -q
bundle="$tree/app/Scripts/bundle-app.sh"

# Package and extract a valid darwin-arm64 VM runtime matching $tree's vm/ hash.
valid_mac_vm="$tmp/valid-mac-vm"
mkdir -p "$valid_mac_vm"
"$tree/vm/stage.sh" --target darwin-arm64 --package "$fake_vm" "$tmp/mac-vm-release" >/dev/null
tar -C "$valid_mac_vm" -xJf "$tmp/mac-vm-release/"*.tar.xz
restore_mac_vm() {
  rm -rf "$tree/app/.vm-out"
  cp -R "$valid_mac_vm" "$tree/app/.vm-out"
}
restore_mac_vm

# refused_for MESSAGE FAULT VAR=VALUE... CONFIG: bundle-app.sh must fail, and for the guard that
# says MESSAGE: it also fails at later steps, which would hide a guard that no longer holds.
# The version asked for is the programs' own unless the case gives another.
engine_version="$(sed -n 's/^ *\.version = "\(.*\)",$/\1/p' "$here/../../engine/build.zig.zon")"
refused_for() {
  local message="$1" fault="$2" config
  shift 2
  config="${!#}"
  if env RAVINE_VERSION="$engine_version" "${@:1:$#-1}" "$bundle" "$config" >"$tmp/bundle.log" 2>&1 ||
    ! grep -q "$message" "$tmp/bundle.log"; then
    echo "test-linux-bundle.sh: bundle-app.sh $config $fault" >&2
    tail -n 5 "$tmp/bundle.log" >&2
    exit 1
  fi
}

# 7a. RAVINE_BUNDLE_* overrides are forbidden in release builds (and release-dmg.sh) so
# vm/stage.sh --target darwin-arm64 --check can never be bypassed.
for override in \
  "RAVINE_BUNDLE_LIBKRUN=$fake_vm/libkrun.dylib" \
  "RAVINE_BUNDLE_GVPROXY=$fake_vm/gvproxy" \
  "RAVINE_BUNDLE_KERNEL=$fake_vm/Image" \
  "RAVINE_BUNDLE_BASE_DISK=$fake_vm/Image"; do
  refused_for 'is not allowed in release builds' "accepted $override in release" \
    "$override" \
    RAVINE_LINUX_BUNDLE_DIR="$tmp/does-not-exist" \
    release
done
if RAVINE_BUNDLE_LIBKRUN="$fake_vm/libkrun.dylib" "$tree/app/Scripts/release-dmg.sh" \
  --skip-build --skip-notarize --identity fake >"$tmp/dmg-override.log" 2>&1 ||
  ! grep -q 'is not allowed for release DMGs' "$tmp/dmg-override.log"; then
  echo "test-linux-bundle.sh: release-dmg.sh accepted RAVINE_BUNDLE_LIBKRUN" >&2
  exit 1
fi

# 7b. bundle-app.sh release fails fast when Linux server bundle is missing (even if Mac VM runtime exists).
refused_for 'missing Linux x86_64 server bundle directory' 'did not require a Linux server bundle' \
  RAVINE_LINUX_BUNDLE_DIR="$tmp/does-not-exist" \
  release

# 8. bundle-app.sh debug fails fast on an incomplete or invalid Linux server bundle dir (never skips silently).
refused_for 'incomplete Linux x86_64 server bundle' 'silently skipped an incomplete Linux bundle dir' \
  RAVINE_LINUX_BUNDLE_DIR="$missing" debug
refused_for 'disallowed dynamic dependencies' 'accepted a Linux bundle with disallowed DT_NEEDED' \
  RAVINE_LINUX_BUNDLE_DIR="$bad_dep" debug

# A VM runtime that was not staged from this vm/ tree is not released.
rm -rf "$tree/app/.vm-out"
mkdir -p "$tree/app/.vm-out"
cp "$fake_vm/libkrun.dylib" "$fake_vm/gvproxy" "$fake_vm/Image" "$tree/app/.vm-out/"
refused_for 'does not match vm tree hash' 'took a VM runtime that was not staged from this tree' \
  RAVINE_LINUX_BUNDLE_DIR="$valid" release
restore_mac_vm

# A Linux server payload that was not staged from this engine is not released either.
refused_for 'was not staged from this source tree' 'took a Linux server payload of another source' \
  RAVINE_LINUX_BUNDLE_DIR="$valid" release
# One staged from it passes that guard, and one staged before a change to the engine does not.
stamped="$tmp/stamped"
cp -R "$valid" "$stamped"
"$tree/app/Scripts/stage-linux-server.sh" --source-hash >"$stamped/.source"
if RAVINE_VERSION="$engine_version" \
  RAVINE_LINUX_BUNDLE_DIR="$stamped" RAVINE_SKIP_ENGINE_LIB=1 \
  "$bundle" release >"$tmp/bundle.log" 2>&1 || grep -q 'was not staged' "$tmp/bundle.log" ||
  ! grep -q 'run Scripts/build-engine-lib.sh' "$tmp/bundle.log"; then
  echo "test-linux-bundle.sh: bundle-app.sh release refused a payload staged from this source" >&2
  tail -n 5 "$tmp/bundle.log" >&2
  exit 1
fi
printf 'engine two\n' >"$tree/engine/source.zig"
refused_for 'was not staged from this source tree' 'took a payload staged before the engine changed' \
  RAVINE_LINUX_BUNDLE_DIR="$stamped" release

# The programs say the version of engine/build.zig.zon, by which a server is found to be older than
# this Mac: a release of any other version, asked for or in Info.plist, is refused before it is
# built, and so is one that a tag gives to another commit.
sed -i.bak 's/^ *\.version = .*/    .version = "3.1.0",/' "$tree/engine/build.zig.zon"
refused_for 'raise .version' 'took programs of another version than --version' RAVINE_VERSION=3.2.0 release
refused_for 'raise .version' 'took programs of another version than Info.plist' RAVINE_VERSION= release
sed -i.bak '/<key>CFBundleShortVersionString<\/key>/{n;s/<string>[^<]*</<string>3.1.0</;}' "$tree/app/Resources/Info.plist"
rm "$tree/engine/build.zig.zon.bak" "$tree/app/Resources/Info.plist.bak"
for asked in '' 3.1.0; do
  refused_for 'missing Linux x86_64 server bundle directory' "refused its programs' own version" \
    RAVINE_VERSION="$asked" \
    RAVINE_LINUX_BUNDLE_DIR="$tmp/does-not-exist" release
done
tree_commit() { git -C "$tree" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m "$1"; }
tree_commit one
git -C "$tree" -c tag.gpgsign=false tag v3.1.0
refused_for 'missing Linux x86_64 server bundle directory' 'refused the commit its version is tagged at' \
  RAVINE_VERSION=3.1.0 \
  RAVINE_LINUX_BUNDLE_DIR="$tmp/does-not-exist" release
tree_commit two
refused_for 'was released from another commit' 'took the version of an earlier release' \
  RAVINE_VERSION=3.1.0 release
git -C "$tree" tag -d v3.1.0 >/dev/null

# release-dmg.sh --skip-build packages the bundle as it is: a version or build number asked for
# that is not the bundle's is refused, and verify_hardened_bundle enforces all core macOS binaries,
# VM runtime assets, and forbidden entitlements. Signing and the disk image are faked, so nothing
# is signed; reading Info.plist takes a Mac.
if [[ -x /usr/libexec/PlistBuddy ]]; then
  app_bundle="$tree/app/.build/Ravine.app"
  mkdir -p \
    "$app_bundle/Contents/MacOS" \
    "$app_bundle/Contents/Helpers/RavineEngine.app/Contents/MacOS" \
    "$app_bundle/Contents/Frameworks" \
    "$app_bundle/Contents/Resources" \
    "$tmp/signers"
  cp -R "$valid" "$app_bundle/Contents/Resources/linux_x86_64"
  chmod 0644 "$app_bundle/Contents/Resources/linux_x86_64/"*
  printf '<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleShortVersionString</key><string>0.1.0</string><key>CFBundleVersion</key><string>7</string><key>RavineConfiguration</key><string>release</string></dict></plist>\n' \
    >"$app_bundle/Contents/Info.plist"
  programs_of() { printf '#!/bin/sh\necho "ravine %s, protocol 10"\n' "$1" >"$app_bundle/Contents/Helpers/ravine"; }
  programs_of 0.1.0
  for exec_bin in \
    "$app_bundle/Contents/MacOS/Ravine" \
    "$app_bundle/Contents/MacOS/ravine-helper" \
    "$app_bundle/Contents/MacOS/gvproxy" \
    "$app_bundle/Contents/Helpers/ravine" \
    "$app_bundle/Contents/Helpers/RavineEngine.app/Contents/MacOS/ravine-engine"; do
    [[ -f "$exec_bin" ]] || printf '#!/bin/sh\nexit 0\n' >"$exec_bin"
    chmod +x "$exec_bin"
  done
  printf 'x' >"$app_bundle/Contents/Helpers/RavineEngine.app/Contents/embedded.provisionprofile"
  printf 'x' >"$app_bundle/Contents/Frameworks/libkrun.dylib"
  printf 'x' >"$app_bundle/Contents/Resources/Image"
  # Asked about a program, it says what the hardened runtime, a timestamp and the entitlements say.
  cat >"$tmp/signers/codesign" <<'SH'
#!/bin/sh
if [ "$1" = -dvv ]; then
  printf "flags=0x10000(runtime)\nTimestamp=now\n"
  exit 0
fi
if [ "$1" = -d ]; then
  if [ -n "${FAKE_CODESIGN_D_FAIL:-}" ]; then
    exit 1
  fi
  printf '%s\n' "com.apple.security.hypervisor keychain-access-groups com.apple.application-identifier ${FAKE_EXTRA_ENTITLEMENT:-}"
  exit 0
fi
exit 0
SH
  printf '#!/bin/sh\nexit 0\n' >"$tmp/signers/security"
  printf '#!/bin/sh\nfor last; do :; done\nprintf dmg >"$last"\n' >"$tmp/signers/hdiutil"
  chmod +x "$tmp/signers/"*
  release() {
    PATH="$tmp/signers:$PATH" "$tree/app/Scripts/release-dmg.sh" \
      --skip-build --skip-notarize --identity fake --out "$tmp/release.dmg" "$@" >"$tmp/release.log" 2>&1
  }
  release --version 0.1.0 --build-number 7 ||
    { echo "test-linux-bundle.sh: release-dmg.sh refused the bundle's own version" >&2; cat "$tmp/release.log" >&2; exit 1; }
  # Planted faults (F-02): missing any required core binary or VM runtime asset fails verification.
  for req_rel in \
    Contents/MacOS/Ravine \
    Contents/MacOS/ravine-helper \
    Contents/MacOS/gvproxy \
    Contents/Helpers/ravine \
    Contents/Helpers/RavineEngine.app/Contents/MacOS/ravine-engine \
    Contents/Frameworks/libkrun.dylib \
    Contents/Resources/Image; do
    rm -f "$tmp/release.dmg"
    mv "$app_bundle/$req_rel" "$tmp/stashed-asset"
    if release || [[ -e "$tmp/release.dmg" ]] || ! grep -q 'bundle is missing required' "$tmp/release.log"; then
      echo "test-linux-bundle.sh: release-dmg.sh packaged a bundle missing $req_rel" >&2
      cat "$tmp/release.log" >&2
      exit 1
    fi
    mv "$tmp/stashed-asset" "$app_bundle/$req_rel"
  done
  # Planted faults (F-02): codesign -d failure and newly blocked forbidden entitlements fail verification.
  rm -f "$tmp/release.dmg"
  if FAKE_CODESIGN_D_FAIL=1 release || [[ -e "$tmp/release.dmg" ]] || ! grep -q 'failed to inspect entitlements' "$tmp/release.log"; then
    echo "test-linux-bundle.sh: verify_hardened_bundle swallowed codesign -d --entitlements failure" >&2
    exit 1
  fi
  for bad_ent in \
    com.apple.security.cs.disable-executable-page-protection \
    com.apple.security.cs.allow-unsigned-executable-memory \
    com.apple.security.cs.debugger; do
    rm -f "$tmp/release.dmg"
    if FAKE_EXTRA_ENTITLEMENT="$bad_ent" release || [[ -e "$tmp/release.dmg" ]] || ! grep -q "forbidden entitlement $bad_ent" "$tmp/release.log"; then
      echo "test-linux-bundle.sh: verify_hardened_bundle accepted forbidden entitlement $bad_ent" >&2
      exit 1
    fi
  done
  # Planted fault (F-02): write_engine_entitlements refuses invalid Team ID / XML injection.
  for bad_team in '' 'short' 'lowercase1' 'BAD</string><key>x</key><string>'; do
    if bash -c 'source "$1"; write_engine_entitlements "$2" "$3" "$4"' _ \
      "$tree/app/Scripts/signing-common.sh" "$bad_team" "${bad_team}.com.amontlabs.ravine.engine" "$tmp/bad-ent.plist" 2>/dev/null; then
      echo "test-linux-bundle.sh: write_engine_entitlements accepted invalid team_id: $bad_team" >&2
      exit 1
    fi
  done
  bash -c 'source "$1"; write_engine_entitlements "AB12CD34EF" "AB12CD34EF.com.amontlabs.ravine.engine" "$2"' _ \
    "$tree/app/Scripts/signing-common.sh" "$tmp/good-ent.plist" ||
    { echo "test-linux-bundle.sh: write_engine_entitlements refused valid team_id" >&2; exit 1; }
  # A debug bundle may hold a base disk and the key that signs in to it: neither is released.
  for extra in disk.raw id_ed25519; do
    rm -f "$tmp/release.dmg"
    printf 'x' >"$app_bundle/Contents/Resources/$extra"
    if release || [[ -e "$tmp/release.dmg" ]]; then
      echo "test-linux-bundle.sh: release-dmg.sh packaged a bundle that holds $extra" >&2
      exit 1
    fi
    rm "$app_bundle/Contents/Resources/$extra"
  done
  # Its programs must say its version: a server is updated by what they say. 0.1.0-rc.1 begins alike.
  for programs in 0.0.0 0.1.0-rc.1; do
    rm -f "$tmp/release.dmg"
    programs_of "$programs"
    if release || [[ -e "$tmp/release.dmg" ]] || ! grep -q 'raise .version' "$tmp/release.log"; then
      echo "test-linux-bundle.sh: release-dmg.sh packaged version 0.1.0 with programs that say $programs" >&2
      exit 1
    fi
  done
  programs_of 0.1.0
  for asked in '--version 0.2.0' '--build-number 8'; do
    rm -f "$tmp/release.dmg"
    # shellcheck disable=SC2086
    if release $asked || [[ -e "$tmp/release.dmg" ]]; then
      echo "test-linux-bundle.sh: release-dmg.sh --skip-build packaged a bundle without the $asked asked for" >&2
      exit 1
    fi
  done

  # A bundle says which configuration bundle-app.sh made it with, and only one made for a release is
  # packaged: the guards on the runtime and the payload are a release's, and a debug bundle passed
  # none. The programs, the app and its resources are stand-ins, signed by the fake above.
  mkdir -p "$tree/app/.zig-out/bin" "$tree/app/.zig-out/lib" "$tmp/swift/Ravine_RavineAppUI.bundle" "$tree/engine/entitlements"
  printf '#!/bin/sh\necho "ravine 3.1.0, protocol 10"\n' >"$tree/app/.zig-out/bin/ravine"
  for f in "$tree/app/.zig-out/bin/ravine-engine" "$tree/app/.zig-out/bin/ravine-helper" "$tree/app/.zig-out/lib/libravine_client.a" "$tmp/swift/RavineApp"; do
    printf '%s' "${f##*/}" >"$f"
  done
  chmod +x "$tree/app/.zig-out/bin/"* "$tmp/swift/RavineApp"
  printf 'x' >"$tree/app/Resources/AppIcon.icns"
  cp "$here/../Resources/RavineEngine-Info.plist" "$tree/app/Resources/"
  printf '#!/bin/sh\nexit 0\n' >"$tmp/signers/install_name_tool"
  chmod +x "$tmp/signers/install_name_tool"
  "$tree/app/Scripts/stage-linux-server.sh" --source-hash >"$stamped/.source"
  for config in debug release; do
    rm -f "$tmp/release.dmg"
    PATH="$tmp/signers:$PATH" RAVINE_SIGN_IDENTITY=- RAVINE_SKIP_ENGINE_LIB=1 RAVINE_SKIP_SWIFT_BUILD=1 \
      RAVINE_SWIFT_BIN_DIR="$tmp/swift" RAVINE_LINUX_BUNDLE_DIR="$stamped" \
      "$bundle" "$config" >"$tmp/bundle.log" 2>&1 ||
      { echo "test-linux-bundle.sh: bundle-app.sh $config made no bundle of stand-ins" >&2; tail -n 5 "$tmp/bundle.log" >&2; exit 1; }
    # A real Developer ID bundle holds its provisioning profile; one signed ad hoc has none.
    printf 'x' >"$app_bundle/Contents/Helpers/RavineEngine.app/Contents/embedded.provisionprofile"
    made=0
    release && [[ -e "$tmp/release.dmg" ]] && made=1
    if [[ "$config" == release && "$made" == 0 ]]; then
      echo "test-linux-bundle.sh: release-dmg.sh --skip-build refused a release bundle" >&2
      tail -n 5 "$tmp/release.log" >&2
      exit 1
    elif [[ "$config" == debug && "$made" == 1 ]] || { [[ "$config" == debug ]] && ! grep -q 'debug bundle' "$tmp/release.log"; }; then
      echo "test-linux-bundle.sh: release-dmg.sh --skip-build packaged a debug bundle" >&2
      tail -n 5 "$tmp/release.log" >&2
      exit 1
    fi
  done

  # Planted fault (F-11): debug build with a stale .source hash must NOT bundle Contents/Resources/linux_x86_64.
  printf 'stale-hash\n' >"$stamped/.source"
  PATH="$tmp/signers:$PATH" RAVINE_SIGN_IDENTITY=- RAVINE_SKIP_ENGINE_LIB=1 RAVINE_SKIP_SWIFT_BUILD=1 \
    RAVINE_SWIFT_BIN_DIR="$tmp/swift" RAVINE_LINUX_BUNDLE_DIR="$stamped" \
    "$bundle" debug >"$tmp/bundle-stale-debug.log" 2>&1 ||
    { echo "test-linux-bundle.sh: bundle-app.sh debug failed on stale Linux server bundle" >&2; cat "$tmp/bundle-stale-debug.log" >&2; exit 1; }
  if [[ -e "$app_bundle/Contents/Resources/linux_x86_64" ]]; then
    echo "test-linux-bundle.sh: bundle-app.sh debug bundled stale linux_x86_64 despite .source mismatch" >&2
    exit 1
  fi
  "$tree/app/Scripts/stage-linux-server.sh" --source-hash >"$stamped/.source"
fi

# 9. A build of the static boundary libraries that stops part way leaves no folder behind. The
# download, the hash and the unpacking are faked, so it needs no network and compiles nothing.
fakes="$tmp/fakes"
mkdir -p "$fakes" "$tmp/scratch" "$tmp/deps"
cat >"$fakes/curl" <<'SH'
#!/bin/sh
while [ $# -gt 0 ]; do [ "$1" = -o ] && { printf 'x' >"$2"; exit 0; }; shift; done
exit 1
SH
cat >"$fakes/sha256sum" <<SH
#!/bin/sh
[ \$# -gt 0 ] || { cat >/dev/null; printf '%064d  -\n' 0; exit 0; }
case "\${1##*/}" in
  openssl-*) name=OPENSSL ;;
  zstd-*) name=ZSTD ;;
  brotli-*) name=BROTLI ;;
  *) name=ZLIB ;;
esac
sed -n "s/^\${name}_SHA256=\"\(.*\)\"\$/\1  x/p" "$stage"
SH
printf '#!/bin/sh\nexit 1\n' >"$fakes/tar"
printf '#!/bin/sh\necho 0.0.0\n' >"$fakes/zig"
chmod +x "$fakes/curl" "$fakes/sha256sum" "$fakes/tar" "$fakes/zig"
if PATH="$fakes:$PATH" TMPDIR="$tmp/scratch" ZIG="$fakes/zig" RAVINE_LINUX_DEPS_CACHE="$tmp/deps" \
  "$stage" --bins-only --out "$tmp/deps-out" >"$tmp/deps.log" 2>&1; then
  echo "test-linux-bundle.sh: a library build whose sources do not unpack succeeded" >&2
  exit 1
fi
grep -q 'building static zlib' "$tmp/deps.log" || { cat "$tmp/deps.log" >&2; exit 1; }
left="$(find "$tmp/scratch" "$tmp/deps" -mindepth 1 -maxdepth 1 ! -name tarballs)"
if [[ -n "$left" ]]; then
  echo "test-linux-bundle.sh: a failed library build left: $left" >&2
  exit 1
fi

# 10. Staging into a folder that holds other files is refused before anything is built.
mkdir -p "$tmp/mine"
printf 'keep' >"$tmp/mine/notes.txt"
if ZIG="$fakes/zig" "$stage" --bins-only --out "$tmp/mine" >"$tmp/mine.log" 2>&1 ||
  ! grep -q 'holds notes.txt' "$tmp/mine.log"; then
  echo "test-linux-bundle.sh: staging did not refuse a folder that holds other files" >&2
  cat "$tmp/mine.log" >&2
  exit 1
fi

# 11. bundle-app.sh release refuses a libkrun that vm/stage.sh --local-libkrun staged, and takes the
# pinned one: it then stops at the missing Linux server bundle.
for source in local pinned; do
  restore_mac_vm
  if [[ "$source" == "local" ]]; then
    sed -i.bak 's/"libkrun_source": "pinned"/"libkrun_source": "local"/' "$tree/app/.vm-out/MANIFEST.json"
    rm -f "$tree/app/.vm-out/MANIFEST.json.bak"
  fi
  if RAVINE_LINUX_BUNDLE_DIR="$tmp/does-not-exist" \
     "$bundle" release >/dev/null 2>"$tmp/err-$source"; then
    echo "test-linux-bundle.sh: bundle-app.sh release succeeded with a $source libkrun and no Linux bundle" >&2
    exit 1
  fi
done
if ! grep -Fq 'is a local libkrun build' "$tmp/err-local"; then
  echo "test-linux-bundle.sh: bundle-app.sh release did not refuse a local libkrun" >&2
  cat "$tmp/err-local" >&2
  exit 1
fi
if ! grep -Fq 'missing Linux x86_64 server bundle' "$tmp/err-pinned"; then
  echo "test-linux-bundle.sh: bundle-app.sh release refused a pinned libkrun" >&2
  cat "$tmp/err-pinned" >&2
  exit 1
fi
restore_mac_vm

# The whole of a staging with nothing compiled: sources that hold one or two files each, a `zig cc`
# that notes what it was given, a `zig ar` that lists its objects in the library, and a `zig build`
# that installs the valid programs of above. `zig cc` fails once on the file $tmp/fail-once names.
whole="$tmp/whole"
mkdir -p "$whole"
cp "$fakes/curl" "$whole/"
# What is no pinned archive is hashed for real, so that the payload's mark is the one a release reads.
real_sum="$(command -v sha256sum || echo "shasum -a 256")"
cat >"$whole/sha256sum" <<SH
#!/bin/sh
case "\$1" in */tarballs/*) exec "$fakes/sha256sum" "\$1" ;; esac
exec $real_sum "\$@"
SH
cat >"$whole/tar" <<'SH'
#!/bin/sh
into="$2"; name="${4##*/}"; name="${name%.tar.gz}"; mkdir -p "$into/$name"; cd "$into/$name" || exit 1
case "$name" in
  zlib-*) printf '#!/bin/sh\n' >configure; echo h >zlib.h; echo h >zconf.h ;;
  brotli-*) mkdir -p c/common c/dec c/enc c/include/brotli
    for f in common/a dec/b enc/c; do echo "$f" >"c/$f.c"; done; echo h >c/include/brotli/decode.h ;;
  zstd-*) mkdir -p lib/common lib/decompress lib/compress
    for f in common/one decompress/two compress/three; do echo "$f" >"lib/$f.c"; done
    for f in zstd zstd_errors zdict; do echo h >"lib/$f.h"; done ;;
  *) printf '#!/bin/sh\nfor a; do case "$a" in --prefix=*) echo "${a#--prefix=}" >prefix ;; esac; done\n' >Configure ;;
esac
for f in configure Configure; do [ ! -f "$f" ] || chmod +x "$f"; done
SH
cat >"$whole/make" <<'SH'
#!/bin/sh
case "$*" in
  *libz.a) echo z >libz.a ;;
  install_dev) prefix="$(cat prefix)"; mkdir -p "$prefix/include/openssl"
    for f in include/openssl/ssl.h lib/libssl.a lib/libcrypto.a; do echo o >"$prefix/$f"; done ;;
esac
SH
cat >"$whole/zig" <<SH
#!/bin/sh
case "\$1" in
  version) echo 0.0.0 ;;
  cc) while [ \$# -gt 0 ]; do case "\$1" in -c) src="\$2" ;; -o) out="\$2" ;; esac; shift; done
    if [ -s "$tmp/fail-once" ] && [ "\${src##*/}" = "\$(cat "$tmp/fail-once")" ]; then
      rm "$tmp/fail-once"; echo "error: No space left on device" >&2; exit 1
    fi
    echo "\$src" >"\$out" ;;
  ar) shift 2; lib="\$1"; shift; for o; do echo "\${o##*/}"; done >"\$lib" ;;
  build) for prefix; do :; done; mkdir -p "\$prefix/bin"
    for b in ravine ravine-engine ravine-helper; do cp "$valid/\$b" "\$prefix/bin/"; done ;;
esac
SH
chmod +x "$whole/"*
staging() {
  PATH="$whole:$PATH" ZIG="$whole/zig" RAVINE_LINUX_DEPS_CACHE="$tmp/whole-deps" \
    "$tree/app/Scripts/stage-linux-server.sh" "$@" >"$tmp/staging.log" 2>&1
}

# 12. One compile that fails ends the build of the libraries, and nothing of it is kept: the next
# staging builds them whole.
echo two.c >"$tmp/fail-once"
if staging --bins-only --out "$tmp/first"; then
  echo "test-linux-bundle.sh: staging went on after a compile that failed" >&2
  exit 1
fi
if [[ -e "$tmp/fail-once" ]] || [[ -n "$(find "$tmp/whole-deps" -name 'prefix-*')" ]]; then
  echo "test-linux-bundle.sh: the libraries of a compile that failed were kept, or none failed" >&2
  tail -n 5 "$tmp/staging.log" >&2
  exit 1
fi
staging --bins-only --out "$tmp/first" || { tail -n 5 "$tmp/staging.log" >&2; exit 1; }
if [[ "$(cat "$tmp/whole-deps"/prefix-*/lib/libzstd.a)" != $'1_one.o\n2_two.o\n3_three.o' ]]; then
  echo "test-linux-bundle.sh: libzstd.a was built without one of its files" >&2
  exit 1
fi

# 13. Only what a release ships is marked as staged from this source: programs built safe, with a VM
# runtime of this vm/ tree. Without the mark a release refuses the payload.
runtime="$tmp/runtime"
mkdir -p "$runtime" "$tmp/runtime-in"
cp "$valid/libkrun.so" "$valid/gvproxy" "$valid/vmlinux" "$tmp/runtime-in/"
chmod +x "$tmp/runtime-in/gvproxy"
echo config >"$tmp/runtime-in/config"
"$tree/vm/stage.sh" --target linux-x86_64 --package "$tmp/runtime-in" "$tmp/runtime-release" >/dev/null
tar -C "$runtime" -xJf "$tmp/runtime-release/"*.tar.xz
old_runtime="$tmp/old-runtime"
cp -R "$runtime" "$old_runtime"
sed -i.bak 's/"vm_tree_hash": "[0-9a-f]*"/"vm_tree_hash": "0123456789abcdef"/' "$old_runtime/MANIFEST.json"
# marked OPTIONS...: whether the payload staged with OPTIONS bears the mark of this source.
marked() {
  staging --out "$tmp/payload" "$@" || { echo "test-linux-bundle.sh: staging failed: $*" >&2; tail -n 5 "$tmp/staging.log" >&2; exit 1; }
  [[ "$(cat "$tmp/payload/.source" 2>/dev/null)" == "$("$tree/app/Scripts/stage-linux-server.sh" --source-hash)" ]]
}
marked --runtime-dir "$runtime" ||
  { echo "test-linux-bundle.sh: a payload a release ships was not marked" >&2; exit 1; }
if marked --runtime-dir "$runtime" --optimize debug; then
  echo "test-linux-bundle.sh: a payload of debug programs was marked as one a release ships" >&2
  exit 1
fi
if marked --runtime-dir "$old_runtime"; then
  echo "test-linux-bundle.sh: a payload with a VM runtime of another tree was marked as one of this source" >&2
  exit 1
fi

# 14. launch-traced.sh refuses nested symbolic links anywhere inside --data (F-13).
if [[ -x "$here/launch-traced.sh" ]]; then
  nested_data="$tmp/nested-data"
  mkdir -p "$nested_data/computers/vm1"
  ln -s /tmp "$nested_data/computers/vm1/escape"
  if "$here/launch-traced.sh" --data "$nested_data" >"$tmp/launch.out" 2>"$tmp/launch.err" ||
    ! grep -Fq 'holds a symbolic link at computers/vm1/escape' "$tmp/launch.err"; then
    echo "test-linux-bundle.sh: launch-traced.sh did not refuse nested symlink inside --data" >&2
    cat "$tmp/launch.err" >&2
    exit 1
  fi
fi

echo "test-linux-bundle.sh: all checks passed"
