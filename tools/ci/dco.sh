#!/usr/bin/env bash
# Checks that every non-merge commit in BASE..HEAD carries a valid DCO Signed-off-by trailer.
#
#   tools/ci/dco.sh BASE HEAD
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "usage: $0 <base-rev> <head-rev>" >&2
  exit 2
fi

base=$1
head=$2
# Name followed by <local@domain.tld>
pat='^[^<>[:space:]][^<>]*[[:space:]]+<[^[:space:]<>@]+@[^[:space:]<>@]+\.[^[:space:]<>@]+>$'

total=0
missing=()

while IFS= read -r sha; do
  [ -n "$sha" ] || continue
  total=$((total + 1))
  ok=0
  while IFS= read -r val; do
    val=${val#"${val%%[![:space:]]*}"}
    val=${val%"${val##*[![:space:]]}"}
    if [[ "$val" =~ $pat ]]; then
      ok=1
      break
    fi
  done < <(git show -s --format='%(trailers:key=Signed-off-by,valueonly)' "$sha")
  if [ "$ok" -eq 0 ]; then
    missing+=("$sha")
  fi
done < <(git rev-list --no-merges "${base}..${head}")

if [ "${#missing[@]}" -gt 0 ]; then
  echo "DCO check failed: ${#missing[@]} of $total commit(s) missing a valid Signed-off-by trailer." >&2
  echo >&2
  for sha in "${missing[@]}"; do
    git show -s --format='  %h %s' "$sha" >&2
  done
  echo >&2
  echo "Sign off each commit to certify the Developer Certificate of Origin (https://developercertificate.org/):" >&2
  echo "  git rebase --signoff ${base}" >&2
  echo "  git push --force-with-lease" >&2
  exit 1
fi

echo "DCO check ok: $total non-merge commit(s) signed off."
