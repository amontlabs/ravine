#!/usr/bin/env bash
# Pins vm/libkrun/PIN to a tag of Ravine's libkrun fork: the commit the tag names and the SHA-256
# of each library its GitHub release holds. The tag and commit cited in
# app/Resources/THIRD_PARTY_NOTICES.txt follow.
#
#   vm/libkrun/bump.sh [--allow-unreleased] [--upstream-tag <tag>] <tag>
#
# A tag named ravine-<upstream tag>-r<N> says which upstream release it starts from, as in
# ravine-v2.0.0-r2 or ravine-v2.1.0-rc1-r1. Any other tag needs --upstream-tag.
#
# A tag whose release is not published yet is refused. With --allow-unreleased it is pinned with
# empty SHA-256s, and CI builds libkrun from the commit until this script is run again.
#
# RAVINE_LIBKRUN_BASE_URL replaces the URL of the release's files, as in vm/stage.sh (https:// or
# file://).
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
pin="$here/PIN"
notices="$repo/app/Resources/THIRD_PARTY_NOTICES.txt"

usage() {
  echo "usage: vm/libkrun/bump.sh [--allow-unreleased] [--upstream-tag <tag>] <tag>   (e.g. ravine-v2.0.0-r2)" >&2
  exit 64
}

die() {
  echo "vm/libkrun/bump.sh: $*" >&2
  exit 1
}

allow_unreleased=0
upstream_tag=""
tag=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --allow-unreleased) allow_unreleased=1 ;;
    --upstream-tag)
      [[ $# -ge 2 && -n "$2" ]] || usage
      upstream_tag="$2"
      shift
      ;;
    -*) usage ;;
    *)
      [[ -z "$tag" ]] || usage
      tag="$1"
      ;;
  esac
  shift
done
[[ -n "$tag" ]] || usage
[[ "$tag" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "not a tag name: $tag"
if [[ -z "$upstream_tag" ]]; then
  [[ "$tag" =~ ^ravine-(v.+)-r[0-9]+$ ]] ||
    die "$tag is not named ravine-v<version>-r<N>: name its upstream release with --upstream-tag"
  upstream_tag="${BASH_REMATCH[1]}"
fi
[[ "$upstream_tag" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "not a tag name: $upstream_tag"

work="$(mktemp -d "${TMPDIR:-/tmp}/ravine-libkrun-bump.XXXXXX")"
pin_tmp="$pin.tmp.$$"
notices_tmp="$notices.tmp.$$"
trap 'rm -rf "$work" "$pin_tmp" "$notices_tmp"' EXIT

pin_value() {
  sed -n "s/^$1=//p" "$pin"
}

libkrun_repo="$(pin_value LIBKRUN_REPO)"
[[ "$libkrun_repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "$pin has no valid LIBKRUN_REPO"

# An annotated tag has two refs: the tag object's own, and `^{}`, the commit it names.
git ls-remote "https://github.com/$libkrun_repo.git" "refs/tags/$tag" "refs/tags/$tag^{}" > "$work/refs" ||
  die "cannot read the tags of $libkrun_repo"
commit="$(awk -v ref="refs/tags/$tag^{}" '$2 == ref { print $1 }' "$work/refs")"
if [[ -z "$commit" ]]; then
  commit="$(awk -v ref="refs/tags/$tag" '$2 == ref { print $1 }' "$work/refs")"
fi
[[ -n "$commit" ]] || die "$libkrun_repo has no tag $tag"
[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die "tag $tag does not resolve to a commit: $commit"

# The SHA-256 the release's SHA256SUMS gives for one file.
release_sum() {
  local name="$1" sum
  sum="$(awk -v name="$name" '$2 == name || $2 == "*" name { print $1 }' "$work/SHA256SUMS")"
  [[ "$sum" =~ ^[0-9a-f]{64}$ ]] || die "SHA256SUMS of $tag has no valid SHA-256 for $name"
  printf '%s\n' "$sum"
}

base_url="${RAVINE_LIBKRUN_BASE_URL:-https://github.com/$libkrun_repo/releases/download/$tag}"
sums_url="${base_url%/}/SHA256SUMS"
# curl keeps to the URL's own protocol, redirects included.
case "$sums_url" in
  https://*) protocol=(--proto "=https" --proto-redir "=https") ;;
  file://*) protocol=(--proto "=file") ;;
  *) die "refusing non-HTTPS URL: $sums_url" ;;
esac
darwin_sum=""
linux_sum=""
if http_code="$(curl -fsSL "${protocol[@]}" --retry 3 -w '%{http_code}' -o "$work/SHA256SUMS" "$sums_url")"; then
  darwin_sum="$(release_sum libkrun-darwin-arm64.dylib)"
  linux_sum="$(release_sum libkrun-linux-x86_64.so)"
elif [[ "$http_code" != 404 ]]; then
  die "cannot fetch $sums_url"
elif [[ $allow_unreleased -eq 0 ]]; then
  die "$tag has no published SHA256SUMS yet ($sums_url).
Wait for the fork's release workflow, or pin the commit alone with --allow-unreleased."
else
  echo "note: $tag has no published release yet. Its SHA-256s are left empty and CI builds libkrun"
  echo "from source. Run vm/libkrun/bump.sh $tag once the release is published."
fi

# Prints FILE with the one line that starts with PREFIX replaced by PREFIX and VALUE.
set_line() {
  local file="$1" prefix="$2" value="$3"
  awk -v prefix="$prefix" -v value="$value" '
    index($0, prefix) == 1 { print prefix value; n++; next }
    { print }
    END { exit n != 1 }
  ' "$file" || die "$file does not have exactly one line starting with \"$prefix\""
}

edit_line() {
  set_line "$1" "$2" "$3" > "$work/edited"
  cat "$work/edited" > "$1"
}

cp "$pin" "$pin_tmp"
edit_line "$pin_tmp" LIBKRUN_UPSTREAM_TAG= "$upstream_tag"
edit_line "$pin_tmp" LIBKRUN_TAG= "$tag"
edit_line "$pin_tmp" LIBKRUN_COMMIT= "$commit"
edit_line "$pin_tmp" LIBKRUN_SHA256_DARWIN_ARM64= "$darwin_sum"
edit_line "$pin_tmp" LIBKRUN_SHA256_LINUX_X86_64= "$linux_sum"

cp "$notices" "$notices_tmp"
edit_line "$notices_tmp" "Pinned upstream libkrun release: " "$upstream_tag"
edit_line "$notices_tmp" "Pinned Ravine fork tag: " "$tag (commit $commit)"

mv "$pin_tmp" "$pin"
mv "$notices_tmp" "$notices"

echo "pinned $libkrun_repo $tag ($commit)"
echo "vm tree hash:     $("$repo/vm/stage.sh" --print-hash)"
echo "vm kernel hash:   $("$repo/vm/stage.sh" --print-kernel-hash)"
