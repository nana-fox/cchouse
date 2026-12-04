#!/usr/bin/env bash
# Exercise L2 base selection and the production manifest/hash checks without opening a VM.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
work="$(cd "$work" && pwd -P)"
trap 'rm -rf -- "$work"' EXIT

swiftc -warnings-as-errors "$ROOT/app/Sources/CCHCore/BaseManifest.swift" "$ROOT/scripts/m1-gate-manifest.swift" \
  -o "$work/parser"
gate="$ROOT/scripts/m1-gate.sh"
sed -n '/^jget() /,/^$/p; /^safe_base_path() /,/^seed_account() /{ /^seed_account() /!p; }; /^run_l2() /,/^run_l2_vm() /{ /^run_l2_vm() /!p; }' \
  "$gate" >"$work/base-functions.sh"

export ROOT WORK="$work/run" FIXTURE_HOME="$work/home" APP="$work/app" FIXTURE_BASE="$work/official" FIXTURE_PARSER="$work/parser"
unset CCH_GATE_BASE CCH_GATE_DMG
mkdir -p "$FIXTURE_HOME" "$APP/Contents/MacOS" "$APP/Contents/Resources/bin" "$FIXTURE_BASE"
for binary in "$APP/Contents/MacOS/cchouse" "$APP/Contents/Resources/bin/cch"; do
  printf '#!/bin/sh\nexit 99\n' >"$binary"
  chmod 755 "$binary"
done
disk_id="$(printf 'b%.0s' {1..64})"
printf '{"disk_id":"%s","manifest_version":"13.1.2"}\n' "$disk_id" >"$APP/Contents/Resources/runtime-manifest.json"
printf 'raw fixture\n' >"$FIXTURE_BASE/debian13-arm64.raw"
printf 'efi fixture\n' >"$FIXTURE_BASE/debian13-arm64.efi"
raw_sha="$(shasum -a 256 <"$FIXTURE_BASE/debian13-arm64.raw" | cut -d' ' -f1)"
efi_sha="$(shasum -a 256 <"$FIXTURE_BASE/debian13-arm64.efi" | cut -d' ' -f1)"
printf '{"disk_id":"%s","version":"13.1.2","built_at":"2026-12-04T00:00:00Z","disk":{"size_bytes":12,"sha256":"%s"},"efi":{"sha256":"%s"}}\n' \
  "$disk_id" "$raw_sha" "$efi_sha" >"$FIXTURE_BASE/manifest.json"

run_gate() {
  mkdir -p "$WORK"
  bash -uo pipefail -s -- "$work/base-functions.sh" <<'SH'
umask 077
BIN="$APP/Contents/Resources/bin"
CCHOUSE_HOME="$WORK/home"
caller_home=""
section() { :; }
log() { printf '%s\n' "$*"; }
pass() { log "$@"; }
fail() { log "$@"; exit 1; }
swiftc() { cp "$FIXTURE_PARSER" "$WORK/gate-manifest"; }
prepare_host_claude() {
  [ -z "$1" ] || return 1
  mkdir -p "$WORK/cache-prep-home/base"
  cp "$FIXTURE_BASE/"* "$WORK/cache-prep-home/base/"
  printf '1.2.3\n'
}
run_l2_vm() { printf 'VM source %s\n' "$1"; }
. "$1"
gate_cache_home() { printf '%s\n' "$FIXTURE_HOME"; }
run_l2
SH
}

cache="$FIXTURE_HOME/Library/Caches/cchouse-gate/base/$disk_id"
run_gate >"$work/miss"
grep -q 'App 通过宿主首启流程准备运行环境' "$work/miss"
cmp "$cache/debian13-arm64.raw" "$FIXTURE_BASE/debian13-arm64.raw"
cmp "$cache/debian13-arm64.efi" "$FIXTURE_BASE/debian13-arm64.efi"
cmp "$cache/manifest.json" "$FIXTURE_BASE/manifest.json"
[ "$(stat -f '%Lp' "$cache")" = 700 ]
run_gate >"$work/hit"
grep -Fq "VM source $cache" "$work/hit"
! grep -q 'App 通过宿主首启流程准备运行环境' "$work/hit"
sed "s/$disk_id/$(printf 'a%.0s' {1..64})/" "$FIXTURE_BASE/manifest.json" >"$cache/manifest.json"
run_gate >"$work/wrong-id"
grep -q 'L2 公共盘缓存不可用，回退' "$work/wrong-id"
grep -Fq "VM source $WORK/cache-prep-home/base" "$work/wrong-id"
cp "$FIXTURE_BASE/manifest.json" "$cache/manifest.json"
printf 'damaged\n' >"$cache/debian13-arm64.efi"
run_gate >"$work/wrong-efi"
grep -Fq "VM source $WORK/cache-prep-home/base" "$work/wrong-efi"

mkdir "$work/other-home" "$work/live-data"
cp -R "$FIXTURE_BASE" "$work/live-data/base"
touch "$work/live-data/layout-version"
if CCH_GATE_BASE="$work/live-data/base" run_gate >"$work/rejected-home"; then exit 1; fi
grep -q '不能指向 cchouse 数据目录' "$work/rejected-home"
printf 'damaged\n' >"$FIXTURE_BASE/debian13-arm64.raw"
if FIXTURE_HOME="$work/other-home" run_gate >"$work/bad-preparation"; then exit 1; fi
grep -q '公共盘 raw 或 EFI SHA-256 不匹配' "$work/bad-preparation"
[ ! -e "$work/other-home/Library/Caches/cchouse-gate" ]
echo 'PASS L2 base cache miss, reuse, mismatched disk ID, corrupt media and real-data refusal'
