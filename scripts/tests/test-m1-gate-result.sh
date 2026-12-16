#!/usr/bin/env bash
# Real gate, public disk checks, manifest parser, report and acceptance. Stub the mounted
# App, the VM work, and checkout metadata. Never start a VM or use a real data directory.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 -I - "$ROOT" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile

source = Path(sys.argv[1])
commit = "1" * 40
version = "13.1.2"
disk = b"fixture raw image"
efi = b"fixture EFI"
disk_sha = hashlib.sha256(disk).hexdigest()
disk_id = "b" * 64
guards = ("directory-mode", "directory-owner", "existing-result", "changed-image", "detach-failed")


def digest(data):
    return hashlib.sha256(data).hexdigest()


with tempfile.TemporaryDirectory(prefix="cch-l2-result-") as directory:
    work = Path(directory)
    repo = work / "repo"
    tools = work / "tools"
    tools.mkdir()
    for rel in ("scripts/m1-gate.sh", "scripts/m1-gate-kit.py", "scripts/m1-gate-manifest.swift", "scripts/release-acceptance.py"):
        target = repo / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source / rel, target)

    gate = repo / "scripts/m1-gate.sh"
    vm_stub = """run_l2_vm() {
  test "$1" = "$CCH_GATE_BASE" || { fail "VM received the wrong base"; return; }
  printf 'boot fixture\\n' >"$TEST_VM_RUN"
  if [ "$TEST_CASE" = app-exits ]; then
    /usr/bin/true &
    APP_PID=$!
    wait "$APP_PID"
  fi
  if [ "$TEST_CASE" = changed-image ]; then printf 'changed\\n' >>"$CCH_GATE_DMG"; fi
  pass 'fixture VM completed'
}
"""
    content, replacements = re.subn(r"(?ms)^run_l2_vm\(\) \{\n.*?^\}\n",
                                    lambda _: vm_stub, gate.read_text(), count=1)
    assert replacements == 1, "RED: missing seam after candidate base verification"
    gate.write_text(content)

    parser = work / "manifest-parser"
    subprocess.run(["swiftc", "-warnings-as-errors", source / "app/Sources/CCHCore/BaseManifest.swift",
                    repo / "scripts/m1-gate-manifest.swift", "-o", parser], check=True)

    def stub(name, text):
        path = tools / name
        path.write_text("#!/usr/bin/env bash\nset -euo pipefail\n" + text + "\n")
        path.chmod(0o755)

    stub("git", '''
case "$3" in
  rev-parse) printf '%s\\n' "$TEST_SOURCE_COMMIT" ;;
  diff|status) exit 0 ;;
  *) exit 99 ;;
esac
''')
    stub("hdiutil", '''
case "$1" in
  attach)
    while [ "$1" != -mountpoint ]; do shift; done
    printf '%s\\n' "$2" >"$TEST_MOUNT"
    app="$2/cchouse.app/Contents"
    mkdir -p "$app/MacOS" "$app/Resources/bin"
    cp "$TEST_INFO" "$app/Info.plist"
    mkdir -p "$app/Resources/guest"
    cp "$TEST_RUNTIME" "$app/Resources/runtime-manifest.json"
    cp "$TEST_INDEX" "$app/Resources/Packages.gz"
    cp "$TEST_GUEST" "$app/Resources/guest/cch-guestd"
    touch "$app/MacOS/cchouse" "$app/Resources/bin/cch"
    chmod +x "$app/MacOS/cchouse" "$app/Resources/bin/cch"
    ;;
  detach) [ "$TEST_CASE" != detach-failed ] ;;
  *) exit 99 ;;
esac
''')
    stub("screencapture", r'''
[ "$1" = -x ] && [ "$2" = -i ]
printf '\211PNG\r\n\032\n%s' "$(basename "$(dirname "$3")")" >"$3"
''')
    stub("stat", '''
if [ "$TEST_CASE" = directory-owner ] && [ "$*" = "-f %Lp:%u $CCH_GATE_REPORT_DIR" ]; then
  printf '700:-1\\n'
else
  exec /usr/bin/stat "$@"
fi
''')
    stub("swiftc", '''
while [ "$1" != -o ]; do shift; done
cp "$TEST_PARSER" "$2"
''')
    nodes = work / "nodes"
    nodes.write_text("exit=socks5://fixture_gate_user:fixture_gate_password@192.0.2.55:1080\n")
    nodes.chmod(0o600)

    def image(name, base_version=version, raw=disk, firmware=efi, identity=disk_id):
        path = work / name
        path.mkdir()
        manifest = {
            "version": base_version, "disk_id": identity, "built_at": "2026-12-04T00:00:00Z",
            "disk": {"sha256": disk_sha, "size_bytes": len(raw)}, "efi": {"sha256": digest(efi)},
        }
        for item, data in (("manifest.json", json.dumps(manifest).encode()),
                           ("debian13-arm64.raw", raw), ("debian13-arm64.efi", firmware)):
            (path / item).write_bytes(data)
        return path

    official = image("official")
    images = {
        "wrong-pin": image("wrong-id", identity="d" * 64),
        "wrong-version": image("dev", base_version="13.9.9-dev"),
        "wrong-raw": image("bad-raw", raw=b"wrong raw bytes"),
        "wrong-efi": image("bad-efi", firmware=b"wrong EFI bytes"),
        "missing-base": work / "missing",
    }
    index = source / "app/Resources/Packages.gz"
    runtime = work / "runtime-manifest.json"
    runtime.write_text(json.dumps({"disk_id": disk_id, "manifest_version": version, "packages_index": {
        "resource": "Packages.gz", "sha256": digest(index.read_bytes())}}))
    guest = work / "guest"
    guest.write_bytes(b"fixture guest " + commit.encode())

    def run(case):
        proof = work / case
        proof.mkdir(mode=0o700)
        if case == "directory-mode":
            proof.chmod(0o755)
        result_path = proof / "m1-result.json"
        if case == "existing-result":
            result_path.write_text("preserve previous result\n")
        candidate = proof / "candidate.dmg"
        candidate.write_bytes(b"fixture candidate image\n")
        dmg_sha = digest(candidate.read_bytes())
        supplied = images.get(case, official)
        info = proof / "mounted.plist"
        app_commit = "2" * 40 if case == "wrong-commit" else commit
        info.write_bytes(plistlib.dumps({
            "CCHGitCommit": app_commit, "CFBundleIdentifier": "com.cchouse.app",
            "CCHGuestdCommit": commit, "CCHGuestBinChecksums": {"cch-guestd": digest(guest.read_bytes())},
            "CCHXrayVersion": "fixture", "CCHXraySHA256": "a" * 64,
        }))
        mount_trace = proof / "attached"
        vm_trace = proof / "vm-run"
        env = dict(os.environ, PATH=f"{tools}:{os.environ['PATH']}", TEST_SOURCE_COMMIT=commit,
                   TEST_CASE=case, TEST_PARSER=str(parser), TEST_INFO=str(info), TEST_MOUNT=str(mount_trace),
                   TEST_VM_RUN=str(vm_trace), CCH_GATE_DMG=str(candidate), CCH_GATE_REPORT_DIR=str(proof),
                   TEST_RUNTIME=str(runtime), TEST_INDEX=str(index), TEST_GUEST=str(guest),
                   CCH_GATE_BASE=str(supplied.resolve()), CCH_GATE_DL_CACHE="",
                   CCH_GATE_NODES=str(nodes),
                   CCH_GATE_LABEL="fixture_gate_password" if case == "leaked" else "candidate bench")
        acceptance = source / "scripts/release-acceptance.py"
        round_path = proof / "round.json"
        if case == "accepted":
            # An optional round file still tags the gate result; release acceptance binds by DMG digest.
            round_path.write_text(json.dumps({
                "round": "f" * 32, "app_commit": commit, "dmg_sha256": dmg_sha,
                "runtime": {"disk_id": disk_id, "version": version, "guestd_commit": commit}}))
        try:
            result = subprocess.run(["bash", gate, "L2"], env=env, text=True, capture_output=True, timeout=30)
        finally:
            # The real gate intentionally retains its private directory after a failed detach.
            # Our attach/detach was a stub, so no filesystem is mounted in that directory.
            if mount_trace.exists():
                gate_work = Path(mount_trace.read_text().strip()).parent
                assert re.fullmatch(r"/(?:private/)?tmp/cch-m1-gate\.[A-Za-z0-9]{6}", str(gate_work))
                if gate_work.exists():
                    assert case == "detach-failed", gate_work
                    shutil.rmtree(gate_work)
        expected = {
            "directory-mode": (2, "private CCH_GATE_REPORT_DIR"),
            "directory-owner": (2, "private CCH_GATE_REPORT_DIR"),
            "existing-result": (2, "candidate result already exists"),
            "changed-image": (1, "候选 DMG 在 L2 期间发生变化"),
            "app-exits": (1, "候选 App 提前退出"),
            "detach-failed": (1, "could not detach candidate"),
            "wrong-pin": (1, "公共盘与候选 App 的运行环境清单不符"),
            "wrong-raw": (1, "公共盘 raw 或 EFI SHA-256 不匹配"),
            "wrong-efi": (1, "公共盘 raw 或 EFI SHA-256 不匹配"),
            "wrong-version": (1, "公共盘与候选 App 的运行环境清单不符"),
            "missing-base": (1, "CCH_GATE_BASE 目录不存在"),
            "wrong-commit": (1, "提交与当前干净的 L2"),
            "leaked": (3, "report contained a node secret"),
            "accepted": (0, "m1-gate: PASS"),
        }
        code, message = expected[case]
        assert result.returncode == code and message in result.stderr, (case, result)
        if case in guards[:3]:
            assert not mount_trace.exists() and not vm_trace.exists(), case
        if case == "existing-result":
            assert result_path.read_text() == "preserve previous result\n"
            return
        if case in (*guards[:2], "detach-failed", "leaked"):
            assert not result_path.exists(), case
            assert vm_trace.is_file() == (case in ("detach-failed", "leaked")), case
            if case == "leaked":
                assert not (proof / "m1-result.md").exists()
            return
        report_path = proof / "m1-result.md"
        report = report_path.read_bytes()
        assert stat.S_IMODE(report_path.stat().st_mode) == 0o600, case
        assert stat.S_IMODE(result_path.stat().st_mode) == 0o600, case
        receipt = json.loads(result_path.read_bytes())
        verdict = {"accepted": "PASS"}.get(case, "FAIL")
        assert receipt["verdict"] == verdict and receipt["levels"] == "L2", (case, receipt)
        assert receipt["fails"] == int(verdict == "FAIL") and receipt["blocked"] == int(verdict == "BLOCKED")
        assert receipt["report_sha256"] == digest(report) and receipt["dmg_sha256"] == dmg_sha
        assert receipt["app_commit"] == app_commit
        if case not in ("accepted", "changed-image", "app-exits"):
            assert not vm_trace.exists(), case
            return
        assert vm_trace.is_file(), case
        assert receipt["disk_id"] == disk_id and receipt["base_version"] == version
        assert receipt["base_disk_sha256"] == disk_sha and receipt["guestd_commit"] == commit
        if case != "accepted":
            return
        assert receipt["round"] == json.loads(round_path.read_bytes())["round"]

        command = ["python3", "-I", acceptance, "--commit", commit,
                   "--plist", info, "--digest", dmg_sha, "--dmg", candidate.name, "--rust", "fixture",
                   "--cargo-lock", "a" * 64, "--team", "LTLULSL8A2", "--ci-run", "1",
                   "--evidence", proof, "--runtime-manifest", runtime]
        accepted = subprocess.run(command, text=True, capture_output=True, timeout=10)
        assert accepted.returncode == 0, accepted
        record = json.loads(accepted.stdout)
        assert record["result"] == "l2-verified" and record.get("local_tests") is None
        l2 = record["m1_gate"]
        assert l2["base_disk_sha256"] == disk_sha and l2["report_sha256"] == digest(report), l2
        line = f"- 公共盘 SHA-256：{disk_sha}\n".encode()
        assert report.count(line) == 1
        # Re-hash missing/duplicate records so the disk check must reject them independently.
        for changed, error in ((report + line, "base_disk_sha256"),
                               (report.replace(line, b""), "base_disk_sha256"),
                               (report + b"- report changed\n", "report_sha256")):
            report_path.write_bytes(changed)
            report_hash = digest(report if error == "report_sha256" else changed)
            result_path.write_text(json.dumps(dict(receipt, report_sha256=report_hash)))
            rejected = subprocess.run(command, text=True, capture_output=True, timeout=10)
            assert rejected.returncode != 0 and error in rejected.stderr, rejected
        report_path.write_bytes(report)
        for key, value in (("base_disk_sha256", "0" * 64), ("base_disk_sha256", "g" * 64),
                           ("report_sha256", None), ("report_sha256", "0" * 63)):
            result_path.write_text(json.dumps(dict(receipt, **{key: value})))
            rejected = subprocess.run(command, text=True, capture_output=True, timeout=10)
            assert rejected.returncode != 0 and key in rejected.stderr, (key, rejected)
        for key, value in (("dmg_sha256", "0" * 64), ("app_commit", "0" * 40), ("verdict", "FAIL")):
            result_path.write_text(json.dumps(dict(receipt, **{key: value})))
            rejected = subprocess.run(command, text=True, capture_output=True, timeout=10)
            assert rejected.returncode != 0 and "M1" in rejected.stderr, (key, rejected)
        for key in ("disk_id", "base_version", "guestd_commit"):
            result_path.write_text(json.dumps(dict(receipt, **{key: "mismatched"})))
            rejected = subprocess.run(command, text=True, capture_output=True, timeout=10)
            assert rejected.returncode != 0 and "M1 runtime disk ID, version or guestd commit" in rejected.stderr, rejected

    case = os.environ.get("TEST_M1_RESULT_GUARD")
    for case in (case,) if case else (*guards, "app-exits", "missing-base", "wrong-pin", "wrong-version", "wrong-raw",
                                      "wrong-efi", "wrong-commit", "leaked", "accepted"):
        run(case)
        print(f"PASS candidate evidence {case}")
PY
