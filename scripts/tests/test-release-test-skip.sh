#!/usr/bin/env bash
# The release may skip test-release.sh and test-install-sh.sh only when their inputs are
# provably unchanged since the verified public release; every doubt runs them.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 -I - "$ROOT" <<'PY'
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile

source = Path(sys.argv[1])
acceptance = source / "scripts/release-acceptance.py"
sys.dont_write_bytecode = True  # Keep the release checkout clean.
spec = importlib.util.spec_from_file_location("release_acceptance", acceptance)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
tests = ["scripts/tests/test-install-sh.sh", "scripts/tests/test-release.sh"]
assert list(module.SCRIPT_TESTS) == tests

# Every tracked checkout path the two tests name must be a compared input or a fixture they write themselves.
fixtures = {
    "LICENSE", "THIRD_PARTY_NOTICES.md", "app/Resources/AppIcon.icns", "app/Resources/runtime-manifest.json",
    "app/Resources/legacy-runtime.json", "app/Sources/CCHGatewayC/include/cch_gateway.h", "rust/Cargo.lock", "rust/Cargo.toml",
    "rust/cch-gateway/include/cch_gateway.h", "scripts/check-release-test-hooks.sh", "scripts/m1-gate.sh",
    "scripts/privacy-audit.sh", "scripts/release-smoke.sh", "scripts/tests/test-run-shell-tests.sh",
    "scripts/with-case-sensitive-apfs.sh",
}
tracked = set(subprocess.check_output(["git", "-C", str(source), "ls-files"], text=True).split())
for test in tests:
    words = set(re.findall(r"[A-Za-z0-9_./-]+", (source / test).read_text()))
    named = {path for path in tracked if path in words or (path.startswith("scripts/") and path.count("/") == 1
                                                        and path.removeprefix("scripts/") in words)}
    unclassified = named - module.SCRIPT_TEST_INPUTS - fixtures - {module.INFO_PLIST}
    assert not unclassified, f"{test} names unclassified checkout files: {sorted(unclassified)}"
print("PASS every checkout path named by the release-script tests is a compared input or a fixture")

with tempfile.TemporaryDirectory() as temp:
    repo = Path(temp) / "repo"
    repo.mkdir()

    def git(*args, check=True):
        return subprocess.run(["git", "-C", str(repo), *args], check=check, capture_output=True, text=True).stdout.strip()

    def write(path, text="fixture\n"):
        target = repo / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)

    def info(version="0.1.0", build="1", **extra):
        return plistlib.dumps(dict(CFBundleIdentifier="com.cchouse.app", CFBundleShortVersionString=version,
                                   CFBundleVersion=build, LSUIElement=True, **extra)).decode()

    git("init", "-q", "-b", "main")
    git("config", "user.email", "fixture@example.invalid")
    git("config", "user.name", "fixture")
    for path in (*sorted(module.SCRIPT_TEST_INPUTS), "scripts/ux-live-audit.sh", "app/Sources/cchouse/App.swift",
                 "guest-image/tests/test-a.sh", "docs/notes.md"):
        write(path)
    write(module.INFO_PLIST, info())
    git("add", "-A")
    git("commit", "-qm", "base")
    base = git("rev-parse", "HEAD")
    git("tag", "-a", "v0.1.0", "-m", "release", "--no-sign")

    def candidate():
        git("add", "-A")
        git("commit", "-qm", "candidate", "--allow-empty")
        return git("rev-parse", "HEAD")

    def decide(head, tag="v0.1.0", commit=base):
        tier = json.dumps(dict(tier="heavy", reason="fixture", previous_tag=tag, previous_commit=commit))
        result = subprocess.run(["python3", "-I", str(acceptance), "skipped-tests", head], cwd=repo, input=tier,
                                capture_output=True, text=True)
        assert result.returncode == 0, result
        return json.loads(result.stdout) if result.stdout else None

    # Unrelated changes, an untouched-input script change and a version-only Info.plist bump may skip.
    write("app/Sources/cchouse/App.swift", "changed\n")
    write("docs/notes.md", "changed\n")
    write("scripts/ux-live-audit.sh", "changed\n")
    write("docs/new.md")
    write(module.INFO_PLIST, info("0.1.1", "2"))
    head = candidate()
    expected = dict(tests=tests, baseline_tag="v0.1.0", baseline_commit=base,
                    reason="release script test inputs unchanged since baseline")
    assert decide(head) == expected, decide(head)
    unchanged = head
    print("PASS unrelated changes and a version-only Info.plist bump skip the release-script tests")

    def must_run(label, change, **baseline):
        git("checkout", "-q", "--detach", unchanged)
        change()
        head = candidate()
        assert decide(head, **baseline) is None, label
        git("checkout", "-q", "--detach", unchanged)

    for path in sorted(module.SCRIPT_TEST_INPUTS):
        must_run(f"modified {path}", lambda path=path: write(path, "changed\n"))
    must_run("executable bit on an input", lambda: (repo / "install.sh").chmod(0o755))
    must_run("Info.plist non-version change", lambda: write(module.INFO_PLIST, info("0.1.1", "2", LSMinimumSystemVersion="15.0")))
    plist = info("0.1.1", "2")
    must_run("Info.plist true became 1", lambda: write(module.INFO_PLIST, plist.replace("<true/>", "<integer>1</integer>")))
    must_run("Info.plist duplicate key", lambda: write(module.INFO_PLIST, plist.replace(
        "<key>LSUIElement</key>", "<key>LSUIElement</key><true/><key>LSUIElement</key>")))
    must_run("Info.plist executable bit", lambda: (repo / module.INFO_PLIST).chmod(0o755))
    must_run("unreadable Info.plist", lambda: write(module.INFO_PLIST, "not a plist\n"))
    for path in ("scripts/new-helper.sh", "app/scripts/new.sh", "app/Resources/new.json", "guest-image/tests/test-b.sh"):
        must_run(f"new {path}", lambda path=path: write(path))
    must_run("deleted guest test", lambda: (repo / "guest-image/tests/test-a.sh").unlink())
    must_run("deleted untested script", lambda: (repo / "scripts/ux-live-audit.sh").unlink())
    print("PASS any input change, new or removed file in the script trees, or plist doubt runs both tests")

    assert decide(unchanged, tag=None, commit=None) is None
    assert decide(unchanged, tag="v0.1.0", commit="0" * 40) is None
    assert decide(unchanged, tag="v9.9.9") is None
    assert decide(unchanged, tag="main") is None
    assert decide(base, tag="v0.1.0", commit=unchanged) is None
    git("tag", "v0.1.0-light", base)
    assert decide(unchanged, tag="v0.1.0-light") is None
    git("checkout", "-q", "--orphan", "other")
    write("other.txt")
    orphan = candidate()
    assert decide(orphan) is None
    broken = subprocess.run(["python3", "-I", str(acceptance), "skipped-tests", unchanged], cwd=repo,
                            input="not json", capture_output=True, text=True)
    assert broken.returncode == 0 and broken.stdout == "", broken
    print("PASS a missing, mismatched, lightweight, non-ancestor or unreadable baseline runs both tests")

    # The receipt names the skipped tests and baseline; acceptance recomputes them before trusting it.
    git("checkout", "-q", "--detach", unchanged)
    out = Path(temp) / "out"
    out.mkdir(mode=0o700)
    digest = hashlib.sha256(b"dmg").hexdigest()

    def receipt(*skip, head=unchanged):
        path = out / "release-tests.json"
        path.unlink(missing_ok=True)
        return subprocess.run(["python3", "-I", str(acceptance), "tests-receipt", str(path), head, digest, "heavy",
                               "clean", *skip], cwd=repo, capture_output=True, text=True)

    def verify(head=unchanged):
        data = (out / "release-tests.json").read_bytes()
        return subprocess.run(["python3", "-I", str(acceptance), "verify-tests", str(out), head, digest, "heavy",
                               hashlib.sha256(data).hexdigest()], cwd=repo, capture_output=True, text=True)

    assert receipt(json.dumps(expected)).returncode == 0
    written = json.loads((out / "release-tests.json").read_text())
    assert written == dict(app_commit=unchanged, dmg_sha256=digest, tier="heavy", swift_mode="clean", result="pass",
                           skipped=expected), written
    assert verify().returncode == 0
    assert receipt().returncode == 0 and "skipped" not in json.loads((out / "release-tests.json").read_text())
    assert verify().returncode == 0
    print("PASS the tests receipt records skipped tests with baseline tag and commit and verifies them")

    for label, bad in (("other tests", dict(expected, tests=tests[:1])), ("other commit", dict(expected, baseline_commit="0" * 40)),
                       ("other tag", dict(expected, baseline_tag="v0.1.0-light")), ("extra field", dict(expected, note="x")),
                       ("not a record", "skip")):
        assert receipt(json.dumps(bad)).returncode != 0, label
        path = out / "release-tests.json"
        path.write_text(json.dumps(dict(written, skipped=bad)))
        path.chmod(0o600)
        result = verify()
        assert result.returncode != 0 and "skipped" in result.stderr, (label, result)
    git("checkout", "-q", "--detach", unchanged)
    write("install.sh", "changed\n")
    changed = candidate()
    assert receipt(json.dumps(expected), head=changed).returncode != 0
    path = out / "release-tests.json"
    path.write_text(json.dumps(dict(written, app_commit=changed)))
    path.chmod(0o600)
    result = verify(changed)
    assert result.returncode != 0 and "install.sh" in result.stderr, result
    print("PASS acceptance rejects a skip record whose tests, baseline or inputs no longer match")
PY
