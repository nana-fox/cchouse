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
mkdir -p scripts/tests tools docs app/Resources app/Sources/CCHouseKit/UI
cp "$ROOT/scripts/release-tier-allowlist.txt" scripts/
cat >app/Resources/Info.plist <<'PLIST'
<plist version="1.0"><dict>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.2.3</string>
<key>CFBundleIdentifier</key><string>com.cchouse.app</string>
</dict></plist>
PLIST
touch scripts/tests/test-fixture.sh
chmod +x scripts/tests/test-fixture.sh
touch docs/guide.md mixed.swift
git add scripts docs app mixed.swift
git commit -qm public
git tag -a v1.2.3 -m fixture
git push -q origin refs/tags/v1.2.3
git tag v9.9.9
cat >tools/gh <<'MOCK'
#!/bin/bash
echo "$1" >>"$PWD/gh-calls.log"
if [ -n "${GH_FAULT:-}" ] && [ "$(grep -cx "$1" "$PWD/gh-calls.log")" -le 2 ]; then
  printf 'partial output\n'
  printf '%s\n' "$GH_FAULT" >&2
  exit 1
fi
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
printf '#!/bin/bash\nexit 0\n' >tools/sleep
chmod +x tools/gh tools/sleep
export PATH="$work/tools:$PATH"
public="$(git rev-parse HEAD)"
export MOCK_PUBLIC_COMMIT=-

check() {
  local expected="$1"; shift
  bash "$ROOT/scripts/release-tier.sh" "$@" | python3 -c '
import json, sys
data = json.load(sys.stdin)
assert (data["tier"], data["previous_tag"], data["previous_commit"]) == (sys.argv[1], "v1.2.3", sys.argv[2]), data
assert data["reason"]
' "$expected" "$public"
}
reject_override() {
  local detail="$1"
  if bash "$ROOT/scripts/release-tier.sh" --tier light --reason "display-only change" >mask.log 2>&1; then
    echo "Accepted a prohibited light override" >&2
    exit 1
  fi
  grep -Fq "$detail" mask.log
}

echo changed >docs/guide.md
git commit -qam docs
check light
check heavy --tier heavy
# A short outage must not raise the tier or change the baseline. A refusal is not asked twice.
: >gh-calls.log
GH_FAULT='Get "https://api.github.com/repos": EOF' RELEASE_RETRY_LOG="$work/retry.log" check light
[ "$(grep -cx api gh-calls.log) $(grep -cx release gh-calls.log) $(grep -c 'retrying in' retry.log)" = '3 3 4' ]
: >gh-calls.log
GH_FAULT='gh: Not Found (HTTP 404)' bash "$ROOT/scripts/release-tier.sh" 2>/dev/null | grep -q '"tier": "heavy".*could not verify'
[ "$(cat gh-calls.log)" = api ]
echo 'PASS baseline queries survive a short outage and stop at a refusal'
if bash "$ROOT/scripts/release-tier.sh" --tier light; then exit 1; fi
# The real presentation file can ship alone. A candidate cannot use a policy
# edit to cover a mixed change, even with a reasoned light override.
spec=app/Sources/CCHouseKit/UI/Specs/AccountTxnStatus.swift
mkdir -p "$(dirname "$spec")"
cp "$ROOT/$spec" "$spec"
git add "$spec"
git commit -qm 'transaction status copy'
check light
for path in app/Sources/CCHCore/Appearance.swift app/Sources/CCHouseKit/{AccountTxn,VMFactory}.swift \
  rust/cch-guestd/src/linux/desktop_apps/wire.rs app/Resources/cchouse.entitlements; do
  mkdir -p "$(dirname "$path")"
  printf 'fixture\n' >"$path"
  git add -- "$path"
  git commit -qm "mix display with $path"
  check heavy
  reject_override "$path"
  printf '%s\n' "$path" >>scripts/release-tier-allowlist.txt
  git commit -qam "attempt to allow $path"
  check heavy
  reject_override "$path"
  git reset -q --hard HEAD~2
done
git reset -q --hard HEAD^
echo 'PASS isolated transaction copy is light, mixed core changes stay heavy even with policy edits'
echo mixed >mixed.swift
git commit -qam mixed
check heavy
check light --head HEAD^
check light --tier light --reason "fixture review"
git reset -q --hard HEAD^
git mv docs/guide.md docs/new.md
git commit -qm renamed
check light
git reset -q --hard HEAD^
echo new >docs/new.md
git add docs/new.md
git commit -qm added
check light
git reset -q --hard HEAD^
printf '#!/bin/sh\ntrue\n' >scripts/tests/test-fixture.sh
git commit -qam 'update existing executable test'
check light
sed -i.bak 's/>1.2.3</>1.2.4</; s/>1</>2</' app/Resources/Info.plist
git commit -qam version
check light
sed -i.bak 's/com.cchouse.app/com.cchouse.fixture/' app/Resources/Info.plist
git commit -qam 'change bundle identity'
check heavy
reject_override 'hard release boundary'
git reset -q --hard HEAD^
# Shipped DMG bytes and security boundaries: heavy, with no override.
for path in rust/test.md guest-image/example app/Sources/CCHGatewayC/header.h \
  app/Sources/CCHCore/example.md app/Sources/cchouse/main.swift app/Sources/CCHouseKit/AccountRuntime.swift \
  runtime-manifest.json cchouse.entitlements app/Package.swift app/Package.resolved Cargo.lock \
  app/Resources/Packages.gz scripts/dmg-package.sh scripts/build-dmg.sh scripts/build-app-extra.sh \
  scripts/release-network.py app/scripts/build-app.sh; do
  mkdir -p "$(dirname "$path")"
  printf 'fixture\n' >"$path"
  git add -- "$path"
  git commit -qm "change $path"
  check heavy
  reject_override "$path"
  git reset -q --hard HEAD^
done
echo 'PASS shipped bytes and security boundaries stay heavy without override'
# UI sheets that edit nodes, backups or the base image, and the CLI: heavy by default, maintainer override allowed.
for path in app/Sources/CCHouseKit/UI/{NodeSheet,BackupSheets,BaseSetupView}.swift \
  cli/Sources/cch/main.swift cli/Package.swift scripts/new-helper.sh; do
  mkdir -p "$(dirname "$path")"
  printf 'fixture\n' >"$path"
  case "$path" in *.sh) chmod +x "$path" ;; esac
  git add -- "$path"
  git commit -qm "change $path"
  check heavy
  check light --tier light --reason "maintainer reviewed $path"
  git reset -q --hard HEAD^
done
echo 'PASS override-only paths default to heavy and accept a reasoned light override'
# Pipeline, CI and install files do not change DMG bytes: light, including executable scripts.
for path in .github/workflows/ci.yml install.sh scripts/release.sh scripts/release-smoke.sh \
  scripts/release-test-stage.sh scripts/release-acceptance.py scripts/release-tier.sh scripts/m1-gate.sh \
  scripts/m1-gate-kit.py scripts/privacy-audit.sh scripts/privacy-audit.py scripts/check-release-test-hooks.sh \
  scripts/ci-native.sh scripts/ci-scope.py scripts/run-shell-tests.py; do
  mkdir -p "$(dirname "$path")"
  printf 'fixture\n' >"$path"
  case "$path" in *.sh) chmod +x "$path" ;; esac
  git add -- "$path"
  git commit -qm "change $path"
  check light
  git reset -q --hard HEAD^
done
echo 'PASS release pipeline, CI and install scripts are light'
printf 'mixed.swift\n' >>scripts/release-tier-allowlist.txt
git commit -qam 'change the tier policy itself'
check heavy
check light --tier light --reason "policy review"
git reset -q --hard HEAD^
echo 'PASS a candidate cannot widen its own automatic light scope'
chmod +x docs/guide.md
git commit -qam executable
check heavy
reject_override 'unsupported mode'
git reset -q --hard HEAD^
ln -s guide.md docs/linked.md
git add docs/linked.md
git commit -qm symlink
reject_override 'non-regular path'
git reset -q --hard HEAD^
ln -s ../install.sh scripts/linked.sh
git add scripts/linked.sh
git commit -qm 'script symlink'
reject_override 'non-regular path'
git reset -q --hard HEAD^
mkdir -p .github/workflows
printf 'fixture\n' >.github/workflows/ci.yml
chmod +x .github/workflows/ci.yml
git add .github
git commit -qm 'executable workflow'
reject_override 'unsupported mode'
git reset -q --hard HEAD^
git tag -f v1.2.3 >/dev/null
reject_override 'public remote'
git push -q --force origin refs/tags/v1.2.3
reject_override 'not annotated'
git tag -fa v1.2.3 "$public" -m fixture >/dev/null
git push -q --force origin refs/tags/v1.2.3
echo 'PASS markerless annotated baseline, glob additions and renames, version-only plist and hard boundaries'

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

# A moved public tag cannot claim the prior App's unchanged asset and release marker.
export MOCK_PUBLIC_COMMIT="$public"
git tag -fa v1.2.3 HEAD^ -m moved >/dev/null
git push -q --force origin refs/tags/v1.2.3
bash "$ROOT/scripts/release-tier.sh" | python3 -c   'import json,sys; p=json.load(sys.stdin); assert p["tier"] == "heavy" and "commit" in p["reason"], p'
echo 'PASS shifted tag cannot masquerade as the published App commit'
