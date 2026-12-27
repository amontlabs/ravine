#!/usr/bin/env bash
# Sets which commit of Ravine's fork of Blood ui-blood/ is built from: ui-blood/PIN, the `toolchain`,
# `url` and `rev` values of ui-blood/package.blood, and ui-blood/package.lock.
#
#   ui-blood/bump.sh <tag>                  pin a tag of the fork, as in ravine-v0.0.22-r1
#   ui-blood/bump.sh --local-blood <path>   build from the HEAD commit of a local checkout of the fork
#   ui-blood/bump.sh --reset                go back from a local checkout to what PIN names
#   ui-blood/bump.sh --check                refuse a local checkout, or files that differ from PIN
#
# A tag is named ravine-v<version>-r<N>, where <version> is both the upstream release it starts from
# and the compiler that builds it.
#
# BLOOD names the compiler to run; the default is `blood` on PATH. --check runs without it and
# without the network. When a step fails, all three files are put back as they were.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pin="$here/PIN"
manifest="$here/package.blood"
lock="$here/package.lock"
blood="${BLOOD:-blood}"
local_mark="// LOCAL BLOOD: "

usage() {
  echo "usage: ui-blood/bump.sh <tag> | --local-blood <path> | --reset | --check   (tag: e.g. ravine-v0.0.22-r1)" >&2
  exit 64
}

die() {
  echo "ui-blood/bump.sh: $*" >&2
  exit 1
}

pin_value() {
  sed -n "s/^$1=//p" "$pin"
}

# Reads PIN into toolchain, fork_url, fork_tag and commit, and refuses values that do not agree.
read_pin() {
  local fork_repo upstream_tag
  toolchain="$(pin_value BLOOD_TOOLCHAIN_VERSION)"
  fork_repo="$(pin_value BLOOD_FORK_REPO)"
  upstream_tag="$(pin_value BLOOD_UPSTREAM_TAG)"
  fork_tag="$(pin_value BLOOD_FORK_TAG)"
  commit="$(pin_value BLOOD_FORK_COMMIT)"
  [[ "$toolchain" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "$pin has no valid BLOOD_TOOLCHAIN_VERSION"
  [[ "$fork_repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "$pin has no valid BLOOD_FORK_REPO"
  [[ "$upstream_tag" == "v$toolchain" ]] || die "$pin: BLOOD_UPSTREAM_TAG is not v$toolchain"
  [[ "$fork_tag" =~ ^ravine-(v[0-9.]+)-r[0-9]+$ && "${BASH_REMATCH[1]}" == "$upstream_tag" ]] ||
    die "$pin: BLOOD_FORK_TAG is not named ravine-$upstream_tag-r<N>"
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die "$pin has no valid BLOOD_FORK_COMMIT"
  fork_url="https://github.com/$fork_repo.git"
}

# Each distinct value FILE gives KEY, one per line, comments left out.
values() {
  local file="$1" key="$2"
  { grep -vE '^[[:space:]]*//' "$file" || true; } |
    { grep -oE "(^|[^A-Za-z_])$key: \"[^\"]*\"" || true; } | sed -E 's/^.*: "(.*)"$/\1/' | sort -u
}

# Ends the script unless every KEY of FILE is WANT, and there is at least one.
expect_only() {
  local file="$1" key="$2" want="$3" got
  got="$(values "$file" "$key")"
  [[ "$got" == "$want" ]] ||
    die "$file: every \`$key\` must be \"$want\", as PIN says, and it has: $(tr '\n' ' ' <<<"${got:-none}")
Run ui-blood/bump.sh --reset."
}

check() {
  local file sources revs
  read_pin
  for file in "$manifest" "$lock"; do
    [[ -f "$file" ]] || die "$file is missing"
    if grep -nE "file://|/Users/|/home/|^$local_mark" "$file" >&2; then
      die "$file names a local checkout of Blood, which only this computer has. Run ui-blood/bump.sh --reset."
    fi
  done
  expect_only "$manifest" toolchain "$toolchain"
  expect_only "$manifest" url "$fork_url"
  expect_only "$manifest" rev "$commit"
  expect_only "$lock" url "$fork_url"
  expect_only "$lock" commit "$commit"
  # A source with a `tag` or a `branch` has no `rev`, so the values above would not show it.
  sources="$({ grep -vE '^[[:space:]]*//' "$manifest" || true; } | { grep -cE '\.Git[[:space:]]*\{' || true; })"
  revs="$({ grep -vE '^[[:space:]]*//' "$manifest" || true; } | { grep -oE '(^|[^A-Za-z_])rev: "' || true; } | wc -l | tr -d ' ')"
  [[ "$sources" == "$revs" ]] || die "$manifest: $sources Git sources and $revs \`rev\` values; each source needs one"
}

# Prints the manifest with every Git source at URL and REV and with TOOLCHAIN, after the line MARK when
# there is one. Values go through the environment, where awk leaves backslashes alone.
render_manifest() {
  URL="$1" REV="$2" TOOLCHAIN="$3" MARK="$4" LOCAL_MARK="$local_mark" awk '
    function put(line, key, value,    at, open, rest) {
      at = index(line, key ": \"")
      if (!at) { bad = 1; return line }
      open = at + length(key) + 3
      rest = substr(line, open)
      return substr(line, 1, open - 1) value substr(rest, index(rest, "\""))
    }
    BEGIN { if (ENVIRON["MARK"] != "") print ENVIRON["MARK"] }
    index($0, ENVIRON["LOCAL_MARK"]) == 1 { next }
    /^[ \t]*\/\// { print; next }
    /\.Git[ \t]*\{/ { print put(put($0, "url", ENVIRON["URL"]), "rev", ENVIRON["REV"]); sources++; next }
    /^[ \t]*toolchain: "/ { print put($0, "toolchain", ENVIRON["TOOLCHAIN"]); toolchains++; next }
    { print }
    END { exit bad || !sources || toolchains != 1 }
  ' "$manifest" || die "$manifest needs one \`toolchain\` line, and each Git source on one line with its \`url\` and \`rev\`"
}

# Prints PIN with the one line that starts with PREFIX replaced by PREFIX and VALUE.
set_pin_line() {
  local prefix="$1" value="$2"
  awk -v prefix="$prefix" -v value="$value" '
    index($0, prefix) == 1 { print prefix value; n++; next }
    { print }
    END { exit n != 1 }
  ' "$pin" > "$work/edited" || die "$pin does not have exactly one line starting with \"$prefix\""
  cat "$work/edited" > "$pin"
}

work=""
finished=0

# Keeps a copy of the three files, which on_exit puts back unless the script reached its end.
begin_edit() {
  local file
  command -v "$blood" >/dev/null || die "no Blood compiler at \`$blood\`: put it on PATH or name it with BLOOD"
  work="$(mktemp -d "${TMPDIR:-/tmp}/ravine-blood-bump.XXXXXX")"
  for file in "$pin" "$manifest" "$lock"; do
    [[ ! -f "$file" ]] || cp "$file" "$work/$(basename "$file")"
  done
}

on_exit() {
  local file saved
  [[ -n "$work" ]] || return 0
  if [[ $finished -eq 0 ]]; then
    for file in "$pin" "$manifest" "$lock"; do
      saved="$work/$(basename "$file")"
      if [[ -f "$saved" ]]; then cat "$saved" > "$file"; else rm -f "$file"; fi
    done
    echo "ui-blood/bump.sh: nothing changed" >&2
  fi
  rm -rf "$work"
}
trap on_exit EXIT

# Writes the manifest for URL, REV and TOOLCHAIN, then has Blood fetch the packages and write the lock.
apply() {
  render_manifest "$1" "$2" "$3" "${4:-}" > "$work/manifest"
  cat "$work/manifest" > "$manifest"
  (cd "$here" && "$blood" pkg lock) || die "blood pkg lock failed"
}

bump() {
  local tag="$1" version new_commit
  [[ "$tag" =~ ^ravine-v([0-9]+\.[0-9]+\.[0-9]+)-r[0-9]+$ ]] || die "$tag is not named ravine-v<version>-r<N>"
  version="${BASH_REMATCH[1]}"
  read_pin
  begin_edit
  # An annotated tag has two refs: the tag object's own, and `^{}`, the commit it names.
  git ls-remote "$fork_url" "refs/tags/$tag" "refs/tags/$tag^{}" > "$work/refs" || die "cannot read the tags of $fork_url"
  new_commit="$(awk -v ref="refs/tags/$tag^{}" '$2 == ref { print $1 }' "$work/refs")"
  if [[ -z "$new_commit" ]]; then
    new_commit="$(awk -v ref="refs/tags/$tag" '$2 == ref { print $1 }' "$work/refs")"
  fi
  [[ -n "$new_commit" ]] || die "$fork_url has no tag $tag"
  set_pin_line BLOOD_TOOLCHAIN_VERSION= "$version"
  set_pin_line BLOOD_UPSTREAM_TAG= "v$version"
  set_pin_line BLOOD_FORK_TAG= "$tag"
  set_pin_line BLOOD_FORK_COMMIT= "$new_commit"
  apply "$fork_url" "$new_commit" "$version"
  check
  finished=1
  echo "pinned $fork_url $tag ($new_commit), built with Blood $version"
}

local_blood() {
  local checkout head
  checkout="$(git -C "$1" rev-parse --show-toplevel)" || die "not a Git checkout: $1"
  [[ -f "$checkout/pkg/ui/package.blood" ]] || die "$checkout is not a checkout of Blood: it has no pkg/ui/package.blood"
  # A Blood string gives these characters a meaning of their own.
  case "$checkout" in *[\"\\\$]*) die "the path of the checkout has a character a manifest cannot hold: $checkout" ;; esac
  head="$(git -C "$checkout" rev-parse HEAD)"
  read_pin
  begin_edit
  export BLOOD_PKG_ALLOW_LOCAL=1
  apply "file://$checkout" "$head" "$toolchain" \
    "${local_mark}built from a checkout on this computer, not from PIN. Run ui-blood/bump.sh --reset before you commit."
  expect_only "$lock" commit "$head"
  finished=1
  echo "LOCAL: ui-blood now builds from $checkout at $head"
  [[ -z "$(git -C "$checkout" status --porcelain)" ]] ||
    echo "note: the checkout has uncommitted changes, which are not in that commit: commit them and run this again"
  echo "Set BLOOD_PKG_ALLOW_LOCAL=1 for every blood command. Go back with ui-blood/bump.sh --reset."
}

reset() {
  read_pin
  begin_edit
  apply "$fork_url" "$commit" "$toolchain"
  check
  finished=1
  echo "ui-blood builds from $fork_url $fork_tag ($commit)"
}

case "${1:-}" in
  --check)
    [[ $# -eq 1 ]] || usage
    check
    echo "ui-blood pin: ok ($fork_tag, $commit)"
    ;;
  --reset)
    [[ $# -eq 1 ]] || usage
    reset
    ;;
  --local-blood)
    [[ $# -eq 2 && -n "$2" ]] || usage
    local_blood "$2"
    ;;
  "" | -*) usage ;;
  *)
    [[ $# -eq 1 ]] || usage
    bump "$1"
    ;;
esac
