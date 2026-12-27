#!/usr/bin/env bash
# Sets which commit of Ravine's fork of Blood ui-blood/ is built from: ui-blood/PIN, the `toolchain`,
# `url` and `rev` values of ui-blood/package.blood, ui-blood/package.lock, and the pinned tag/commit
# cited in ui-blood/resources/BLOOD_NOTICES.txt.
#
#   ui-blood/bump.sh [--upstream-tag <tag>] <tag>
#   ui-blood/bump.sh --allow-unreleased --commit <40-hex-sha> [--upstream-tag <tag>] <tag>
#   ui-blood/bump.sh --local-blood <path>   build from the HEAD commit of a local checkout of the fork
#   ui-blood/bump.sh --reset                go back from a local checkout to what PIN names
#   ui-blood/bump.sh --check [--verify-remote]
#                                           refuse a local checkout, or files that differ from PIN
#
# A tag named ravine-v<version>-r<N> names both the upstream release (v<version>) it starts from
# and the Blood compiler (<version>) that builds it. Any other tag needs --upstream-tag v<version>.
#
# A tag that does not exist on the fork remote (`git ls-remote --tags`) is refused unless
# --allow-unreleased --commit <40-hex-sha> is passed; even then, an existing remote tag pointing to
# a different commit is refused.
#
# BLOOD names the compiler to run; the default is `blood` on PATH. BLOOD_FORK_URL replaces the
# remote git URL queried by `git ls-remote --tags`. `--check` runs without Blood and without the
# network (unless `--verify-remote` is passed). When a step fails, all four managed files are
# atomically restored to their exact prior contents.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pin="$here/PIN"
manifest="$here/package.blood"
lock="$here/package.lock"
notices="$here/resources/BLOOD_NOTICES.txt"
blood="${BLOOD:-blood}"
local_mark="// LOCAL BLOOD: "

usage() {
  cat >&2 <<'EOF'
usage:
  ui-blood/bump.sh [--upstream-tag <tag>] <tag>
  ui-blood/bump.sh --allow-unreleased --commit <40-hex-sha> [--upstream-tag <tag>] <tag>
  ui-blood/bump.sh --local-blood <path>
  ui-blood/bump.sh --reset
  ui-blood/bump.sh --check [--verify-remote]
EOF
  exit 64
}

die() {
  echo "ui-blood/bump.sh: $*" >&2
  exit 1
}

pin_value() {
  local key="$1" count
  count="$(awk -v k="${key}=" 'index($0, k) == 1 { n++ } END { print n + 0 }' "$pin")"
  [[ "$count" -eq 1 ]] || die "$pin must define $key exactly once (found $count)"
  awk -v k="${key}=" 'index($0, k) == 1 { print substr($0, length(k) + 1); exit }' "$pin" | tr -d '\r'
}

# Reads PIN into toolchain, fork_repo, upstream_tag, fork_tag, commit, fork_url, and remote_url,
# and refuses values that do not agree.
read_pin() {
  [[ -f "$pin" ]] || die "$pin is missing"
  toolchain="$(pin_value BLOOD_TOOLCHAIN_VERSION)"
  fork_repo="$(pin_value BLOOD_FORK_REPO)"
  upstream_tag="$(pin_value BLOOD_UPSTREAM_TAG)"
  fork_tag="$(pin_value BLOOD_FORK_TAG)"
  commit="$(pin_value BLOOD_FORK_COMMIT)"
  [[ "$toolchain" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "$pin has no valid BLOOD_TOOLCHAIN_VERSION"
  [[ "$fork_repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "$pin has no valid BLOOD_FORK_REPO"
  [[ "$upstream_tag" == "v$toolchain" ]] || die "$pin: BLOOD_UPSTREAM_TAG is not v$toolchain"
  [[ "$fork_tag" =~ ^ravine-(v[0-9]+\.[0-9]+\.[0-9]+)-r[0-9]+$ && "${BASH_REMATCH[1]}" == "$upstream_tag" ]] ||
    die "$pin: BLOOD_FORK_TAG ($fork_tag) does not match ravine-${upstream_tag}-r<N>"
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die "$pin has no valid BLOOD_FORK_COMMIT"
  fork_url="https://github.com/$fork_repo.git"
  remote_url="${BLOOD_FORK_URL:-$fork_url}"
}

# Extracts the target commit for TAG from `git ls-remote --tags` output on stdin, preferring
# annotated tag target `^{}` over lightweight tag ref.
extract_tag_commit() {
  local tag="$1" refs="$2" resolved
  resolved="$(printf '%s\n' "$refs" | awk -v ref="refs/tags/$tag^{}" '$2 == ref { print $1 }')"
  if [[ -z "$resolved" ]]; then
    resolved="$(printf '%s\n' "$refs" | awk -v ref="refs/tags/$tag" '$2 == ref { print $1 }')"
  fi
  printf '%s' "$resolved"
}

# Resolves TAG on REMOTE_URL via `git ls-remote --tags`, failing closed on query errors.
resolve_remote_tag() {
  local url="$1" tag="$2" refs
  [[ -n "$url" && "$url" != -* ]] || die "refusing invalid git remote URL: $url"
  refs="$(GIT_TERMINAL_PROMPT=0 git ls-remote --tags -- "$url" "refs/tags/$tag" "refs/tags/$tag^{}")" ||
    die "cannot read the tags of $url"
  extract_tag_commit "$tag" "$refs"
}

# Queries REMOTE_URL for TAG via `git ls-remote --tags`, setting PROBED_COMMIT and returning:
#   0 = remote reachable and tag exists (PROBED_COMMIT populated)
#   1 = remote reachable and tag is absent
#   2 = remote query failed (unreachable, auth error, invalid URL)
PROBED_COMMIT=""
probe_remote_tag() {
  local url="$1" tag="$2" refs=""
  PROBED_COMMIT=""
  [[ -n "$url" && "$url" != -* ]] || return 2
  if ! refs="$(GIT_TERMINAL_PROMPT=0 git ls-remote --tags -- "$url" "refs/tags/$tag" "refs/tags/$tag^{}" 2>/dev/null)"; then
    return 2
  fi
  PROBED_COMMIT="$(extract_tag_commit "$tag" "$refs")"
  if [[ -n "$PROBED_COMMIT" ]]; then
    return 0
  fi
  return 1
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

# Ends the script unless FILE has exactly one line equal to PREFIX + WANT.
expect_line() {
  local file="$1" prefix="$2" want="$3" count got
  count="$(awk -v p="$prefix" 'index($0, p) == 1 { n++ } END { print n + 0 }' "$file")"
  [[ "$count" -eq 1 ]] || die "$file does not have exactly one line starting with \"$prefix\" (found $count)"
  got="$(awk -v p="$prefix" 'index($0, p) == 1 { print substr($0, length(p) + 1); exit }' "$file" | tr -d '\r')"
  [[ "$got" == "$want" ]] ||
    die "$file: \"$prefix$got\" does not match PIN (expected \"$prefix$want\"). Run ui-blood/bump.sh --reset."
}

check() {
  local verify_remote="${1:-0}"
  local file sources revs remote_commit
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

  [[ -f "$notices" ]] || die "$notices is missing"
  expect_line "$notices" "Pinned upstream Blood release: " "$upstream_tag"
  expect_line "$notices" "Pinned Ravine fork tag: " "$fork_tag (commit $commit)"

  if [[ "$verify_remote" -eq 1 ]]; then
    remote_commit="$(resolve_remote_tag "$remote_url" "$fork_tag")"
    [[ -n "$remote_commit" ]] || die "$remote_url has no tag $fork_tag"
    [[ "$remote_commit" == "$commit" ]] ||
      die "$remote_url tag $fork_tag points to $remote_commit, not PIN commit $commit"
  fi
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

work=""
inflight_tmp=""
rollback_armed=0
finished=0

# Writes SRC atomically into DST via a same-directory temporary file and rename.
atomic_install() {
  local src="$1" dst="$2" dst_dir tmp_dst
  dst_dir="$(dirname -- "$dst")"
  tmp_dst="$dst_dir/.$(basename -- "$dst").tmp.$$.${RANDOM}"
  inflight_tmp="$tmp_dst"
  cp -- "$src" "$tmp_dst" || die "failed to stage $dst"
  mv -f -- "$tmp_dst" "$dst" || die "failed to replace $dst"
  inflight_tmp=""
}

# Rewrites the one line in FILE starting with PREFIX to PREFIX + VALUE atomically.
edit_line() {
  local file="$1" prefix="$2" value="$3"
  awk -v prefix="$prefix" -v value="$value" '
    index($0, prefix) == 1 { print prefix value; n++; next }
    { print }
    END { exit n != 1 }
  ' "$file" > "$work/edited" || die "$file does not have exactly one line starting with \"$prefix\""
  atomic_install "$work/edited" "$file"
}

# Backs up all four managed files into $work. Rollback is armed ONLY after every backup succeeds,
# and files that existed beforehand are never deleted on rollback.
begin_edit() {
  local file base
  command -v "$blood" >/dev/null || die "no Blood compiler at \`$blood\`: put it on PATH or name it with BLOOD"
  work="$(mktemp -d "${TMPDIR:-/tmp}/ravine-blood-bump.XXXXXX")"
  for file in "$pin" "$manifest" "$lock" "$notices"; do
    base="$(basename -- "$file")"
    if [[ -e "$file" ]]; then
      : > "$work/$base.existed"
      cp -p -- "$file" "$work/$base.bak" || die "failed to back up $file"
    fi
  done
  rollback_armed=1
}

on_exit() {
  set +e
  local file base saved dst_dir tmp_restore restore_failed=0
  local failed_files=()
  if [[ -n "$inflight_tmp" ]]; then
    rm -f -- "$inflight_tmp" 2>/dev/null || true
    inflight_tmp=""
  fi
  if [[ -n "$work" ]]; then
    if [[ $finished -eq 0 && $rollback_armed -eq 1 ]]; then
      for file in "$pin" "$manifest" "$lock" "$notices"; do
        base="$(basename -- "$file")"
        saved="$work/$base.bak"
        if [[ -f "$saved" ]]; then
          dst_dir="$(dirname -- "$file")"
          tmp_restore="$dst_dir/.$base.restore.$$.${RANDOM}"
          if cp -p -- "$saved" "$tmp_restore" 2>/dev/null && mv -f -- "$tmp_restore" "$file" 2>/dev/null; then
            :
          else
            rm -f -- "$tmp_restore" 2>/dev/null || true
            restore_failed=1
            failed_files+=("$file")
          fi
        elif [[ ! -f "$work/$base.existed" ]]; then
          if ! rm -f -- "$file" 2>/dev/null; then
            restore_failed=1
            failed_files+=("$file")
          fi
        fi
      done
      if [[ $restore_failed -eq 1 ]]; then
        echo "ui-blood/bump.sh: ERROR: rollback failed; backups preserved at $work" >&2
        for file in "${failed_files[@]}"; do
          echo "ui-blood/bump.sh: failed to restore $file" >&2
        done
      else
        echo "ui-blood/bump.sh: nothing changed" >&2
      fi
    fi
    if [[ $restore_failed -eq 0 ]]; then
      rm -rf -- "$work" 2>/dev/null || true
    fi
  fi
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Writes the manifest for URL, REV and TOOLCHAIN atomically, then has Blood fetch and write the lock.
apply() {
  render_manifest "$1" "$2" "$3" "${4:-}" > "$work/manifest"
  atomic_install "$work/manifest" "$manifest"
  (cd "$here" && "$blood" pkg lock) || die "blood pkg lock failed"
}

bump() {
  local tag="$1" allow_unreleased="$2" explicit_upstream="$3" explicit_commit="$4"
  local new_upstream version new_commit="" probe_rc=0

  # Match tools/ci/install-blood.sh strict PIN tag contract so bump.sh never writes a PIN that
  # install-blood.sh rejects.
  [[ "$tag" =~ ^ravine-(v([0-9]+\.[0-9]+\.[0-9]+))-r[0-9]+$ ]] ||
    die "$tag is not named ravine-v<major>.<minor>.<patch>-r<N>"
  new_upstream="${BASH_REMATCH[1]}"
  version="${BASH_REMATCH[2]}"
  if [[ -n "$explicit_upstream" ]]; then
    [[ "$explicit_upstream" =~ ^v([0-9]+\.[0-9]+\.[0-9]+)$ ]] ||
      die "--upstream-tag must be named v<major>.<minor>.<patch>, not $explicit_upstream"
    [[ "$explicit_upstream" == "$new_upstream" ]] ||
      die "--upstream-tag $explicit_upstream does not match tag $tag (expected $new_upstream)"
  fi
  if [[ -n "$explicit_commit" ]]; then
    [[ "$explicit_commit" =~ ^[0-9a-f]{40}$ ]] || die "--commit must be a 40-hex commit SHA, not $explicit_commit"
  fi

  read_pin
  [[ -f "$notices" ]] || die "$notices is missing"

  # Resolve and validate the target commit BEFORE entering begin_edit so missing/mismatched tags
  # fail fast without touching any managed file.
  if [[ "$allow_unreleased" -eq 0 ]]; then
    new_commit="$(resolve_remote_tag "$remote_url" "$tag")"
    [[ -n "$new_commit" ]] ||
      die "$remote_url has no tag $tag. Push the tag to the fork first, or pass --allow-unreleased --commit <sha>."
    [[ "$new_commit" =~ ^[0-9a-f]{40}$ ]] || die "tag $tag does not resolve to a commit: $new_commit"
    if [[ -n "$explicit_commit" && "$explicit_commit" != "$new_commit" ]]; then
      die "remote tag $tag on $remote_url points to $new_commit, not --commit $explicit_commit"
    fi
  else
    [[ -n "$explicit_commit" ]] ||
      die "--allow-unreleased requires explicit --commit <40-hex-sha>"
    probe_rc=0
    probe_remote_tag "$remote_url" "$tag" || probe_rc=$?
    case "$probe_rc" in
      0)
        if [[ "$PROBED_COMMIT" != "$explicit_commit" ]]; then
          die "remote tag $tag on $remote_url already exists at $PROBED_COMMIT, not --commit $explicit_commit"
        fi
        ;;
      1) ;;
      *)
        die "cannot verify whether tag $tag exists on $remote_url (remote query failed); refusing --allow-unreleased"
        ;;
    esac
    new_commit="$explicit_commit"
    echo "note: $tag pinned with --allow-unreleased ($new_commit). Push the tag and re-run ui-blood/bump.sh $tag once published." >&2
  fi

  begin_edit

  edit_line "$pin" BLOOD_TOOLCHAIN_VERSION= "$version"
  edit_line "$pin" BLOOD_UPSTREAM_TAG= "$new_upstream"
  edit_line "$pin" BLOOD_FORK_TAG= "$tag"
  edit_line "$pin" BLOOD_FORK_COMMIT= "$new_commit"

  edit_line "$notices" "Pinned upstream Blood release: " "$new_upstream"
  edit_line "$notices" "Pinned Ravine fork tag: " "$tag (commit $new_commit)"

  apply "$fork_url" "$new_commit" "$version"
  check 0
  finished=1
  echo "pinned $fork_url $tag ($new_commit), built with Blood $version"
}

local_blood() {
  local given="$1" checkout head
  [[ -n "$given" && "$given" != -* ]] || die "invalid local checkout path: $given"
  checkout="$(git -C "$given" rev-parse --show-toplevel)" || die "not a Git checkout: $given"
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
  [[ -f "$notices" ]] || die "$notices is missing"
  begin_edit
  edit_line "$notices" "Pinned upstream Blood release: " "$upstream_tag"
  edit_line "$notices" "Pinned Ravine fork tag: " "$fork_tag (commit $commit)"
  apply "$fork_url" "$commit" "$toolchain"
  check 0
  finished=1
  echo "ui-blood builds from $fork_url $fork_tag ($commit)"
}

mode=""
allow_unreleased=0
verify_remote=0
explicit_upstream=""
explicit_commit=""
local_path=""
tag_arg=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check)
      [[ -z "$mode" ]] || usage
      mode="check"
      shift
      ;;
    --verify-remote)
      verify_remote=1
      shift
      ;;
    --reset)
      [[ -z "$mode" ]] || usage
      mode="reset"
      shift
      ;;
    --local-blood)
      [[ -z "$mode" && $# -ge 2 && -n "$2" ]] || usage
      mode="local"
      local_path="$2"
      shift 2
      ;;
    --allow-unreleased)
      allow_unreleased=1
      shift
      ;;
    --upstream-tag)
      [[ $# -ge 2 && -n "$2" ]] || usage
      explicit_upstream="$2"
      shift 2
      ;;
    --commit)
      [[ $# -ge 2 && -n "$2" ]] || usage
      explicit_commit="$2"
      shift 2
      ;;
    -h | --help)
      usage
      ;;
    -*)
      usage
      ;;
    *)
      [[ -z "$tag_arg" ]] || usage
      tag_arg="$1"
      shift
      ;;
  esac
done

case "$mode" in
  check)
    [[ -z "$tag_arg" && "$allow_unreleased" -eq 0 && -z "$explicit_upstream" && -z "$explicit_commit" ]] || usage
    check "$verify_remote"
    echo "ui-blood pin: ok ($fork_tag, $commit)"
    ;;
  reset)
    [[ -z "$tag_arg" && "$allow_unreleased" -eq 0 && "$verify_remote" -eq 0 && -z "$explicit_upstream" && -z "$explicit_commit" ]] || usage
    reset
    ;;
  local)
    [[ -z "$tag_arg" && "$allow_unreleased" -eq 0 && "$verify_remote" -eq 0 && -z "$explicit_upstream" && -z "$explicit_commit" ]] || usage
    local_blood "$local_path"
    ;;
  "")
    [[ -n "$tag_arg" && "$verify_remote" -eq 0 ]] || usage
    bump "$tag_arg" "$allow_unreleased" "$explicit_upstream" "$explicit_commit"
    ;;
esac
