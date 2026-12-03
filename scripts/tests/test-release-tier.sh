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
printf '#!/bin/sh\nprintf "2025-01-02T00:00:00Z\\tv1.2.3\\n"\n' >tools/gh
chmod +x tools/gh
export PATH="$work/tools:$PATH"
public="$(git rev-parse HEAD)"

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
