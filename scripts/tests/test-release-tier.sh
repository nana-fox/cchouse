#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
cd "$work"
git init -q
git config user.name Fixture
git config user.email fixture
git init -q --bare "$work/remote.git"
git remote add origin "$work/remote.git"
mkdir scripts tools docs
printf '# Exact paths\ndocs/guide.md\ndocs/new.md\n' >scripts/release-tier-allowlist.txt
touch docs/guide.md mixed.swift
git add scripts docs mixed.swift
git commit -qm public
git tag -a v1.2.3 -m fixture
git push -q origin refs/tags/v1.2.3
git tag v9.9.9
cat >tools/gh <<'MOCK'
#!/bin/bash
case "$1" in
  api)
    if [ -e "$PWD/baseline/rows-extra" ]; then
      case "$*" in *".assets"*) ;; *) printf '2025-01-03T00:00:00Z\tv1.2.4\n' ;; esac
    fi
    printf '2025-01-02T00:00:00Z\tv1.2.3\tsha256:%s' "$(printf 'a%.0s' {1..64})"
    case "$*" in *".body"*) printf '\t%s' "$MOCK_PUBLIC_COMMIT" ;; esac
    printf '\n' ;;
  release)
    printf '%s  cchouse-v1.2.3-arm64.dmg\n' "$(printf '%64s' '' | tr ' ' "${CHECKSUM_CHAR:-a}")" ;;
  *) exit 99 ;;
esac
MOCK
chmod +x tools/gh
export PATH="$work/tools:$PATH"
public="$(git rev-parse HEAD)"
export MOCK_PUBLIC_COMMIT="$public"

check() {
  local expected="$1"; shift
  bash "$ROOT/scripts/release-tier.sh" "$@" | python3 -c '
import json, sys
data = json.load(sys.stdin)
assert (data["tier"], data["previous_tag"], data["previous_commit"]) == (sys.argv[1], "v1.2.3", sys.argv[2]), data
assert data["reason"]
' "$expected" "$public"
}
echo changed >docs/guide.md
git commit -qam docs
check light
check heavy --tier heavy
if bash "$ROOT/scripts/release-tier.sh" --tier light; then exit 1; fi
echo mixed >mixed.swift
git commit -qam mixed
check heavy
check light --head HEAD^
git reset -q --hard HEAD^
git mv docs/guide.md docs/new.md
git commit -qm renamed
check heavy
git reset -q --hard HEAD^
echo new >docs/new.md
git add docs/new.md
git commit -qm added
check heavy
git reset -q --hard HEAD^
chmod +x docs/guide.md
git commit -qam executable
check heavy
git tag -f v1.2.3 >/dev/null
bash "$ROOT/scripts/release-tier.sh" | python3 -c 'import json,sys; assert json.load(sys.stdin)["tier"] == "heavy"'
echo 'PASS full public-tag diff, exact allowlist, new/renamed/mode/mixed paths and force-heavy'

git reset -q --hard "$public"
printf 'network change\n' >mixed.swift
git commit -qam network
git tag -a v1.2.4 -m base-only
git push -q origin refs/tags/v1.2.4
printf 'docs only after base-only release\n' >docs/guide.md
git commit -qam docs
mkdir -p baseline
touch baseline/rows-extra
git tag -d v1.2.3 > /dev/null
git fetch -q origin tag v1.2.3
check heavy
echo 'PASS a base-only release cannot omit intervening product changes'

CHECKSUM_CHAR=b bash "$ROOT/scripts/release-tier.sh" | python3 -c   'import json,sys; p=json.load(sys.stdin); assert p["tier"] == "heavy" and "disagree" in p["reason"]'

# Exercise compare-and-create and exact-owner deletion with real Git transport in the fixture.
ref=refs/notes/cchouse-latest-lock
newer="$(git rev-parse refs/tags/v1.2.4)"
older="$(git rev-parse refs/tags/v1.2.3)"
git push -q --no-follow-tags --force-with-lease="$ref:" origin "$newer:$ref"
if git push -q --no-follow-tags --force-with-lease="$ref:" origin "$older:$ref" >"$work/locked.log" 2>&1; then
  echo 'a second publisher acquired the same Latest lock' >&2
  exit 1
fi
[ "$(git ls-remote --refs origin "$ref")" = "$newer"$'\t'"$ref" ]
git push -q --no-follow-tags --force-with-lease="$ref:$newer" origin ":$ref"
echo 'PASS Git transport rejects a competing Latest promotion lease'

# A moved public tag cannot claim the prior App's unchanged asset and release marker.
git tag -fa v1.2.3 HEAD^ -m moved >/dev/null
git push -q --force origin refs/tags/v1.2.3
bash "$ROOT/scripts/release-tier.sh" | python3 -c   'import json,sys; p=json.load(sys.stdin); assert p["tier"] == "heavy" and "commit" in p["reason"], p'
echo 'PASS shifted tag cannot masquerade as the published App commit'
