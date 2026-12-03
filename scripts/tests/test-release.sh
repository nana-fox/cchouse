#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 -I - "$ROOT" <<'PY'
import hashlib
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile

source = Path(sys.argv[1])
with tempfile.TemporaryDirectory() as temp:
    root = Path(temp)
    for directory in ("tools", "scripts/tests", "app/Resources", "app/scripts", "guest-image/tests"):
        (root / directory).mkdir(parents=True)
    for name in ("release.sh", "release-test-stage.sh"):
        shutil.copy2(source / "scripts" / name, root / "scripts")
    info = {"CFBundleShortVersionString": "0.1.6", "CCHGitCommit": "fixture"}
    (root / "app/Resources/Info.plist").write_bytes(plistlib.dumps(info))

    def script(name, contents):
        path = root / name
        path.write_text("#!/usr/bin/env bash\nset -euo pipefail\n" + contents + "\n")
        path.chmod(0o755)

    script("tools/git", r'''
case "$1" in
  status) exit 0 ;;
  show-ref) [ "$CASE" = local ] && exit 0; exit 1 ;;
  ls-remote)
    [ "${*:2}" = '--exit-code --tags --refs origin refs/tags/v0.1.6' ]
    case "$CASE" in
      remote) printf 'fixture refs/tags/v0.1.6\n' ;;
      unavailable) exit 128 ;;
      *) exit 2 ;;
    esac ;;
  rev-parse) printf 'fixture\n' ;;
  *) exit 99 ;;
esac
''')
    script("tools/swift", r'''
[ "$CCH_NETHELPER" = "$CCH_GATEWAY_LIB_DIR/cch-nethelper" ] && [ -x "$CCH_NETHELPER" ]
echo reached-tests
''')
    script("tools/cargo", r'''
[[ "$*" == *"build --manifest-path "* && "$*" == *"--locked --release --target aarch64-apple-darwin"* ]]
while [ "$1" != --target-dir ]; do shift; done
target="$2"
[ ! -e "$target" ]
mkdir -p "$target/aarch64-apple-darwin/release"
touch "$target/aarch64-apple-darwin/release/libcch_gateway.a" "$target/aarch64-apple-darwin/release/cch-nethelper"
chmod +x "$target/aarch64-apple-darwin/release/cch-nethelper"
echo built-rust
''')
    for test in ("guest-image/tests/test-first-use-claude.sh", "scripts/tests/test-build-dmg.sh",
                 "scripts/tests/test-release.sh", "scripts/privacy-audit.sh"):
        script(test, ':')
    script("app/scripts/build-app.sh", r'''
[ "$1" = --release ]
test -f "$CCH_RELEASE_BUILD_MARKER"
test -f "$CCH_GATEWAY_LIB_DIR/libcch_gateway.a"
test -f "$CCH_GATEWAY_LIB_DIR/cch-nethelper"
mkdir -p app/build/cchouse.app/Contents
cp app/Resources/Info.plist app/build/cchouse.app/Contents/
''')
    script("scripts/build-dmg.sh", r'''
[ "$CODESIGN_IDENTITY" = 'Developer ID Application: Fixture' ]
[ "$NOTARY_PROFILE" = fixture-notary ]
[ -z "${CCH_ALLOW_ADHOC+x}" ]
[[ "$3" == "$FINAL_OUT"/.cch-release.*/package ]]
mkdir -p "$3"
printf dmg > "$3/cchouse-$1-arm64.dmg"
printf 'private sums' > "$3/SHA256SUMS"
''')
    script("tools/hdiutil", r'''
if [ "$1" = attach ]; then
  [[ "$2" == */candidate.dmg ]]
  cp -R app/build/cchouse.app "$6/"
else
  [ "$1" = detach ]
  rm -r -- "$2/cchouse.app"
fi
''')
    script("tools/codesign", r'''
[[ "$*" == *"anchor apple generic"* && "$*" == *"1.2.840.113635.100.6.1.13"* ]]
[ "$CASE" != bad-chain ]
echo signed
''')
    script("tools/xcrun", r'''
[ "$1 $2" = 'stapler validate' ]
[[ "$3" == */candidate.dmg ]]
[ "$CASE" != no-ticket ]
echo ticket
''')
    script("tools/spctl", r'''
[ "${*:1:5}" = '--assess --type open --context context:primary-signature' ]
[[ "$6" == */candidate.dmg ]]
[ "$CASE" != gatekeeper-fails ]
echo gatekeeper
''')
    script("scripts/release-smoke.sh", r'''
test -f "$1/Contents/Info.plist"
[ "$#" -eq 1 ]
[ ! -e "$FINAL_OUT/cchouse-v0.1.6-arm64.dmg" ]
[ "$(cat "$FINAL_OUT/SHA256SUMS")" = 'base-checksum  base.tar.zst' ]
echo "PASS fresh"
[ "$CASE" != smoke-fails ]
echo "PASS outdated"
echo "PASS retain"
''')

    def run(case, **overrides):
        output = root / case
        output.mkdir()
        (output / "SHA256SUMS").write_text("base-checksum  base.tar.zst\n")
        env = dict(os.environ, PATH=f"{root}/tools:{os.environ['PATH']}", CASE=case, FINAL_OUT=str(output),
                   CODESIGN_IDENTITY="Developer ID Application: Fixture", NOTARY_PROFILE="fixture-notary")
        env.pop("CCH_ALLOW_ADHOC", None)
        env.update(overrides)
        result = subprocess.run(["bash", root / "scripts/release.sh", "v0.1.6", "--out", output],
                                env=env, text=True, capture_output=True, timeout=30)
        return result, output

    for case, message, overrides in [
        ("local", "local tag already exists", {}),
        ("remote", "remote tag already exists", {}),
        ("unavailable", "unable to check remote tags", {}),
        ("adhoc", "CCH_ALLOW_ADHOC is forbidden", {"CCH_ALLOW_ADHOC": "1"}),
        ("no-identity", "must select a Developer ID", {"CODESIGN_IDENTITY": "-"}),
        ("no-profile", "NOTARY_PROFILE is required", {"NOTARY_PROFILE": ""}),
    ]:
        result, output = run(case, **overrides)
        assert result.returncode != 0 and message in result.stderr, result
        assert "built-rust" not in result.stdout, result
        assert [p.name for p in output.iterdir()] == ["SHA256SUMS"]
        print(f"PASS release rejects {case}")

    for case in ("bad-chain", "no-ticket", "gatekeeper-fails", "smoke-fails"):
        result, output = run(case)
        assert result.returncode != 0 and "verified DMG" not in result.stdout, result
        assert set(p.name for p in output.iterdir()) == {"SHA256SUMS"}
        assert (output / "SHA256SUMS").read_text() == "base-checksum  base.tar.zst\n"
        print(f"PASS {case} leaves canonical artifacts untouched")

    result, output = run("success")
    assert result.returncode == 0 and "verified DMG" in result.stdout, result
    stages = ("built-rust", "reached-tests", "signed", "ticket", "gatekeeper", "PASS fresh", "PASS outdated", "PASS retain", "verified DMG")
    positions = [result.stdout.index(stage) for stage in stages]
    assert positions == sorted(positions), result
    assert (output / "release-smoke.log").read_text().splitlines() == ["PASS fresh", "PASS outdated", "PASS retain"]
    dmg = output / "cchouse-v0.1.6-arm64.dmg"
    digest = hashlib.sha256(dmg.read_bytes()).hexdigest()
    assert (output / "SHA256SUMS").read_text() == f"base-checksum  base.tar.zst\n{digest}  {dmg.name}\n"
    print("PASS Rust ordering, Developer ID and ticket, three smokes, canonical artifacts")

    # Run the real build-app.sh preflight in a different fixture, without fetching or compiling.
    stale_app = root / "stale-app"
    (stale_app / "app/scripts").mkdir(parents=True)
    (stale_app / "rust/cch-gateway/include").mkdir(parents=True)
    shutil.copy2(source / "app/scripts/build-app.sh", stale_app / "app/scripts")
    header = stale_app / "rust/cch-gateway/include/cch_gateway.h"
    header.touch()
    vendored = stale_app / "app/Sources/CCHGatewayC/include"
    vendored.mkdir(parents=True)
    (vendored / header.name).touch()
    binaries = stale_app / "binaries"
    binaries.mkdir()
    gateway = binaries / "libcch_gateway.a"
    gateway.touch()
    helper = binaries / "cch-nethelper"
    helper.touch()
    helper.chmod(0o755)
    marker = stale_app / "marker"
    marker.touch()
    for artifact in (gateway, helper):
        os.utime(artifact, (1000, 1000))
    xray = stale_app / "fake-xray.zip"
    xray.touch()
    env = dict(os.environ, CCH_GATEWAY_LIB_DIR=str(binaries), CCH_RELEASE_BUILD_MARKER=str(marker), CCH_XRAY_ZIP=str(xray))

    def preflight():
        return subprocess.run(["bash", stale_app / "app/scripts/build-app.sh", "--release"],
                              env=env, text=True, capture_output=True, timeout=10)

    result = preflight()
    assert result.returncode != 0 and "stale Rust release artifact" in result.stderr, result
    fresh = marker.stat().st_mtime + 2
    os.utime(gateway, (fresh, fresh))
    result = preflight()
    assert result.returncode != 0 and "stale Rust release artifact" in result.stderr and "cch-nethelper" in result.stderr, result
    os.utime(helper, (fresh, fresh))
    result = preflight()
    assert result.returncode != 0 and "xray archive SHA-256 mismatch" in result.stderr, result
    print("PASS release build-app rejects both stale Rust inputs and accepts fresh inputs")
PY
