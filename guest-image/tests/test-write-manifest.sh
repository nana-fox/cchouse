#!/usr/bin/env bash
# Regression test for the build.sh P0: guest-controlled CLAUDE_VER must never reach host code.
#   guest-image/tests/test-write-manifest.sh
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
W="$HERE/scripts/write-manifest.py"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
S512="$(printf '%0128d' 0 | tr 0 a)"; S256="$(printf '%064d' 0 | tr 0 b)"
pass=0; failn=0
ok() { pass=$((pass + 1)); }
bad() { echo "FAIL: $*" >&2; failn=$((failn + 1)); }

run() { (cd "$T" && python3 -I "$W" "$T/m.json" debian13-arm64 debian-13-generic-arm64.tar.xz "$S512" "$S256" 12884901888 "$S256" "$S256" "$1" 2.1.333 "${2:-0}") >/dev/null 2>"$T/err"; }

# 1. A normal version is written verbatim as a JSON string; file is 0600.
rm -f "$T/m.json"
if run "2.1.333 (Claude Code)" && python3 -I -c 'import json,sys; m=json.load(open(sys.argv[1])); assert m["claude_code_version"]=="2.1.333 (Claude Code)" and m["network"]["ipv6"] is False and m["capabilities"]==["netmode_dhcp","share_bind"]' "$T/m.json"; then ok; else bad "valid version"; fi
[ "$(stat -f %Lp "$T/m.json")" = 600 ] && ok || bad "manifest mode"
if run on_first_use && python3 -I -c 'import json,sys; m=json.load(open(sys.argv[1])); assert m["claude_code_version"] is None and m["claude_code_install_version"] == "2.1.333" and m["release_policy"] == {"host_ssh_keys_included": False, "claude_code_baked": False}' "$T/m.json"; then ok; else bad "public defaults"; fi
if run '2.1.333' 1 && python3 -I -c 'import json,sys; m=json.load(open(sys.argv[1])); assert all(m["release_policy"].values())' "$T/m.json"; then ok; else bad "local opt-ins"; fi
if run '2.1.334' || run on_first_use 2; then bad "invalid release policy accepted"; else ok; fi

# 2. Injection attempts: rejected, no manifest, no side effects, payload never echoed.
payloads=(
  '2.1.0", "x": __import__("os").system("touch PWNED"), "y": "'
  '2.1.0"; import os; os.system("touch PWNED") #'
  "\$(touch PWNED)"
  '2.1.0
"__import__(\"os\").system(\"touch PWNED\")"'
  '2.1.0 (Claude Code) extra'
  ''
)
for p in "${payloads[@]}"; do
  rm -f "$T/m.json" "$T/PWNED"
  if run "$p"; then bad "accepted: $p"; else ok; fi
  [ ! -e "$T/m.json" ] && ok || bad "manifest written for: $p"
  [ ! -e "$T/PWNED" ] && ok || bad "code executed for: $p"
  grep -q PWNED "$T/err" && bad "payload echoed" || ok
done

# 3. build.sh never interpolates shell values into Python source any more.
if grep -nE 'python3 -( |$)|<<EOM' "$HERE/build.sh" | grep -v "user-data\|meta-data" | grep -q python; then bad "inline python in build.sh"; else ok; fi

# 4. The image masks the serial getty on hvc0 (console is output-only).
grep -q 'mask serial-getty@hvc0.service' "$HERE/files/cch-provision.sh" && ok || bad "serial getty not masked"

echo "write-manifest: $pass passed, $failn failed"
[ "$failn" = 0 ]
