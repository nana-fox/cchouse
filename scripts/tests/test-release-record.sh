#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 -I - "$ROOT" <<'PY'
import hashlib, json, os, plistlib, subprocess, sys, tempfile
from pathlib import Path

source = Path(sys.argv[1]) / "scripts"
# Exercise the actual dispatch with a sentinel stage, without packaging or signing.
phase = (source / "release.sh").read_text().split("  begin_phase tests\n", 1)[1].split("  begin_phase app-build\n", 1)[0]
with tempfile.TemporaryDirectory() as work:
    os.chdir(work)
    def git(*args):
        return subprocess.check_output(["git", *args], text=True).strip()

    git("init", "-q")
    git("config", "user.name", "Fixture")
    git("config", "user.email", "fixture@example.org")
    tools = dict.fromkeys(["swift", "rustc", "cargo", "xcodebuild"], "v1")
    for name in tools:
        Path(name).write_text('#!/bin/sh\nif [ "$1" = package ]; then echo clean-$3; else echo "${TOOLCHAINS:-v1}"; fi\n')
        Path(name).chmod(0o755)
    passed = ["app/Tests/ATests", "cli/Tests/BTests", "guest-image/tests/test-a.sh", "rust/host", "scripts/tests/test-b.sh"]
    plist = Path("app/Resources/Info.plist")
    for name in ("app/Tests/ATests/a", "cli/Tests/BTests/b", "rust/host/Cargo.toml", passed[2], passed[4], str(plist)):
        Path(name).parent.mkdir(parents=True, exist_ok=True)
        Path(name).touch()
    for name in ("release-acceptance.py", "release-tier.sh"):
        (Path("scripts") / name).write_bytes((source / name).read_bytes())
    Path("scripts/release-test-stage.sh").write_text('echo full "$@"\n')
    Path("scripts/privacy-audit.sh").write_text('echo audit\n')
    def revision(version="1", label="A"):
        plist.write_bytes(plistlib.dumps(dict(CFBundleVersion=version, CFBundleShortVersionString=version, Label=label)))
        git("add", "app", "cli", "rust", "scripts", "guest-image")
        git("commit", "-qm", "fixture", "--allow-empty")
        return git("rev-parse", "HEAD")

    base = revision()
    record = dict(commit=base, tree=git("rev-parse", "HEAD^{tree}"), scope="clean-all-v1", tools=tools, passed=passed,
                  failures=0, finished="2026-01-01 12:00:00", log_sha256="a"*64)
    errors = []
    def check(label, head=base, reuse=False, version="v1", raw=None, **changes):
        data = dict(record, **changes)
        data["sha256"] = hashlib.sha256(json.dumps(data, sort_keys=True).encode()).hexdigest()
        Path("record").write_text(raw if raw is not None else json.dumps(data))
        Path("record").chmod(0o600)
        env = dict(os.environ, ROOT=work, PATH=work+":"+os.environ["PATH"], RUSTC=work+"/rustc", TOOLCHAINS=version,
                   tier="light", clean="no", publish="yes", commit=head, test_record="record", release_log="log")
        r = subprocess.run(["bash", "-euc", phase + 'printf "%s" "$reused" >snapshot'],
                           env=env, capture_output=True, text=True)
        ran = [line for line in r.stdout.splitlines() if line.startswith(("full ", "clean-", "audit"))]
        ok = r.returncode == 0 and ran == (["audit"] if reuse else ["full --clean"]) + ["clean-app", "clean-cli"]
        if ok:
            snapshot = Path("snapshot").read_text()
            assert (json.loads(snapshot) == data) if reuse else not snapshot
        print("PASS" if ok else "RED", label, ran)
        if not ok:
            errors.append((label, r.stderr))

    check("identical tree", revision(), True)
    check("versions only", revision("2"), True)
    # The checkpoint is self-contained and does not depend on today's toolchain.
    Path("record").unlink()
    cmd = [sys.executable, "-I", "scripts/release-acceptance.py"]
    receipt = Path("release-tests.json")
    args = [git("rev-parse", "HEAD"), "b"*64, "heavy"]
    subprocess.check_call(cmd + ["tests-receipt", receipt, *args, "clean", Path("snapshot").read_text()])
    verify = cmd + ["verify-tests", ".", *args, hashlib.sha256(receipt.read_bytes()).hexdigest()]
    subprocess.check_call(verify)
    receipt.write_text("{}")
    assert subprocess.run(verify, capture_output=True).returncode != 0
    check("other plist field", revision(label="B"))
    Path("app/Tests/ATests/a").write_text("a")
    other = revision()
    check("source byte", other)
    Path("app/Tests/ATests/a").write_text("")
    Path(passed[-1]).write_text("#")
    check("test script", revision())
    check("changed toolchain", version="v2")
    check("partial", passed=passed[:-1])
    check("failure", failures=1)
    check("wrong failure type", failures=False)
    check("truncated", raw='{"commit":')
    check("other commit", commit=other, tree=git("rev-parse", other+"^{tree}"))
    check("missing object", commit="b"*40)
    check("other scope", scope="macos")
    assert not errors, errors
PY
