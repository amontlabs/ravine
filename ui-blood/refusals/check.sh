#!/bin/sh
# Checks what `blood check` must refuse of a secret's bytes (`src/secret.blood`).
#
# Each `*.blood` here is one mistake. It is checked alone, as one more file of a copy of this package, and must be
# refused exactly once: with the kind its first line ends on and, when its second line is `/// expect: TEXT`, with
# TEXT in the refusal. The copy is checked without any of them before and after, and must be accepted both times, so
# a refusal is the fixture's own. `package.blood` keeps these files out of the package (`unloaded`).
#
# The compiler does not say where a call is written, so two counts of the sources follow: only `src/secret.blood`
# is of the namespace that can open a `SecretBytes`, and only it, the two services and their fakes name the calls
# that fill or read plain bytes of a secret.
#
#   ui-blood/refusals/check.sh [path/to/blood]      default: $BLOOD, then `blood` on PATH
set -u
unset CDPATH BLOOD_DB
BLOOD_DAEMON=0
export BLOOD_DAEMON
blood=${1:-${BLOOD:-blood}}
script_dir=$(dirname -- "$0") || exit 1
here=$(cd -- "$script_dir" && pwd -P) || exit 1
pkg=$(cd -- "$here/.." && pwd -P) || exit 1
case "$blood" in
    */*)
        blood_dir=$(cd -- "$(dirname -- "$blood")" && pwd -P) || { echo "FAIL: no Blood compiler at $blood" >&2; exit 2; }
        blood="$blood_dir/$(basename -- "$blood")"
        ;;
esac
command -v "$blood" >/dev/null 2>&1 || { echo "FAIL: no Blood compiler at \`$blood\`: put it on PATH or name it" >&2; exit 2; }
pinned=$(sed -n 's/^BLOOD_TOOLCHAIN_VERSION=//p' "$pkg/PIN")
case "$("$blood" --version 2>/dev/null)" in
    "blood $pinned "*) ;;
    *) echo "FAIL: \`$blood\` is not Blood $pinned, the version ui-blood/PIN names" >&2; exit 2 ;;
esac
tmp=$(mktemp -d) || exit 1
[ -n "$tmp" ] || exit 1
cleanup() { [ -n "${tmp:-}" ] && rm -rf -- "$tmp"; }
trap cleanup EXIT
trap 'cleanup; trap - EXIT; exit 130' INT
trap 'cleanup; trap - EXIT; exit 143' TERM

# The copy: the manifest, the lock, the sources, and the fixtures where the manifest leaves them out. Tests are not
# copied: no fixture reads them.
ws="$tmp/ravine"
probe="$ws/src/zz_refusal_probe.blood"
mkdir -p -- "$ws/src" "$ws/refusals" || exit 1
cp -- "$pkg/package.blood" "$pkg/package.lock" "$ws/" || exit 1
cp -- "$here"/*.blood "$ws/refusals/" || exit 1
for f in "$pkg"/src/*.blood; do
    case "$f" in
        *_tests.blood | */zz_refusal_probe.blood) continue ;;
    esac
    cp -- "$f" "$ws/src/" || exit 1
done

fail=0
checked=0

# Runs `blood check` on the copy: sets `out` and `rc`.
check_copy() {
    rc=0
    out=$(cd -- "$ws" && "$blood" --db "$tmp/db" --color never check . 2>&1) || rc=$?
}

# The copy as it is must be accepted. $1 says when.
accepted() {
    check_copy
    if [ "$rc" -ne 0 ]; then
        printf 'FAIL: the package is refused %s\n' "$1"
        printf '%s\n' "$out" | head -n 8
        fail=1
        return 1
    fi
}

# One fixture's verdict: $1 its name, $2 the kind, $3 the text expected or nothing.
verdict() {
    if [ "$rc" -eq 0 ]; then
        printf 'FAIL %s: accepted\n' "$1"
        return 1
    fi
    if [ "$rc" -ne 1 ]; then
        printf 'FAIL %s: the compiler exited %s\n' "$1" "$rc"
        printf '%s\n' "$out" | head -n 5
        return 1
    fi
    if printf '%s\n' "$out" | grep -q '^blood trap:'; then
        printf 'FAIL %s: the compiler trapped\n' "$1"
        printf '%s\n' "$out" | grep '^blood trap:'
        return 1
    fi
    stages=$(printf '%s\n' "$out" | grep -E '^\[[a-z_][a-z_]*\] ')
    errors=$(printf '%s\n' "$out" | grep '^error:' | grep -Fxv 'error: 1 definition(s) refused')
    if [ -n "$errors" ]; then
        printf 'FAIL %s: an error that is no refusal\n' "$1"
        printf '%s\n' "$errors"
        return 1
    fi
    count=$(printf '%s\n' "$stages" | grep -c .)
    if [ "$count" -ne 1 ]; then
        printf 'FAIL %s: expected 1 refusal, got %s\n' "$1" "$count"
        printf '%s\n' "$stages"
        return 1
    fi
    if ! printf '%s\n' "$stages" | grep -Eq "^\[[a-z_][a-z_]*\] rejected $2([^a-z0-9_]|\$)"; then
        printf 'FAIL %s: wanted %s\n' "$1" "$2"
        printf '%s\n' "$stages"
        return 1
    fi
    if [ -n "$3" ] && ! printf '%s\n' "$stages" | grep -Fq -- "$3"; then
        printf "FAIL %s: wanted a refusal that says '%s'\n" "$1" "$3"
        printf '%s\n' "$stages"
        return 1
    fi
    printf 'ok   %s: %s\n' "$1" "$2"
}

accepted 'before any fixture' || exit 1
for f in "$here"/*.blood; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    name=$(basename -- "$f" .blood) || exit 1
    checked=$((checked + 1))
    kind=$(sed -n '1s/.*: \([a-z0-9_][a-z0-9_]*\)\.$/\1/p' "$f")
    if [ -z "$kind" ]; then
        printf 'FAIL %s: first line names no refusal kind\n' "$name"
        fail=1
        continue
    fi
    expect=$(sed -n '2s|^/// expect: \(.*\)$|\1|p' "$f")
    cp -- "$f" "$probe" || exit 1
    check_copy
    rm -f -- "$probe"
    verdict "$name" "$kind" "$expect" || fail=1
done
if [ "$checked" -eq 0 ]; then
    echo 'FAIL: no refusal fixtures found'
    fail=1
fi
accepted 'after the fixtures' || true

# Where the calls are written, which no refusal says.
homes=$(grep -lE '^[[:space:]]*namespace[[:space:]]+ravine\.secret([^a-z0-9_.]|$)' "$pkg"/src/*.blood | sed "s|^$pkg/||" | tr '\n' ' ')
if [ "$homes" = 'src/secret.blood ' ]; then
    echo 'ok   namespace ravine.secret: src/secret.blood alone'
else
    printf 'FAIL namespace ravine.secret: declared in %s\n' "${homes:-no file}"
    fail=1
fi
plain=
for f in "$pkg"/src/*.blood; do
    case "$f" in
        *_tests.blood | */fakes.blood | */presenter.blood | */secret.blood) continue ;;
    esac
    found=$(grep -nE '(secret_take|read_preview_key|preview_open)[[:space:]]*\(' "$f" | sed "s|^|${f#"$pkg"/}:|")
    [ -z "$found" ] || plain="$plain$found
"
done
if [ -z "$plain" ]; then
    echo 'ok   plain bytes of a secret: named in presenter.blood, fakes.blood and secret.blood alone'
else
    echo 'FAIL plain bytes of a secret are named outside secret.blood:'
    printf '%s' "$plain"
    fail=1
fi
exit $fail
