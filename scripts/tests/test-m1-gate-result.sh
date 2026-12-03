#!/usr/bin/env bash
# Real gate, archive extraction, manifest parser, report, and acceptance. Stub only the mounted
# App, the VM work, and checkout metadata. Never start a VM or use a real data directory.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 -I - "$ROOT" <<'PY'
import hashlib
import io
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile

source = Path(sys.argv[1])
commit = "1" * 40
version = "13.1.2"
disk = b"fixture raw image"
efi = b"fixture EFI"
disk_sha = hashlib.sha256(disk).hexdigest()
guards = ("directory-mode", "directory-owner", "existing-result", "changed-image", "detach-failed")


def digest(data):
    return hashlib.sha256(data).hexdigest()


with tempfile.TemporaryDirectory(prefix="cch-l2-result-") as directory:
    work = Path(directory)
    repo = work / "repo"
    tools = work / "tools"
    tools.mkdir()
    for rel in ("scripts/m1-gate.sh", "scripts/m1-gate-kit.py", "scripts/m1-gate-manifest.swift",
                "scripts/base-unpack.sh", "guest-image/scripts/data-root-guard.sh", "guest-image/scripts/release-base.py"):
        target = repo / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source / rel, target)

    gate = repo / "scripts/m1-gate.sh"
    vm_stub = """run_l2_vm() {
  test "$1" = "$WORK/pinned-base" || { fail "VM received the wrong base"; return; }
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

    def archive(name, base_version=version, raw=disk, firmware=efi):
        path = work / f"{name}.tar.zst"
        manifest = {
            "version": base_version,
            "capabilities": ["share_bind", "netmode_dhcp", "display_scale", "claude_cache"],
            "release_policy": {"host_ssh_keys_included": False, "claude_code_baked": False},
            "disk": {"file": "debian13-arm64.raw", "sha256": disk_sha, "size_bytes": len(raw)},
            "efi": {"file": "debian13-arm64.efi", "sha256": digest(efi)},
        }
        tar = io.BytesIO()
        with tarfile.open(fileobj=tar, mode="w") as stream:
            for name, data in (("manifest.json", json.dumps(manifest).encode()),
                               ("debian13-arm64.raw", raw), ("debian13-arm64.efi", firmware)):
                member = tarfile.TarInfo(name)
                member.size = len(data)
                stream.addfile(member, io.BytesIO(data))
        path.write_bytes(subprocess.check_output(["zstd", "-qc"], input=tar.getvalue()))
        return path

    official = archive("official")
    dev = archive("dev", base_version="13.9.9-dev")
    archives = {
        "wrong-pin": (dev, official),
        "wrong-version": (dev, dev),
        "wrong-raw": ((bad_raw := archive("bad-raw", raw=b"wrong raw bytes")), bad_raw),
        "wrong-efi": ((bad_efi := archive("bad-efi", firmware=b"wrong EFI bytes")), bad_efi),
    }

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
        supplied, pinned = archives.get(case, (official, official))
        base_sha = digest(pinned.read_bytes())
        info = proof / "mounted.plist"
        app_commit = "2" * 40 if case == "wrong-commit" else commit
        info.write_bytes(plistlib.dumps({
            "CCHGitCommit": app_commit, "CFBundleIdentifier": "com.cchouse.app",
            "CCHBaseURL": "https://example.test/official.tar.zst", "CCHBaseSHA256": base_sha,
            "CCHBaseVersion": version, "CCHXrayVersion": "fixture", "CCHXraySHA256": "a" * 64,
        }))
        mount_trace = proof / "attached"
        vm_trace = proof / "vm-run"
        env = dict(os.environ, PATH=f"{tools}:{os.environ['PATH']}", TEST_SOURCE_COMMIT=commit,
                   TEST_CASE=case, TEST_PARSER=str(parser), TEST_INFO=str(info), TEST_MOUNT=str(mount_trace),
                   TEST_VM_RUN=str(vm_trace), CCH_GATE_DMG=str(candidate), CCH_GATE_REPORT_DIR=str(proof),
                   CCH_GATE_BASE=str(work / "optional-dev-directory"),
                   CCH_GATE_BASE_ARCHIVE="" if case == "missing-archive" else str(supplied),
                   CCH_GATE_NODES=str(nodes),
                   CCH_GATE_LABEL="fixture_gate_password" if case == "leaked" else "candidate bench")
        acceptance = source / "scripts/release-acceptance.py"
        round_path = proof / "round.json"
        if case == "accepted":
            subprocess.run(["python3", "-I", acceptance, "new-round", round_path, commit, dmg_sha, info, info],
                           check=True)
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
            "wrong-pin": (1, "归档或 raw/EFI 摘要校验失败"),
            "wrong-raw": (1, "归档或 raw/EFI 摘要校验失败"),
            "wrong-efi": (1, "归档或 raw/EFI 摘要校验失败"),
            "wrong-version": (1, "底包版本与候选 App 固定的官方版本不符"),
            "missing-archive": (4, "CCH_GATE_BASE_ARCHIVE"),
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
        report = (proof / "m1-result.md").read_bytes()
        assert stat.S_IMODE(result_path.stat().st_mode) == 0o600, case
        receipt = json.loads(result_path.read_bytes())
        verdict = {"accepted": "PASS", "missing-archive": "BLOCKED"}.get(case, "FAIL")
        assert receipt["verdict"] == verdict and receipt["levels"] == "L2", (case, receipt)
        assert receipt["fails"] == int(verdict == "FAIL") and receipt["blocked"] == int(verdict == "BLOCKED")
        assert receipt["report_sha256"] == digest(report) and receipt["dmg_sha256"] == dmg_sha
        assert receipt["app_commit"] == app_commit
        if case not in ("accepted", "changed-image", "app-exits"):
            assert not vm_trace.exists(), case
            assert receipt["base_archive_sha256"] == ""
            return
        assert vm_trace.is_file(), case
        assert receipt["base_archive_sha256"] == base_sha and receipt["base_version"] == version
        assert receipt["base_disk_sha256"] == disk_sha
        if case != "accepted":
            return
        assert receipt["round"] == json.loads(round_path.read_bytes())["round"]

        for scenario in ("fresh-install", "previous-base-upgrade"):
            scene = ["python3", "-I", acceptance, "scene", proof, scenario, candidate]
            subprocess.run(scene, env=env, check=True)
            result = subprocess.run(scene, env=env, capture_output=True)
            assert result.returncode != 0, "pre-existing screenshot directory reused"
        copied_report = proof / "upload.md"
        command = ["python3", "-I", source / "scripts/release-acceptance.py", "--commit", commit,
                   "--plist", info, "--digest", dmg_sha, "--dmg", candidate.name, "--rust", "fixture",
                   "--cargo-lock", "a" * 64, "--team", "LTLULSL8A2", "--ci-run", "1",
                   "--evidence", proof, "--report-out", copied_report, "--previous-plist", info, "--round-file", round_path]
        accepted = subprocess.run(command, text=True, capture_output=True, timeout=10)
        assert accepted.returncode == 0 and copied_report.read_bytes() == report, accepted
        assert json.loads(accepted.stdout)["m1_gate"]["base_disk_sha256"] == disk_sha
        copied_report.unlink()
        for key in ("base_archive_sha256", "base_version"):
            result_path.write_text(json.dumps(dict(receipt, **{key: "mismatched"})))
            rejected = subprocess.run(command, text=True, capture_output=True, timeout=10)
            assert rejected.returncode != 0 and "M1 base archive digest or version" in rejected.stderr, rejected

    case = os.environ.get("TEST_M1_RESULT_GUARD")
    for case in (case,) if case else (*guards, "app-exits", "missing-archive", "wrong-pin", "wrong-version", "wrong-raw",
                                      "wrong-efi", "wrong-commit", "leaked", "accepted"):
        run(case)
        print(f"PASS candidate evidence {case}")
PY
