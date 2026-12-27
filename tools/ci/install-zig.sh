#!/usr/bin/env bash
# Puts Zig $ZIG_VERSION on a GitHub runner's PATH, for the jobs of .github/workflows/ci.yml.
#
#   tools/ci/install-zig.sh HOST SHA256      HOST as in Zig's archive names: x86_64-linux
#
# Needs ZIG_VERSION, RUNNER_TEMP and GITHUB_PATH. A toolchain already in
# ~/.cache/ravine/tools/zig, restored from the job's cache, is used as it is. Otherwise the archive
# is downloaded from a community mirror, else from ziglang.org, and unpacked only when its SHA-256
# is SHA256: a mirror is trusted for nothing.
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "usage: $0 <host> <sha256>" >&2
  exit 2
fi
host=$1
sha256=$2
case "$host" in
  *-macos) sha256_check=(shasum -a 256 --check --strict -) ;;
  *) sha256_check=(sha256sum --check --strict -) ;;
esac

zig_dir="$HOME/.cache/ravine/tools/zig"
archive_dir="$HOME/.cache/ravine/tools/zig-archives"
tarball="zig-$host-$ZIG_VERSION.tar.xz"
cached_archive="$archive_dir/$tarball"
archive="$RUNNER_TEMP/$tarball"
extract_dir="$RUNNER_TEMP/zig-extract"

verify_archive() {
  local target=$1
  [ -f "$target" ] && [ ! -L "$target" ] || return 1
  echo "$sha256  $target" | "${sha256_check[@]}" >/dev/null 2>&1
}

# Always verify SHA-256 unconditionally, including on cache hits: a poisoned or tampered cache
# archive or unpacked toolchain is never trusted.
source_archive=""
if verify_archive "$cached_archive"; then
  source_archive="$cached_archive"
else
  if [ -e "$cached_archive" ] || [ -L "$cached_archive" ]; then
    echo "Cached $tarball failed SHA-256 check; deleting and re-downloading" >&2
    rm -f "$cached_archive"
  fi
  urls=()
  seen=" "
  add_mirror() {
    local base=${1%$'\r'}
    while [ "${base%/}" != "$base" ]; do base=${base%/}; done
    [[ "$base" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$ ]] || return 0
    case "$seen" in
      *" $base "*) return 0 ;;
    esac
    seen="$seen$base "
    urls+=("$base/$tarball?source=ravine-ci")
  }
  live_mirrors=$(curl -fsSL --globoff --proto '=https' --connect-timeout 5 --max-time 10 https://ziglang.org/download/community-mirrors.txt 2>/dev/null || true)
  if [ -n "$live_mirrors" ]; then
    shuffled_mirrors=$(printf '%s\n' "$live_mirrors" | perl -MList::Util=shuffle -e 'print shuffle <>' 2>/dev/null || printf '%s\n' "$live_mirrors")
    live_added=0
    while IFS= read -r mirror; do
      before_len=${#urls[@]}
      add_mirror "$mirror"
      if [ "${#urls[@]}" -gt "$before_len" ]; then
        live_added=$((live_added + 1))
        [ "$live_added" -ge 6 ] && break
      fi
    done <<< "$shuffled_mirrors"
  fi
  for mirror in \
    https://zig.chainsafe.dev \
    https://zig.mirror.mschae23.de/zig \
    https://pkg.earth/zig \
    https://pkg.hexops.org/zig; do
    add_mirror "$mirror"
  done
  urls+=("https://ziglang.org/download/$ZIG_VERSION/$tarball")

  downloaded=0
  for url in "${urls[@]}"; do
    rm -f "$archive"
    echo "Downloading Zig $ZIG_VERSION from $url"
    if curl --fail --silent --show-error --location --globoff --proto '=https' \
      --connect-timeout 10 --max-time 60 --speed-time 15 --speed-limit 262144 \
      -o "$archive" -- "$url"; then
      if echo "$sha256  $archive" | "${sha256_check[@]}"; then
        downloaded=1
        break
      fi
      echo "SHA-256 mismatch from $url; deleting archive and trying next mirror" >&2
    else
      echo "Download failed from $url; trying next mirror" >&2
    fi
    rm -f "$archive"
  done

  if [ "$downloaded" -ne 1 ]; then
    echo "error: failed to download and verify $tarball from all mirrors" >&2
    exit 1
  fi
  mkdir -p "$archive_dir"
  mv "$archive" "$cached_archive"
  verify_archive "$cached_archive" || {
    rm -f "$cached_archive"
    echo "error: cached archive $cached_archive failed verification" >&2
    exit 1
  }
  source_archive="$cached_archive"
fi

rm -rf "$zig_dir" "$extract_dir"
mkdir -p "$extract_dir" "$(dirname "$zig_dir")"
tar -xJf "$source_archive" -C "$extract_dir" --strip-components=1
mv "$extract_dir" "$zig_dir"
test -x "$zig_dir/zig"
echo "$zig_dir" >> "$GITHUB_PATH"
