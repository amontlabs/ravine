#!/usr/bin/env bash
# Stages the complete Linux x86_64 server payload into app/.linux-x86_64-out/ so
# app/Scripts/bundle-app.sh seals all six files into Ravine.app/Contents/Resources/linux_x86_64/:
#
#   Programs (cross-compiled from engine/ for x86_64-linux-gnu.2.35 with static boundary libs):
#     ravine, ravine-engine, ravine-helper
#   VM runtime (staged via vm/stage.sh --target linux-x86_64):
#     libkrun.so, gvproxy, vmlinux
#
# Usage:
#   app/Scripts/stage-linux-server.sh [options]
#
# Options:
#   --out DIR              Output directory (default: app/.linux-x86_64-out)
#   --runtime-dir DIR      Use pre-staged Linux x86_64 VM runtime dir instead of running vm/stage.sh
#   --optimize safe|debug  Zig optimize mode (default: safe; fast/small refused)
#   --bins-only            Build and verify only ravine, ravine-engine and ravine-helper into --out
#                          A payload of debug programs, of a runtime dir of another vm/ tree or of the
#                          programs alone bears no .source, and a release refuses it
#   --check                Verify --out holds all six valid Linux x86_64 ELF files
#   --source-hash          Print the hash of what a staging is built from, which --out keeps in
#                          .source for bundle-app.sh to compare
#   -h, --help             Show usage
#
# Environment overrides:
#   ZIG                       Zig 0.17.1 executable (default: zig on PATH)
#   RAVINE_LINUX_DEPS_CACHE   Cache dir for pinned Linux static C libs (default: ~/.cache/ravine/linux-x86_64-boundary)
#   RAVINE_LINUX_VM_OUT       Default staged Linux VM runtime dir (default: vm/.out/linux-x86_64)
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
app="$(cd "$here/.." && pwd)"
repo="$(cd "$app/.." && pwd)"
engine="$repo/engine"

linux_target="x86_64-linux-gnu.2.35"

# Pinned upstream source archives for static Linux x86_64 network-boundary C libraries.
# Every archive is verified against its SHA-256 before extraction.
OPENSSL_VERSION="3.6.5"
OPENSSL_ARCHIVE="openssl-${OPENSSL_VERSION}.tar.gz"
OPENSSL_URL="https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VERSION}/${OPENSSL_ARCHIVE}"
OPENSSL_SHA256="a2157c2830efdec3788939b00c9b0638306d3f0bbb76dc4832ee503bb397df98"

ZSTD_VERSION="1.6.0"
ZSTD_ARCHIVE="zstd-${ZSTD_VERSION}.tar.gz"
ZSTD_URL="https://github.com/meta/zstd/releases/download/v${ZSTD_VERSION}/${ZSTD_ARCHIVE}"
ZSTD_SHA256="2ba599ae2a257976278e7e71e998433a387bfd18aa7b78678229fd5d84f5e9b8"

BROTLI_VERSION="1.2.0"
BROTLI_ARCHIVE="brotli-${BROTLI_VERSION}.tar.gz"
BROTLI_URL="https://github.com/google/brotli/archive/refs/tags/v${BROTLI_VERSION}.tar.gz"
BROTLI_SHA256="816c96e8e8f193b40151dad7e8ff37b1221d019dbcb9c35cd3fadbfe6477dfec"

ZLIB_VERSION="1.4"
ZLIB_ARCHIVE="zlib-${ZLIB_VERSION}.tar.gz"
ZLIB_URL="https://github.com/madler/zlib/releases/download/v${ZLIB_VERSION}/${ZLIB_ARCHIVE}"
ZLIB_SHA256="02dd159783677a749c04adbdd02b55b8a2bcc7e054f51b76b549199a916ad584"

DEPS_RECIPE_VERSION="1"

cleanup_paths=()
cleanup_all() {
  local p
  for p in "${cleanup_paths[@]+${cleanup_paths[@]}}"; do
    [[ -n "$p" ]] && rm -rf "$p"
  done
}
trap cleanup_all EXIT

usage() {
  cat >&2 <<'EOF'
usage:
  app/Scripts/stage-linux-server.sh [--out DIR] [--runtime-dir DIR] [--optimize safe|debug]
  app/Scripts/stage-linux-server.sh --bins-only [--out DIR] [--optimize safe|debug]
  app/Scripts/stage-linux-server.sh --check [--out DIR]
  app/Scripts/stage-linux-server.sh --source-hash
EOF
  exit 64
}

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

sha256_stdin() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print $1}'
  else
    shasum -a 256 | awk '{print $1}'
  fi
}

ncpu() {
  if command -v sysctl >/dev/null 2>&1 && sysctl -n hw.ncpu >/dev/null 2>&1; then
    sysctl -n hw.ncpu
  elif command -v nproc >/dev/null 2>&1; then
    nproc
  else
    echo 4
  fi
}

# The hash of everything a staged payload is built from: the engine and its extensions, the
# guest's setup script, this script and the VM runtime's own tree hash. A payload that does not
# carry it was built from another source.
source_hash() {
  local sum=(sha256sum)
  command -v sha256sum >/dev/null 2>&1 || sum=(shasum -a 256)
  (
    cd "$repo"
    {
      git ls-files -co --exclude-standard -- engine extensions vm/image/guest-setup.sh \
        app/Scripts/stage-linux-server.sh | LC_ALL=C sort |
        while IFS= read -r f; do [[ ! -f "$f" ]] || printf '%s\0' "$f"; done |
        xargs -0 "${sum[@]}"
      vm/stage.sh --print-hash
    } | sha256_stdin
  )
}

atomic_replace_dir() {
  local staged="$1"
  local dest="$2"
  local parent backup_dir backup
  parent="$(dirname "$dest")"
  mkdir -p "$parent"
  backup_dir="$(mktemp -d "$parent/.linux-x86_64-out.old.XXXXXX")"
  backup="$backup_dir/prev"
  if [[ -e "$dest" ]]; then
    mv "$dest" "$backup"
  fi
  if mv "$staged" "$dest"; then
    rm -rf "$backup_dir"
  else
    if [[ -e "$backup" ]]; then
      mv "$backup" "$dest" || true
    fi
    rm -rf "$backup_dir"
    return 1
  fi
}

fetch_verified_archive() {
  local cache_dir="$1"
  local archive="$2"
  local url="$3"
  local expected="$4"
  local dest="$cache_dir/$archive"
  local part actual

  mkdir -p "$cache_dir"
  if [[ -f "$dest" ]]; then
    actual="$(sha256_file "$dest")"
    if [[ "$actual" == "$expected" ]]; then
      return 0
    fi
    rm -f "$dest"
  fi

  part="$cache_dir/$archive.part.$$"
  cleanup_paths+=("$part")
  echo "stage-linux-server.sh: downloading $url" >&2
  curl -fsSL --retry 3 "$url" -o "$part"
  actual="$(sha256_file "$part")"
  if [[ "$actual" != "$expected" ]]; then
    echo "stage-linux-server.sh: SHA-256 mismatch for $archive (expected $expected, got $actual)" >&2
    exit 1
  fi
  mv "$part" "$dest"
}

verify_deps_prefix() {
  local prefix="$1"
  [[ -f "$prefix/READY" ]] || return 1
  local f
  for f in \
    include/openssl/ssl.h \
    include/zstd.h \
    include/brotli/decode.h \
    include/zlib.h \
    lib/libssl.a \
    lib/libcrypto.a \
    lib/libzstd.a \
    lib/libbrotlidec.a \
    lib/libbrotlienc.a \
    lib/libbrotlicommon.a \
    lib/libz.a; do
    [[ -s "$prefix/$f" ]] || return 1
  done
  return 0
}

ensure_linux_boundary_deps() {
  local zig_bin="$1"
  local zig_ver cache_root key prefix tar_cache work tmp_prefix wrap_dir jobs

  # Runs in a command substitution, a subshell in which bash turns `set -e` off, and which the
  # script's own trap does not reach: the first step that fails ends it, so that a library with a
  # file missing is never kept, and what it makes is removed by a trap of its own.
  set -e
  cleanup_paths=()
  trap cleanup_all EXIT

  zig_ver="$("$zig_bin" version)"
  cache_root="${RAVINE_LINUX_DEPS_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/ravine/linux-x86_64-boundary}"
  key="$(printf '%s\n' \
    "$DEPS_RECIPE_VERSION" \
    "$linux_target" \
    "$zig_ver" \
    "$OPENSSL_SHA256" \
    "$ZSTD_SHA256" \
    "$BROTLI_SHA256" \
    "$ZLIB_SHA256" | sha256_stdin | cut -c1-16)"
  prefix="$cache_root/prefix-$key"

  if verify_deps_prefix "$prefix"; then
    printf '%s\n' "$prefix"
    return 0
  fi

  tar_cache="$cache_root/tarballs"
  fetch_verified_archive "$tar_cache" "$ZLIB_ARCHIVE" "$ZLIB_URL" "$ZLIB_SHA256"
  fetch_verified_archive "$tar_cache" "$BROTLI_ARCHIVE" "$BROTLI_URL" "$BROTLI_SHA256"
  fetch_verified_archive "$tar_cache" "$ZSTD_ARCHIVE" "$ZSTD_URL" "$ZSTD_SHA256"
  fetch_verified_archive "$tar_cache" "$OPENSSL_ARCHIVE" "$OPENSSL_URL" "$OPENSSL_SHA256"

  mkdir -p "$cache_root"
  work="$(mktemp -d "${TMPDIR:-/tmp}/ravine-linux-deps.XXXXXX")"
  tmp_prefix="$(mktemp -d "$cache_root/.prefix-$key.XXXXXX")"
  cleanup_paths+=("$work" "$tmp_prefix")
  mkdir -p "$tmp_prefix/include" "$tmp_prefix/lib"

  wrap_dir="$work/bin"
  mkdir -p "$wrap_dir"
  cat >"$wrap_dir/cc" <<EOF
#!/usr/bin/env bash
exec "$zig_bin" cc -target "$linux_target" "\$@"
EOF
  cat >"$wrap_dir/ar" <<EOF
#!/usr/bin/env bash
exec "$zig_bin" ar "\$@"
EOF
  cat >"$wrap_dir/ranlib" <<EOF
#!/usr/bin/env bash
exec "$zig_bin" ranlib "\$@"
EOF
  chmod 0755 "$wrap_dir/cc" "$wrap_dir/ar" "$wrap_dir/ranlib"

  jobs="$(ncpu)"

  # 1. zlib (static libz.a)
  echo "stage-linux-server.sh: building static zlib $ZLIB_VERSION ($linux_target)..." >&2
  tar -C "$work" -xzf "$tar_cache/$ZLIB_ARCHIVE"
  (
    cd "$work/zlib-$ZLIB_VERSION"
    CC="$wrap_dir/cc" AR="$wrap_dir/ar" RANLIB="$wrap_dir/ranlib" \
      CFLAGS="-O2 -fPIC" CHOST="x86_64-linux-gnu" \
      ./configure --prefix="$tmp_prefix" --static >/dev/null
    make -j"$jobs" libz.a >/dev/null
    cp libz.a "$tmp_prefix/lib/libz.a"
    cp zlib.h zconf.h "$tmp_prefix/include/"
  )

  # 2. brotli (static libbrotlicommon.a, libbrotlidec.a, libbrotlienc.a)
  echo "stage-linux-server.sh: building static brotli $BROTLI_VERSION ($linux_target)..." >&2
  tar -C "$work" -xzf "$tar_cache/$BROTLI_ARCHIVE"
  (
    cd "$work/brotli-$BROTLI_VERSION"
    mkdir -p "$work/obj/brotli-common" "$work/obj/brotli-dec" "$work/obj/brotli-enc"
    for src in c/common/*.c; do
      "$wrap_dir/cc" -O2 -fPIC -Ic/include -c "$src" -o "$work/obj/brotli-common/$(basename "$src" .c).o"
    done
    "$wrap_dir/ar" rcs "$tmp_prefix/lib/libbrotlicommon.a" "$work/obj/brotli-common/"*.o
    for src in c/dec/*.c; do
      "$wrap_dir/cc" -O2 -fPIC -Ic/include -c "$src" -o "$work/obj/brotli-dec/$(basename "$src" .c).o"
    done
    "$wrap_dir/ar" rcs "$tmp_prefix/lib/libbrotlidec.a" "$work/obj/brotli-dec/"*.o
    for src in c/enc/*.c; do
      "$wrap_dir/cc" -O2 -fPIC -Ic/include -c "$src" -o "$work/obj/brotli-enc/$(basename "$src" .c).o"
    done
    "$wrap_dir/ar" rcs "$tmp_prefix/lib/libbrotlienc.a" "$work/obj/brotli-enc/"*.o
    cp -R c/include/brotli "$tmp_prefix/include/brotli"
  )

  # 3. zstd (static libzstd.a)
  echo "stage-linux-server.sh: building static zstd $ZSTD_VERSION ($linux_target)..." >&2
  tar -C "$work" -xzf "$tar_cache/$ZSTD_ARCHIVE"
  (
    cd "$work/zstd-$ZSTD_VERSION"
    mkdir -p "$work/obj/zstd"
    idx=0
    for src in lib/common/*.c lib/decompress/*.c lib/compress/*.c; do
      idx=$((idx + 1))
      "$wrap_dir/cc" -O2 -fPIC -DZSTD_DISABLE_ASM -Ilib -Ilib/common -c "$src" \
        -o "$work/obj/zstd/${idx}_$(basename "$src" .c).o"
    done
    "$wrap_dir/ar" rcs "$tmp_prefix/lib/libzstd.a" "$work/obj/zstd/"*.o
    cp lib/zstd.h lib/zstd_errors.h lib/zdict.h "$tmp_prefix/include/"
  )

  # 4. OpenSSL (static libssl.a, libcrypto.a; no DSO/engine/apps/tests)
  echo "stage-linux-server.sh: building static OpenSSL $OPENSSL_VERSION ($linux_target)..." >&2
  tar -C "$work" -xzf "$tar_cache/$OPENSSL_ARCHIVE"
  (
    cd "$work/openssl-$OPENSSL_VERSION"
    openssl_log="$work/openssl.log"
    if ! (
      CC="$wrap_dir/cc" AR="$wrap_dir/ar" RANLIB="$wrap_dir/ranlib" \
        ./Configure linux-x86_64 no-shared no-tests no-apps no-docs no-dso no-engine \
        --prefix="$tmp_prefix" --libdir=lib &&
      make -j"$jobs" build_libs &&
      make install_dev
    ) >"$openssl_log" 2>&1; then
      tail -n 60 "$openssl_log" >&2
      exit 1
    fi
  )

  printf '%s\n' "$key" >"$tmp_prefix/READY"
  if ! verify_deps_prefix "$tmp_prefix"; then
    echo "stage-linux-server.sh: staged static boundary prefix is incomplete" >&2
    exit 1
  fi

  atomic_replace_dir "$tmp_prefix" "$prefix"
  echo "stage-linux-server.sh: cached static boundary deps in $prefix" >&2
  printf '%s\n' "$prefix"
}

# Validates ELF64 little-endian x86_64 header and DT_NEEDED shared library allowlist without
# requiring GNU readelf on macOS.
verify_elf_files() {
  local dir="$1"
  local bins_only="$2"
  python3 - "$dir" "$bins_only" <<'PY'
import os
import struct
import sys

root = sys.argv[1]
bins_only = sys.argv[2] == "1"

GLIBC_ONLY = {
    "libc.so.6",
    "libm.so.6",
    "libpthread.so.0",
    "libdl.so.2",
    "libresolv.so.2",
    "librt.so.1",
    "ld-linux-x86-64.so.2",
}
LIBKRUN_ALLOWED = GLIBC_ONLY | {"libgcc_s.so.1"}

def inspect_elf(path):
    with open(path, "rb") as f:
        data = f.read()
    if len(data) < 64 or data[:4] != b"\x7fELF":
        raise SystemExit(f"stage-linux-server.sh: {path} is not an ELF file")
    ei_class, ei_data = data[4], data[5]
    if ei_class != 2 or ei_data != 1:
        raise SystemExit(f"stage-linux-server.sh: {path} is not 64-bit little-endian ELF")
    e_type, e_machine = struct.unpack_from("<HH", data, 16)
    if e_machine != 62:
        raise SystemExit(f"stage-linux-server.sh: {path} machine is {e_machine}, expected x86_64 (62)")

    e_shoff = struct.unpack_from("<Q", data, 40)[0]
    e_shentsize, e_shnum = struct.unpack_from("<HH", data, 58)

    # The section table says which libraries the file links, and it ends the file: a file
    # without it, or cut short, is one whose libraries cannot be read.
    if not e_shoff or not e_shnum or e_shentsize < 64 or e_shoff + e_shnum * e_shentsize > len(data):
        raise SystemExit(f"stage-linux-server.sh: {path} has no whole section table: it is cut short or damaged")

    needed = []
    shdrs = []
    for i in range(e_shnum):
        off = e_shoff + i * e_shentsize
        sh_name, sh_type, sh_flags, sh_addr, sh_offset, sh_size, sh_link, sh_info, sh_addralign, sh_entsize = struct.unpack_from(
            "<IIQQQQIIQQ", data, off
        )
        shdrs.append((sh_type, sh_offset, sh_size, sh_link, sh_entsize))
    for sh_type, sh_offset, sh_size, sh_link, sh_entsize in shdrs:
        if sh_type == 6 and sh_link < len(shdrs):  # SHT_DYNAMIC
            _, str_off, str_size, _, _ = shdrs[sh_link]
            strtab = data[str_off : str_off + str_size]
            entsize = sh_entsize or 16
            pos = sh_offset
            end = sh_offset + sh_size
            while pos + 16 <= end and pos + 16 <= len(data):
                d_tag, d_val = struct.unpack_from("<qQ", data, pos)
                pos += entsize
                if d_tag == 0:
                    break
                if d_tag == 1:  # DT_NEEDED
                    nul = strtab.find(b"\x00", d_val)
                    if nul != -1:
                        needed.append(strtab[d_val:nul].decode("utf-8", "replace"))
    return e_type, needed

specs = [
    ("ravine", {2, 3}, GLIBC_ONLY),
    ("ravine-engine", {2, 3}, GLIBC_ONLY),
    ("ravine-helper", {2, 3}, GLIBC_ONLY),
]
if not bins_only:
    specs += [
        ("libkrun.so", {3}, LIBKRUN_ALLOWED),
        ("gvproxy", {2, 3}, set()),
        ("vmlinux", {2}, set()),
    ]

for name, allowed_types, allowed_needed in specs:
    path = os.path.join(root, name)
    if not os.path.isfile(path) or os.path.getsize(path) == 0:
        raise SystemExit(f"stage-linux-server.sh: missing or empty {path}")
    e_type, needed = inspect_elf(path)
    if e_type not in allowed_types:
        raise SystemExit(f"stage-linux-server.sh: {path} has ELF type {e_type}, expected one of {sorted(allowed_types)}")
    disallowed = [lib for lib in needed if lib not in allowed_needed]
    if disallowed:
        raise SystemExit(
            f"stage-linux-server.sh: {path} has disallowed dynamic dependencies: {', '.join(disallowed)} "
            f"(allowed: {', '.join(sorted(allowed_needed)) or 'none'})"
        )
PY
}

mode="stage"
out_dir="$app/.linux-x86_64-out"
runtime_dir=""
optimize="safe"
bins_only="0"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --out)
      [[ $# -ge 2 ]] || usage
      out_dir="$2"
      shift 2
      ;;
    --runtime-dir)
      [[ $# -ge 2 ]] || usage
      runtime_dir="$2"
      shift 2
      ;;
    --optimize)
      [[ $# -ge 2 ]] || usage
      optimize="$2"
      shift 2
      ;;
    --bins-only)
      bins_only="1"
      shift
      ;;
    --check)
      mode="check"
      shift
      ;;
    --source-hash)
      mode="source-hash"
      shift
      ;;
    -h | --help)
      usage
      ;;
    *)
      usage
      ;;
  esac
done

case "$optimize" in
  safe | debug) ;;
  *)
    echo "stage-linux-server.sh: engine optimize must be safe or debug, not $optimize" >&2
    exit 2
    ;;
esac

if [[ "$mode" == "source-hash" ]]; then
  source_hash
  exit 0
fi

if [[ "$mode" == "check" ]]; then
  verify_elf_files "$out_dir" "$bins_only"
  echo "stage-linux-server.sh: ok ($out_dir)"
  exit 0
fi

zig="${ZIG:-zig}"
if ! command -v "$zig" >/dev/null 2>&1; then
  echo "stage-linux-server.sh: zig not found (put zig 0.17.1 on PATH or set ZIG)" >&2
  exit 1
fi
zig_bin="$(command -v "$zig")"

# The directory is replaced whole, so one holding anything a staging did not put there is
# refused: `--out` naming a folder of one's own never empties it.
if [[ -e "$out_dir" ]]; then
  foreign="$(find "$out_dir/" -mindepth 1 -maxdepth 1 ! \( -type f \( \
    -name ravine -o -name ravine-engine -o -name ravine-helper -o -name libkrun.so -o \
    -name gvproxy -o -name vmlinux -o -name .source -o -name .DS_Store \) \) | sed -n 1p)"
  if [[ -n "$foreign" ]]; then
    echo "stage-linux-server.sh: $out_dir holds ${foreign##*/}, which staging did not put there: give a new or empty --out" >&2
    exit 1
  fi
fi

# Why the payload is not one a release ships, or nothing.
unshipped=""
if [[ "$bins_only" == "1" ]]; then
  unshipped="it holds the programs alone"
elif [[ "$optimize" != "safe" ]]; then
  unshipped="its programs are built $optimize"
fi

# 1. Stage or verify the Linux x86_64 VM runtime unless --bins-only was requested.
if [[ "$bins_only" == "0" ]]; then
  if [[ -n "$runtime_dir" ]]; then
    for f in libkrun.so gvproxy vmlinux; do
      if [[ ! -s "$runtime_dir/$f" ]]; then
        echo "stage-linux-server.sh: --runtime-dir $runtime_dir is missing $f" >&2
        exit 1
      fi
    done
    "$repo/vm/stage.sh" --target linux-x86_64 --check --out "$runtime_dir" ||
      unshipped="its VM runtime is not of this vm/ tree"
  else
    runtime_dir="${RAVINE_LINUX_VM_OUT:-$repo/vm/.out/linux-x86_64}"
    "$repo/vm/stage.sh" --target linux-x86_64 --out "$runtime_dir"
    "$repo/vm/stage.sh" --target linux-x86_64 --check --out "$runtime_dir"
  fi
fi

# What the payload is built from, read before building: a change made during the build leaves a
# payload that is staged again.
built_from="$(source_hash)"

# 2. Build (or reuse cached) static Linux x86_64 network-boundary C libraries.
deps_prefix="$(ensure_linux_boundary_deps "$zig_bin")"

# 3. Cross-compile ravine, ravine-engine and ravine-helper for x86_64-linux-gnu.2.35.
parent="$(dirname "$out_dir")"
mkdir -p "$parent"
zig_out="$(mktemp -d "${TMPDIR:-/tmp}/ravine-linux-zig.XXXXXX")"
stage_tmp="$(mktemp -d "$parent/.linux-x86_64-out.stage.XXXXXX")"
cleanup_paths+=("$zig_out" "$stage_tmp")

strip_flag="false"
if [[ "$optimize" == "safe" ]]; then
  strip_flag="true"
fi
echo "stage-linux-server.sh: cross-compiling ravine, ravine-engine and ravine-helper ($linux_target, $optimize, strip=$strip_flag)..." >&2
(
  cd "$engine"
  "$zig_bin" build server-bins \
    -Dtarget="$linux_target" \
    -Doptimize="$optimize" \
    -Dstrip="$strip_flag" \
    -Dboundary_prefix="$deps_prefix" \
    --prefix "$zig_out"
)

for bin in ravine ravine-engine ravine-helper; do
  if [[ ! -s "$zig_out/bin/$bin" ]]; then
    echo "stage-linux-server.sh: zig build did not produce bin/$bin" >&2
    exit 1
  fi
  cp "$zig_out/bin/$bin" "$stage_tmp/$bin"
  chmod 0644 "$stage_tmp/$bin"
done

if [[ "$bins_only" == "0" ]]; then
  for f in libkrun.so gvproxy vmlinux; do
    cp "$runtime_dir/$f" "$stage_tmp/$f"
    chmod 0644 "$stage_tmp/$f"
  done
fi

verify_elf_files "$stage_tmp" "$bins_only"
if [[ -z "$unshipped" ]]; then
  printf '%s\n' "$built_from" >"$stage_tmp/.source"
else
  echo "stage-linux-server.sh: note: a release refuses this payload: $unshipped" >&2
fi
atomic_replace_dir "$stage_tmp" "$out_dir"
echo "stage-linux-server.sh: staged $out_dir ($linux_target, $optimize)"
