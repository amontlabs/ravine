#!/usr/bin/env bash
# Stages Ravine's pinned VM runtime assets for one target into a directory (`--out DIR`):
#
#   darwin-arm64   `libkrun.dylib`, `gvproxy`, arm64 Linux `Image`     default `app/.vm-out/`
#   linux-x86_64   `libkrun.so`, `gvproxy`, x86_64 Linux `vmlinux`     default `vm/.out/linux-x86_64/`
#
# each with the kernel's `config` and `THIRD_PARTY_NOTICES.txt`. `--target` picks the target;
# without it, it is linux-x86_64 on x86_64 Linux and darwin-arm64 on every other machine.
#
# Usage:
#   vm/stage.sh [--out DIR]                      Download & verify matching prebuilt release archive
#   vm/stage.sh --check [--out DIR]              Verify staged directory matches current vm/ tree hash
#   vm/stage.sh --from-source [--out DIR]        Build libkrun, gvproxy and the Linux kernel locally
#   vm/stage.sh --package STAGED_DIR OUT_DIR     Package a staged directory into a versioned release tarball
#   vm/stage.sh --print-hash                     Print the deterministic 16-hex vm tree hash
#
# A download over https is held to the SHA-256 that vm/release-sums.sha256 pins for its archive.
# A file:// base URL names an archive of one's own, held to the .sha256 beside it.
#
# Every form but --print-hash takes --target darwin-arm64|linux-x86_64.
#
# Environment overrides:
#   RAVINE_VM_RUNTIME_REPO       GitHub repo slug (default: amontlabs/ravine)
#   RAVINE_VM_RUNTIME_BASE_URL   Base URL holding the archive + .sha256 (supports https:// and file://)
#   RAVINE_VM_RUNTIME_CACHE      Local cache directory (default: ${XDG_CACHE_HOME:-$HOME/.cache}/ravine/vm-runtime)
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/.." && pwd)"
notices_src="$repo/app/Resources/THIRD_PARTY_NOTICES.txt"
# Outside the folders the vm tree hash covers: pinning a release's sums asks for no new release.
pinned_sums="$here/release-sums.sha256"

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
  vm/stage.sh [--target darwin-arm64|linux-x86_64] [--out DIR]
  vm/stage.sh [--target darwin-arm64|linux-x86_64] --check [--out DIR]
  vm/stage.sh [--target darwin-arm64|linux-x86_64] --from-source [--out DIR]
  vm/stage.sh [--target darwin-arm64|linux-x86_64] --package STAGED_DIR OUT_DIR
  vm/stage.sh --print-hash
EOF
  exit 64
}

# The target of the machine this runs on: the one whose runtime it can run.
host_target() {
  if [[ "$(uname -s)" == "Linux" && "$(uname -m)" == "x86_64" ]]; then
    echo linux-x86_64
  else
    echo darwin-arm64
  fi
}

# Sets what a target's runtime is made of: the name of its libkrun and of its kernel, the
# start of its archive's name and where it is staged by default. darwin-arm64 was once the
# only target, so its archive's name does not say it.
set_target() {
  target="$1"
  case "$target" in
    darwin-arm64)
      lib_name=libkrun.dylib
      kernel_name=Image
      archive_stem=ravine-vm-runtime
      default_out="$repo/app/.vm-out"
      ;;
    linux-x86_64)
      lib_name=libkrun.so
      kernel_name=vmlinux
      archive_stem=ravine-vm-runtime-linux-x86_64
      default_out="$repo/vm/.out/linux-x86_64"
      ;;
    *)
      echo "vm/stage.sh: unknown target $target (darwin-arm64 or linux-x86_64)" >&2
      exit 64
      ;;
  esac
}

# The files of a staged directory that SHA256SUMS lists, in the order it lists them.
summed_files() {
  printf '%s\n' "$lib_name" gvproxy "$kernel_name" config THIRD_PARTY_NOTICES.txt MANIFEST.json |
    LC_ALL=C sort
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

file_size() {
  wc -c < "$1" | tr -d '[:space:]'
}

# Deterministic 16-hex hash over every build-relevant file in vm/kernel, vm/libkrun, vm/gvproxy,
# and app/Resources/THIRD_PARTY_NOTICES.txt. Pure documentation edits (README.md) are excluded.
# Every target's runtime is built from the same files, so they share the hash.
compute_vm_hash() {
  (
    cd "$repo"
    {
      find vm/kernel vm/libkrun vm/gvproxy -type f ! -name 'README.md' ! -name '.DS_Store'
      printf '%s\n' "app/Resources/THIRD_PARTY_NOTICES.txt"
    } | LC_ALL=C sort | while IFS= read -r rel; do
      if [[ ! -f "$rel" ]]; then
        echo "vm/stage.sh: missing input file $rel" >&2
        exit 1
      fi
      printf '%s  %s\n' "$(sha256_file "$rel")" "$rel"
    done | sha256_stdin | cut -c1-16
  )
}

write_manifest_and_sums() {
  local dir="$1"
  local hash="$2"
  local f

  for f in "$lib_name" gvproxy "$kernel_name" config; do
    if [[ ! -s "$dir/$f" ]]; then
      echo "vm/stage.sh: missing or empty $dir/$f" >&2
      return 1
    fi
  done

  if [[ ! -f "$notices_src" ]]; then
    echo "vm/stage.sh: missing $notices_src" >&2
    return 1
  fi
  cp "$notices_src" "$dir/THIRD_PARTY_NOTICES.txt"
  chmod 0755 "$dir/gvproxy" "$dir/$lib_name"
  chmod 0644 "$dir/$kernel_name" "$dir/config" "$dir/THIRD_PARTY_NOTICES.txt"

  local h_libkrun s_libkrun h_gvproxy s_gvproxy h_kernel s_kernel h_config s_config h_notices s_notices
  h_libkrun="$(sha256_file "$dir/$lib_name")"
  s_libkrun="$(file_size "$dir/$lib_name")"
  h_gvproxy="$(sha256_file "$dir/gvproxy")"
  s_gvproxy="$(file_size "$dir/gvproxy")"
  h_kernel="$(sha256_file "$dir/$kernel_name")"
  s_kernel="$(file_size "$dir/$kernel_name")"
  h_config="$(sha256_file "$dir/config")"
  s_config="$(file_size "$dir/config")"
  h_notices="$(sha256_file "$dir/THIRD_PARTY_NOTICES.txt")"
  s_notices="$(file_size "$dir/THIRD_PARTY_NOTICES.txt")"

  cat > "$dir/MANIFEST.json" <<EOF
{
  "schema": 1,
  "vm_tree_hash": "$hash",
  "target": "$target",
  "assets": {
    "$lib_name": { "sha256": "$h_libkrun", "bytes": $s_libkrun },
    "gvproxy": { "sha256": "$h_gvproxy", "bytes": $s_gvproxy },
    "$kernel_name": { "sha256": "$h_kernel", "bytes": $s_kernel },
    "config": { "sha256": "$h_config", "bytes": $s_config },
    "THIRD_PARTY_NOTICES.txt": { "sha256": "$h_notices", "bytes": $s_notices }
  }
}
EOF
  chmod 0644 "$dir/MANIFEST.json"

  summed_files | while IFS= read -r f; do
    printf '%s  %s\n' "$(sha256_file "$dir/$f")" "$f"
  done > "$dir/SHA256SUMS"
  chmod 0644 "$dir/SHA256SUMS"
}

verify_staged_dir() {
  local dir="$1"
  local want_hash="$2"
  local f

  if [[ ! -d "$dir" ]]; then
    return 1
  fi
  for f in "$lib_name" gvproxy "$kernel_name" config THIRD_PARTY_NOTICES.txt MANIFEST.json SHA256SUMS; do
    if [[ ! -s "$dir/$f" ]]; then
      return 1
    fi
  done
  if [[ ! -x "$dir/gvproxy" ]]; then
    return 1
  fi

  local got_hash got_target
  got_hash="$(sed -n 's/^[[:space:]]*"vm_tree_hash":[[:space:]]*"\([0-9a-f]\{16\}\)".*/\1/p' "$dir/MANIFEST.json" | head -n 1)"
  if [[ "$got_hash" != "$want_hash" ]]; then
    return 1
  fi
  got_target="$(sed -n 's/^[[:space:]]*"target":[[:space:]]*"\([a-z0-9_-]*\)".*/\1/p' "$dir/MANIFEST.json" | head -n 1)"
  if [[ "$got_target" != "$target" ]]; then
    return 1
  fi

  local line expected rel actual listed=""
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    expected="${line%%  *}"
    rel="${line#*  }"
    if [[ ! "$expected" =~ ^[0-9a-f]{64}$ ]] || [[ -z "$rel" ]] || [[ "$rel" == */* ]] || [[ "$rel" == ".." ]]; then
      return 1
    fi
    if [[ ! -f "$dir/$rel" ]]; then
      return 1
    fi
    actual="$(sha256_file "$dir/$rel")"
    if [[ "$actual" != "$expected" ]]; then
      return 1
    fi
    listed+="$rel"$'\n'
  done < "$dir/SHA256SUMS"

  # SHA256SUMS lists this target's files, each once and nothing else.
  [[ "$listed" == "$(summed_files)"$'\n' ]]
}

# Staging replaces its directory whole, so one holding anything a staging did not put there is
# refused: `--out` naming a folder of one's own never empties it.
refuse_foreign_out() {
  local dir="$1" foreign
  [[ -e "$dir" ]] || return 0
  foreign="$(find "$dir/" -mindepth 1 -maxdepth 1 ! \( -type f \( \
    -name libkrun.dylib -o -name libkrun.so -o -name gvproxy -o -name Image -o -name vmlinux -o \
    -name config -o -name THIRD_PARTY_NOTICES.txt -o -name MANIFEST.json -o -name SHA256SUMS -o \
    -name .DS_Store \) \) | sed -n 1p)"
  if [[ -n "$foreign" ]]; then
    echo "vm/stage.sh: $dir holds ${foreign##*/}, which staging did not put there: give a new or empty --out" >&2
    exit 1
  fi
}

atomic_replace_dir() {
  local staged="$1"
  local dest="$2"
  local parent backup
  parent="$(dirname "$dest")"
  mkdir -p "$parent"
  backup="$parent/.vm-out.old.$$"
  rm -rf "$backup"
  if [[ -e "$dest" ]]; then
    mv "$dest" "$backup"
  fi
  if mv "$staged" "$dest"; then
    rm -rf "$backup"
  else
    if [[ -e "$backup" ]]; then
      mv "$backup" "$dest" || true
    fi
    return 1
  fi
}

do_package() {
  local staged_dir="$1"
  local out_dir="$2"
  local hash archive tmp_stage archive_tmp sum f
  local members=()

  hash="$(compute_vm_hash)"
  archive="$archive_stem-$hash.tar.xz"
  mkdir -p "$out_dir"

  tmp_stage="$(mktemp -d "${TMPDIR:-/tmp}/ravine-vm-pkg.XXXXXX")"
  cleanup_paths+=("$tmp_stage")

  for f in "$lib_name" gvproxy "$kernel_name" config; do
    if [[ ! -s "$staged_dir/$f" ]]; then
      echo "vm/stage.sh: --package requires $staged_dir/$f" >&2
      exit 1
    fi
    cp "$staged_dir/$f" "$tmp_stage/$f"
  done

  write_manifest_and_sums "$tmp_stage" "$hash"
  verify_staged_dir "$tmp_stage" "$hash"

  while IFS= read -r f; do
    members+=("$f")
  done < <({ summed_files; echo SHA256SUMS; } | LC_ALL=C sort)
  archive_tmp="$out_dir/$archive.tmp.$$"
  COPYFILE_DISABLE=1 tar -C "$tmp_stage" -cJf "$archive_tmp" "${members[@]}"
  mv "$archive_tmp" "$out_dir/$archive"

  sum="$(sha256_file "$out_dir/$archive")"
  printf '%s  %s\n' "$sum" "$archive" > "$out_dir/$archive.sha256"
  cp "$tmp_stage/MANIFEST.json" "$out_dir/MANIFEST.json"
  cp "$tmp_stage/SHA256SUMS" "$out_dir/SHA256SUMS"
  cp "$tmp_stage/THIRD_PARTY_NOTICES.txt" "$out_dir/THIRD_PARTY_NOTICES.txt"

  echo "packaged $out_dir/$archive (sha256 $sum, vm hash $hash, target $target)"
}

# The SHA-256 the repository pins for the archive named $1, or nothing.
pinned_sum() {
  [[ -f "$pinned_sums" ]] || return 0
  awk -v name="$1" '$2 == name && length($1) == 64 && $1 !~ /[^0-9a-f]/ { print $1; exit }' "$pinned_sums"
}

do_download() {
  local out_dir="$1"
  local hash archive sumfile repo_slug base_url cache_dir cached sum_tmp part_tmp stage_tmp
  local expected_line expected_sum actual_sum parent source_of_sum

  hash="$(compute_vm_hash)"
  if verify_staged_dir "$out_dir" "$hash"; then
    echo "vm/stage.sh: up to date ($out_dir, hash $hash)"
    return 0
  fi

  refuse_foreign_out "$out_dir"

  archive="$archive_stem-$hash.tar.xz"
  sumfile="$archive.sha256"
  repo_slug="${RAVINE_VM_RUNTIME_REPO:-amontlabs/ravine}"
  base_url="${RAVINE_VM_RUNTIME_BASE_URL:-https://github.com/$repo_slug/releases/download/vm-runtime-$hash}"

  case "$base_url" in
    https://* | file://*) ;;
    *)
      echo "vm/stage.sh: refusing non-HTTPS base URL: $base_url" >&2
      exit 1
      ;;
  esac
  base_url="${base_url%/}"

  # The sums that come with a download are the sender's own: a download is held to the pinned
  # one, and there is none to take when nothing is pinned.
  expected_sum=""
  source_of_sum="the .sha256 beside it"
  if [[ "$base_url" == https://* ]]; then
    expected_sum="$(pinned_sum "$archive")"
    source_of_sum="vm/release-sums.sha256"
    if [[ -z "$expected_sum" ]]; then
      echo "vm/stage.sh: no SHA-256 pinned for $archive in vm/release-sums.sha256, so it is not downloaded" >&2
      echo "vm/stage.sh: the VM Runtime workflow that publishes vm-runtime-$hash prints the lines to commit there; or run vm/stage.sh --from-source" >&2
      exit 1
    fi
  fi

  cache_dir="${RAVINE_VM_RUNTIME_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/ravine/vm-runtime}"
  mkdir -p "$cache_dir"
  parent="$(dirname "$out_dir")"
  mkdir -p "$parent"

  part_tmp=""
  stage_tmp=""

  if [[ -z "$expected_sum" ]]; then
    sum_tmp="$(mktemp "$cache_dir/$sumfile.XXXXXX")"
    cleanup_paths+=("$sum_tmp")
    if ! curl -fsSL --retry 3 "$base_url/$sumfile" -o "$sum_tmp"; then
      echo "vm/stage.sh: failed to fetch $base_url/$sumfile" >&2
      exit 1
    fi
    expected_line="$(head -n 1 "$sum_tmp" | tr -d '\r')"
    expected_sum="${expected_line%%  *}"
    if [[ ! "$expected_sum" =~ ^[0-9a-f]{64}$ ]] || [[ "${expected_line#*  }" != "$archive" ]]; then
      echo "vm/stage.sh: invalid checksum file for $archive" >&2
      exit 1
    fi
  fi

  cached="$cache_dir/$archive"
  if [[ -f "$cached" && "$(sha256_file "$cached")" == "$expected_sum" ]]; then
    echo "vm/stage.sh: using cached $cached"
  else
    part_tmp="$cache_dir/$archive.part.$$"
    cleanup_paths+=("$part_tmp")
    echo "vm/stage.sh: downloading $base_url/$archive"
    if ! curl -fsSL --retry 3 "$base_url/$archive" -o "$part_tmp"; then
      echo "vm/stage.sh: failed to fetch $base_url/$archive" >&2
      echo "vm/stage.sh: if this vm/ tree hash ($hash) has no published $target release, run vm/stage.sh --from-source" >&2
      exit 1
    fi
    actual_sum="$(sha256_file "$part_tmp")"
    if [[ "$actual_sum" != "$expected_sum" ]]; then
      echo "vm/stage.sh: SHA-256 mismatch for $archive ($source_of_sum says $expected_sum, the download is $actual_sum)" >&2
      exit 1
    fi
    mv "$part_tmp" "$cached"
    part_tmp=""
  fi

  stage_tmp="$(mktemp -d "$parent/.vm-out.stage.XXXXXX")"
  cleanup_paths+=("$stage_tmp")
  tar -C "$stage_tmp" -xJf "$cached"
  if [[ -f "$stage_tmp/gvproxy" && -f "$stage_tmp/$lib_name" ]]; then
    chmod 0755 "$stage_tmp/gvproxy" "$stage_tmp/$lib_name"
  fi

  if ! verify_staged_dir "$stage_tmp" "$hash"; then
    echo "vm/stage.sh: extracted archive failed manifest or SHA256SUMS verification" >&2
    exit 1
  fi

  atomic_replace_dir "$stage_tmp" "$out_dir"
  stage_tmp=""
  echo "vm/stage.sh: staged $out_dir (hash $hash)"
}

# Builds the arm64 kernel `Image` into DIR: on arm64 Linux itself, elsewhere in a linux/arm64
# container.
build_arm64_kernel() {
  local dir="$1" os="$2" arch="$3"

  if [[ "$os" == "Linux" && ( "$arch" == "aarch64" || "$arch" == "arm64" ) ]]; then
    echo "vm/stage.sh: building arm64 Linux kernel natively..."
    "$repo/vm/kernel/build.sh" --arch arm64 "$dir"
  elif command -v docker >/dev/null 2>&1; then
    echo "vm/stage.sh: building arm64 Linux kernel in linux/arm64 container..."
    docker run --rm --platform linux/arm64 \
      -v "$repo/vm/kernel:/src:ro" \
      -v "$dir:/out" \
      ubuntu:24.04 \
      bash -euo pipefail -c '
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq
        apt-get install -y -qq --no-install-recommends \
          build-essential bc bison flex libssl-dev libelf-dev curl patch xz-utils ca-certificates
        /src/build.sh --arch arm64 /out
      '
  else
    echo "vm/stage.sh --from-source: building the arm64 Linux kernel on $os requires Docker/OrbStack (linux/arm64) or an arm64 Linux host" >&2
    echo "vm/stage.sh: or run vm/stage.sh (without --from-source) to fetch the prebuilt CI release" >&2
    exit 1
  fi
}

do_from_source() {
  local out_dir="$1"
  local hash parent work stage_tmp os arch

  hash="$(compute_vm_hash)"
  os="$(uname -s)"
  arch="$(uname -m)"
  # libkrun.so is built by the machine's own Rust toolchain and the x86_64 kernel by its own
  # compiler: neither is cross-compiled.
  if [[ "$target" == "linux-x86_64" && "$(host_target)" != "linux-x86_64" ]]; then
    echo "vm/stage.sh --from-source: the linux-x86_64 runtime is built on x86_64 Linux, not on $os $arch" >&2
    exit 1
  fi
  refuse_foreign_out "$out_dir"
  parent="$(dirname "$out_dir")"
  mkdir -p "$parent"

  work="$(mktemp -d "${TMPDIR:-/tmp}/ravine-vm-src.XXXXXX")"
  stage_tmp="$(mktemp -d "$parent/.vm-out.stage.XXXXXX")"
  cleanup_paths+=("$work" "$stage_tmp")

  # 1. Build libkrun
  if ! command -v cargo >/dev/null 2>&1; then
    echo "vm/stage.sh --from-source: cargo is required to build libkrun" >&2
    exit 1
  fi
  echo "vm/stage.sh: building libkrun..."
  "$repo/vm/libkrun/verify-patches.sh" --keep "$work/libkrun"
  (cd "$work/libkrun" && cargo build --release -p libkrun --features blk,net,ffi)
  cp "$work/libkrun/target/release/$lib_name" "$stage_tmp/$lib_name"
  chmod 0755 "$stage_tmp/$lib_name"
  if [[ "$target" == "darwin-arm64" && "$os" == "Darwin" ]]; then
    install_name_tool -id @executable_path/../Frameworks/libkrun.dylib "$stage_tmp/libkrun.dylib"
    codesign --force --sign - "$stage_tmp/libkrun.dylib"
  fi

  # 2. Build gvproxy
  if ! command -v go >/dev/null 2>&1; then
    echo "vm/stage.sh --from-source: go is required to build gvproxy" >&2
    exit 1
  fi
  echo "vm/stage.sh: building gvproxy..."
  "$repo/vm/gvproxy/verify-patches.sh" --keep "$work/gvproxy"
  if [[ "$target" == "linux-x86_64" ]]; then
    # Without cgo the binary is static: it runs whatever C library the machine has.
    (cd "$work/gvproxy" && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -o "$stage_tmp/gvproxy" ./cmd/gvproxy)
  else
    (cd "$work/gvproxy" && GOOS=darwin GOARCH=arm64 go build -o "$stage_tmp/gvproxy" ./cmd/gvproxy)
  fi
  chmod 0755 "$stage_tmp/gvproxy"
  if [[ "$target" == "darwin-arm64" && "$os" == "Darwin" ]]; then
    codesign --force --sign - "$stage_tmp/gvproxy"
  fi

  # 3. Build the Linux kernel
  mkdir -p "$work/kernel-out"
  if [[ "$target" == "linux-x86_64" ]]; then
    echo "vm/stage.sh: building x86_64 Linux kernel natively..."
    "$repo/vm/kernel/build.sh" --arch x86_64 "$work/kernel-out"
  else
    build_arm64_kernel "$work/kernel-out" "$os" "$arch"
  fi

  cp "$work/kernel-out/$kernel_name" "$stage_tmp/$kernel_name"
  cp "$work/kernel-out/config" "$stage_tmp/config"

  write_manifest_and_sums "$stage_tmp" "$hash"
  verify_staged_dir "$stage_tmp" "$hash"
  atomic_replace_dir "$stage_tmp" "$out_dir"
  stage_tmp=""
  echo "vm/stage.sh: built and staged $out_dir from source (hash $hash)"
}

mode="download"
target_arg=""
out_dir=""
pkg_staged=""
pkg_out=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --print-hash)
      mode="print-hash"
      shift
      ;;
    --check)
      mode="check"
      shift
      ;;
    --from-source)
      mode="from-source"
      shift
      ;;
    --package)
      [[ $# -ge 3 ]] || usage
      mode="package"
      pkg_staged="$2"
      pkg_out="$3"
      shift 3
      ;;
    --out)
      [[ $# -ge 2 ]] || usage
      out_dir="$2"
      shift 2
      ;;
    --target)
      [[ $# -ge 2 ]] || usage
      target_arg="$2"
      shift 2
      ;;
    -h | --help)
      usage
      ;;
    *)
      usage
      ;;
  esac
done

set_target "${target_arg:-$(host_target)}"
out_dir="${out_dir:-$default_out}"

case "$mode" in
  print-hash)
    compute_vm_hash
    ;;
  check)
    hash="$(compute_vm_hash)"
    if verify_staged_dir "$out_dir" "$hash"; then
      echo "vm/stage.sh: ok ($out_dir, hash $hash)"
    else
      echo "vm/stage.sh: $out_dir does not match vm tree hash $hash for $target (run vm/stage.sh)" >&2
      exit 1
    fi
    ;;
  package)
    do_package "$pkg_staged" "$pkg_out"
    ;;
  download)
    do_download "$out_dir"
    ;;
  from-source)
    do_from_source "$out_dir"
    ;;
esac
